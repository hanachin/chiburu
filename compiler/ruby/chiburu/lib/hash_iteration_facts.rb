# frozen_string_literal: true
module ChiburuPrototype
  class WatGenerator
    def hash_iteration_callback_fact(record,ins)
      if capture_collection?
        analyses=(@capture_context_analyses || {}).select{|key,_|key[2]==[record['id'],ins['pc']]}.values
        types=analyses.flat_map{|analysis|analysis[:outcomes].select(&:normal?).filter_map(&:value_types)}.reduce(TypeSet.new([])){|l,r|l.union(r)}
        return HeapFact.new(type:types.to_s,literals:[],points_to:[],versions:['provisional-callback-result'])
      end
      summaries=capture_summary_candidates(record,ins).map(&:last)
      facts=summaries.filter_map do |summary|
        payload=summary.dig('exits','NORMAL');next unless payload
        value=payload['capture_value']
        if value.respond_to?(:types)
          HeapFact.new(type:payload.fetch('return_type'),literals:value.literals,points_to:value.points_to,versions:['hash-callback-result'])
        elsif value.is_a?(Hash)
          HeapFact.new(type:payload.fetch('return_type'),literals:Array(value['literals']),points_to:Array(value['points_to']),versions:['hash-callback-result'])
        else
          HeapFact.new(type:payload.fetch('return_type'),literals:[],points_to:[],versions:['hash-callback-result'])
        end
      end
      facts.reduce{|l,r|l.join(r)} || HeapFact.new(type:'',literals:[],points_to:[],versions:[])
    end
    alias_method :capture_before_hash_iteration_facts, :capture_type_before
    def capture_type_before(record,ins,facts,domain,phase,last:)
      before=facts.transform_values(&:dup)
      result=capture_before_hash_iteration_facts(record,ins,facts,domain,phase,last:last)
      data=ins['app_iteration'];return result unless data && data['kind']=='Hash.entry' && data['hash_mode']>=3
      mode=data['hash_mode'];targets=data['hash_result'] ? [data['hash_result']] : data['object_ids']
      values=hash_api_value_types(data,before)
      values=TypeSet.new(hash_iteration_callback_fact(record,ins).type.split('|')) if [11,12].include?(mode)
      @app_collection_fact_keys.each do |(kind,oid,selector),key|
        next unless targets.include?(oid)
        if kind=='Hash.entry'
          type=values
          type=type.union(TypeSet.new([:nil])) unless selector=='*'
          type=type.union(before[key].first) if before[key] && !data['hash_result']
          facts[key]=[type,"hash-iteration:#{ins['pc']}"]
        elsif kind=='Hash.presence'
          facts[key]=[TypeSet.new([:hash_present,:hash_absent]),"hash-iteration-presence:#{ins['pc']}"]
        elsif kind=='Hash.default' && data['hash_result']
          facts[key]=[TypeSet.new([:nil]),"hash-iteration-default:#{ins['pc']}"]
        end
      end
      result
    end
    alias_method :heap_before_hash_iteration_facts, :app_collection_created!
    def app_collection_created!(record,ins,operation,state,symbolic,capture_before)
      heap_before_hash_iteration_facts(record,ins,operation,state,symbolic,capture_before)
      data=ins['app_iteration'];return unless data && data['kind']=='Hash.entry' && data['hash_mode']>=3
      mode=data['hash_mode'];operation['_hash_input_state']=state.dup
      targets=data['hash_result'] ? [data['hash_result']] : data['object_ids']
      values=hash_api_fact(data,state);values=hash_iteration_callback_fact(record,ins) if [11,12].include?(mode)
      @app_collection_fact_keys.each_key do |kind,oid,selector|
        next unless targets.include?(oid)
        fact=case kind
        when 'Hash.entry'
          source=selector=='*' ? values : values.join(heap_fact_for_snapshot_value(nil))
          old=state[[kind,oid,selector]];source=old.join(source) if old && !data['hash_result']
          source
        when 'Hash.presence' then HeapFact.new(type:'hash_present|hash_absent',literals:[],points_to:[],versions:['hash-iteration'])
        when 'Hash.default' then heap_fact_for_snapshot_value(nil) if data['hash_result']
        end
        next unless fact
        loc=[kind,oid,selector];state[loc]=fact;symbolic[loc]=[{'source_pc'=>ins['pc'],'fact'=>fact}]
      end
    end
    alias_method :input_before_hash_iteration_facts, :app_iteration_current_input!
    def app_iteration_current_input!(record,ins,operation,state)
      original=operation.delete('_hash_input_state')
      input_before_hash_iteration_facts(record,ins,operation,original || state)
    end
  end
end
