# frozen_string_literal: true
require_relative 'app_collection_views'
module ChiburuPrototype
  class WatGenerator
    include AppCollectionViews
    def prepare_app_collection_facts!
      @app_collection_fact_keys={};@app_collection_view_equivalents={}
      next_key=@instance_type_keys.values.min.to_i-1
      @app_receiver_contexts.each_key do |id|
        record=@ireps.fetch(id)
        instructions(record).each do |ins|
          data=ins['collection_operation']
          if !data && (iteration=ins['app_iteration'])
            data=iteration.merge('receiver_register'=>ins['args'][0],'kind'=>(iteration['kind'] || 'Array.slot'),'selector'=>'*')
            ins['iteration_collection_location']=data
          end
          next unless data
          view=app_collection_view(record,data.fetch('receiver_register'),ins['pc'],
            'owner_virtual_self'=>@instance_receivers.fetch(id)['object_id'],
            'physical_object_ids'=>data.fetch('object_ids'),'kind'=>data.fetch('kind'))
          if view
            view['may_rebind_calls'].reject!{|call|app_collection_call_preserves_field?(record,call,view)}
            if view['unresolved_reasons'].empty? && view['may_rebind_calls'].empty?
              view['must_alias']=true;view['binding_status']='proven-current-field-version'
            end
            equivalence=[id,view['owner_virtual_self'],view['field'],view['version'],view['kind']]
            if view['must_alias']
              canonical=(@app_collection_view_equivalents[equivalence] ||= view['id'])
              view['canonical_view_id']=canonical
            end
            data['view']=view;data['location_object_ids']=[view['canonical_view_id'] || view['id']]
          end
          Array(data['location_object_ids'] || data['object_ids']).product(data['selector_candidates'] || [data['selector']]).each do |oid,slot|
            key=[data['kind'],oid,slot]
            next if @app_collection_fact_keys.key?(key)
            @app_collection_fact_keys[key]=next_key;next_key-=1
          end
        end
      end
    end
    def app_collection_call_preserves_field?(record,call,view,seen=Set.new)
      ins=instructions(record).find{|candidate|candidate['pc']==call['pc']};return false unless ins
      return true if ins['app_new_site'] # freshly allocated self differs from this receiver.
      targets=if ins['app_receiver_binding'] then [ins['app_receiver_binding']['target_irep']]
        elsif ins['app_iteration'] then [ins['app_iteration']['block_irep']]
        elsif %w[SSENDB].include?(ins['op']) && %w[proc lambda].include?(symbol(record,ins['args'][1])) then []
        else
          name=%w[SEND SEND0 SENDB SSEND SSEND0 SSENDB].include?(ins['op']) && symbol(record,ins['args'][1])
          return true if %w[length size [] []= << push to_s +].include?(name)
          return false
        end
      targets.all? do |id|
        next true if seen.include?(id)
        child=@ireps.fetch(id);visited=seen.dup.add(id)
        instructions(child).none?{|operation|operation['op']=='INSTANCESETIV' && operation['instance_ivar']['object_id']==view['owner_virtual_self'] && operation['instance_ivar']['name']==view['field']} &&
          instructions(child).select{|operation|operation['app_receiver_binding'] || operation['app_iteration']}.all?{|operation|app_collection_call_preserves_field?(child,{'pc'=>operation['pc']},view,visited)}
      end
    end
    def app_type_location_key?(key)
      @instance_type_keys.value?(key) || (@app_collection_fact_keys && @app_collection_fact_keys.value?(key))
    end
    def app_collection_type_write!(ins,state)
      data=ins.fetch('collection_operation');register=ins['args'][0]+(ins['op']=='APPPUSH' ? 1 : 2)
      value=state[register]&.first;return unless value
      if data['kind']=='Array.slot' && !value.atoms.empty?
        ins['array_region_value_type']=TypeSet.new(ins['array_region_value_type'].to_s.split('|')+value.atoms).to_s
      end
      if ins['dynamic_hash_selector']
        @app_collection_fact_keys.each do |(kind,oid,selector),key|
          next unless data['object_ids'].include?(oid)
          if kind=='Hash.entry'
            state[key]=[(state[key]&.first || TypeSet.new([])).union(value),"dynamic-hash-write:#{ins['pc']}"]
          elsif kind=='Hash.presence'
            state[key]=[TypeSet.new([:hash_present,:hash_absent]),'dynamic-hash-presence']
          end
        end
      end
      ids=data['location_object_ids'] || data['object_ids']
      if ins['op']=='APPPUSH' && data['selector']=='*' && ins['missing_arguments_append']
        @app_collection_fact_keys.each do |(kind,oid,selector),key|
          next unless kind=='Array.slot' && ids.include?(oid) && selector.is_a?(Integer) && selector>=0
          prior=state[key]&.first || TypeSet.new([])
          next unless prior.atoms.empty? || prior.atoms.include?(:nil)
          state[key]=[prior.union(value),"collection-dynamic-push:#{ins['pc']}"]
        end
      end
      ids.each do |oid|
        key=@app_collection_fact_keys.fetch([data['kind'],oid,data['selector']])
        old=state[key]&.first
        strong=ids.one? && data['selector']!='*' && (!data['view'] || data['view']['must_alias'])
        state[key]=[strong || !old ? value : old.union(value),"collection-current-write:#{ins['pc']}"]
        if data['kind']=='Array.slot' && data['selector']!='*' && (summary_key=@app_collection_fact_keys[[data['kind'],oid,'*']])
          prior=state[summary_key]&.first
          state[summary_key]=[prior ? prior.union(value) : value,"collection-element-union:#{ins['pc']}"]
        end
      end
    end
    def app_collection_type_read(ins,state,overrides)
      data=ins.fetch('collection_operation');ids=data['location_object_ids'] || data['object_ids']
      values=ids.product(data['selector_candidates'] || [data['selector']]).filter_map{|oid,slot|state[@app_collection_fact_keys[[data['kind'],oid,slot]]]&.first}
      current=values.reduce{|left,right|left.union(right)}
      if data['kind']=='Hash.entry' && data['selector']=='*'
        defaults=ids.filter_map{|oid|state[@app_collection_fact_keys[['Hash.default',oid,'value']]]&.first}
        current=(values+defaults+[TypeSet.new([:nil])]).reduce{|l,r|l.union(r)}
      end
      current=current.union(TypeSet.new([:nil])) if current && ins['dynamic_array_read']
      current && !current.atoms.empty? ? current.to_s : app_collection_read_type(ins,overrides)
    end
    alias_method :app_location_before_collection_views, :app_collection_location
    def app_collection_location(ins)
      location=app_location_before_collection_views(ins);data=ins['collection_operation'];view=data['view'];return location unless view
      ids=data.fetch('location_object_ids');strong=ids.one? && data['selector']!='*' && view['must_alias']
      location.merge('object_ids'=>ids,'object_id'=>ids.first,'candidate_locations'=>ids.product(data['selector_candidates'] || [data['selector']]).map{|oid,slot|{'kind'=>data['kind'],'object_id'=>oid,'selector'=>slot}},
        'update_strength'=>strong ? 'strong':'weak','certainty'=>strong ? 'must':'may','view_proof'=>view)
    end
    alias_method :type_entry_before_collection_facts, :instance_type_entry
    def instance_type_entry(record,entry)
      type_entry_before_collection_facts(record,entry)
      return entry unless @app_collection_fact_keys
      name=@methods.key(record['id'])&.sub('App#','App_') || "App_block_#{record['id']}"
      @app_collection_fact_keys.each do |location,key|
        current=@instance_heap_entries[name][location]
        entry[key] ||= [TypeSet.new([]),"collection-location-entry:#{location.inspect}"]
        entry[key]=[TypeSet.new(current.type.split('|')),"collection-location-entry:#{location.inspect}"] if current && !current.type.empty?
      end
      entry
    end
    alias_method :snapshot_before_collection_views, :snapshot_heap_facts
    def snapshot_heap_facts
      facts=snapshot_before_collection_views
      return facts unless @app_collection_fact_keys
      @app_collection_fact_keys.each_key do |kind,oid,selector|
        next unless (view=@app_collection_views && @app_collection_views[oid])
        view['physical_object_ids'].each{|physical|facts[[kind,physical,selector]] ||= HeapFact.new(type:'',literals:[],points_to:[],versions:['unallocated-site'])}
        facts[[kind,oid,selector]]=HeapFact.new(type:'',literals:[],points_to:[],versions:['unbound-current-view'])
      end
      Array(@app_collection_views&.values).each do |view|
        oid=view['canonical_view_id'] || view['id'];next unless view['kind']=='Array.slot'
        facts[['Array.slot',oid,'*']] ||= HeapFact.new(type:'',literals:[],points_to:[],versions:['unbound-current-view'])
        facts[['Array.length',oid,'length']] ||= HeapFact.new(type:'',literals:[],points_to:[],versions:['unbound-current-view'])
      end
      facts
    end
    def app_collection_capture_views!(record,ins,operation,state,symbolic)
      return unless ins['op']=='INSTANCEGETIV' && @app_collection_views
      views=@app_collection_views.values.select{|view|view['definition_provenance']['irep']==record['id'] && view['source_getiv_pc']==ins['pc']}
      return if views.empty?
      field=ins.fetch('instance_ivar');edge=state.fetch(['Instance.ivar',field['object_id'],field['name']])
      operation['collection_view_captures']=views.map do |view|
        id=view['canonical_view_id'] || view['id'];points=edge.points_to
        proof={'view_id'=>id,'field'=>field['name'],'read_pc'=>ins['pc'],'entry_points_to'=>points,'edge_versions'=>edge.versions,'must_alias'=>view['must_alias']}
        proof['uncomputed']=true if points.empty?
        unless points.empty?
          raise Unsupported,'current collection view points to noncollection object' if points.any?{|oid|!@object_by_id[oid] || !%w[Array Hash].include?(@object_by_id[oid]['kind'])}
          state.keys.select{|key|key[1]==id}.each do |key|
            name=@methods.key(record['id'])&.sub('App#','App_') || "App_block_#{record['id']}"
            # Entry-view facts already came from the caller's captured actual
            # field pointer. Shape-only physical site storage is not a newer
            # fact and must not replace that binding at the first field load.
            next if view['entry_binding'] && @instance_heap_entries[name].key?(key)
            alternatives=points.filter_map{|physical|state[[key[0],physical,key[2]]]}
            next if alternatives.empty?
            fact=alternatives.reduce{|left,right|left.join(right)}
            # A second alias load of the same proven field version must retain
            # the local store facts established through the first alias.
            next if state[key].versions.any?{|version|version.to_s.start_with?('write:','push:','view-current:')}
            state[key]=HeapFact.new(type:fact.type,literals:fact.literals,points_to:fact.points_to,versions:fact.versions|["view-current:#{ins['pc']}"])
            symbolic[key]=[{'entry'=>true}]
          end
        end
        proof
      end
    end
    def app_bind_collection_view_calls!(record,ins,operation,state)
      return unless @app_collection_views && operation['receiver_binding']
      binding=operation['receiver_binding'];target=@instance_receivers[binding['target_irep']];return unless target
      operation['collection_view_bindings']={}
      @app_collection_views.each do |id,view|
        next unless view['owner_virtual_self']==target['object_id']
        points=if view['allocation_site_binding'] then [view['allocation_site_binding']]
          else binding['object_ids'].flat_map{|oid|state[['Instance.ivar',oid,view['field']]]&.points_to || []}.uniq
          end
        proof={'object_ids'=>points,'field'=>view['field'],'capture'=>'call entry Instance.ivar points_to; never reread after callee effects'}
        caller=@instance_receivers[record['id']]
        canonical=view['canonical_view_id'] || id
        if view['entry_binding'] && caller && caller['object_id']==view['owner_virtual_self'] &&
            state.keys.any?{|key|key[1]==canonical && !state[key].type.empty?}
          proof['physical_object_ids']=points
          proof['object_ids']=[canonical]
          proof['capture']='same lexical receiver entry-view current Location; physical identity remains separately bound'
        end
        if proof['object_ids'].empty?
          proof['uncomputed']=true
          proof['object_ids']=view['physical_object_ids'] # exploration routing only; final guard rejects.
        end
        operation['collection_view_bindings'][id]=proof
      end
    end
    alias_method :heap_binding_before_collection_views, :concrete_heap_binding
    def concrete_heap_binding(operation,item)
      if @app_collection_views && @app_collection_views.key?(item['object_id'])
        return operation.fetch('collection_view_bindings').fetch(item['object_id'])
      end
      heap_binding_before_collection_views(operation,item)
    end
  end
end
