# frozen_string_literal: true
module ChiburuPrototype
  class WatGenerator
    def hash_slice_bang_selection(record,ins)
      selectors=hash_api_selected_selectors(record,ins)
      raise Unsupported,'Hash#slice!: dynamic key selection remains unsupported' if selectors.any?(&:nil?)
      selectors
    end
    alias_method :types_before_hash_slice_bang, :hash_api_transfer_types!
    def hash_api_transfer_types!(record,ins,before,state)
      types_before_hash_slice_bang(record,ins,before,state)
      data=ins['hash_api'];return unless data['name']=='slice!'
      selected=hash_slice_bang_selection(record,ins);result=ins.fetch('app_collection_site')['site_id']
      default=data['object_ids'].filter_map{|id|before[@app_collection_fact_keys[['Hash.default',id,'value']]]&.first}.reduce(TypeSet.new([])){|l,r|l.union(r)}
      @app_collection_fact_keys.each do |(kind,oid,selector),key|
        removed=oid==result;next unless removed || data['object_ids'].include?(oid)
        if kind=='Hash.default'
          type=removed ? TypeSet.new([:nil]) : default
        elsif kind=='Hash.entry'
          keep=selector=='*' || (selected.include?(selector)!=removed)
          type=keep ? hash_api_value_types(data,before,selector) : (removed ? TypeSet.new([:nil]) : default)
        elsif kind=='Hash.presence'
          keep=selected.include?(selector)!=removed
          type=keep ? data['object_ids'].filter_map{|id|before[@app_collection_fact_keys[[kind,id,selector]]]&.first}.reduce(TypeSet.new([])){|l,r|l.union(r)} : TypeSet.new([:hash_absent])
        else next
        end
        state[key]=[type,"hash-slice-bang:#{ins['pc']}"]
      end
    end
    alias_method :heap_before_hash_slice_bang, :app_collection_created!
    def app_collection_created!(record,ins,operation,state,symbolic,capture_before)
      before=state.dup
      heap_before_hash_slice_bang(record,ins,operation,state,symbolic,capture_before)
      data=ins['hash_api'];return unless data && data['name']=='slice!'
      selected=hash_slice_bang_selection(record,ins);result=ins.fetch('app_collection_site')['site_id']
      default=hash_api_fact(data,before,'value','Hash.default')
      @app_collection_fact_keys.each_key do |kind,oid,selector|
        removed=oid==result;next unless removed || data['object_ids'].include?(oid)
        if kind=='Hash.default'
          fact=removed ? heap_fact_for_snapshot_value(nil) : default
        elsif kind=='Hash.entry'
          keep=selector=='*' || (selected.include?(selector)!=removed)
          fact=keep ? hash_api_fact(data,before,selector) : (removed ? heap_fact_for_snapshot_value(nil) : default)
        elsif kind=='Hash.presence'
          keep=selected.include?(selector)!=removed
          fact=keep ? hash_api_fact(data,before,selector,kind) : HeapFact.new(type:'hash_absent',literals:[],points_to:[],versions:['removed'])
        else next
        end
        loc=[kind,oid,selector];state[loc]=fact;symbolic[loc]=[{'source_pc'=>ins['pc'],'fact'=>fact}]
      end
    end
  end
end
