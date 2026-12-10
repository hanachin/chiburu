# frozen_string_literal: true
module ChiburuPrototype
  class WatGenerator
    def array_runtime_seed_elements(record,data,pc,receiver,seen=Set.new)
      offset=data['start'] || 0
      containers=if data['seed_object_ids']
        data['seed_object_ids'].map{|oid|@object_by_id.fetch(oid)}
      elsif instructions(record).any?{|i|i['splat_coercion']}
        array_runtime_sources(record,{'pc'=>pc},data).map{|oid|@object_by_id.fetch(oid)}
      else
        app_receiver_candidates(record,data['source_register'],pc,receiver)
      end
      containers.flat_map do |object|
        next [] unless seen.add?(object['id'])
        elements=if object['shape_identity_only']
          site=@app_collection_allocation_sites.fetch(object['allocation_site'])
          origin=@snapshot['ireps'].fetch(site['source_irep'])
          runtime=site['array_runtime'] || instructions(origin).find{|i|i['pc']==site['pc']}&.fetch('array_runtime',nil)
          context=@app_receiver_contexts[site['source_irep']]
          owners=Array(context && context['object_ids']).filter_map{|oid|@object_by_id[oid]}
          if owners.empty?
            source_id=origin['context_origin_irep'] || origin['id']
            klass=@snapshot['methods'].find{|_,id|id==source_id}&.first&.split('#',2)&.first
            owners=@objects.select{|value|value['kind']=='Instance' && value['class']==klass}
          end
          owners=[receiver] if owners.empty?
          owners.flat_map do |owner|
            if runtime
              array_runtime_seed_elements(origin,runtime.merge('start'=>offset+(runtime['start'] || 0)),site['pc'],owner,seen)
            else
              creation=instructions(origin).find{|ins|ins['pc']==site['pc']}
              if (fill=creation && creation['array_dynamic_fill'])
                next [app_iteration_seed_value(origin,fill['fill_register'],site['pc'],owner)]
              end
              values=site['element_registers'].drop(offset).map{|reg|app_iteration_seed_value(origin,reg,site['pc'],owner)}
              source=instructions(origin).find{|ins|ins['pc']==site['pc']}
              if source && source['splat_wrap']
                definitions=app_reaching_reference_definitions(origin,source['args'][1],site['pc']).compact
                values=definitions.map{|definition|app_iteration_seed_value(origin,definition['args'][0],definition['pc']+1,owner)}
                values.reject{|fact|(!fact.type.empty? && fact.type.split('|').all?{|type|type.start_with?('saved_array_')}) || (fact.type=='instance' && !fact.points_to.empty? && fact.points_to.all?{|oid|splat_to_a_returns_array_literal?(@object_by_id.fetch(oid)['class'])})}
              else
                values
              end
            end
          end
        else
          object['elements'].drop(offset).map{|value|heap_fact_for_snapshot_value(value)}
        end
        @app_receiver_contexts.each do |id,context|
          writer=@snapshot['ireps'][id]
          instructions(writer).each do |write|
            if (concat=write['array_runtime_concat'])
              context['object_ids'].each do |oid|
                owner=@object_by_id.fetch(oid)
                next unless app_receiver_candidates(writer,write['args'][0],write['pc'],owner).any?{|o|o['id']==object['id']}
                destination=concat['destination_length'] || (concat['empty_destination'] ? 0 : nil)
                from=destination ? [offset-destination,0].max : 0
                elements+=array_runtime_seed_elements(writer,concat.merge('start'=>from),write['pc'],owner,seen.dup)
              end
            end
            next if write['array_opcode_index'].is_a?(Integer) && write['array_opcode_index']<offset
            next unless %w[SEND SSEND].include?(write['op']) && %w[<< push].include?(symbol(writer,write['args'][1]))
            context['object_ids'].each do |oid|
              owner=@object_by_id.fetch(oid)
              next unless app_receiver_candidates(writer,write['args'][0],write['pc'],owner).any?{|o|o['id']==object['id']}
              elements<<app_iteration_seed_value(writer,write['args'][0]+1,write['pc'],owner)
            end
          end
        end
        elements
      end
    end
    # Runtime expansion still has allocation identities and current heap transfers.
    def array_runtime_array_type!(state,register)
      type=state[register]&.first
      raise Unsupported,'runtime expansion requires an Array type on every source path' unless type && !type.atoms.empty? && type.atoms.all?{|atom|atom.to_s.start_with?('saved_array_')}
    end
    def array_runtime_slot_type(state,oid,index)
      object=@object_by_id.fetch(oid)
      return nil if index.is_a?(Integer) && index<0
      current=state[@app_collection_fact_keys[['Array.slot',oid,index]]]&.first
      if (!current || current.atoms.empty?) && !object['shape_identity_only'] && index.is_a?(Integer) && index>=0 && index<object['elements'].length
        current=TypeSet.new(heap_fact_for_snapshot_value(object['elements'][index]).type.split('|'))
      end
      current && !current.atoms.empty? ? current : nil
    end
    def array_runtime_sources(record,ins,data)
      context=@app_receiver_contexts.fetch(record['id'])
      origin=@snapshot['ireps'].fetch(record['id'])
      objects=context['object_ids'].flat_map{|oid|app_receiver_candidates(origin,data.fetch('source_register'),ins['pc'],@object_by_id.fetch(oid))}.uniq{|o|o['id']}
      raise Unsupported,'runtime Array expansion source is not proven Array' if objects.empty? || objects.any?{|o|o['kind']!='Array'}
      objects.map{|o|o['id']}
    end
    alias_method :prepare_collections_before_runtime_arrays, :prepare_app_collection_operations!
    def prepare_app_collection_operations!(originals)
      prepare_collections_before_runtime_arrays(originals)
      @app_receiver_contexts.each_key do |id|
        record=@ireps.fetch(id)
        instructions(record).each do |ins|
          data=ins['array_runtime'] || ins['array_runtime_concat'] || ins['array_runtime_suffix']
          next unless data
          data['object_ids']=array_runtime_sources(record,ins,data)
          if ins['array_runtime']
            ins.fetch('app_collection_site')['array_runtime']=data
          end
        end
      end
    end
    alias_method :prepare_facts_before_runtime_arrays, :prepare_app_collection_facts!
    def prepare_app_collection_facts!
      prepare_facts_before_runtime_arrays
      key=@app_collection_fact_keys.values.min.to_i-1
      add=lambda do |location|
        unless @app_collection_fact_keys.key?(location)
          @app_collection_fact_keys[location]=key;key-=1
        end
      end
      loop do
        count=@app_collection_fact_keys.length
        @app_receiver_contexts.each_key do |id|
          instructions(@ireps.fetch(id)).each do |ins|
            data=ins['array_runtime'] || ins['array_runtime_concat'] || ins['array_runtime_suffix'];next unless data
            data.fetch('object_ids').each{|oid|add.call(['Array.slot',oid,'*'])}
            destinations=ins['array_runtime'] ? [ins.fetch('app_collection_site')['site_id']] : (ins['array_runtime_concat'] && data['empty_destination'] ? ins['collection_operation']['object_ids'] : [])
            @app_collection_fact_keys.keys.each do |kind,oid,selector|
              next unless kind=='Array.slot' && destinations.include?(oid) && selector.is_a?(Integer) && selector>=0
              data['object_ids'].each{|source|add.call(['Array.slot',source,selector+(data['start'] || 0)])}
            end
          end
        end
        break if count==@app_collection_fact_keys.length
      end
    end
    alias_method :heap_facts_before_runtime_source_slots, :snapshot_heap_facts
    def snapshot_heap_facts
      facts=heap_facts_before_runtime_source_slots
      (@app_collection_fact_keys || {}).each_key do |location|
        next unless @app_collection_allocations&.key?(location[1])
        facts[location] = HeapFact.new(type:'',literals:[],points_to:[],versions:['unallocated-site'])
      end
      facts
    end
    def array_runtime_active_type_sources(data,state)
      atoms=state[data['source_register']]&.first&.atoms || []
      ids=atoms.flat_map{|atom|atom.to_s.start_with?('saved_array_') ? saved_object_ids(atom) : []}
      data.merge('object_ids'=>data['object_ids'] & ids)
    end
    def array_runtime_active_heap_sources(data)
      data['_heap_source_ids'] ? data.merge('object_ids'=>data['_heap_source_ids']) : data
    end
    def array_runtime_current_heap_sources!(ins,domain)
      data=ins['array_runtime'] || ins['array_runtime_concat'];return unless data
      value=domain.fetch(:capture_values,{})[data['source_register']]
      ids=value&.types&.atoms&.flat_map{|atom|atom.to_s.start_with?('saved_array_') ? saved_object_ids(atom) : []} || []
      data['_heap_source_ids']=data['object_ids'] & ids unless ids.empty?
    end
    def array_runtime_join(state,ids,selector)
      facts=ids.filter_map{|oid|state[['Array.slot',oid,selector]]}
      facts.reduce{|left,right|left.join(right)}
    end
    def array_runtime_element(state,data,selector)
      reliable=selector.is_a?(Integer) && selector>=0
      exact=reliable ? array_runtime_join(state,data['object_ids'],selector+data['start']) : nil
      return exact if exact && !exact.type.empty? && data['suffix']==0
      summary=array_runtime_join(state,data['object_ids'],'*') || HeapFact.new(type:'',literals:[],points_to:[],versions:['empty'])
      # Unallocated bottom is not an allocated Array containing nil.
      lengths=data['object_ids'].filter_map{|oid|state[['Array.length',oid,'length']]}
      return summary if summary.type.empty? && (lengths.empty? || lengths.all?{|fact|fact.type.empty?})
      summary=array_runtime_region_fact(data,summary) if selector=='*'
      selector=='*' ? summary : summary.join(heap_fact_for_snapshot_value(nil))
    end
    alias_method :read_type_before_runtime_arrays, :app_collection_type_read
    def app_collection_type_read(ins,state,overrides)
      array_runtime_array_type!(state,ins['array_runtime_suffix']['source_register']) if ins['array_runtime_suffix']
      result=read_type_before_runtime_arrays(ins,state,overrides)
      if ins.dig('finite_argument_read','loose_scalar_argument')
        %w[String Symbol Integer NilClass TrueClass FalseClass].each{|klass|raise Unsupported,'runtime loose Proc requires native scalar to_ary behavior' if instance_method_lookup(klass,'to_ary')}
        atoms=result.split('|')
        raise Unsupported,'runtime loose Proc Array destructuring requires a separate element proof' unless (atoms-%w[integer string nil bool symbol]).empty?
        return TypeSet.new(atoms+(ins.dig('finite_argument_read','loose') ? ['nil'] : [])).to_s
      end
      ins['array_runtime_suffix'] ? TypeSet.new(result.split('|')+['nil']).to_s : result
    end
    alias_method :created_types_before_runtime_arrays, :app_collection_created_types!
    def app_collection_created_types!(record,ins,before,state)
      data=ins['array_runtime'];return created_types_before_runtime_arrays(record,ins,before,state) unless data
      array_runtime_array_type!(before,data['source_register'])
      data=array_runtime_active_type_sources(data,before)
      oid=ins.fetch('app_collection_site')['site_id']
      @app_collection_fact_keys.each do |(kind,dest,selector),key|
        next unless kind=='Array.slot' && dest==oid
        sources=data['object_ids'].filter_map do |source|
          object=@object_by_id.fetch(source)
          reliable=selector.is_a?(Integer) && selector>=0
          index=selector=='*' ? '*' : (reliable ? selector+data['start'] : nil)
          next nil unless index
          current=before[@app_collection_fact_keys[[kind,source,index]]]&.first
          if (!current || current.atoms.empty?) && !object['shape_identity_only'] && index.is_a?(Integer) && index<object['elements'].length
            current=TypeSet.new(heap_fact_for_snapshot_value(object['elements'][index]).type.split('|'))
          end
          current
        end
        type=sources.reduce(TypeSet.new([])){|l,r|l.union(r)}
        if type.atoms.empty? || data['suffix']>0
          sources=data['object_ids'].filter_map{|source|before[@app_collection_fact_keys[[kind,source,'*']]]&.first}
          type=sources.reduce(TypeSet.new([])){|l,r|l.union(r)}
          type=type.union(TypeSet.new([:nil])) if selector!='*'
        end
        if selector=='*' && data['start']>0 && data['suffix']==0 && !type.atoms.empty?
          proofs=data['object_ids'].map{|source|array_runtime_region_type(source,data['start'])}
          type=proofs.reduce(TypeSet.new([])){|left,right|left.union(right)} if proofs.all?
        end
        type=state[key].first.union(type) if app_allocation_many?(oid) && state[key]
        state[key]=[type,"runtime-array-copy:#{ins['pc']}"]
      end
    end
    alias_method :created_heap_before_runtime_arrays, :app_collection_created!
    def app_collection_created!(record,ins,operation,state,symbolic,capture_before)
      data=ins['array_runtime'];return created_heap_before_runtime_arrays(record,ins,operation,state,symbolic,capture_before) unless data
      data=array_runtime_active_heap_sources(data)
      oid=ins.fetch('app_collection_site')['site_id']
      @app_collection_fact_keys.each_key do |kind,dest,selector|
        next unless kind=='Array.slot' && dest==oid
        fact=array_runtime_element(state,data,selector)
        if app_allocation_many?(oid) && (old=state[[kind,dest,selector]]) && !old.type.empty?
          joined=old.join(fact)
          fact=HeapFact.new(type:joined.type,literals:old.literals.empty? || fact.literals.empty? ? [] : joined.literals,points_to:joined.points_to,versions:joined.versions)
        end
        state[[kind,dest,selector]]=fact;symbolic[[kind,dest,selector]]=[{'source_pc'=>ins['pc'],'fact'=>fact}]
      end
      lengths=data['object_ids'].filter_map{|source|state[['Array.length',source,'length']]}
      literals=lengths.length==data['object_ids'].length && lengths.all?{|f|!f.literals.empty?} ? lengths.flat_map{|f|f.literals.map{|n|[n-data['start']-data['suffix'],0].max}}.uniq : []
      location=['Array.length',oid,'length']
      if app_allocation_many?(oid) && (old=state[location]) && old.type=='integer'
        literals=old.literals.empty? || literals.empty? ? [] : (old.literals | literals)
      end
      state[location]=HeapFact.new(type:'integer',literals:literals,points_to:[],versions:["runtime-copy:#{ins['pc']}"]);symbolic[location]=[{'source_pc'=>ins['pc'],'fact'=>state[location]}]
      operation['array_runtime_expansion']=data.merge('proof'=>'current source HeapFact; runtime length')
    end
    alias_method :assigned_before_runtime_arrays, :app_assigned_heap_fact
    def app_assigned_heap_fact(record,ins,operation,state,fallback)
      data=ins['array_runtime_concat']
      data=array_runtime_active_heap_sources(data) if data
      return array_runtime_join(state,data['object_ids'],'*') || HeapFact.new(type:'',literals:[],points_to:[],versions:['empty']) if data
      assigned_before_runtime_arrays(record,ins,operation,state,fallback)
    end
    alias_method :write_types_before_runtime_arrays, :app_collection_type_write!
    def app_collection_type_write!(ins,state)
      data=ins['array_runtime_concat'];return write_types_before_runtime_arrays(ins,state) unless data
      array_runtime_array_type!(state,data['source_register']);array_runtime_array_type!(state,ins['args'][0])
      data=array_runtime_active_type_sources(data,state)
      value=data['object_ids'].filter_map{|oid|state[@app_collection_fact_keys[['Array.slot',oid,'*']]]&.first}.reduce(TypeSet.new([])){|l,r|l.union(r)}
      ins['collection_operation']['object_ids'].each do |oid|
        @app_collection_fact_keys.each do |(kind,dest,selector),key|
          next unless kind=='Array.slot' && dest==oid
          old=state[key]&.first || TypeSet.new([])
          if data['destination_length'].is_a?(Integer) && selector.is_a?(Integer) && selector<data['destination_length']
            next
          end
          offset=data['destination_length'] || (data['empty_destination'] ? 0 : nil)
          exact=offset && selector.is_a?(Integer) && data['object_ids'].filter_map{|source|array_runtime_slot_type(state,source,selector-offset)}.reduce{|l,r|l.union(r)}
          exact ||= data['empty_destination'] && selector.is_a?(Integer) && data['object_ids'].filter_map{|source|array_runtime_slot_type(state,source,selector)}.reduce{|l,r|l.union(r)}
          state[key]=[exact || old.union(value),"runtime-array-concat:#{ins['pc']}"]
        end
      end
    end
    alias_method :push_heap_before_runtime_arrays, :app_collection_pushed!
    def app_collection_pushed!(ins,incoming,state,symbolic)
      return push_heap_before_runtime_arrays(ins,incoming,state,symbolic) unless ins['array_runtime_concat']
      data=array_runtime_active_heap_sources(ins['array_runtime_concat'])
      ins['collection_operation']['object_ids'].each do |oid|
        state.keys.each do |key|
          next unless key[0]=='Array.slot' && key[1]==oid
          offset=data['destination_length'] || (data['empty_destination'] ? 0 : nil)
          next if offset && key[2].is_a?(Integer) && key[2]<offset
          source_index=offset && key[2].is_a?(Integer) ? key[2]-offset : key[2]
          reliable=source_index.is_a?(Integer) && source_index>=0
          exact=offset && reliable && array_runtime_join(state,data['object_ids'],source_index)
          state[key]=exact || state[key].join(incoming);symbolic[key]=[{'source_pc'=>ins['pc'],'fact'=>state[key]}]
        end
        key=['Array.length',oid,'length'];state[key]=HeapFact.new(type:'integer',literals:[],points_to:[],versions:["runtime-concat:#{ins['pc']}"]);symbolic[key]=[{'source_pc'=>ins['pc'],'fact'=>state[key]}]
      end
    end
    alias_method :runtime_wat_before_array_loops, :app_collection_runtime_wat
    def app_collection_runtime_wat
      require_relative 'native_collection_runtime_ir' unless defined?(ModuleIR::NativeCollectionRuntimeIR)
      runtime_wat_before_array_loops + ModuleIR::NativeCollectionRuntimeIR.array_runtime_lowering_fields






























    end
  end
end

module ChiburuPrototype
  class WatGenerator
    # A closed native write provenance can prove a suffix's scalar types.
    # It supplies no literal values: request-time contents remain current.
    def array_runtime_region_type(oid,start,seen=Set.new)
      token=[oid,start];return TypeSet.new([]) if seen.include?(token)
      return nil if seen.any?{|source,_|source==oid}
      visited=seen.dup.add(token);object=@object_by_id.fetch(oid);type=TypeSet.new([])
      if object['shape_identity_only']
        site=@app_collection_allocation_sites.fetch(object['allocation_site'])
        origin=@ireps.fetch(site['source_irep']);creation=instructions(origin).find{|i|i['pc']==site['pc']}
        if (runtime=creation['array_runtime'])
          return nil unless runtime['suffix']==0
          ids=runtime['object_ids'] || array_runtime_sources(origin,creation,runtime)
          ids.each do |source|
            inherited=array_runtime_region_type(source,start+runtime['start'],visited);return nil unless inherited
            type=type.union(inherited)
          end
        else
          owners=Array(@app_receiver_contexts.dig(origin['id'],'object_ids')).map{|id|@object_by_id.fetch(id)}
          return nil if owners.empty?
          site['element_registers'].drop(start).each do |reg|
            owners.each do |owner|
              value=app_iteration_seed_value(origin,reg,site['pc'],owner)
              # Array/nil paths bypass the scalar wrapper in mruby's splat CFG.
              # The inactive wrapper contributes no elements to a region.
              if creation['splat_wrap'] && !value.type.empty? && value.type.split('|').all?{|atom|atom=='nil' || atom.start_with?('saved_array_')}
                next
              end
              return nil if value.type.empty? || !(value.type.split('|')-%w[integer string nil bool symbol]).empty?
              type=type.union(TypeSet.new(value.type.split('|')))
            end
          end
        end
      else
        object['elements'].drop(start).each{|value|type=type.union(TypeSet.new(heap_fact_for_snapshot_value(value).type.split('|')))}
      end
      @app_receiver_contexts.each_key do |id|
        record=@ireps.fetch(id)
        instructions(record).each do |ins|
          if (api=ins['array_aot_api']) && api['object_ids'].include?(oid) && api['name']!='clear'
            return nil
          end
          return nil if ins.dig('array_initialize_copy','target_ids')&.include?(oid) || (ins['array_initialize_loop'] && array_initializer_target_ids(ins).include?(oid))
          data=ins['collection_operation'];next unless data && data['kind']=='Array.slot' && data['object_ids'].include?(oid) && %w[APPSETIDX APPPUSH].include?(ins['op'])
          if (concat=ins['array_runtime_concat'])
            offset=concat['destination_length'] || (concat['empty_destination'] ? 0 : nil)
            return nil unless offset && start>=offset
            concat['object_ids'].each do |source|
              inherited=array_runtime_region_type(source,start-offset,visited);return nil unless inherited
              type=type.union(inherited)
            end
            next
          end
          selector=data['selector'];return nil if selector.is_a?(Integer) && selector<0
          return nil if ins['op']=='APPSETIDX' && !selector.is_a?(Integer)
          next if selector.is_a?(Integer) && selector<start
          reg=ins['args'][0]+(ins['op']=='APPPUSH' ? 1 : 2)
          value=ins['array_region_value_type'] || @app_collection_write_types[['Array.slot',oid,selector]]
          if !value || value.empty?
            owners=Array(@app_receiver_contexts.dig(id,'object_ids')).map{|owner|@object_by_id.fetch(owner)}
            facts=owners.map{|owner|app_iteration_seed_value(record,reg,ins['pc'],owner)}
            return nil if facts.empty? || facts.any?{|fact|fact.type.empty?}
            value=facts.map(&:type).join('|')
          end
          atoms=value.split('|');return nil unless (atoms-%w[integer string nil bool symbol]).empty?
          type=type.union(TypeSet.new(atoms))
          type=type.union(TypeSet.new([:nil])) if ins['op']=='APPSETIDX'
        end
      end
      return nil unless (type.atoms.map(&:to_s)-%w[integer string nil bool symbol]).empty?
      type
    end
    def array_runtime_region_fact(data,current)
      return current unless data['start']>0 && data['suffix']==0
      proofs=data['object_ids'].map{|oid|array_runtime_region_type(oid,data['start'])}
      return current unless proofs.all?
      type=proofs.reduce(TypeSet.new([])){|left,right|left.union(right)}
      # Empty current contents stay bottom. Static provenance must never
      # manufacture elements for an unallocated or currently empty Array.
      return current if current.type.empty?
      elements=array_runtime_seed_elements(@ireps.first,data.merge('seed_object_ids'=>data['object_ids']),0,@app)
      points=elements.flat_map(&:points_to).uniq
      HeapFact.new(type:type.to_s,literals:[],points_to:points,versions:current.versions|['native-array-region'])
    end
  end
end
