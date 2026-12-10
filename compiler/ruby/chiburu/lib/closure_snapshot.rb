# frozen_string_literal: true
require_relative 'closure_values'
require_relative 'object_graph'

module ChiburuPrototype
  # Validate producer identity before allocating addresses. Relocation is a
  # second pass so a Cell may point back to its Closure without recursion.
  class ClosureSnapshot
    attr_reader :objects, :offsets, :heap_start, :memory_pages

    def initialize(snapshot, instance_layouts: nil, snapshot_max_bytes: 1_048_576)
      raise ArgumentError, 'invalid snapshot budget' unless snapshot_max_bytes.is_a?(Integer) && snapshot_max_bytes.between?(65_536, 2**32 - 65_536)
      @snapshot = snapshot
      @snapshot_max_bytes = snapshot_max_bytes
      @object_graph = snapshot['schema_version'] == ObjectGraph::SCHEMA
      raise Unsupported, 'object graph codec/contract mismatch' if @object_graph && (snapshot['object_graph_codec'] != ObjectGraph::VERSION || snapshot['object_graph_contract'] != ObjectGraph.contract)
      raise Unsupported, 'Closure snapshot codec/version missing' unless @object_graph || (snapshot['schema_version'] == 3 && snapshot['closure_codec'] == ClosureValues::VERSION)
      raise Unsupported, 'Closure snapshot base codec missing' unless snapshot['value_codec'] == 'tagged-i64-v1' && snapshot['heap_codec'] == 'header32-v1'
      @objects = snapshot.fetch('objects')
      @by_id = {}
      @objects.each do |object|
        id = object['id']
        raise Unsupported, 'snapshot duplicate/invalid object ID' unless id.is_a?(Integer) && id > 0 && id < 2**64 && !@by_id.key?(id)
        @by_id[id] = object
      end
      environment_objects=@objects.select{|object|object['guest_environment']=='initial-v1'}
      if snapshot.key?('guest_environment') || !environment_objects.empty?
        contract=snapshot['guest_environment']
        raise Unsupported,'guest ENV snapshot contract mismatch' unless @object_graph && contract=={'version'=>1,'keys'=>Array(contract && contract['keys']).sort,'runtime_injection'=>'not_implemented'}
        raise Unsupported,'guest ENV facade is missing or duplicated' unless environment_objects.length==1
        facade=environment_objects.first
        values=facade['environment_values']
        raise Unsupported,'guest ENV facade layout mismatch' unless facade['kind']=='Instance' && facade['class']=='Object' && values.is_a?(Hash)
        raise Unsupported,'guest ENV key manifest mismatch' unless values.keys.sort==contract['keys'] && values.keys.all?{|key|key.is_a?(String) && !key.empty? && !key.include?("\0") && !key.include?('=')}
        raise Unsupported,'guest ENV value malformed' unless values.values.all?{|value|value.is_a?(String) && !value.include?("\0")}
      end
      @ireps = snapshot.fetch('ireps')
      @parents = {}
      @ireps.each_with_index do |record, index|
        raise Unsupported, 'Closure snapshot IREP identity mismatch' unless record['id'] == index
        record.fetch('children').each do |child|
          raise Unsupported, 'Closure snapshot child IREP unknown' unless child.is_a?(Integer) && child > 0 && child < @ireps.length
          raise Unsupported, 'Closure snapshot lexical ancestry ambiguous' if @parents.key?(child)
          @parents[child] = index
        end
      end
      @ireps.each_index do |id|
        current = id; seen = {}
        while current != 0
          raise Unsupported, 'Closure snapshot lexical graph is cyclic/orphaned' if seen[current] || !@parents.key?(current)
          seen[current] = true; current = @parents.fetch(current)
        end
      end
      @app = @by_id[snapshot['root_app_id']]
      raise Unsupported, 'Closure snapshot root must be App' unless @app && @app['kind'] == 'Instance' && (@object_graph || @app['class'] == 'App')
      @slots = @app.fetch('ivars').keys.sort
      validate_graph_metadata! if @object_graph
      if @objects.any?{|o|%w[NativeProc Enumerator].include?(o['kind'])}
        contract=snapshot['native_value_contract']
        raise Unsupported,'native value codec/contract mismatch' unless @object_graph && [NativeValues.contract,NativeValues.v3_contract,NativeValues.array_contract,NativeValues.legacy_contract].include?(contract)
        if contract==NativeValues.array_contract
          raise Unsupported,'Enumerator method is outside v2 contract' if @objects.any?{|o|o['kind']=='Enumerator' && !NativeValues::ENUM_METHODS.first(32).include?(o['method'])}
        end
        if contract==NativeValues.legacy_contract
          raise Unsupported,'legacy Enumerator cannot carry arguments' if @objects.any?{|o|o['kind']=='Enumerator' && (o['arguments']!=[] || o.key?('arguments_array'))}
          raise Unsupported,'legacy Enumerator method is outside its contract' if @objects.any?{|o|o['kind']=='Enumerator' && !NativeValues::ENUM_METHODS.first(16).include?(o['method'])}
        end
      end
      if @objects.any?{|o|o['kind']=='Mutex'}
        raise Unsupported,'Mutex snapshot codec/contract mismatch' unless @object_graph && snapshot['mutex_value_contract']==NativeValues.mutex_contract
        mutex_class=snapshot.fetch('classes',{})['Mutex']
        thread_error=snapshot.fetch('classes',{})['ThreadError']
        standard_error=snapshot.fetch('classes',{})['StandardError']
        object_class=snapshot.fetch('classes',{})['Object']
        raise Unsupported,'Mutex class missing or invalid' unless mutex_class && (mutex_class['builtin']==true || mutex_class['reopened']==true) && object_class && mutex_class['super']==object_class['id']
        raise Unsupported,'Mutex snapshot requires ThreadError < StandardError' unless thread_error && standard_error && thread_error['super']==standard_error['id']
      end
      if snapshot.key?('closure_contract')
      actual_ids = ClosureValues::CLASS_IDS.to_h { |name, _| [name, snapshot.fetch('classes').fetch(name).fetch('id')] }
      expected_contract = ClosureValues.manifest(class_ids: actual_ids)
      raise Unsupported, 'Closure snapshot layout/class contract mismatch' unless snapshot['closure_contract'] == expected_contract
      ClosureValues::CLASS_IDS.each_key do |name|
        metadata = snapshot['classes'][name]
        allowed_ids = [ClosureValues::CLASS_IDS.fetch(name), ClosureValues::LEGACY_CLASS_IDS[name]].compact
        unless allowed_ids.include?(metadata['id']) && metadata['builtin'] == true && !metadata['reopened']
          raise Unsupported, "Closure snapshot requires sealed #{name}"
        end
      end
      { 'StandardError' => 'Exception', 'RuntimeError' => 'StandardError',
        'ArgumentError' => 'StandardError', 'LocalJumpError' => 'StandardError' }.each do |child, parent|
        unless snapshot['classes'].fetch(child)['super'] == snapshot['classes'].fetch(parent)['id']
          raise Unsupported, 'Closure snapshot sealed exception ancestry mismatch'
        end
      end
      end
      raise Unsupported,'Closure graph requires closure codec/contract' if @object_graph && @objects.any?{|o|o['kind']=='Closure'} && (!snapshot.key?('closure_contract') || snapshot['closure_codec']!=ClosureValues::VERSION)
      if @objects.any?{|o|o['kind']=='Float'}
        raise Unsupported,'Float snapshot requires binary64 contract' unless @object_graph && snapshot['float_value_contract']==ObjectGraph.float_contract
      end
      @objects.each { |object| validate_object!(object) }
      unless @object_graph || @objects.any? { |object| object['kind'] == 'Closure' } || ClosureValues.request_closure_constructor?(@ireps, snapshot.fetch('methods'))
        raise Unsupported, 'Closure snapshot lacks a saved or request Closure producer'
      end
      @instance_layouts=instance_layouts
      allocate_offsets
    rescue KeyError => error
      raise Unsupported, "incomplete Closure snapshot: #{error.message}"
    end

    def validate_graph_metadata!
      keyword_methods=@snapshot.fetch('method_ruby2_keywords',{})
      method_tokens=@snapshot.fetch('method_definition_tokens',{})
      raise Unsupported,'method ruby2_keywords metadata malformed' unless keyword_methods.is_a?(Hash) && keyword_methods.all?{|key,value|key.is_a?(String) && value==true}
      keyword_ireps=@snapshot.fetch('irep_ruby2_keywords',{})
      raise Unsupported,'IREP ruby2_keywords metadata malformed' unless keyword_ireps.is_a?(Hash) && keyword_ireps.all? do |key,value|
        id=key.is_a?(String) && /\A(?:0|[1-9][0-9]*)\z/.match?(key) ? key.to_i : key
        (id.is_a?(Integer) && id>=0 && id<@ireps.length && value==true)
      end
      raise Unsupported,'method definition-token metadata malformed' unless method_tokens.is_a?(Hash) && method_tokens.all?{|key,value|key.is_a?(String) && value.is_a?(Integer) && value>0}
      @symbols = {}
      names = {}
      @snapshot.fetch('symbols').each do |entry|
        id, name = entry.values_at('id','name')
        raise Unsupported, 'invalid/duplicate Symbol intern' unless id.is_a?(Integer) && id > 0 && id < 2**61 && name.is_a?(String) && !@symbols.key?(id) && !names.key?(name)
        @symbols[id] = name; names[name] = id
      end
      @shapes = {}
      @snapshot.fetch('shapes').each do |entry|
        id, slots = entry.values_at('id','ivars')
        raise Unsupported, 'invalid/duplicate Instance shape' unless id.is_a?(Integer) && id > 0 && id < 2**32 && !@shapes.key?(id) && slots.is_a?(Array) && slots.all?{|slot|slot.is_a?(String) && slot.start_with?('@')} && slots == slots.uniq.sort
        @shapes[id] = slots
      end
      ids = {}
      @snapshot.fetch('classes').each do |name, metadata|
        raise Unsupported,'class metadata must be a record' unless metadata.is_a?(Hash)
        if metadata.key?('private_constants')
          names=metadata['private_constants']
          constants=metadata.fetch('constants',{})
          raise Unsupported,'private constant visibility metadata malformed' unless names.is_a?(Array) && names.all?{|constant|constant.is_a?(String) && /\A[A-Z]\w*\z/u.match?(constant) && constants.key?(constant)} && names.uniq==names
        end
        id = metadata['id']
        if metadata.key?('builtin')
          raise Unsupported,'class builtin flag invalid' unless metadata['builtin']==true || metadata['builtin']==false
        end
        raise Unsupported,'class superclass descriptor missing' unless metadata.key?('super')
        raise Unsupported,'class superclass type invalid' unless metadata['super'].nil? || (metadata['super'].is_a?(Integer) && metadata['super']>0 && metadata['super']<2**32)
        if id == 0
          raise Unsupported,'historical class ID0 outside Array/Hash' unless %w[Array Hash].include?(name) && metadata['builtin']==true && metadata['super']==1 && !metadata['reopened']
          next
        end
        raise Unsupported, 'duplicate/invalid class ID' unless name.is_a?(String) && id.is_a?(Integer) && id > 0 && id < 2**32 && !ids.key?(id)
        ids[id] = name
      end
      @snapshot['classes'].each do |name, metadata|
        current = metadata; seen = {}
        while current && current['super']
          raise Unsupported, 'unknown/cyclic class ancestry' if seen[current['id']] || !ids.key?(current['super'])
          seen[current['id']] = true
          current = @snapshot['classes'][ids[current['super']]]
        end
      end
      @objects.each do |object|
        raise Unsupported, 'unknown frozen flag' unless object['frozen'] == true || object['frozen'] == false || %w[Cell Env].include?(object['kind'])
      end
    end

    def referenced(value, expected = nil)
      unless value.is_a?(Hash) && value.keys == ['ref'] && @by_id.key?(value['ref'])
        raise Unsupported, 'Closure snapshot dangling/malformed ref'
      end
      object = @by_id.fetch(value['ref'])
      raise Unsupported, "Closure snapshot expected #{expected}, got #{object['kind']}" if expected && object['kind'] != expected
      object
    end

    def validate_value!(value)
      return if value.nil? || value == true || value == false
      return if value.is_a?(Integer) && (-2**60...2**60).cover?(value)
      return if @object_graph && value.is_a?(Hash) && value.keys == ['symbol'] && @symbols.key?(value['symbol'])
      referenced(value)
    end

    def record!(id)
      raise Unsupported, 'Closure snapshot code/scope IREP unknown' unless id.is_a?(Integer) && id >= 0 && id < @ireps.length
      @ireps.fetch(id)
    end

    def string_subclass_class?(name)
      classes = @snapshot.fetch('classes')
      base = classes['String']
      current = classes[name]
      return false unless base && base['id'].is_a?(Integer) && base['id'] > 0 && base['id'] < 2**32 && current && current['id'].is_a?(Integer) && current['id'] > 0 && current['id'] < 2**32
      base_id = base['id']
      ids = {}
      classes.each do |class_name, metadata|
        id = metadata['id']
        next if id == 0 && %w[Array Hash].include?(class_name)
        next unless id.is_a?(Integer) && id > 0 && id < 2**32
        return false if ids.key?(id)
        ids[id] = class_name
      end
      return false unless ids[base_id] == 'String'
      seen = {}
      while current
        return false unless current['id'].is_a?(Integer) && current['id'] > 0 && current['id'] < 2**32
        return true if current['id'] == base_id
        parent_id = current['super']
        return false if seen[current['id']] || !parent_id.is_a?(Integer) || !ids.key?(parent_id)
        seen[current['id']] = true
        current = classes[ids[parent_id]]
      end
      false
    end

    def validate_object!(object)
      case object['kind']
      when 'ClassRef'
        raise Unsupported,'unknown saved ClassRef' unless @object_graph && @snapshot['classes'].key?(object['name'])
      when 'Instance' 
        raise Unsupported,'Instance ivars must be a name/value map' unless object['ivars'].is_a?(Hash) && object['ivars'].keys.all?{|name|name.is_a?(String) && name.start_with?('@')}
        if @object_graph
          raise Unsupported, 'unknown Instance class/shape' unless @snapshot['classes'].key?(object['class']) && @shapes[object['shape_id']] == object.fetch('ivars').keys.sort
        else
          raise Unsupported, 'Closure snapshot supports exact App self' unless object['id'] == @app['id'] && object['class'] == 'App'
        end
        object.fetch('ivars').each_value { |value| validate_value!(value) }
      when 'Range'
        raise Unsupported,'Range subclass ivars require a runtime layout' unless object.fetch('ivars',{}).empty?
        raise Unsupported,'Range class missing' unless @snapshot['classes'].key?(object['class'] || 'Range')
        validate_value!(object['begin']);validate_value!(object['end'])
        raise Unsupported,'Range exclusion must be boolean' unless [true,false].include?(object['exclude_end'])
      when 'Mutex'
        raise Unsupported,'Mutex class missing or invalid' unless object['class']=='Mutex' && @snapshot['classes'].key?('Mutex')
        raise Unsupported,'Mutex lock state must be boolean' unless [true,false].include?(object['locked'])
        raise Unsupported,'Mutex ivars are not supported by the request layout' unless object.fetch('ivars',{}).empty?
      when 'Float'
        raise Unsupported,'Float bit payload must be uint64' unless object['bits'].is_a?(Integer) && object['bits']>=0 && object['bits']<(1<<64)
        raise Unsupported,'Float must be frozen' unless object['frozen']==true
        raise Unsupported,'Float class missing or invalid' unless @snapshot['classes'].key?('Float') && (!object.key?('class') || object['class']=='Float')
      when 'String'
        raise Unsupported,'unknown String character mode' if object.key?('string_mode') && !%w[utf8 binary us_ascii].include?(object['string_mode'])
        raise Unsupported, 'snapshot String encoding unavailable' if @object_graph && object['encoding']!='binary'
        raise Unsupported, 'Closure snapshot String bytes invalid' unless object['bytes'].is_a?(String) && object['bytes'].match?(/\A(?:[0-9a-f]{2})*\z/)
        string_ivars = object.fetch('ivars', {})
        raise Unsupported, 'String ivars are not supported by the request layout' unless string_ivars.is_a?(Hash) && string_ivars.empty?
        if object['class'] && object['class'] != 'String'
          raise Unsupported, 'String subclass metadata missing' unless string_subclass_class?(object['class'])
        end
      when 'Array'
        raise Unsupported,'Array elements must be ordered Values' unless object['elements'].is_a?(Array)
        raise Unsupported,'Array class missing' unless @snapshot['classes'].key?(object['class'] || 'Array')
        raise Unsupported,'Array ivars must be a name/value map' unless object.fetch('ivars',{}).is_a?(Hash) && object.fetch('ivars',{}).keys.all?{|name|name.is_a?(String) && name.start_with?('@')}
        object.fetch('ivars',{}).each_value{|value|validate_value!(value)}
        object.fetch('elements').each { |value| validate_value!(value) }
      when 'Hash'
        raise Unsupported,'Hash ordered entries malformed' unless object['entries'].is_a?(Array) && object['entries'].all?{|entry|entry.is_a?(Array) && entry.length==2}
        object.fetch('entries').each { |key, value| validate_value!(key); validate_value!(value) }
        if object.key?('key_hashes')
          raise Unsupported,'Hash cached insertion hashes malformed' unless object['key_hashes'].is_a?(Array) && object['key_hashes'].length==object['entries'].length && object['key_hashes'].all?{|c|c.is_a?(Integer) && c>=0 && c<(1<<60)}
        end
        if @object_graph
          seen_keys={}
          object['entries'].each_with_index do |(key,_),key_index|
            target=key.is_a?(Hash) && key.key?('ref') ? referenced(key) : nil
            if target && !object.key?('key_hashes')
              custom=%w[Array Hash].include?(target['kind'])
              owner=target['class'] || target['kind']
              while owner
                custom ||= @snapshot['methods'].key?(owner+'#hash') || @snapshot['methods'].key?(owner+'#eql?')
                parent=@snapshot['classes'].dig(owner,'super');owner=@snapshot['classes'].find{|_,c|c['id']==parent}&.first
              end
              raise Unsupported,'saved custom/structural Hash key requires cached insertion hashes' if custom && !object['compare_by_identity']
            end
            if target && target['kind']=='String' && !object['compare_by_identity']
              raise Unsupported,'normal Hash String key must be frozen' unless target['frozen']==true
            end
            signature=target && target['kind']=='String' && !object['compare_by_identity'] ? ['String',target['bytes'],target['encoding']] : key
            signature=[signature,object['key_hashes'][key_index]] if object.key?('key_hashes') && !object['compare_by_identity'] && target && target['kind']!='String'
            raise Unsupported,'duplicate Hash key identity/equality' if seen_keys.key?(signature)
            seen_keys[signature]=true
          end
          validate_value!(object.fetch('default')); validate_value!(object.fetch('default_proc'))
          mode = object.fetch('default_mode')
          raise Unsupported, 'Hash default mode mismatch' unless %w[value proc].include?(mode) && (mode == 'proc' ? object['default'].nil? && referenced(object['default_proc'], 'Closure') : object['default_proc'].nil?)
          raise Unsupported, 'Hash identity mode invalid' unless [true,false].include?(object.fetch('compare_by_identity'))
          raise Unsupported, 'Hash ruby2_keywords marker invalid' unless [true,false].include?(object.fetch('ruby2_keywords_hash',false))
        end
      when 'VisibilityScope'
        raise Unsupported,'VisibilityScope owner/default malformed' unless (object['owner'].nil? || (@snapshot['classes'] && @snapshot['classes'].key?(object['owner']))) && %w[public private protected].include?(object.fetch('default'))
        validate_value!(object.fetch('self'))
      when 'Cell' then validate_value!(object.fetch('value'))
      when 'NativeProc'
        hash_lookup=object['method']=='[]' && object['opcode']=='GETIDX' && object['arity']==1
        symbol_send=object['method']=='symbol_send' && object['arity'].nil?
        raise Unsupported,'unsupported saved native Proc descriptor' unless hash_lookup || symbol_send
        if symbol_send
          selector=object.fetch('receiver')
          raise Unsupported,'Symbol callback requires a Symbol receiver' unless selector.is_a?(Hash) && selector.key?('symbol') && @symbols.key?(selector['symbol'])
        else
          referenced(object.fetch('receiver'),'Hash')
        end
        raise Unsupported,'native Proc requires sealed builtin Proc class' unless @snapshot.dig('classes','Proc','builtin')==true && !@snapshot.dig('classes','Proc','reopened')
      when 'Enumerator'
        validate_value!(object.fetch('receiver'))
        raise Unsupported,'unsupported Enumerator method/arguments' unless (NativeValues::ENUM_METHODS.include?(object['method']) || (@snapshot['native_value_contract']==NativeValues.contract && @symbols.value?(object['method']))) && object['arguments'].is_a?(Array)
        if object['arguments_array']
          raise Unsupported,'Enumerator arguments mismatch' unless referenced(object['arguments_array'],'Array')['elements']==object['arguments']
        else
          raise Unsupported,'Enumerator arguments require Array storage' unless object['arguments']==[]
        end
        cursor=object.fetch('cursor')
        raise Unsupported,'invalid Enumerator cursor' unless cursor.is_a?(Integer) && cursor>=0 && cursor<2**32
        if object.key?('sequence')
          raise Unsupported,'invalid saved Enumerator method' unless %w[each each_pair each_key each_value].include?(object['method'])
          referenced(object['receiver'],'Hash')
          tuples=referenced(object['sequence'],'Array')['elements']
          raise Unsupported,'Enumerator cursor out of bounds' if cursor>tuples.length
          tuples.each{|tuple|raise Unsupported,'Enumerator yield tuple malformed' unless referenced(tuple,'Array')['elements'].length==1}
          if object.key?('peek_values')
            raise Unsupported,'Enumerator peek/cursor mismatch' unless cursor<tuples.length && object['peek_values']==tuples[cursor]
          end
        else
          raise Unsupported,'Enumerator cursor requires continuation data' unless cursor==0 && !object.key?('peek_values')
        end
        raise Unsupported,'Enumerator requires sealed builtin class' unless @snapshot.dig('classes','Enumerator','builtin')==true && !@snapshot.dig('classes','Enumerator','reopened')
      when 'Env'
        scope = record!(object.fetch('scope_irep'))
        raise Unsupported, 'saved Env must be explicitly closed' unless object['closed'] == true
        if object['parent']
          parent = referenced(object['parent'], 'Env')
          raise Unsupported, 'saved Env lexical parent mismatch' unless @parents[scope['id']] == parent['scope_irep']
        end
        seen = {}
        object.fetch('cells').each do |slot, cell|
          raise Unsupported, 'saved Cell slot is not a unique declared local' unless slot.is_a?(Integer) && slot > 0 && slot < scope['nlocals'] && !seen[slot]
          seen[slot] = true; referenced(cell, 'Cell')
        end
      when 'Closure'
        code = record!(object.fetch('irep'))
        env = referenced(object.fetch('env'), 'Env')
        referenced(object['visibility_scope'],'VisibilityScope') if object['visibility_scope']
        raise Unsupported, 'Closure defining Env/code mismatch' unless @parents[code['id']] == env['scope_irep']
        validate_value!(object.fetch('self'))
        unless @object_graph
          lexical_self=referenced(object['self'],'Instance')
          raise Unsupported, 'Closure lexical self must be exact App' unless lexical_self['id']==@app['id']
        end
        %w[strict orphan].each do |flag|
          raise Unsupported, "Closure #{flag} unknown" unless object[flag] == true || object[flag] == false
        end
        raise Unsupported, 'Closure creation mode unknown' unless %w[block proc].include?(object['creation_kind'])
        valid_orphan = object['creation_kind'] == 'proc' && !object['strict']
        raise Unsupported, 'Closure mode/orphan mismatch' unless object['orphan'] == valid_orphan
        parent_code = @ireps.fetch(env['scope_irep'])
        producer_code_id=code['id']
        if (origin=code['saved_method_wrapper_source'])
          source=record!(origin)
          unless @snapshot['saved_method_lowering'] && origin!=code['id'] && @parents[origin]==@parents[code['id']] && source['nlocals']==code['nlocals'] && source['catch_handlers'].length==code['catch_handlers'].length
            raise Unsupported,'saved Method wrapper source/lexical contract is invalid'
          end
          # Per-environment code clones retain the original Proc constructor,
          # strictness and inactive control homes. Only Method invocation changes.
          producer_code_id=origin
        end
        producers = parent_code.fetch('instructions').select do |instruction|
          %w[BLOCK LAMBDA].include?(instruction['op']) && parent_code.fetch('children')[instruction['args'][1]] == producer_code_id
        end
        modes=producers.map{|producer|producer.key?('proc_api_strict') ? producer['proc_api_strict'] : producer['op']=='LAMBDA'}
        equivalent_curry_sites=parent_code['curried_proc'] && object['creation_kind']=='block' && !producers.empty? && modes.uniq.one?
        raise Unsupported, 'Closure code producer is missing/ambiguous' unless producers.one? || equivalent_curry_sites
        proven_strict = producers.first.key?('proc_api_strict') ? producers.first['proc_api_strict'] : producers.first['op'] == 'LAMBDA'
        if object['creation_kind'] == 'block'
          raise Unsupported, 'Closure block has constructor proof' if object.key?('constructor_chain')
        else
          chain = object['constructor_chain']
          raise Unsupported, 'Closure constructor proof missing' unless chain.is_a?(Array) && !chain.empty?
          prior_sites = []
          chain.each do |site|
            proven_strict = constructor_strict_mode!(site, proven_strict, producer_code_id, prior_sites)
            prior_sites << site
          end
        end
        if object['method_definition']
          bindings=@snapshot.fetch('method_closures',{}).select{|_,ref|ref=={'ref'=>object['id']}}
          definitions=@snapshot.fetch('core_methods',{}).merge(@snapshot.fetch('methods'))
          captured=@snapshot.fetch('objects').any?{|method|d=method['method_value'];d && d['body']=={'ref'=>object['id']} && d['irep']==object['irep']}
          raise Unsupported,'saved define_method binding mismatch' if (!captured && bindings.empty?) || bindings.any?{|name,_|definitions[name]!=object['irep']}
          proven_strict=true
        end
        unless object['strict'] == proven_strict
          raise Unsupported, 'Closure mode disagrees with code/constructor producer'
        end
        home = object.fetch('return_home')
        home_env = referenced(home.fetch('env'), 'Env')
        unless home['state'] == 'inactive' && %w[method lambda].include?(home['scope_kind']) && home['scope_irep'] == home_env['scope_irep']
          raise Unsupported, 'snapshot RETURN home must be inactive, with matching Env/scope'
        end
        ancestors = []
        current = env
        while current
          raise Unsupported, 'snapshot lexical Env cycle' if ancestors.include?(current['id'])
          ancestors << current['id']
          current = current['parent'] && referenced(current['parent'], 'Env')
        end
        raise Unsupported, 'snapshot RETURN home is outside lexical Env chain' unless ancestors.include?(home_env['id'])
        expected_guard = home['scope_kind'] == 'lambda' ? home_env['parent'] : nil
        unless object['return_guard_env'] == expected_guard
          raise Unsupported, 'snapshot RETURN guard disagrees with home scope'
        end
        code.fetch('instructions').each do |instruction|
          next unless %w[GETUPVAR SETUPVAR].include?(instruction['op'])
          _, slot, depth = instruction.fetch('args')
          unless depth.is_a?(Integer) && depth >= 0 && depth < @ireps.length && slot.is_a?(Integer) && slot > 0
            raise Unsupported, 'snapshot capture depth/slot invalid'
          end
          owner = env
          depth.times do
            raise Unsupported, 'snapshot capture lexical Env missing' unless owner['parent']
            owner = referenced(owner['parent'], 'Env')
          end
          unless owner.fetch('cells').any? { |index, _| index == slot }
            raise Unsupported, 'snapshot capture declared Cell missing'
          end
        end
        break_home = object.fetch('break_home')
        record!(break_home.fetch('scope_irep'))
        raise Unsupported, 'snapshot BREAK home must be inactive, not a live token' unless break_home['state'] == 'inactive' && !break_home.key?('scope') && !break_home.key?('token')
      when 'GuestException'
        owner=object['class'];seen={}
        while owner && owner!='Exception' && !seen[owner]
          seen[owner]=true;parent=@snapshot['classes'].dig(owner,'super');owner=@snapshot['classes'].find{|_,entry|entry['id']==parent}&.first
        end
        raise Unsupported,'saved exception must descend from Exception' unless owner=='Exception'
        referenced(object.fetch('message'),'String')
        %w[name args backtrace].each{|field|validate_value!(object[field]) if object.key?(field)}
        raise Unsupported,'saved explicit_message flag invalid' if object.key?('explicit_message') && ![true,false].include?(object['explicit_message'])
      else raise Unsupported, "unknown Closure graph kind #{object['kind']}"
      end
    end

    # Recompute mode from the concrete initializer's ordered constructor sites.
    # A valid bool pair alone cannot turn Kernel#proc into a lambda.
    def constructor_strict_mode!(site, input_strict, code_id, prior_sites)
      unless site.is_a?(Hash) && site.keys.sort == %w[irep pc] && site['pc'].is_a?(Integer)
        raise Unsupported, 'Closure constructor site malformed'
      end
      record = record!(site['irep'])
      instruction = record.fetch('instructions').find { |entry| entry['pc'] == site['pc'] }
      unless instruction && %w[SSENDB SENDB].include?(instruction['op']) && instruction['args'][2] == 0
        raise Unsupported, 'Closure constructor site is not a fixed block call'
      end
      name = record.fetch('symbols').fetch(instruction['args'][1])
      input_register = instruction['args'][0] + instruction['args'][2] + 1
      input_code = constructor_input_code!(record, input_register, site['pc'], code_id, prior_sites, {})
      raise Unsupported, 'Closure constructor input/code mismatch' unless input_code == code_id
      if instruction['op'] == 'SSENDB' && %w[proc lambda].include?(name) && !@snapshot.fetch('methods').key?("App##{name}")
        return name == 'lambda'
      end
      if instruction['op'] == 'SENDB' && name == 'new'
        register = instruction['args'][0]
        before = record.fetch('instructions').take_while { |entry| entry['pc'] != site['pc'] }
        before.reverse_each do |definition|
          next unless definition['args'][0] == register
          next if %w[ENTER NOP DEBUG SETIV SETUPVAR SETIDX JMP JMPUW JMPIF JMPNOT JMPNIL].include?(definition['op'])
          if definition['op'] == 'MOVE'
            register = definition['args'][1]
            next
          end
          if definition['op'] == 'GETCONST' && record.fetch('symbols').fetch(definition['args'][1]) == 'Proc'
            return input_strict
          end
          break
        end
      end
      raise Unsupported, 'Closure constructor producer is not sealed proc/lambda/Proc.new'
    end

    def constructor_input_code!(record, register, pc, code_id, prior_sites, seen)
      key = [record['id'], register, pc]
      raise Unsupported, 'Closure constructor input binding is cyclic' if seen[key]
      seen = seen.merge(key => true)
      before = record.fetch('instructions').take_while { |entry| entry['pc'] != pc }
      nonwrites = %w[ENTER NOP DEBUG SETIV SETUPVAR SETIDX JMP JMPUW JMPIF JMPNOT JMPNIL RETURN RETURN_BLK BREAK RAISEIF]
      definition = before.reverse.find { |entry| entry['args'][0] == register && !nonwrites.include?(entry['op']) }
      raise Unsupported, 'Closure constructor input binding unproved' unless definition
      case definition['op']
      when 'MOVE'
        constructor_input_code!(record, definition['args'][1], definition['pc'], code_id, prior_sites, seen)
      when 'BLOCK', 'LAMBDA'
        record.fetch('children').fetch(definition['args'][1])
      when 'SSENDB', 'SENDB'
        site = {'irep' => record['id'], 'pc' => definition['pc']}
        raise Unsupported, 'Closure constructor input lacks preceding producer proof' unless prior_sites.include?(site)
        code_id
      when 'GETIV'
        symbol = definition['args'][1]
        writer = before.take_while { |entry| entry['pc'] != definition['pc'] }.reverse.find { |entry| entry['op'] == 'SETIV' && entry['args'][1] == symbol }
        raise Unsupported, 'Closure constructor ivar binding unproved' unless writer
        constructor_input_code!(record, writer['args'][0], writer['pc'], code_id, prior_sites, seen)
      when 'SSEND', 'SSEND0'
        name = record.fetch('symbols').fetch(definition['args'][1])
        target = @snapshot.fetch('methods')["App##{name}"]
        raise Unsupported, 'Closure constructor helper binding unproved' unless target
        callee = record!(target)
        exits = callee.fetch('instructions').select { |entry| entry['op'] == 'RETURN' }
        raise Unsupported, 'Closure constructor helper return is ambiguous' unless exits.one?
        constructor_input_code!(callee, exits.first['args'][0], exits.first['pc'], code_id, prior_sites, seen)
      else
        raise Unsupported, 'Closure constructor input binding unproved'
      end
    end

    def object_bytes(object)
      case object['kind']
      when 'Instance' then @instance_layouts&.key?(object['id']) ? 32+@instance_layouts.fetch(object['id']).fetch('payload_bytes') : 32 + (@object_graph ? object.fetch('ivars').length : @slots.length) * 8
      when 'Mutex' then 32
      when 'String' then 48 + object.fetch('bytes').length / 2
      when 'Array' then 40 + object.fetch('elements').length * 8
      when 'Hash' then 40 + object.fetch('entries').length * 16 + (@object_graph ? ObjectGraph::HASH_TRAILER_BYTES : 0)
      when 'Range' then 56
      when 'Cell', 'GuestException','Float','ClassRef' then 40
      when 'Env' then 48 + object.fetch('cells').length * 16
      when 'Closure' then ClosureValues::CLOSURE_BYTES
      when 'VisibilityScope' then 48
      when 'NativeProc' then 48
      when 'Enumerator' then 72
      end
    end

    def align(value) = (value + 7) & ~7

    def allocate_offsets
      @offsets = { @app['id'] => 8 }
      cursor = [64, align(8 + object_bytes(@app))].max
      @objects.each do |object|
        next if object['id'] == @app['id']
        size = align(object_bytes(object))
        # Preserve the Host object and literal regions; a larger new graph
        # continues beyond them instead of colliding with fixed old data.
        cursor = 16_384 if cursor < 16_384 && cursor + size >= 4096
        @offsets[object['id']] = cursor
        cursor += size
        raise Unsupported, 'Closure snapshot exceeds request memory budget' if cursor > @snapshot_max_bytes
      end
      @heap_start = [16_384, align(cursor)].max
      @memory_pages = [2, (@heap_start + 65_535) / 65_536].max
    end

    def value_number(value)
      return 0 if value.nil?
      return 2 if value == false
      return 6 if value == true
      return (value * 8 + 1) & (2**64 - 1) if value.is_a?(Integer)
      return value.fetch('symbol') * 8 + 3 if @object_graph && value.key?('symbol')
      @offsets.fetch(value.fetch('ref'))
    end

    def value_bytes(value) = [value_number(value)].pack('Q<')

    def header(kind, flags, class_id, payload_size, object_id, shape = 0)
      [kind, flags, class_id, payload_size].pack('V4') + [object_id].pack('Q<') + [shape, 1].pack('V2')
    end

    def segments
      @objects.map do |object|
        class_id = 0; flags = @object_graph && object['frozen'] ? 1 : 0; shape = 0
        kind, payload = case object['kind']
                        when 'ClassRef'
                          class_id=@snapshot['classes'].fetch('Class').fetch('id')
                          [11,[@snapshot['classes'].fetch(object['name']).fetch('id'),0].pack('V2')]
                        when 'Instance' 
                          class_id = @snapshot['classes'][object['class']]['id']; shape = @object_graph ? object.fetch('shape_id') : 1
                          if (layout=@instance_layouts && @instance_layouts[object['id']])
                            shape=layout.fetch('runtime_shape_id')
                            slots=layout.fetch('slots');bitmap=Array.new(layout.fetch('presence_bytes')/8,0)
                            slots.each do |slot|
                              field=layout.fetch('fields').fetch(slot)
                              bitmap[(field.fetch('presence_offset')-layout.fetch('presence_offset'))/8]|=field.fetch('presence_mask') if object['ivars'].key?(slot)
                            end
                            [4, slots.map{|slot|value_bytes(object['ivars'][slot])}.join+bitmap.pack('Q<*')]
                          else
                            [4, (@object_graph ? object.fetch('ivars').keys.sort : @slots).map { |slot| value_bytes(object['ivars'].fetch(slot)) }.join]
                          end
                        when 'Mutex'
                          class_id=@snapshot['classes'].fetch('Mutex').fetch('id')
                          flags |= 2 if object.fetch('locked')
                          [NativeValues::MUTEX_KIND,''.b]
                        when 'Range'
                          class_id=@snapshot['classes'].fetch(object['class'] || 'Range').fetch('id')
                          [13,value_bytes(object['begin'])+value_bytes(object['end'])+[object['exclude_end'] ? 1 : 0,object.fetch('range_initialized',true) ? 1 : 0].pack('V2')]
                        when 'Float'
                          class_id=@snapshot['classes'].fetch('Float').fetch('id')
                          flags=1
                          [12,[object.fetch('bits')].pack('Q<')]
                        when 'String'
                          class_name = object['class']
                          class_id = @snapshot.fetch('classes').fetch(class_name).fetch('id') if class_name && class_name != 'String'
                          bytes = [object.fetch('bytes')].pack('H*'); flags = (object['frozen'] ? 1 : 0) | (object['string_mode']=='binary' ? 4 : (object['string_mode']=='us_ascii' ? 8 : 0))
                          [1, [bytes.length, bytes.length, 0, 0].pack('V4') + bytes]
                        when 'Array'
                          class_id=@snapshot['classes'].fetch(object['class'] || 'Array').fetch('id')
                          values = object.fetch('elements')
                          [2, [values.length, values.length].pack('V2') + values.map { |value| value_bytes(value) }.join]
                        when 'Hash'
                          entries = object.fetch('entries')
                          payload = [entries.length, entries.length].pack('V2') + entries.flatten(1).map { |value| value_bytes(value) }.join
                          if @object_graph
                            flags=(object['compare_by_identity'] ? 1 : 0) | (object.fetch('ruby2_keywords_hash',false) ? 2 : 0)
                            payload += value_bytes(object.fetch('default')) + value_bytes(object.fetch('default_proc')) + [object['default_mode'] == 'proc' ? 1 : 0, flags].pack('V2')
                          end
                          [3, payload]
                        when 'Cell' then [8, value_bytes(object.fetch('value'))]
                        when 'Env'
                          flags = 1
                          entries = object.fetch('cells').map { |slot, cell| [slot, 0].pack('V2') + value_bytes(cell) }.join
                          [9, value_bytes(object['parent']) + [object.fetch('scope_irep'), object['cells'].length].pack('V2') + entries]
                        when 'Closure'
                          class_id = @snapshot['classes']['Proc']['id']
                          keyword_ireps=@snapshot.fetch('irep_ruby2_keywords',{})
                          closure_flags = (object['strict'] ? ClosureValues::STRICT : 0) |
                            (object['orphan'] ? ClosureValues::ORPHAN : 0) |
                            ((keyword_ireps[object.fetch('irep').to_s] || keyword_ireps[object.fetch('irep')]) ? ClosureValues::RUBY2_KEYWORDS : 0)
                          home = object.fetch('return_home')
                          closure_flags |= ClosureValues::LAMBDA_HOME if home['scope_kind'] == 'lambda'
                          data = [object.fetch('irep'), closure_flags].pack('V2') + value_bytes(object.fetch('self')) + value_bytes(object.fetch('env'))
                          data += [0].pack('Q<') + value_bytes(object['return_guard_env']) + [0].pack('Q<')
                          data += [home.fetch('scope_irep'), ClosureValues::INACTIVE_HOME | ClosureValues::INACTIVE_BREAK].pack('V2')
                          data += value_bytes(home.fetch('env'))
                          scope=object['visibility_scope'] && @offsets.fetch(object['visibility_scope'].fetch('ref'))+32
                          data += [scope || 0,0].pack('V2')
                          [ClosureValues::CLOSURE_KIND, data]
                        when 'VisibilityScope'
                          owner=object['owner'] ? @snapshot.fetch('classes').fetch(object['owner']).fetch('id') : 0
                          visibility={'public'=>0,'private'=>1,'protected'=>2}.fetch(object.fetch('default'))
                          [16,[owner,visibility].pack('V2')+value_bytes(object.fetch('self'))]
                        when 'GuestException'
                          class_id = @snapshot['classes'].fetch(object.fetch('class')).fetch('id')
                          [7, value_bytes(object.fetch('message'))]
                        when 'NativeProc'
                          class_id=@snapshot['classes'].fetch('Proc').fetch('id')
                          opcode=object['method']=='symbol_send' ? 2 : 1
                          [NativeValues::PROC_KIND,value_bytes(object.fetch('receiver'))+[opcode==2 ? 2 : 0,1].pack('V2')]
                        when 'Enumerator'
                          class_id=@snapshot['classes'].fetch('Enumerator').fetch('id')
                          data=value_bytes(object.fetch('receiver'))+[NativeValues::ENUM_METHODS.index(object.fetch('method')) || -@symbols.key(object.fetch('method')),object.fetch('cursor')].pack('V2')
                          data+=value_bytes(object['sequence'])+value_bytes(object['peek_values'])+[object.key?('sequence') ? 1 : 0,object['arguments_array'] ? @offsets.fetch(object['arguments_array']['ref']) : 0].pack('V2')
                          [NativeValues::ENUM_KIND,data]
                        end
        [@offsets.fetch(object.fetch('id')), header(kind, flags, class_id, payload.bytesize, object.fetch('id'), shape) + payload]
      end
    end

    def wat_data
      segments.map do |offset, bytes|
        escaped = bytes.bytes.map { |byte| format('\\%02x', byte) }.join
        %(  (data (i32.const #{offset}) "#{escaped}"))
      end
    end
  end
end

require_relative 'app_collection_snapshot'
ChiburuPrototype::ClosureSnapshot.prepend(ChiburuPrototype::AppCollectionSnapshot)
