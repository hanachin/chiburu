# frozen_string_literal: true
module ChiburuPrototype
  class WatGenerator
    # A saved Hash survives app_call. Entry facts include every admitted request
    # mutation; only a dominating write can recover a narrower current fact.
    def hash_persistent_mutations(oid)
      sites=Array(@hash_api_sites&.to_a).select{|_,data|HASH_MUTATORS.include?(data['name']) && data['object_ids'].include?(oid)}
      blocks=Array(@app_iteration_sites&.to_a).select{|_,data|data['kind']=='Hash.entry' && [5,6,7,8,10,12].include?(data['hash_mode']) && data['object_ids'].include?(oid)}
      writes=Array(@app_receiver_contexts&.keys).flat_map do |id|
        instructions(@ireps[id]).filter_map do |ins|
          data=ins['collection_operation'];[[id,ins['pc']],data.merge('name'=>'store','assigned_register'=>ins['args'][0]+2)] if ins['op']=='APPSETIDX' && data['kind']=='Hash.entry' && data['object_ids'].include?(oid)
        end
      end
      sites+blocks+writes
    end
    def hash_persistent_seed(record_id,pc,register)
      record=@snapshot['ireps'].fetch(record_id)
      owners=Array(@app_receiver_contexts.dig(record_id,'object_ids')).map{|id|@object_by_id.fetch(id)}
      fact=owners.map{|owner|app_iteration_seed_value(record,register,pc,owner)}.reduce{|l,r|l.join(r)}
      return fact if fact && !fact.type.empty?
      HeapFact.new(type:'unknown',literals:[],points_to:[],versions:['unproved-persistent-write'])
    end
    def hash_persistent_fact(oid,kind,selector,original)
      object=@object_by_id.fetch(oid);return original if object['shape_identity_only']
      mutations=hash_persistent_mutations(oid);return original if mutations.empty?
      if kind=='Hash.presence'
        return HeapFact.new(type:'hash_absent|hash_present',literals:[],points_to:[],versions:['persistent-Hash-presence'])
      end
      default=heap_fact_for_snapshot_value(object['default']);values=object['entries'].map{|_,v|heap_fact_for_snapshot_value(v)}
      mutations.each do |(id,pc),data|
        ins=instructions(@snapshot['ireps'][id]).find{|i|i['pc']==pc} || instructions(@ireps[id]).find{|i|i['pc']==pc}
        name=data['name']
        if name=='default='
          default=default.join(hash_persistent_seed(id,pc,ins['args'][0]+1))
        elsif name=='default_proc='
          default=default.join(HeapFact.new(type:'nil',literals:[],points_to:[],versions:['cleared-default-proc']))
        elsif name=='store'
          values<<hash_persistent_seed(id,pc,data['assigned_register'] || ins['args'][0]+2)
        elsif %w[replace merge! update __merge].include?(name)
          # Missing provenance is top, never an initialization-value guess.
          values<<HeapFact.new(type:'unknown',literals:[],points_to:[],versions:['persistent-composition'])
          default=default.join(values.last) if name=='replace'
        elsif [10,12].include?(data['hash_mode'])
          values<<HeapFact.new(type:'unknown',literals:[],points_to:[],versions:['persistent-transform'])
        end
      end
      return default if kind=='Hash.default'
      return original unless kind=='Hash.entry'
      combined=values.reduce{|l,r|l.join(r)} || HeapFact.new(type:'',literals:[],points_to:[],versions:['empty-values'])
      combined=combined.join(default) unless selector=='*'
      original.join(combined)
    end
    alias_method :snapshot_before_persistent_hash, :snapshot_heap_facts
    def snapshot_heap_facts
      result=snapshot_before_persistent_hash
      return result unless @hash_api_profile
      result.each do |(kind,oid,selector),fact|
        next unless %w[Hash.entry Hash.default Hash.presence].include?(kind) && @object_by_id[oid]
        result[[kind,oid,selector]]=hash_persistent_fact(oid,kind,selector,fact)
      end
      result
    end
    alias_method :entry_before_persistent_hash, :instance_type_entry
    def instance_type_entry(record,entry)
      entry_before_persistent_hash(record,entry)
      return entry unless @hash_api_profile && record['id']==@methods['App#call']
      @app_collection_fact_keys.each do |(kind,oid,selector),key|
        next unless %w[Hash.entry Hash.default Hash.presence].include?(kind) && @object_by_id[oid] && entry[key]
        old=entry[key].first;fact=hash_persistent_fact(oid,kind,selector,HeapFact.new(type:old.to_s,literals:[],points_to:[],versions:[]))
        entry[key]=[TypeSet.new(fact.type.split('|')),'persistent-Hash-entry']
      end
      entry
    end
  end
end
