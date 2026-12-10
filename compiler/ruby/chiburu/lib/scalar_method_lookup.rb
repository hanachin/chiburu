# frozen_string_literal: true
module ChiburuPrototype
  class WatGenerator
    SCALAR_LOOKUP_CLASSES = {integer: 'Integer', string: 'String', nil: 'NilClass', symbol: 'Symbol'}.freeze

    alias_method :prepare_before_scalar_lookup, :prepare_instance_receivers!
    def prepare_instance_receivers!
      scalar_definitions=@snapshot.fetch('methods').keys.any?{|name| SCALAR_LOOKUP_CLASSES.value?(name.split('#',2).first)}
      if scalar_definitions && @snapshot['schema_version']==4
        @arithmetic_profile=true
        prepare_singleton_catalog!
        @app_allocation_requested=true;@app_collection_requested=true;@app_returned_reference_requested=true
        prepare_app_instance_contexts!
      else
        prepare_before_scalar_lookup
      end
      prepare_scalar_method_aliases!
    end

    def prepare_scalar_method_aliases!
      @scalar_method_aliases={}; @scalar_method_self_types={}
      @scalar_method_alias_sources={};@scalar_method_ambiguous=Set.new
      return unless @app_instance_profile
      SCALAR_LOOKUP_CLASSES.each do |type,klass|
        next unless @snapshot.fetch('classes').key?(klass)
        @snapshot.fetch('methods').each_key do |qualified|
          method=qualified.split('#',2).last
          next if method=='to_a' && @splat_scalar_methods&.key?(klass)
          found=instance_method_lookup(klass,method)
          next unless found && found.first==qualified.split('#',2).first
          owner,id=found
          next if @instance_receivers.key?(id) && !@ireps[id]['aot_codec_method']
          next if !@methods.value?(id) && @app_context_clones.any?{|entry|entry['source_irep']==id && entry.key?('positional_argc')}
          if @scalar_method_ambiguous.include?(id) || (@scalar_method_self_types[id] && @scalar_method_self_types[id]!=type)
            @scalar_method_ambiguous << id
            @scalar_method_self_types.delete(id)
            @methods.delete_if{|name,target|target==id && name.start_with?('App#scalar_')}
          end
          name="scalar_#{type}_#{id}"
          @scalar_method_aliases[[type,method]]=name
          @scalar_method_alias_sources[[type,method]]=id
          unless @scalar_method_ambiguous.include?(id)
            @scalar_method_self_types[id]=type
            @methods["App##{name}"]=id
          end
        end
      end
    end

    alias_method :solve_before_scalar_lookup, :solve_interprocedural_types
    def solve_interprocedural_types
      solve_before_scalar_lookup
      @methods.delete_if do |name,id|
        @scalar_method_self_types&.key?(id) && name.start_with?('App#scalar_') && !@method_argument_types.key?(name.sub('App#','App_'))
      end
    end

    # Resolve actual SEND sites using the current type fact and the captured
    # method table. Numeric OPCODEs never enter this lookup path.
    def resolve_scalar_send!(record,ins,state)
      return unless @scalar_method_aliases
      return unless %w[SEND SEND0 SSEND SSEND0].include?(ins['op'])
      if (lookup=ins['scalar_method_lookup'])
        actual=state.dig(lookup['receiver_register'] || 0,0)
        expected=SCALAR_LOOKUP_CLASSES.key(lookup['class'])
        raise Unsupported,'scalar SEND receiver requires exact current type proof' unless actual&.atoms==[expected]
        return
      end
      type=ins['op'].start_with?('SSEND') ? @scalar_method_self_types[record['id']] : state.dig(ins['args'][0],0)&.atoms&.then{|atoms|atoms.first if atoms.one?}
      return unless SCALAR_LOOKUP_CLASSES.key?(type)
      state[ins['args'][0]]=state.fetch(0) if ins['op'].start_with?('SSEND')
      method=symbol(record,ins['args'][1]); name=@scalar_method_aliases[[type,method]]
      unless name
        if method=='to_s' && (ins['op']=='SEND0' || ins['args'][2]==0)
          ins['op']='APPTOSTRING';@app_scalar_requested=true
        end
        return
      end
      if @scalar_method_ambiguous.include?(@scalar_method_alias_sources[[type,method]])
        raise Unsupported,'reachable shared scalar method requires receiver specialization'
      end
      original=ins['op'];ins['scalar_source_opcode']=original; register=original.start_with?('SSEND') ? nil : ins['args'][0]
      index=record['symbols'].index(name) || record['symbols'].length.tap{record['symbols']<<name}
      ins['scalar_method_lookup']={'class'=>SCALAR_LOOKUP_CLASSES.fetch(type),'method'=>method,'target_irep'=>@methods.fetch("App##{name}"),'receiver_register'=>register}
      ins['op']=original.end_with?('0') ? 'SSEND0' : 'SSEND';ins['args'][1]=index
    end

    alias_method :entry_before_scalar_lookup, :instance_type_entry
    def instance_type_entry(record,entry)
      entry_before_scalar_lookup(record,entry)
      entry[0]=[TypeSet.new([@scalar_method_self_types[record['id']]]),'scalar:self'] if @scalar_method_self_types&.key?(record['id'])
    end

    alias_method :capture_entry_before_scalar_lookup, :capture_type_entry
    def capture_type_entry(record,facts,phase)
      facts[0]=[TypeSet.new([@scalar_method_self_types[record['id']]]),'scalar:self'] if @scalar_method_self_types&.key?(record['id'])
      capture_entry_before_scalar_lookup(record,facts,phase)
    end
  end
end
module ChiburuPrototype
  class WatGenerator
    alias_method :apply_types_before_scalar_collections, :instance_type_apply
    def instance_type_apply(record,ins,state,kind)
      apply_types_before_scalar_collections(record,ins,state,kind)
      return unless ins['scalar_method_lookup'] && @app_collection_fact_keys
      name="App_#{symbol(record,ins['args'][1])}"
      payload=@method_summaries.dig(name,'exits',kind)
      Array(payload && payload['heap_transformers']).each do |transformer|
        next unless %w[Array.slot Hash.entry Hash.default Hash.presence].include?(transformer['location_kind'])
        selected=instance_selected_transformer(record,ins,transformer)
        oid=transformer['object_id'];key=@app_collection_fact_keys[[transformer['location_kind'],oid,transformer['selector']]]
        next unless key
        old=state[key]&.first || TypeSet.new([])
        types=selected['alternatives'].map{|item|item['entry'] ? old : TypeSet.new(item.fetch('type').split('|'))}.reduce{|l,r|l.union(r)}
        types=old.union(types) unless selected['certainty']=='must' && !app_allocation_many?(oid)
        state[key]=[types,"scalar-method-effect:#{ins['pc']}"]
      end
      result=@instance_type_exits.dig(name,kind)
      if result
        @app_collection_fact_keys.each do |(_location_kind,oid,_selector),key|
          value=result[key];next unless value && !value.first.atoms.empty?
          old=state[key]&.first || TypeSet.new([])
          state[key]=[app_allocation_many?(oid) ? old.union(value.first) : value.first,"scalar-content-call:#{ins['pc']}:#{key}"]
        end
      end
    end
  end
end
