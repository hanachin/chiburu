# frozen_string_literal: true
require 'open3'
require 'tempfile'
require 'tmpdir'
require 'digest'
require 'prism'
require_relative 'keyword_default_local_lowering'
require_relative 'implicit_super_block_lowering'

module ChiburuPrototype
  # Initialization-only APIs whose result depends on live guest execution
  # frames. These objects and dynamic RITE units are deliberately not treated
  # as request-runtime capabilities.
  module GuestInitRuntimeApis
    def execute(irep_id, self_value, arguments, **options)
      frame={irep:irep_id,pc:nil,self:self_value,method:(@execution_method_entries || []).last}
      (@guest_execution_frames ||=[]) << frame
      super
    ensure
      @guest_execution_frames.pop
    end

    def dispatch(receiver,name,args,record,ins,**kwargs,&block)
      if (frame=(@guest_execution_frames || []).last) && record && ins
        frame[:irep]=record[:id];frame[:pc]=ins[:pc]
      end
      if %w[caller caller_locations].include?(name) && implicit_kernel_call?(ins) && !guest_method_override?(receiver,name)
        (@initialization_only_api_sites ||= []) << {
          'kind'=>'kernel_'+name,'irep'=>record[:id],'pc'=>ins[:pc],
          'source_path'=>@source_loader_record_paths && @source_loader_record_paths[record[:id]],
          'line'=>source_loader_line(record,ins[:pc],@source_loader_record_paths && @source_loader_record_paths[record[:id]])
        }
        return guest_caller_locations(args,record,ins) if name=='caller_locations'
        locations,frames=guest_caller_locations(args,record,ins,with_frames:true)
        return guest_caller_strings(locations,frames)
      end
      if name=='eval' && implicit_kernel_call?(ins) && !guest_method_override?(receiver,name)
        return guest_eval(args,receiver,record,ins,kwargs)
      end
      location=core_object(receiver)
      if location && location['kind']=='ClassRef' && %w[class_eval module_eval].include?(name) &&
          !kwargs.fetch(:block) && kwargs.fetch(:keywords,[]).empty? && guest_string_value?(args.first)
        owner=location['name']
        singleton=@classes.dig(owner,'singleton_class') || definition_singleton(receiver)
        override=lookup_instance_method_entry(singleton,name)
        return super if override && !(@installed_core_methods || {}).value?(override[1])
        # String class_eval has class/module self and a fresh lexical scope for
        # the target. Reuse initialization eval's compiler, source mapping,
        # digest, and fail-closed local/control-flow checks.
        return guest_eval([args[0],nil,*args.drop(1)],receiver,record,ins,kwargs,
          scope_owner:owner,scope_nesting:[owner])
      end
      if location && location['kind']=='Instance' && location['class']=='Thread::Backtrace::Location'
        return guest_location_dispatch(receiver,name,args,record,ins)
      end
      super
    end

    def snapshot
      result=super
      if result.fetch('objects').any?{|object|object['kind']=='Instance' && object['class']=='Thread::Backtrace::Location'}
        raise Unsupported,'caller_locations objects are initialization-only and cannot be saved'
      end
      result['initialization_eval_units']=@initialization_eval_units.dup if @initialization_eval_units && !@initialization_eval_units.empty?
      if @initialization_only_api_sites && !@initialization_only_api_sites.empty?
        result['source_loader'] ||= {}
        result['source_loader']['initialization_only_api_sites']=@initialization_only_api_sites.uniq
      end
      result
    end

    private

    def implicit_kernel_call?(ins)
      ins && %w[SSEND SSEND0 SSENDB].include?(ins[:op])
    end

    def guest_method_override?(receiver,name)
      object=core_object(receiver)
      owner=object && object['singleton_class'] || core_class(receiver)
      entry=lookup_instance_method_entry(owner,name)
      !!entry && !(@installed_core_methods || {}).value?(entry[1])
    end

    def guest_caller_locations(args,record,ins,with_frames:false)
      unsupported(record,ins,'caller_locations supports only skip and optional length') unless args.length<=2
      skip=args.empty? ? 1 : guest_integer(args[0],record,ins)
      length=args.length<2 || args[1].nil? ? nil : guest_integer(args[1],record,ins)
      core_error('ArgumentError',"negative level (#{skip})") if skip<0
      core_error('ArgumentError',"negative size (#{length})") if length && length<0
      frames=Array(@guest_execution_frames).reverse.drop(skip)
      frames=frames.take(length) if length
      pairs=frames.filter_map{|frame|location=guest_location_for(frame);[location,frame] if location}
      values=allocate('Array','elements'=>pairs.map(&:first))
      with_frames ? [values,pairs.map(&:last)] : values
    end

    def guest_caller_strings(locations,frames)
      values=obj(locations).fetch('elements').each_with_index.map do |location,index|
        object=obj(location);ivars=object.fetch('ivars')
        path=string_core_host(ivars.fetch('@path'));line=ivars.fetch('@lineno')
        frame=frames[index]
        method=frame && frame[:method]
        label=method ? method : '<main>'
        core_string("#{path}:#{line}:in '#{label}'")
      end
      allocate('Array','elements'=>values)
    end

    def guest_integer(value,record,ins)
      return value if value.is_a?(Integer)
      type=core_class(value)
      core_error('TypeError','no implicit conversion from nil to integer') if type=='NilClass'
      core_error('TypeError','no implicit conversion of String into Integer') if type=='String'
      converted=core_send(value,'to_int')
      unsupported(record,ins,'integer argument conversion is unsupported') unless converted.is_a?(Integer)
      converted
    rescue GuestVM::GuestRaised
      raise
    end

    def guest_location_for(frame)
      record=@rite.records[frame[:irep]]
      return nil unless record
      pc=frame[:pc]
      maps=record.fetch(:debug_source_maps,[])
      map=maps.select{|candidate|candidate['start']<= (pc || 0)}.max_by{|candidate|candidate['start']} || maps.first
      return nil unless map
      line=map['points'].select{|point|point[0]<= (pc || 0)}.last&.last || record[:source_location]&.last
      return nil unless line
      path=@source_loader_record_paths && @source_loader_record_paths[frame[:irep]] || map['file']
      method=frame[:method]
      label=method && method.split('#',2).last || '<main>'
      @classes['Thread::Backtrace::Location'] ||= {'id'=>(@classes.values.map{|entry|entry['id']}.max||0)+1,'super'=>@classes.fetch('Object')['id'],'builtin'=>true}
      allocate('Instance','class'=>'Thread::Backtrace::Location','ivars'=>{
        '@path'=>core_string(path),'@absolute_path'=>core_string(path),'@lineno'=>line,
        '@label'=>core_string(label),'@base_label'=>core_string(label)
      })
    end

    def guest_location_dispatch(receiver,name,args,record,ins)
      object=obj(receiver);core_arity!(args,0)
      return object.fetch('ivars').fetch('@'+name) if %w[path absolute_path lineno label base_label].include?(name)
      if name=='to_s'
        path=string_core_host(object['ivars']['@path']);line=object['ivars']['@lineno'];label=string_core_host(object['ivars']['@label'])
        return core_string("#{path}:#{line}:in `#{label}'")
      end
      core_error('NoMethodError',"undefined method `#{name}' for Thread::Backtrace::Location")
    end

    def guest_eval(args,self_value,record,ins,kwargs,scope_owner:nil,scope_nesting:nil)
      unsupported(record,ins,'eval keywords and blocks are not supported') unless kwargs.fetch(:keywords,[]).empty? && !kwargs[:block]
      unsupported(record,ins,'eval accepts a source and optional nil Binding, filename, and line') unless (1..4).cover?(args.length)
      source_obj=core_object(args[0]);unsupported(record,ins,'eval source must be a String') unless source_obj && source_obj['kind']=='String'
      unsupported(record,ins,'eval Binding/local-variable evaluation is unsupported') if args.length>1 && !args[1].nil?
      filename=args.length>2 ? string_core_host(string_core_convert(args[2])) : '(eval)'
      line=args.length>3 ? guest_integer(args[3],record,ins) : 1
      core_error('ArgumentError','line number must be positive') unless line.is_a?(Integer) && line>0
      source=[source_obj.fetch('bytes')].pack('H*').force_encoding(Encoding::UTF_8)
      source_digest=Digest::SHA256.hexdigest(source.b)
      source_bytes=source.bytesize
      eval_reject_unsupported_context!(source,filename,record,ins)
      source=eval_source_file_constants(source,filename)
      source=("\n"*(line-1))+source
      defined_lowering = @source_loader_entry && DefinedConstantLowering.new(filename,source)
      source=defined_lowering.source if defined_lowering
      keyword_lowering = @source_loader_entry && KeywordDefaultLocalLowering.new(filename,source)
      source=keyword_lowering.source if keyword_lowering
      super_lowering = @source_loader_entry && ImplicitSuperBlockLowering.new(filename,source)
      source=super_lowering.source if super_lowering
      mrbc=ENV['MRBC'];unsupported(record,ins,'eval requires configured mrbc 4.0') unless mrbc && File.executable?(mrbc)
      Dir.mktmpdir('chiburu-eval-') do |directory|
        input=File.join(directory,File.basename(filename.empty? ? '(eval)' : filename))
        input += '.rb' unless File.extname(input)=='.rb'
        output=File.join(directory,'eval.mrb')
        File.binwrite(input,source.b)
        log,status=Open3.capture2e(mrbc,'-g','-o',output,input)
        core_error('SyntaxError',log) unless status.success?
        compiled=File.binread(output)
        compiled=KeywordDefaultLocalLowering.normalize_rite(compiled,keyword_lowering.manifest) if keyword_lowering
        compiled=ImplicitSuperBlockLowering.normalize_rite(compiled,super_lowering.manifest) if super_lowering
        parsed=RiteLite.new(compiled)
        offset=@rite.records.length
        records=Marshal.load(Marshal.dump(parsed.records))
        records.each do |entry|
          entry[:id]+=offset;entry[:children]=entry.fetch(:children,[]).map{|child|child+offset}
        end
        parent=@rite.records.fetch(record[:id]);parent[:children] << offset;parent[:rlen]=parent.fetch(:rlen,0)+1
        @rite.records.concat(records)
        owner=scope_owner || @definition_frames.last || core_class(self_value) || 'Object'
        nesting=scope_nesting || @record_nesting.fetch(record[:id],[]).dup
        # Eval source is a compilation unit even when Ruby supplies no
        # explicit filename. Keep a stable virtual path for synthetic
        # callsite matching; record provenance still retains the user-facing
        # filename above.
        dynamic_paths={}
        dynamic_path=File.expand_path(filename)
        records.each do |entry|
          @record_owners[entry[:id]]=owner if @record_owners
          @record_nesting[entry[:id]]=nesting.dup if @record_nesting
          (@source_loader_record_paths ||= {})[entry[:id]]=dynamic_path if @source_loader_entry && (defined_lowering || keyword_lowering)
          dynamic_paths[entry[:id]]=dynamic_path if defined_lowering
        end
        if defined_lowering || keyword_lowering || super_lowering
          # The newly compiled eval IREPs may introduce captures that were
          # not visible when the original bundle's capture map was built.
          @initializer_capture_slots=nil
        end
        if defined_lowering
          source_loader_register_call_sites(records,defined_lowering.manifest,dynamic_paths)
        end
        (@initialization_eval_units ||= []) << {
          'filename'=>filename,'line'=>line,'sha256'=>source_digest,'bytes'=>source_bytes,
          'root_irep'=>offset,'defined_constant_lowerings'=>defined_lowering&.manifest || [],
          'keyword_default_local_lowerings'=>keyword_lowering&.manifest || [],
          'implicit_super_block_lowerings'=>super_lowering&.manifest || [],
          'lowered_sha256'=>Digest::SHA256.hexdigest(source.b)
        }
        execute(offset,self_value,[])
      end
    end

    def guest_string_value?(value)
      object=core_object(value)
      object && object['kind']=='String'
    end

    def eval_reject_unsupported_context!(source,filename,record,ins)
      parsed=Prism.parse(source,filepath:filename)
      core_error('SyntaxError',parsed.errors.map(&:message).join('; ')) unless parsed.success?
      nodes=[parsed.value];reads=[];writes=[];control=[]
      until nodes.empty?
        node=nodes.pop
        # A method definition is a local-variable scope boundary. Its
        # parameters and assignments belong to the method body, never to the
        # caller's Binding. In particular, generated source such as
        # `def wrapper(*args, **options); super(*args, **options); end` must
        # not be rejected as though args/options were captured eval locals.
        # The nested body is compiled into its own IREP below, where mrbc
        # performs the authoritative local-variable analysis.
        next if node.is_a?(Prism::DefNode)
        reads << node.name.to_s if node.is_a?(Prism::LocalVariableReadNode)
        writes << node.name.to_s if node.is_a?(Prism::LocalVariableWriteNode) || node.is_a?(Prism::LocalVariableTargetNode)
        if node.is_a?(Prism::CallNode) && node.receiver.nil? && node.arguments.nil? && node.block.nil?
          reads << node.name.to_s if eval_active_local_names.include?(node.name.to_s)
        end
        control << node.type if %i[return_node break_node next_node redo_node retry_node yield_node forwarding_super_node].include?(node.type)
        nodes.concat(node.compact_child_nodes)
      end
      external=(reads-writes).uniq
      unsupported(record,ins,"eval references unavailable local variables: #{external.join(', ')}") unless external.empty?
      unsupported(record,ins,"eval control flow requires its caller frame: #{control.first}") unless control.empty?
    end

    def eval_active_local_names
      names=[]
      frame=@initializer_frames&.last
      env=frame && frame[:env]
      while env
        env_object=obj(env)
        scope_id=env_object['scope_irep']
        scope=@rite.records[scope_id] if scope_id.is_a?(Integer) && scope_id>=0
        names.concat(Array(scope && scope[:local_names]).compact.map(&:to_s))
        env=env_object['parent']
      end
      names.uniq
    end

    def eval_source_file_constants(source,filename)
      parsed=Prism.parse(source,filepath:filename)
      replacements=[]
      nodes=[parsed.value]
      until nodes.empty?
        node=nodes.pop
        replacements << [node.location.start_offset,node.location.end_offset,filename.dump.b] if node.is_a?(Prism::SourceFileNode)
        nodes.concat(node.compact_child_nodes)
      end
      bytes=source.b.dup
      replacements.sort_by(&:first).reverse_each do |start,finish,replacement|
        bytes[start...finish]=replacement
      end
      bytes.force_encoding(Encoding::UTF_8)
    end
  end

  GuestVM.prepend(GuestInitRuntimeApis)
end
