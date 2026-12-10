# frozen_string_literal: true
require_relative 'analysis_demand_sites'
require_relative 'frozen_symbol_block_relation'
require_relative 'entry_predicate_semantics'
require_relative 'block_argument_flow'
require_relative 'rbs_block_self_contracts'
module ChiburuPrototype
  # A literal block used only by the reviewed Array map/collect loop keeps
  # lexical self. Neither the spelling `map` nor an RBS block type proves it.
  class ArrayBlockSelfRelation
    def initialize(snapshot,types:)
      @s=snapshot;@receiver=ReceiverDispatchContext.new(snapshot)
      @classref=ClassRefDispatchContext.new(snapshot)
      @cfg=CallableBodyClosure.new(snapshot);@operands=BlockArgumentFlow.new(snapshot)
      @semantics=EntryPredicateSemantics.new(snapshot,types:types)
      @consumer=FrozenSymbolBlockRelation.new(snapshot,type_contracts:types)
      @types=types;@consumer_cache={}
      @block_self=RbsBlockSelfContracts.new(snapshot,types:types)
    end
    def prove(record:,self_context:,classref_sites:,runtime_bound:,stable_slot:)
      return [] if AnalysisDemandSites.query(record,ops:%w[SENDB],selectors:%w[map collect]).empty?
      return [] unless runtime_bound==true && self_context.is_a?(ReceiverDispatchContext::Bound) &&
        @receiver.metadata_complete? && @classref.metadata_complete? && valid?(record)
      rows=record['instructions'];by_pc=rows.each_with_index.to_h { |r,i|[r['pc'],i] };by_pc[record['ilen']]=rows.length
      edges=rows.each_index.to_h do |i|
        e=@cfg.send(:successors,record,i,by_pc);return [] if e[:error]
        [i,e[:indices]]
      end
      preds=Hash.new { |h,k|h[k]=[] };edges.each { |i,targets|targets.each { |j|preds[j]<<i } }
      rows.each_with_index.filter_map do |call,i|
        next unless i>=6 && call['op']=='SENDB' && call['args'][2]==0
        selector=record['symbols'][call['args'][1]]
        next unless %w[map collect].include?(selector) && consumer_valid?(selector)
        get,copy,predicate,branch,receiver,block=rows[i-6,6]
        a=call['args'][0];tested=copy.dig('args',1);local=receiver.dig('args',1)
        next unless a.is_a?(Integer) && a>=record['nlocals'] && local.is_a?(Integer) && local.positive? && local<record['nlocals'] &&
          get['op']=='GETCONST' && get['args'][0]==a &&
          copy.values_at('op','args')==['MOVE',[a+1,tested]] &&
          predicate['op']=='SEND' && predicate['args']==[a,predicate['args'][1],1] && record['symbols'][predicate['args'][1]]=='===' &&
          branch['op']=='JMPNOT' && branch['args'][0]==a &&
          receiver.values_at('op','args')==['MOVE',[a,local]] &&
          block['op']=='BLOCK' && block['args'][0]==a+1
        next unless tested==local || alias_at_guard?(record,tested,local,i-6,preds,stable_slot)
        next unless ((i-5)..i).all? { |j|preds[j]==[j-1] }
        jump=by_pc[@cfg.send(:branch_target_pc,record,i-3,branch['args'][1])]
        next unless jump && jump!=i-2 && edges[i-3].include?(jump)
        site=classref_sites[predicate['pc']]
        fact=site && site['receiver_fact']
        next unless site['selector']=='===' && fact.is_a?(ConstructorReceiverFlow::Fact) && fact.exact_classrefs? && fact.classrefs==['Array']
        next unless native_array_case? && temporary_dies?(record,i,a+1,edges)
        binding=@block_self.resolve(mapping:"Array##{selector}",positional_count:0,
          lexical_self:self_context,receiver_self:@receiver.for_mapping('Array#_'),effect: :lexical)
        next unless binding
        child=record['children'][block['args'][1]]
        next unless child.is_a?(Integer) && @s['ireps'].any? { |r|r['id']==child }
        {'child_irep'=>child,'block_pc'=>block['pc'],'consumer_pc'=>call['pc'],
          'predicate_pc'=>predicate['pc'],'consumer'=>selector,'receiver_domain'=>'Array and captured descendants',
          'relation'=>'reviewed nonescaping Array block preserves lexical self',
          'rbs_block_self'=>binding.reject { |k,_|k=='self_context' },
          'effects_inferred_from_rbs'=>false,'selection_authorized'=>false,'retention_authorized'=>false}
      end
    rescue StandardError, SystemStackError
      []
    end
    private
    def valid?(record)
      record && record['catch_handlers']==[] && record['instructions'].none? { |r|r.key?('core_fixed') || r.key?('core_operation') } &&
        @cfg.analyze_record(record).complete? && @operands.send(:validate_frame,record)[:valid] &&
        @operands.send(:validate_operand_tables,record,reject_unmodeled_control_flow:true).nil?
    end
    def consumer_valid?(selector)
      return @consumer_cache[selector] if @consumer_cache.key?(selector)
      prefixes=Set.new
      ancestry=ConstructorReceiverFlow.new(@s)
      @s['classes'].each_key do |root|
        chain=ancestry.send(:constant_ancestors,root)
        return @consumer_cache[selector]=false unless chain
        at=chain.index('Array');next unless at
        prefixes.merge(chain.take(at+1))
      end
      @consumer_cache[selector]=!prefixes.empty? && @types.array_map_relation?(selector) &&
        @consumer.send(:consumer_valid?,selector) && @consumer.send(:native_index_loop?) &&
        @consumer.send(:sealed_proc_call?) && @consumer.send(:metadata_clean?,prefixes,selector) &&
        %w[methods core_methods].all? do |field|
          @s.fetch(field).all? do |mapping,id|
            owner,name=mapping.split('#',2)
            name!=selector || (!prefixes.include?(owner) && @s['classes'].key?(owner)) ||
              (mapping=="Array##{selector}" && id==@s['core_methods'][mapping])
          end
        end
    end
    # Case expressions can keep a copy in a temporary while reloading the
    # original local on the true arm. Prove identity, not mutable contents.
    def alias_at_guard?(record,tested,local,guard,preds,stable_slot)
      return false unless tested.is_a?(Integer) && tested>=record['nlocals'] && stable_slot.call(local)==true
      rows=record['instructions']
      copy=(0...guard).to_a.reverse.find { |i|rows[i].values_at('op','args')==['MOVE',[tested,local]] }
      return false unless copy
      queue=preds[guard].dup;seen=Set.new
      until queue.empty?
        i=queue.shift;next if i==copy || !seen.add?(i)
        return false if i<copy || i>=guard || seen.length>4096 || preds[i].empty?
        row=rows[i];op=row['op'];a=row['args'][0]
        if %w[SEND SEND0 SSEND SSEND0 SENDB SSENDB EQ LT LE GT GE ADD SUB MUL DIV STRCAT GETIDX SETIDX].include?(op)
          # Source-bound VM calls/results cannot write below outgoing A;
          # the only local involved has no captured-slot writer anywhere.
          return false unless a.is_a?(Integer) && a>tested && a>local
        else
          effect=OpcodeRegisterEffects.describe(record,row)
          writes=if effect.local_normal?
            effect.writes
          elsif %w[GETCONST GETMCNST GETIV GETGV GETCV GETSV].include?(op)
            [a]
          else
            return false
          end
          return false unless (writes & [tested,local]).empty?
        end
        queue.concat(preds[i])
      end
      true
    end
    def native_array_case?
      return @native_array_case unless @native_array_case.nil?
      domain=@classref.possible_lookup_owners(ConstructorReceiverFlow::Fact.exact_classrefs(['Array']),
        direct_static_new_site:true,strict_host_gate:true,semantic_pins_current:true,world_epoch_current:true,owner_refinement_enabled:true)
      @native_array_case=domain && @semantics.send(:clean?,domain,'===') && @semantics.send(:rows,domain,'===').empty?
    end
    def temporary_dies?(record,call_index,slot,edges)
      queue=edges[call_index].dup;seen=Set.new
      until queue.empty?
        i=queue.shift;next unless seen.add?(i)
        return false if seen.length>4096 || i<=call_index
        row=record['instructions'][i];effect=OpcodeRegisterEffects.describe(record,row)
        return false unless effect.local_normal? && !effect.reads.include?(slot)
        next if effect.writes.include?(slot) || %w[RETURN RETSELF RETNIL RETTRUE RETFALSE STOP RETURN_BLK BREAK].include?(row['op'])
        queue.concat(edges[i])
      end
      true
    end
  end
end
