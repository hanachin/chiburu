# frozen_string_literal: true
require_relative 'app_collection_allocations'
module ChiburuPrototype
  class WatGenerator
    include AppCollectionAllocations
    def app_collection_creation_type(ins)
      saved_kind({'ref'=>ins.fetch('app_collection_site').fetch('site_id')})
    end
    def app_saved_array_length_fact(object)
      mutable=@ireps.any? do |record|
        instructions(record).any?{|ins|(%w[APPSETIDX APPPUSH].include?(ins['op']) && ins.dig('collection_operation','object_ids')&.include?(object['id'])) || (ins['array_initialize_loop'] && ins.dig('app_iteration','object_ids')&.include?(object['id'])) || ins.dig('array_initialize_copy','target_ids')&.include?(object['id']) || ins.dig('array_aot_api','object_ids')&.include?(object['id'])}
      end
      HeapFact.new(type:'integer',literals:mutable ? [] : [object.fetch('elements').length],points_to:[],versions:[mutable ? 'saved-current-length' : 'saved-readonly-length'])
    end
    alias_method :snapshot_heap_facts_before_app_collection_creation, :snapshot_heap_facts
    def snapshot_heap_facts
      facts=snapshot_heap_facts_before_app_collection_creation
      @objects.select{|object|object['kind']=='Array' && !object['shape_identity_only']}.each do |object|
        key=['Array.slot',object['id'],'*']
        elements=object.fetch('elements').map{|value|heap_fact_for_snapshot_value(value)}
        facts[key]=elements.reduce{|left,right|left.join(right)} || HeapFact.new(type:'',literals:[],points_to:[],versions:['saved-empty'])
        # Saved arrays can persist across requests. Their current length is
        # not the initialization length after a request has appended to them.
        facts[['Array.length',object['id'],'length']]=app_saved_array_length_fact(object)
      end
      Array(@app_collection_allocations&.values).each do |object|
        kind=object['kind']=='Array' ? 'Array.slot':'Hash.entry'
        facts[[kind,object['id'],'*']]=HeapFact.new(type:'',literals:[],points_to:[],versions:['unallocated-site'])
        if object['kind']=='Array'
          facts[['Array.length',object['id'],'length']]=HeapFact.new(type:'',literals:[],points_to:[],versions:['unallocated-site'])
        end
        @ireps.each do |record|
          instructions(record).each do |ins|
            data=ins['collection_operation'];next unless data && data['object_ids'].include?(object['id']) && data['selector']!='*'
            facts[[kind,object['id'],data['selector']]]=HeapFact.new(type:'',literals:[],points_to:[],versions:['unallocated-site'])
          end
        end
      end
      facts
    end
    alias_method :app_assigned_heap_fact_before_collection_creation, :app_assigned_heap_fact
    def app_assigned_heap_fact(record,ins,operation,state,fallback)
      result=app_assigned_heap_fact_before_collection_creation(record,ins,operation,state,fallback)
      return result unless %w[INSTANCESETIV APPSETIDX APPPUSH].include?(ins['op'])
      value_register=ins['args'][0]+(ins['op']=='INSTANCESETIV' ? 0 : (ins['op']=='APPPUSH' ? 1 : 2))
      definition=app_reference_definition(record,value_register,ins['pc'])
      if definition && (site=definition['app_collection_site'])
        return HeapFact.new(type:app_collection_creation_type(definition).to_s,literals:[],points_to:[site['site_id']],versions:["collection-create:#{definition['pc']}"])
      end
      if definition && (site=definition['app_new_site'])
        return HeapFact.new(type:'instance',literals:[],points_to:[site['site_id']],versions:["instance-create:#{definition['pc']}"])
      end
      result
    end

    # One cell geometry is shared by the type and HeapFact transfers.
    def app_collection_creation_cells(record,ins)
      site=ins.fetch('app_collection_site')
      return site.fetch('element_registers').each_with_index.map{|register,index|{'selector'=>index,'register'=>register}} if site['kind']=='Array'
      site.fetch('pair_registers').map do |key_register,value_register|
        definition=app_reference_definition(record,key_register,ins['pc'])
        key=definition && graph_key_definition(record,definition)
        raise Unsupported,'created Hash key is not statically proven' unless key
        selector=key.key?('bytes') ? [key['bytes']].pack('H*') : graph_key_selector(key.key?('scalar') ? key['scalar'] : key)
        {'selector'=>selector,'register'=>value_register}
      end
    end
    def app_collection_created_types!(record,ins,before,state)
      return unless @app_collection_fact_keys && (site=ins['app_collection_site'])
      kind=site['kind']=='Array' ? 'Array.slot':'Hash.entry';oid=site['site_id']
      cells=app_collection_creation_cells(record,ins)
      exact=cells.to_h{|cell|[cell['selector'],before[cell['register']]&.first || TypeSet.new([:unknown])]}
      @app_collection_fact_keys.each do |(location_kind,object_id,selector),key|
        next unless location_kind==kind && object_id==oid
        if kind=='Array.slot' && selector.is_a?(Integer) && selector<0
          type=exact.values.reduce(TypeSet.new([:nil])){|left,right|left.union(right)}
          state[key]=[type,"collection-relative-create:#{ins['pc']}"]
          next
        end
        type=selector=='*' ? exact.values.reduce(TypeSet.new([])){|left,right|left.union(right)} : exact.fetch(selector){TypeSet.new([:nil])}
        type=state[key].first.union(type) if app_allocation_many?(oid) && state[key]
        state[key]=[type,"collection-create:#{ins['pc']}:#{selector}"]
      end
    end

    def app_collection_created!(record,ins,operation,state,symbolic,capture_before)
      site=ins['app_collection_site']
      return unless site
      oid=site['site_id'];cells=operation.fetch('collection_creation_values');registers=cells.map{|cell|cell.fetch('register')};kind=site['kind']=='Array' ? 'Array.slot':'Hash.entry'
      # The event, rather than registry placeholders, establishes contents.
      if site['kind']=='Array'
        key=['Array.length',oid,'length']
        state[key]=HeapFact.new(type:'integer',literals:[registers.length],points_to:[],versions:["create:#{ins['pc']}"])
        symbolic[key]=[{'source_pc'=>ins['pc'],'fact'=>state[key]}]
      end
      if site['kind']=='Array'
        @app_collection_fact_keys.each_key do |location_kind,object_id,selector|
          next unless location_kind==kind && object_id==oid && selector.is_a?(Integer) && selector>=registers.length
          key=[kind,oid,selector];state[key]=heap_fact_for_snapshot_value(nil)
          symbolic[key]=[{'source_pc'=>ins['pc'],'fact'=>state[key]}]
        end
      end
      if registers.empty?
        key=[kind,oid,'*']
        state[key]=HeapFact.new(type:'',literals:[],points_to:[],versions:["created-empty:#{ins['pc']}"])
        symbolic[key]=[{'source_pc'=>ins['pc'],'fact'=>state[key]}]
      else
        elements=cells.each_with_index.map do |value,index|
          register=value.fetch('register');captured=capture_before.fetch(:capture_values,{})[register]
          points=captured ? captured.points_to : []
          if points.empty? && (definition=app_reference_definition(record,register,ins['pc']))
            points=[definition['app_new_site']['site_id']] if definition['app_new_site']
            points=[definition['app_collection_site']['site_id']] if definition['app_collection_site']
            if definition['op']=='INSTANCEGETIV'
              field=definition.fetch('instance_ivar');points=state.fetch(['Instance.ivar',field['object_id'],field['name']]).points_to
            end
          end
          fact=HeapFact.new(type:value.fetch('type'),literals:captured ? captured.literals : [],points_to:points,versions:["create:#{ins['pc']}:#{index}"])
          key=[kind,oid,value.fetch('selector')];state[key]=fact;symbolic[key]=[{'source_pc'=>ins['pc'],'fact'=>state[key]}]
          fact
        end
        key=[kind,oid,'*'];state[key]=elements.reduce{|left,right|left.join(right)};symbolic[key]=[{'source_pc'=>ins['pc'],'fact'=>state[key]}]
      end
    end

    def app_collection_pushed!(ins,incoming,state,symbolic)
      return unless ins['op']=='APPPUSH' || (ins['op']=='APPSETIDX' && ins.dig('collection_operation','kind')=='Array.slot')
      ins.fetch('collection_operation').fetch('object_ids').each do |oid|
        summary_key=['Array.slot',oid,'*']
        old_summary=state[summary_key]
        state[summary_key]=old_summary ? old_summary.join(incoming) : incoming
        symbolic[summary_key]=[{'source_pc'=>ins['pc'],'fact'=>state[summary_key]}]
        length_key=['Array.length',oid,'length'];length=state[length_key]
        next unless length && !length.literals.empty? && length.literals.all?{|n|n.is_a?(Integer)}
        lengths=length.literals.uniq
        selector=ins['collection_operation']['selector']
        next if ins['op']=='APPSETIDX' && (!selector.is_a?(Integer) || selector<0)
        indices=ins['op']=='APPPUSH' ? lengths : [selector]
        indices.each do |index|
          @app_collection_fact_keys.each_key do |kind,object_id,slot|
            next unless kind=='Array.slot' && object_id==oid && slot.is_a?(Integer) && slot>=lengths.min && slot<index
            gap=[kind,oid,slot];nil_fact=heap_fact_for_snapshot_value(nil)
            state[gap]=lengths.one? ? nil_fact : state.fetch(gap,nil_fact).join(nil_fact)
            symbolic[gap]=[{'source_pc'=>ins['pc'],'fact'=>state[gap]}]
          end
          key=['Array.slot',oid,index]
          state[key]=indices.one? ? incoming : state.fetch(key,heap_fact_for_snapshot_value(nil)).join(incoming)
          symbolic[key]=[{'source_pc'=>ins['pc'],'fact'=>state[key]}]
        end
        next_lengths=lengths.map{|n|ins['op']=='APPPUSH' ? n+1 : [n,selector+1].max}.uniq.sort
        state[length_key]=HeapFact.new(type:'integer',literals:next_lengths,points_to:[],versions:["array-write:#{ins['pc']}"])
        symbolic[length_key]=[{'source_pc'=>ins['pc'],'fact'=>state[length_key]}]
      end
    end
  end
end
