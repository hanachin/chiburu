# frozen_string_literal: true
require 'json'
require_relative 'callable_body_closure'
require_relative 'constructor_receiver_flow'
require_relative 'native_self_class_result'
require_relative 'classref_dispatch_context'

module ChiburuPrototype
  # A deliberately bounded implementation of a branch relation. It does not
  # trust an annotation as a value: the predicate, native lookup and the true
  # edge's dominance must all be proved against the current captured program.
  class NativeClassEqualityGuard
    def initialize(snapshot)
      @snapshot = snapshot
      @cfg = CallableBodyClosure.new(snapshot)
      @operands = ConstructorReceiverFlow.new(snapshot)
      @receivers = ReceiverDispatchContext.new(snapshot)
      @classrefs = ClassRefDispatchContext.new(snapshot)
      @native_cache = {}
    end

    def sites(record:, self_context:, runtime_bound:, world_epoch:)
      return {} unless runtime_bound == true
      return {} unless record.is_a?(Hash) && record['children'] == [] && record['catch_handlers'] == []
      ins = record['instructions']
      return {} unless ins.is_a?(Array) && ins.length >= 7 &&
        ins.first.values_at('op','args') == ['ENTER',[262144]]
      # Both native orders are valid. The reversed form requires a stronger
      # ClassRef equality audit because the left operand is unknown.
      a,b,c,d,e = ins[1,5]
      reg = a.dig('args',0)
      return {} unless reg.is_a?(Integer) && record['nlocals'].is_a?(Integer) &&
        reg >= record['nlocals'] && record['nlocals'] >= 2
      order = if a['op'] == 'SSEND0' && selector(record,a) == 'class' &&
          b.values_at('op','args') == ['MOVE',[reg+1,1]] &&
          c['op'] == 'SEND0' && c['args'] == [reg+1,a['args'][1]] && selector(record,c) == 'class'
        'self_first'
      elsif a.values_at('op','args') == ['MOVE',[reg,1]] &&
          b['op'] == 'SEND0' && b.dig('args',0) == reg && selector(record,b) == 'class' &&
          c['op'] == 'SSEND0' && c['args'] == [reg+1,b['args'][1]] && selector(record,c) == 'class'
        'argument_first'
      end
      return {} unless order && d.values_at('op','args') == ['EQ',[reg]] &&
        e['op'] == 'JMPNOT' && e.dig('args',0) == reg
      cfg = @cfg.analyze_record(record)
      return {} unless cfg.complete? && native_predicate?(self_context, order:order)
      nregs = record['nregs']
      return {} unless nregs.is_a?(Integer) && ins.all? do |i|
        @operands.send(:valid_register_operands?,record,i['op'],i['args'],nregs)
      end
      pcs = ins.each_with_index.to_h { |i,k| [i['pc'],k] }
      pcs[record['ilen']] = ins.length
      edges = {}
      cfg.reachable_indices.each do |i|
        row = @cfg.send(:successors,record,i,pcs)
        return {} if row[:error]
        edges[i] = row[:indices]
        # No loop can reenter the predicate or a partially checked local state.
        return {} if edges[i].any? { |j| j <= i }
      end
      false_pc = @cfg.send(:branch_target_pc,record,5,e['args'][1])
      false_index = pcs[false_pc]
      return {} unless false_index && false_index > 6
      # A failed native ClassRef == produces exactly false. Track this
      # register on the false branch; a later JMPNOT on the same false value
      # cannot fall through into a subsequent && operand.
      false_reachable = reachable_from_false_edge(false_index, reg, record, edges, pcs)
      return {} unless false_reachable
      true_reachable = reachable(6,edges)
      result = {}
      argument_unchanged = true
      ins.each_with_index do |i,k|
        next if k < 6
        # A conservative linear check also rejects writes on paths that will
        # not reach this site; it can lose precision but cannot invent a fact.
        previous = ins[k-1]
        receiver = i.dig('args',0)
        if argument_unchanged && true_reachable.include?(k) && !false_reachable.include?(k) &&
            fixed_call?(i) &&
            previous.values_at('op','args') == ['MOVE',[receiver,1]] &&
            previous['pc'] < i['pc'] &&
            edges.select { |_,targets| targets.include?(k) }.keys == [k-1]
          result[i['pc']] = {bound:self_context,event:{
            'flow_kind'=>'native_class_equality_guard','world_epoch'=>world_epoch,
            'runtime_bound'=>true,'flow_complete'=>true,
            'predicate_site'=>{'irep'=>record['id'],'pc'=>d['pc'],'op'=>'EQ'},
            'true_edge_dominates'=>true,'predicate_order'=>order,'formal_argument_index'=>0,
            'receiver_context'=>self_context.to_h,
            'classification'=>'true native class-equality edge; ancestry candidate only',
            'selection_authorized'=>false,'retention_authorized'=>false}}
        end
        op=i['op']; args=i['args']
        argument_unchanged = false if %w[APOST ARGARY RESCUE ENTER].include?(op)
        if GenericReachability::SENDS.include?(op) || ConstructorReceiverFlow::DEST_A_OPS.include?(op) || op == 'MOVE'
          argument_unchanged = false if args[0] == 1
        elsif !ConstructorReceiverFlow::PRESERVE_OPS.include?(op) && !%w[JMP JMPIF JMPNOT JMPNIL].include?(op)
          argument_unchanged = false
        end
        argument_unchanged = false if %w[SENDB SSENDB].include?(op) ||
          GenericReachability::MUTABLE_WORLD.include?(op) ||
          ConstructorReceiverFlow::WORLD_MUTATION_SELECTORS.include?(selector(record,i))
      end
      result
    rescue StandardError, SystemStackError
      {}
    end

    private
    def fixed_call?(ins)
      return false if ins.key?('core_operation') || ins.key?('core_fixed')
      args=ins['args']
      (ins['op']=='SEND0' && args.length==2) ||
        (ins['op']=='SEND' && args.length==3 && args[2].is_a?(Integer) && args[2].between?(0,14))
    end
    def selector(record,ins)
      return unless GenericReachability::SENDS.include?(ins['op'])
      record.fetch('symbols',[])[ins.dig('args',1)]
    end
    def reachable(start,edges)
      seen=Set.new; queue=[start]
      until queue.empty?
        k=queue.shift
        next unless seen.add?(k)
        queue.concat(edges.fetch(k,[]))
      end
      seen
    end
    # Track a literal false from the first equality, without rewriting the
    # CFG or assuming that other branches have constant conditions. Unknown
    # instruction effects forget the fact and keep both successors.
    def reachable_from_false_edge(start, false_register, record, edges, pcs)
      queue = [[start,Set.new([false_register])]]
      visited = Set.new
      reachable = Set.new
      until queue.empty?
        return if visited.length >= 4096
        index, known_false = queue.shift
        next unless visited.add?([index,known_false.to_a.sort])
        reachable.add(index)
        instruction = record['instructions'][index]
        next unless instruction
        op = instruction['op']
        targets = edges.fetch(index,[])
        if known_false.include?(instruction.dig('args',0)) && %w[JMPNOT JMPIF JMPNIL].include?(op)
          jump_pc = @cfg.send(:branch_target_pc,record,index,instruction['args'][1])
          jump_index = pcs[jump_pc]
          return unless jump_index && targets.include?(jump_index)
          # A known false value takes JMPNOT, but not JMPIF or JMPNIL.
          if op == 'JMPNOT'
            targets = [jump_index]
          else
            fallthrough_index = index + 1
            return unless targets.include?(fallthrough_index)
            targets = [fallthrough_index]
          end
        end
        outgoing = transfer_known_false(known_false,instruction)
        targets.each { |target| queue << [target,outgoing] }
      end
      reachable
    rescue StandardError, SystemStackError
      nil
    end

    def transfer_known_false(input,instruction)
      known = input.dup
      op = instruction['op']
      args = instruction['args']
      if op == 'MOVE' && args.is_a?(Array) && args.length == 2
        was_false = known.include?(args[1])
        known.delete(args[0])
        known.add(args[0]) if was_false
      elsif %w[JMP JMPIF JMPNOT JMPNIL RETURN STOP].include?(op)
        # Pure control flow; the register value is unchanged.
      elsif ConstructorReceiverFlow::DEST_A_OPS.include?(op) &&
          !GenericReachability::SENDS.include?(op) &&
          !%w[APOST ARGARY RESCUE ENTER].include?(op)
        known.delete(args[0])
      else
        known.clear
      end
      known
    end

    def native_predicate?(context, order:'self_first')
      return false unless context.is_a?(ReceiverDispatchContext::Bound) &&
        %w[self_first argument_first].include?(order)
      key=[context.signature,order]
      return @native_cache[key] if @native_cache.key?(key)
      @native_cache[key]=false
      names=NativeSelfClassResult.classrefs(snapshot:@snapshot,context:context,
        receiver_dispatch:@receivers,runtime_bound:true)
      return false unless names && !names.empty?
      gates={direct_static_new_site:true,strict_host_gate:true,semantic_pins_current:true,
        world_epoch_current:true,owner_refinement_enabled:true}
      owner_names = order == 'self_first' ? names : @snapshot.fetch('classes').keys
      # The ClassRef on the reversed equality is obtained from an unknown
      # argument. Every saved class's ClassRef lookup is therefore possible.
      owners=Set.new
      owner_names.each_slice(ClassRefDispatchContext::MAX_CLASSREFS) do |batch|
        candidate=@classrefs.possible_lookup_owners(
          ConstructorReceiverFlow::Fact.exact_classrefs(batch),**gates)
        return false unless candidate
        owners.merge(candidate)
      end
      %w[methods core_methods method_native_aliases method_visibility
         method_definition_names method_closures].each do |field|
        table=@snapshot.fetch(field,{})
        return false unless table.is_a?(Hash)
        table.each do |mapping,value|
          return false unless mapping.is_a?(String) && mapping.include?('#')
          owner,name=mapping.split('#',2)
          return false if name == 'class'
          return false if name == '==' && (!@classrefs.known_owner?(owner) || owners.include?(owner))
          if field == 'method_definition_names' && !@classrefs.known_owner?(owner)
            return false if %w[class ==].include?(value)
          end
        end
      end
      return false unless @snapshot.fetch('classes').all? do |owner,row|
        %w[undefined_methods removed_native_methods native_methods].all? do |field|
          values=row.fetch(field,[])
          values.is_a?(Array) && values.all? { |v| v.is_a?(String) } &&
            (field == 'native_methods' || (!values.include?('class') &&
              (!owners.include?(owner) || !values.include?('=='))))
        end
      end
      @native_cache[key]=true
    rescue StandardError
      false
    end
  end
end
