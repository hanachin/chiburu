# frozen_string_literal: true
require_relative 'runtime_functions'
require_relative '../chiburu/lib/guest_vm'
module ChiburuPrototype
  module RubyIR
    # Reviewed orchestration copies of install_core/guest_eval. All execution,
    # lowering, lookup, exception and snapshot helpers remain inherited.
    # See diagnostic271/adapter-review.json for the exact original sources.
    class InitializationVM < GuestVM
      def runtime_functions
        @runtime_functions ||= RuntimeFunctions.new(rite.records)
      end
    def install_core(bytes)
      closure_class_contract!
      {'Float'=>'Numeric','Range'=>'Object','Symbol'=>'Object','Enumerable'=>'Object','Comparable'=>'Object','Module'=>'Object','Enumerator'=>'Object','NilClass'=>'Object','TrueClass'=>'Object','FalseClass'=>'Object'}.each do |name,parent|
        @classes[name] ||= {'id'=>(@classes.values.map{|c|c['id']}+ClosureValues::CLASS_IDS.values).max+1,'super'=>@classes.fetch(parent)['id'],'builtin'=>true}
      end
      %w[Enumerable Comparable Kernel].each{|name|@classes[name]['module']=true;@classes[name]['super']=nil}
      @classes['Class']['super']=@classes['Module']['id']
      {'TypeError'=>'StandardError','RangeError'=>'StandardError','ZeroDivisionError'=>'StandardError','IndexError'=>'StandardError','NameError'=>'StandardError','NoMethodError'=>'NameError','RegexpError'=>'StandardError','ScriptError'=>'Exception','SyntaxError'=>'ScriptError','LoadError'=>'ScriptError','NotImplementedError'=>'ScriptError'}.each do |name,parent|
        @classes[name] ||= {'id'=>(@classes.values.map{|entry|entry['id']}+ClosureValues::CLASS_IDS.values).max+1,'super'=>@classes.fetch(parent)['id'],'builtin'=>true}
      end
      @classes['ThreadError'] ||= {'id'=>(@classes.values.map{|entry|entry['id']}+ClosureValues::CLASS_IDS.values).max+1,'super'=>@classes.fetch('StandardError')['id'],'builtin'=>true}
      @classes['EncodingError'] ||= {'id'=>(@classes.values.map{|entry|entry['id']}+ClosureValues::CLASS_IDS.values).max+1,'super'=>@classes.fetch('StandardError')['id'],'builtin'=>true}
      %w[UndefinedConversionError InvalidByteSequenceError].each do |suffix|
        full='Encoding::'+suffix
        @classes[full] ||= {'id'=>(@classes.values.map{|entry|entry['id']}+ClosureValues::CLASS_IDS.values).max+1,'super'=>@classes['EncodingError']['id'],'builtin'=>true}
      end
      (@classes['Object']['includes'] ||= []).unshift('Kernel') unless @classes['Object'].fetch('includes', []).include?('Kernel')
      @method_visibility['Range#initialize_copy']='private'
      @method_visibility['Module#ruby2_keywords']='private'
      @method_visibility['Kernel#eval']='private'
      @method_visibility['Kernel#caller_locations']='private'
      @method_visibility['Kernel#caller']='private'
      @method_visibility['Kernel#raise']='private'
      @method_visibility['Kernel#fail']='private'
      core=RiteLite.new(bytes)
      offset = runtime_functions.append_owned(core.records, parent_id: 0, update_rlen: false) do |record|
        CoreOperations.annotate!(record)
      end
      @initializer_capture_slots=nil
      (@installed_core_roots ||= []) << offset
      # The core RITE executes before application initialization and may
      # reference built-in constants such as Object and String. Publish the
      # canonical ClassRefs in Object's constant table before executing it;
      # merely having an entry in @classes is not a Ruby constant binding.
      root_constants=(@classes.fetch('Object')['constants'] ||= {})
      @classes.each do |name,entry|
        next unless (entry['builtin'] || %w[Class Chiburu Host].include?(name)) && /\A[A-Z]\w*\z/.match?(name)
        next if entry['removed_constant']
        root_constants[name] ||= class_value(name)
      end
      file_constants=@classes.fetch('File').fetch('constants',{})
      file_constants['SEPARATOR'] ||= string_core_value('/')
      file_constants['ALT_SEPARATOR'] = nil unless file_constants.key?('ALT_SEPARATOR')
      # File.open consumers (notably logger) inspect these constants even when
      # the guest deliberately has no filesystem implementation. Mirror the
      # active CRuby's File::Constants metadata so the values match the host
      # platform instead of baking in POSIX flag numbers.
      %w[RDONLY WRONLY RDWR APPEND CREAT EXCL TRUNC NOCTTY NONBLOCK BINARY
         SYNC DSYNC RSYNC NOFOLLOW NOATIME DIRECT TMPFILE].each do |name|
        next unless File::Constants.const_defined?(name, false)
        file_constants[name] ||= File::Constants.const_get(name, false)
      end
      @classes['File']['constants']=file_constants
      prior_methods=@methods.dup
      reopened=@classes.transform_values{|entry|entry['reopened']}
      execute(offset,class_value('Object'),[])
      @installed_core_methods ||= {}
      @methods.each{|name,id|@installed_core_methods[name]=id unless prior_methods[name]==id}
      # Mutex is implemented by Chiburu's core RITE but its instance state is
      # carried by the native value codec. Mark that reopened core class so the
      # snapshot validator can distinguish it from an arbitrary guest class.
      @classes['Mutex']['builtin']=true if @classes['Mutex']
      @classes.each{|name,entry|reopened[name] ? entry['reopened']=reopened[name] : entry.delete('reopened') if entry['builtin']}
      @classes.each do |name,entry|
        next unless (entry['builtin'] || %w[Class Chiburu Host].include?(name)) && /\A[A-Z]\w*\z/.match?(name)
        next if entry['removed_constant']
        (@classes['Object']['constants'] ||= {})[name] ||= class_value(name)
      end
      if @classes['Encoding']
        constants=(@classes['Encoding']['constants'] ||= {})
        constants['UndefinedConversionError'] ||= class_value('Encoding::UndefinedConversionError')
        constants['InvalidByteSequenceError'] ||= class_value('Encoding::InvalidByteSequenceError')
      end
      if @rite.records.any?{|record|record[:symbols].include?('RUBY_VERSION')}
        # This guest models CRuby 4.0.0 regardless of the host tool Ruby.
        (@classes['Object']['constants'] ||= {})['RUBY_VERSION'] ||= string_core_value('4.0.0')
      end
      # Identify the executing implementation separately from the Ruby
      # language compatibility target. This is a guest core constant, so its
      # existence does not depend on whether this particular source bundle
      # happens to mention it.
      (@classes['Object']['constants'] ||= {})['RUBY_ENGINE'] ||= string_core_value('chiburu')
      # ENV is a dedicated guest facade, not a Hash and never inherits the
      # host process environment. The explicit build mapping is retained with
      # the facade for initialization reads and snapshot provenance.
      env_constants = (@classes['Object']['constants'] ||= {})
      unless env_constants.key?('ENV')
        @guest_environment_ref = allocate('Instance', 'class'=>'Object', 'ivars'=>{},
          'guest_environment'=>'initial-v1', 'environment_values'=>@guest_environment_values.dup)
        env_constants['ENV'] = @guest_environment_ref
      end
      self
    end

    private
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
        records = parsed.records
        offset = runtime_functions.append_owned(records, parent_id: record[:id], update_rlen: true)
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

    end
  end
end

module ChiburuPrototype
  module RubyIR
    # Keep the original outer install_core hooks, without prepending their
    # unrelated dispatch methods a second time. Binding the existing method
    # bodies preserves their lexical constants and their super chain here.
    expected = [GuestCoreIntrinsicLinker, GuestFixedBindings, GuestScalarParity, GuestCoreDefinitions]
    chain = []; method = GuestVM.instance_method(:install_core)
    while method
      chain << method.owner
      method = method.super_method
    end
    raise Invalid, 'unreviewed GuestVM install_core chain' unless chain == expected
    module InitializationFixedBindings
      define_method(:install_core, GuestFixedBindings.instance_method(:install_core))
    end
    module InitializationScalarParity
      define_method(:install_core, GuestScalarParity.instance_method(:install_core))
    end
    InitializationVM.prepend(InitializationScalarParity)
    InitializationVM.prepend(InitializationFixedBindings)
    module InitializationIntrinsicLinker
      define_method(:install_core, GuestCoreIntrinsicLinker.instance_method(:install_core))
    end
    InitializationVM.prepend(InitializationIntrinsicLinker)
  end
end

require_relative 'generated_functions'
ChiburuPrototype::RubyIR::InitializationVM.prepend(ChiburuPrototype::RubyIR::GeneratedFunctions)

require_relative 'method_functions'
ChiburuPrototype::RubyIR::InitializationVM.prepend(ChiburuPrototype::RubyIR::MethodFunctions)

require_relative 'initialization_state'
ChiburuPrototype::RubyIR::InitializationVM.prepend(ChiburuPrototype::RubyIR::InitializationState)

require_relative 'initialization_restore'
