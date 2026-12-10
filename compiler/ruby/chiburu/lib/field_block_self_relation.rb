# frozen_string_literal: true
require_relative 'analysis_demand_sites'
require_relative 'rbs_class_field_flow'
require_relative 'lexical_block_effect'
require_relative 'array_block_self_relation'
module ChiburuPrototype
  class FieldBlockSelfRelation
    def initialize(snapshot,types:)
      @s=snapshot;@types=types;@receiver=ReceiverDispatchContext.new(snapshot)
      @cfg=CallableBodyClosure.new(snapshot);@records=snapshot['ireps'].to_h { |r|[r['id'],r] }
      @effects=LexicalBlockEffect.new(snapshot)
      @guard=FrozenSymbolBlockRelation.new(snapshot,type_contracts:types)
      @binding=RbsBlockSelfContracts.new(snapshot,types:types)
      @lifetime=ArrayBlockSelfRelation.new(snapshot,types:types)
      @ancestry=ConstructorReceiverFlow.new(snapshot)
      @consumer_proof_cache={}
    end
    def prove(record:,self_context:,flow:,runtime_bound:)
      return [] if AnalysisDemandSites.query(record,ops:%w[SENDB]).empty?
      return [] unless runtime_bound==true && flow&.complete? && self_context && @receiver.metadata_complete? &&
        record['catch_handlers']==[] && @guard.send(:sealed_proc_call?)
      rows=record['instructions'];by_pc=rows.each_with_index.to_h { |r,i|[r['pc'],i] };by_pc[record['ilen']]=rows.length
      edges=rows.each_index.to_h { |i|e=@cfg.send(:successors,record,i,by_pc);return [] if e[:error];[i,e[:indices]] }
      preds=Hash.new { |h,k|h[k]=[] };edges.each { |i,targets|targets.each { |j|preds[j]<<i } }
      flow.send_sites.filter_map do |site|
        call_index=by_pc[site.dig('site','pc')];next unless call_index && call_index.positive?
        call=rows[call_index];a,b,count=call['args'];block=rows[call_index-1]
        next unless call['op']=='SENDB' && count.between?(0,14) && a>=record['nlocals'] &&
          block['op']=='BLOCK' && block['args'][0]==a+count+1 && preds[call_index]==[call_index-1]
        slot=block['args'][0];next unless private_slot?(record,slot) &&
          @lifetime.send(:temporary_dies?,record,call_index,slot,edges)
        fact=site['receiver_fact'];next unless fact.owner?
        selector=record['symbols'][b]
        protocols=@types.block_interface_mappings(selector,positional_count:count)
        next unless protocols.one?
        proofs=consumer_proofs(fact.bound,selector);next unless proofs
        binding=@binding.resolve(mapping:protocols.first,positional_count:count,lexical_self:self_context,effect: :lexical)
        next unless binding
        {'child_irep'=>record['children'][block['args'][1]],'block_pc'=>block['pc'],'consumer_pc'=>call['pc'],
          'consumer'=>selector,'receiver_fact'=>fact.to_h,'implementations'=>proofs,
          'rbs_block_self'=>binding.reject { |k,_|k=='self_context' },
          'relation'=>'source-proven private field callback lexical self',
          'effects_inferred_from_rbs'=>false,'selection_authorized'=>false,'retention_authorized'=>false}
      end
    rescue StandardError, SystemStackError
      []
    end
    private
    def private_slot?(record,slot)
      queue=record['children'].map { |id|[id,0] };seen=Set.new
      until queue.empty?
        id,depth=queue.shift;return false if depth>64 || seen.length>4096
        next unless seen.add?([id,depth])
        child=@records[id];return false unless child
        return false if child['instructions'].any? { |i|%w[GETUPVAR SETUPVAR].include?(i['op']) && i['args'][1]==slot && i['args'][2]==depth }
        queue.concat(child['children'].map { |kid|[kid,depth+1] })
      end
      true
    end
    def consumer_proofs(bound,selector)
      key=[bound.signature,selector]
      return @consumer_proof_cache[key] if @consumer_proof_cache.key?(key)
      @consumer_proof_cache[key]=prove_consumers(bound,selector)
    end
    def prove_consumers(bound,selector)
      # Unknown mapping owners remain possible in the selector analyzer.
      # Enumerating known class roots must not silently discard those rows.
      return unless %w[methods core_methods aot_lookup_methods].all? do |table|
        entries=@s.fetch(table,{})
        entries.is_a?(Hash) && entries.all? do |mapping,id|
          mapping.is_a?(String) && mapping.include?('#') &&
            (mapping.split('#',2)[1]!=selector ||
              @s['classes'].key?(mapping.split('#',2)[0]) && (table=='aot_lookup_methods' || @records.key?(id)))
        end
      end
      anchors=@receiver.anchors(bound);proofs=[]
      @s['classes'].each_key do |root|
        chain=@ancestry.send(:constant_ancestors,root);return unless chain
        next unless anchors.any? { |a|chain.include?(a) }
        return unless @guard.send(:metadata_clean?,chain.to_set,selector)
        mappings=chain.filter_map do |owner|
          key="#{owner}##{selector}"
          ids=%w[methods core_methods].filter_map { |table|@s.fetch(table,{})[key] }.uniq
          return if ids.length>1
          [key,ids.first] unless ids.empty?
        end
        return if mappings.empty?
        return if @s.fetch('aot_lookup_methods',{}).keys.any? { |m|m.end_with?("##{selector}") && chain.include?(m.split('#',2)[0]) }
        prove_next=nil
        prove_next=lambda do |index|
          mapping,id=mappings[index];return unless mapping && index<32
          # A different physical defining selector would change super lookup.
          definition=@s.fetch('method_definition_names',{})[mapping] || selector
          return unless definition==selector
          proof=@effects.prove(@records[id],sealed_call:true,
            super_proof:-> { prove_next.call(index+1) })
          proofs<<proof.merge('mapping'=>mapping) if proof
          proof
        end
        return unless prove_next.call(0)
      end
      proofs.uniq unless proofs.empty?
    end
  end
end
