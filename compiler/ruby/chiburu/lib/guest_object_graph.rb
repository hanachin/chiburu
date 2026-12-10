# frozen_string_literal: true
require_relative 'request_reference_flow'
require_relative 'object_graph'
module ChiburuPrototype
  class GuestVM
    alias_method :allocate_before_graph, :allocate
    def allocate(kind, fields)
      @object_graph_used = true if (kind == 'Instance' && fields['class'] != 'App') || %w[Float Range].include?(kind)
      if %w[NativeProc Enumerator Mutex].include?(kind)
        @object_graph_used = true
        closure_class_contract! if kind == 'NativeProc'
        @classes['Enumerator'] ||= {'id'=>@classes.values.map{|c|c['id']}.max+1,'super'=>1,'builtin'=>true} if kind == 'Enumerator'
      end
      if %w[Instance String Array Hash Range Closure GuestException NativeProc Enumerator Mutex].include?(kind)
        fields = {'frozen'=>false}.merge(fields)
      end
      fields=fields.merge('frozen'=>true) if kind=='Float'
      if kind == 'Hash'
        fields = {'default'=>nil,'default_proc'=>nil,'default_mode'=>'value','compare_by_identity'=>false,'ruby2_keywords_hash'=>false}.merge(fields)
        fields['entries']=fields.fetch('entries').map{|key,value|[insertion_hash_key(key,identity:fields['compare_by_identity']),value]}
      end
      allocate_before_graph(kind, fields)
    end

    # Staged duplicate identities do not consume the historical allocator's
    # IDs. Schema4 materializes them as ordinary object IDs; schema2/3's
    # adapter retains its historical key-ID view for byte compatibility.
    def insertion_hash_key(key,identity: false)
      return key if identity || !key.is_a?(Hash) || !key.key?('ref')
      original=obj(key)
      return key unless original['kind']=='String' && !original['frozen']
      @key_shadow_next=(@key_shadow_next || 0)-1
      @key_shadow_sources ||= {}; @key_shadow_sources[@key_shadow_next]=key['ref']
      @heap[@key_shadow_next]=Marshal.load(Marshal.dump(original)).merge('id'=>@key_shadow_next,'frozen'=>true)
      ref(@key_shadow_next)
    end

    def legacy_key_id_view(data)
      return data unless @key_shadow_sources && !@key_shadow_sources.empty?
      rewrite=nil
      rewrite=lambda do |value|
        case value
        when Array then value.map{|child|rewrite.call(child)}
        when Hash
          return ref(@key_shadow_sources[value['ref']]) if value.keys==['ref'] && @key_shadow_sources.key?(value['ref'])
          value.to_h{|name,child|[name,rewrite.call(child)]}
        else value end
      end
      objects=data['objects'].map do |object|
        original=@key_shadow_sources[object['id']]
        rewrite.call(original ? @heap.fetch(original) : object)
      end
      rewrite.call(data).merge('objects'=>objects.uniq{|object|object['id']}.sort_by{|object|object['id']})
    end

    def intern_symbol(name)
      @intern_symbols ||= {}
      {'symbol'=>(@intern_symbols[name] ||= @intern_symbols.length + 1)}
    end

    def admit_legacy_entry!(record,ins,arguments)
      aspec=ins.fetch(:args).first
      spec=ClosureValues::PositionalEntry.decode(aspec)
      unsupported(record,ins,'legacy initialization requires exact required-only positional ENTER') unless aspec==(spec.fetch(:required)<<18)
      bound=ClosureValues::PositionalEntry.bind(aspec,arguments,strict:true,
        array_elements:->(_value){nil},make_array:->(_values){raise Unsupported,'unexpected legacy rest binding'})
      unsupported(record,ins,bound.fetch(:error)) if bound[:error]
      # Fixed positional arguments are already in r1..rn. The common binder
      # proves their admission; optional/default-PC work belongs to the full
      # Closure initializer and is never emulated by ENTER noop.
      nil
    end

    def lookup_instance_method_entry(owner,name)
      definition_ancestors(owner).each do |candidate|
        return nil if @classes[candidate].fetch('undefined_methods',[]).include?(name)
        key="#{candidate}##{name}"
        return [key,@methods[key],@method_closures[key]] if @methods.key?(key)
      end
      nil
    end

    def lookup_instance_method(owner,name)
      lookup_instance_method_entry(owner,name)&.[](1)
    end

    alias_method :dispatch_before_graph, :dispatch
    def dispatch(receiver, name, arguments, record, ins, block: nil, keywords: [])
      value = receiver.is_a?(Hash) && receiver.key?('ref') ? obj(receiver) : nil
      if value && value['kind']=='Instance' && value['guest_environment']=='initial-v1'
        singleton=value['singleton_class']
        override=singleton && lookup_instance_method_entry(singleton,name)
        if override
          key,id,closure=override
          return execute_guest_method_entry(key,id,receiver,arguments,closure:closure,block:block,keywords:keywords)
        end
        return guest_environment_dispatch(receiver,name,arguments,record,ins,block:block,keywords:keywords)
      end
      native_keyword = value && (value['kind'] == 'Hash' || name == 'freeze' || (value['kind'] == 'ClassRef' && value['name'] == 'Hash'))
      unsupported(record, ins, 'native operation does not accept explicit keywords') if native_keyword && !keywords.empty?
      if value && name == 'freeze' && arguments.empty? && %w[Instance String Array Hash Closure GuestException Mutex].include?(value['kind'])
        value['frozen'] = true
        singleton=value['singleton_class']
        @classes[singleton]['frozen']=true if singleton && @classes[singleton]
        @object_graph_used = true
        return receiver
      end
      if value && value['kind'] == 'ClassRef' && value['name'] == 'Hash' && name == 'new'
        unsupported(record, ins, 'Hash.new supports at most one default or one block') unless arguments.length <= 1 && !(block && !arguments.empty?)
        @object_graph_used = true
        return allocate('Hash', 'entries'=>[], 'default'=>arguments.first,
          'default_proc'=>block, 'default_mode'=>block ? 'proc' : 'value')
      end
      if value && value['kind']=='ClassRef' && value['name']=='Mutex' && name=='new'
        singleton=@classes.dig('Mutex','singleton_class')
        return super if singleton && lookup_instance_method_entry(singleton,'new')
        @object_graph_used=true
        instance=allocate('Mutex','class'=>'Mutex','locked'=>false,'ivars'=>{})
        entry=lookup_instance_method_entry('Mutex','initialize')
        if entry
          key,id,closure=entry
          execute_guest_method_entry(key,id,instance,arguments,closure:closure,block:block,keywords:keywords)
        else
          core_arity!(arguments,0)
          core_error('ArgumentError','no keywords accepted') unless keywords.empty?
        end
        return instance
      end
      if value && value['kind']=='ClassRef' && value['name']=='Monitor' && name=='new' && @classes.dig('Monitor','monitor_core')=='reentrant-lock-v1'
        core_arity!(arguments,0);core_error('ArgumentError','no keywords accepted') unless keywords.empty?
        core_error('ArgumentError','no block given') if block
        @object_graph_used=true
        return allocate('Instance','class'=>'Monitor','ivars'=>{},'monitor_owner'=>nil,'monitor_count'=>0)
      end
      if value && value['kind'] == 'ClassRef' && name == 'new' && @classes.dig(value['name'],'singleton_of')
        core_error('TypeError', "can't create instance of singleton class")
      end
      if value && value['kind']=='ClassRef' && name=='new' && @classes.dig(value['name'],'anonymous') && definition_native_ancestor?(value['name'],'Numeric')
        @object_graph_used=true
        instance=allocate('Instance','class'=>value['name'],'ivars'=>{})
        initializer_entry=lookup_instance_method_entry(value['name'],'initialize')
        if initializer_entry
          initializer_key,initializer,initializer_closure=initializer_entry
          execute_guest_method_entry(initializer_key,initializer,instance,arguments,closure:initializer_closure,block:block,keywords:keywords)
        elsif !arguments.empty? || !keywords.empty? || block
          unsupported(record,ins,'constructor arguments require known initializer')
        end
        return instance
      end
      # User classes use Class#new even when there are no explicit arguments.
      # Invoke initialize as an internal call so its Ruby-private visibility
      # does not block construction.
      if value && value['kind']=='ClassRef' && name=='new' && @classes.key?(value['name']) &&
          !@classes[value['name']]['builtin'] && !definition_exception_class?(value['name'])
        @object_graph_used=true
        instance=allocate('Instance','class'=>value['name'],'ivars'=>{})
        initializer_entry=lookup_instance_method_entry(value['name'],'initialize')
        if initializer_entry
          initializer_key,initializer,initializer_closure=initializer_entry
          execute_guest_method_entry(initializer_key,initializer,instance,arguments,closure:initializer_closure,block:block,keywords:keywords)
        elsif !arguments.empty? || !keywords.empty?
          core_error('ArgumentError','wrong number of arguments')
        end
        return instance
      end
      if value && value['kind'] == 'ClassRef' && name == 'new' && @classes.key?(value['name']) && !%w[Class Module Proc Hash].include?(value['name']) && (!arguments.empty? || !keywords.empty? || block)
        @object_graph_used = true
        instance = allocate('Instance','class'=>value['name'],'ivars'=>{})
        initializer_entry = lookup_instance_method_entry(value['name'],'initialize')
        unsupported(record, ins, 'constructor arguments require known initializer') unless initializer_entry
        _initializer_key,initializer,initializer_closure=initializer_entry
        execute_guest_method_entry(_initializer_key,initializer, instance, arguments, closure:initializer_closure, block: block, keywords: keywords)
        return instance
      end
      if value && value['kind'] == 'Hash'
        if name == 'compare_by_identity' && arguments.empty?
          unsupported(record,ins,'write to frozen Hash') if value['frozen']
          unsupported(record,ins,'identity mode change with existing entries is not supported') unless value['entries'].empty?
          @object_graph_used=true; value['compare_by_identity']=true; return receiver
        end
        if name == '[]=' && arguments.length == 2
          unsupported(record,ins,'write to frozen Hash') if value['frozen']
          @object_graph_used = true
          entry = value['entries'].find{|key,_|value['compare_by_identity'] ? key==arguments[0] : guest_equal?(key,arguments[0])}
          entry ? entry[1] = arguments[1] : value['entries'] << [insertion_hash_key(arguments[0],identity:value['compare_by_identity']),arguments[1]]
          return arguments[1]
        end
        if name == 'default_proc=' && arguments.length == 1
          unsupported(record,ins,'write to frozen Hash') if value['frozen']
          proc_value=arguments[0]
          unless proc_value.nil?
            unsupported(record,ins,'default_proc must be nil or known Closure') unless proc_value.is_a?(Hash) && proc_value.keys==['ref']
            closure=obj(proc_value)
            unsupported(record,ins,'default_proc must be known Closure') unless closure['kind']=='Closure'
            if closure['strict']
              spec=ClosureValues::PositionalEntry.decode(@rite.records[closure['irep']][:instructions].first[:args].first)
              minimum=spec[:required]+spec[:post]; maximum=minimum+spec[:optional]
              unsupported(record,ins,'strict default_proc must accept two arguments') unless (spec[:rest]==1 || spec[:optional]>0) ? minimum<=2 : minimum==2
            end
          end
          @object_graph_used=true; value['default']=nil; value['default_proc']=proc_value; value['default_mode']=proc_value ? 'proc':'value'
          return proc_value
        end
        if name == '[]' && arguments.length == 1
          entry=value['entries'].find{|key,_|value['compare_by_identity'] ? key==arguments[0] : guest_equal?(key,arguments[0])}
          return entry[1] if entry
          return value['default'] if value['default_mode']=='value'
          closure=obj(value['default_proc'])
          return execute(closure['irep'],closure['self'],[receiver,arguments[0]],closure:value['default_proc'])
        end
        if name == 'default=' && arguments.length == 1
          unsupported(record,ins,'write to frozen Hash') if value['frozen']
          @object_graph_used = true
          value['default']=arguments[0]; value['default_proc']=nil; value['default_mode']='value'
          return arguments[0]
        end
      end
      if value && value['kind'] == 'Instance'
        id = lookup_instance_method(value['class'],name)
        return execute(id,receiver,arguments,block: block,keywords: keywords) if id
      end
      dispatch_before_graph(receiver,name,arguments,record,ins,block: block,keywords: keywords)
    end

    def guest_environment_dispatch(receiver,name,arguments,record,ins,block:nil,keywords:[])
      env=core_object(receiver).fetch('environment_values')
      supported=%w[[] fetch key? has_key? include? member? size length empty? keys values to_h to_hash]
      return dispatch_before_graph(receiver,name,arguments,record,ins,block:block,keywords:keywords) unless supported.include?(name)
      core_error('ArgumentError','ENV operation does not accept keywords') unless keywords.empty?
      if name=='[]' || %w[key? has_key? include? member?].include?(name) || name=='fetch'
        minimum=name=='fetch' ? 1 : 1
        maximum=name=='fetch' ? 2 : 1
        core_arity!(arguments,minimum..maximum)
        key=guest_environment_key(arguments.first)
        if name=='fetch'
          return guest_environment_string(env.fetch(key)) if env.key?(key)
          return dispatch(block,'call',[arguments.first],record,ins) if block
          return arguments[1] if arguments.length==2
          core_error('KeyError',"key not found: #{key.inspect}")
        end
        return name=='[]' ? (env.key?(key) ? guest_environment_string(env.fetch(key)) : nil) : env.key?(key)
      end
      core_arity!(arguments,0)
      case name
      when 'size','length' then env.size
      when 'empty?' then env.empty?
      when 'keys' then allocate('Array','elements'=>env.keys.map{|key|guest_environment_string(key)})
      when 'values' then allocate('Array','elements'=>env.values.map{|value|guest_environment_string(value)})
      when 'to_h','to_hash'
        entries=env.map{|key,value|[guest_environment_string(key),guest_environment_string(value)]}
        allocate('Hash','entries'=>entries)
      end
    end

    def guest_environment_string(value)
      result=string_core_value(value)
      obj(result)['frozen']=true
      result
    end

    def guest_environment_key(value)
      string=string_core_convert(value)
      key=string_core_host(string)
      core_error('ArgumentError','environment variable name contains a null byte') if key.include?("\0")
      key
    end

    alias_method :snapshot_before_graph, :snapshot
    def snapshot
      data = snapshot_before_graph
      @rite.records.each{|record|record[:instructions].each{|ins|intern_symbol(symbol(record,ins[:args][1])) if ins[:op]=='LOADSYM'}}
      need = RequestReferenceFlow.needed?(data['ireps'],data['methods'],data['classes']) || @object_graph_used || @intern_symbols&.any? || data['objects'].any?{|o|o['kind']=='Instance' && (o['id'] != @root_app_id || o['class'] != 'App')}
      unless need
        if @graph_standard_error_reserved && !@closure_classes_registered
          data=Marshal.load(Marshal.dump(data));data.fetch('classes').delete('StandardError')
          data.fetch('classes').fetch('RuntimeError')['super']=data.fetch('classes').fetch('Exception').fetch('id')
        end
        return legacy_key_id_view(data)
      end
      staged_ids={}
      live = {}; visit = nil
      edge = ->(v){visit.call(v['ref']) if v.is_a?(Hash) && v.key?('ref')}
      visit = lambda do |id|
        next if live[id]
        value = Marshal.load(Marshal.dump(@heap.fetch(id)))
        if id < 0
          staged_ids[id] ||= begin; result=@next_id;@next_id+=1;result;end
          value['id']=staged_ids[id]
        end
        live[id] = value
        case value['kind']
        when 'Instance','Mutex'
          host_file=@guest_host_files && @guest_host_files[id]
          if host_file && !host_file.closed?
            cleanup_guest_host_files!
            raise Unsupported,'cannot save a reachable live host-native File handle'
          end
          value.fetch('ivars').each_value(&edge)
          if (method=value['method_value'])
            edge.call(method['receiver']);edge.call(method['body'])
          end
        when 'Array' then value.fetch('elements').each(&edge);value.fetch('ivars',{}).each_value(&edge)
        when 'Hash'
          value.fetch('entries').flatten(1).each(&edge); edge.call(value['default']); edge.call(value['default_proc'])
        when 'Cell' then edge.call(value['value'])
        when 'VisibilityScope' then edge.call(value['self'])
        when 'Env'
          raise Unsupported,'cannot save active Env' unless value['closed']
          edge.call(value['parent']); value.fetch('cells').each{|_,v|edge.call(v)}
        when 'Closure'
          edge.call(value['self']); edge.call(value['env']); edge.call(value['return_guard_env']); edge.call(value['visibility_scope']); edge.call(value.fetch('return_home')['env'])
          value['return_home']['state']='inactive'; value['break_home'].delete('scope'); value['break_home']['state']='inactive'
        when 'GuestException'
          raise Unsupported,'cannot save StopIteration result metadata' if value.key?('result')
          %w[message name args backtrace].each{|field|edge.call(value[field])}
        when 'NativeProc'
          supported_hash_lookup=value['method']=='[]' && value['opcode']=='GETIDX' && value['arity']==1
          supported_symbol_send=value['method']=='symbol_send' && value['arity'].nil? && value['receiver'].is_a?(Hash) && value['receiver'].key?('symbol')
          raise Unsupported, 'cannot save transient native callback' unless supported_hash_lookup || supported_symbol_send
          edge.call(value.fetch('receiver'))
        when 'Enumerator'
          raise Unsupported, 'cannot save Enumerator feed metadata' if value.key?('feed')
          raise Unsupported, 'cannot save suspended Ruby Enumerator continuation' if @core_enum_fibers&.key?(id)
          edge.call(value.fetch('receiver'));value.fetch('arguments').each(&edge);edge.call(value['arguments_array'])
          edge.call(value['sequence']);edge.call(value['peek_values'])
        when 'Range' then edge.call(value['begin']);edge.call(value['end']);value.fetch('ivars',{}).each_value(&edge)
        when 'String','Float','ClassRef' then nil
        else raise Unsupported,"unsupported saved object kind #{value['kind']}"
        end
      end
      visit.call(@root_app_id)
      definition_roots.each(&edge) if respond_to?(:definition_roots)
      # No live host IO can be represented in a request snapshot. The walk
      # above rejects reachable handles; now close and discard handles whose
      # guest wrappers are unreachable from the saved app state.
      cleanup_guest_host_files!(live.keys) if respond_to?(:cleanup_guest_host_files!)
      relocate=nil
      relocate=lambda do |value|
        case value
        when Array then value.map{|child|relocate.call(child)}
        when Hash
          return ref(staged_ids.fetch(value['ref'])) if value.keys==['ref'] && value['ref']<0
          value.to_h{|name,child|[name,relocate.call(child)]}
        else value end
      end
      live.transform_values!{|value|relocate.call(value)}
      shapes = []
      live.values.select{|v|v['kind']=='Instance'}.each do |v|
        names = v['ivars'].keys.sort
        shape = shapes.find{|entry|entry['ivars']==names}
        shape ||= {'id'=>shapes.length+1,'ivars'=>names}.tap{|entry|shapes << entry}
        v['shape_id']=shape['id']
      end
      forwarded_block=@rite.records.any? do |record|
        entry=record[:instructions].first
        (entry && entry[:op]=='ENTER' && (entry[:args][0] & 4096)!=0 && (entry[:args][0] & 3)==3) || record[:instructions].any?{|ins|ins[:op]=='SUPER'}
      end
      if data.key?('closure_contract') || live.values.any?{|v|v['kind']=='Closure' || v['method_value']} || forwarded_block
        closure_class_contract!
        data['closure_codec']=ClosureValues::VERSION
        data['closure_contract']=ClosureValues.manifest(class_ids: ClosureValues::CLASS_IDS.to_h{|name,_|[name,@classes.fetch(name).fetch('id')]})
      end
      data['float_value_contract']=ObjectGraph.float_contract if live.values.any?{|v|v['kind']=='Float'}
      data['native_value_contract']=NativeValues.contract if live.values.any?{|v|%w[NativeProc Enumerator].include?(v['kind'])}
      data['mutex_value_contract']=NativeValues.mutex_contract if live.values.any?{|v|v['kind']=='Mutex'}
      data.merge('schema_version'=>ObjectGraph::SCHEMA,'object_graph_codec'=>ObjectGraph::VERSION,
        'object_graph_contract'=>ObjectGraph.contract, 'shapes'=>shapes,
        'symbols'=>(@intern_symbols || {}).map{|name,id|{'id'=>id,'name'=>name}},
        'objects'=>live.values.sort_by{|v|v['id']})
    end
  end
end
