# frozen_string_literal: true

module ChiburuPrototype
  # Runtime-ordered catch-table routing for the demand receiver query. This
  # class describes alternatives only; the caller owns register, heap, world,
  # and pending-outcome state so that routing never hides cleanup side effects.
  class DemandReceiverExceptionRoutes
    RESCUE = 0
    ENSURE = 1

    def routes(record:, pc:, family:, target: nil)
      return unknown_route('IREP record is malformed') unless record.is_a?(Hash)
      return unknown_route('outcome family is malformed') unless family.is_a?(String)
      # Older normalized synthetic IREPs omit catch_handlers to represent an
      # empty table. No catch-selection PC or ilen is needed when no row exists.
      unless record.key?('catch_handlers')
        return no_handler_routes(family)
      end
      handlers = record['catch_handlers']
      return unknown_route('catch table is malformed') unless handlers.is_a?(Array)
      return no_handler_routes(family) if handlers.empty?
      instructions = record['instructions']
      return unknown_route('catch table or instruction sequence is malformed') unless instructions.is_a?(Array)
      return unknown_route('instruction PC is malformed') unless pc.is_a?(Integer)
      return unknown_route('catch table row is malformed') unless handlers.all? { |h| valid_handler?(h, instructions, record['ilen']) }
      # If every protected range already ended at or before the current
      # instruction, the runtime's next-PC check cannot select any row even
      # when a legacy/synthetic record omits ilen for the final instruction.
      return no_handler_routes(family) if handlers.all? { |handler| pc >= handler['end'] }

      # mruby's catch_handler_find receives the PC of the next instruction,
      # scans the table from its last row to its first, and uses begin < pc <= end.
      next_pc = next_instruction_pc(instructions, pc, record['ilen'])
      return unknown_route('instruction PC has no following PC') unless next_pc
      covering = handlers.each_with_index.reverse_each.filter_map do |handler, index|
        [handler, index] if next_pc > handler['begin'] && next_pc <= handler['end']
      end

      case family
      when 'RAISE'
        # catch_handler_find(MRB_CATCH_FILTER_ALL) chooses the first applicable
        # row before RESCUE executes. The RESCUE opcode, not the catch table,
        # decides whether the exception matches the clause and RAISEIF then
        # propagates a nonmatch from the rescue body.
        first = covering.find { |handler, _index| [RESCUE, ENSURE].include?(handler['type']) }
        first ? [route(first, 'RAISE', 'first runtime catch handler receives pending raise')] :
          [{'family' => 'RAISE', 'action' => 'escape', 'certainty' => 'proven',
            'reason' => 'no catch handler covers this instruction'}]
      when 'NORMAL'
        []
      when 'METHOD_RETURN', 'BREAK_TO', 'RETURN_TO', 'JUMP_TO'
        ensure_route = covering.find do |h, _i|
          h['type'] == ENSURE && !(family == 'JUMP_TO' && target.is_a?(Integer) &&
            target >= h['begin'] && target < h['end'])
        end
        ensure_route ? [route(ensure_route, family, 'pending outcome resumes after cleanup')] : []
      else
        # Unknown control kinds may be exceptions or other abrupt outcomes.
        # Preserve every compatible edge and an explicit escape alternative.
        candidates = covering.select { |h, _i| [RESCUE, ENSURE].include?(h['type']) }
        candidates.map { |pair| route(pair, 'UNKNOWN', 'outcome applicability is unknown') } +
          [{'family' => 'UNKNOWN', 'action' => 'escape', 'certainty' => 'possible',
            'reason' => 'outcome may leave this IREP without a matching catch'}]
      end
    end

    private

    def valid_handler?(handler, instructions, ilen)
      return false unless handler.is_a?(Hash) && [RESCUE, ENSURE].include?(handler['type']) &&
        %w[begin end target].all? { |field| handler[field].is_a?(Integer) }
      pcs = instructions.filter_map { |ins| ins['pc'] if ins.is_a?(Hash) && ins['pc'].is_a?(Integer) }
      handler['begin'] <= handler['end'] && pcs.include?(handler['begin']) &&
        (pcs.include?(handler['end']) || handler['end'] == ilen) && pcs.include?(handler['target'])
    end

    def next_instruction_pc(instructions, pc, ilen)
      index = instructions.index { |ins| ins.is_a?(Hash) && ins['pc'] == pc }
      following = index && instructions[index + 1]
      following ? following['pc'] : (ilen if index && ilen.is_a?(Integer))
    end

    def route(pair, family, reason, certainty: 'proven')
      handler, index = pair
      {'family' => family, 'action' => handler['type'] == ENSURE ? 'ensure' : 'rescue',
        'handler_index' => index, 'handler' => handler.dup, 'certainty' => certainty,
        'reason' => reason, 'pending_outcome' => family}
    end

    def unknown_route(reason)
      [{'family' => 'UNKNOWN', 'action' => 'unresolved', 'certainty' => 'possible', 'reason' => reason}]
    end

    def no_handler_routes(family)
      case family
      when 'RAISE'
        [{'family' => 'RAISE', 'action' => 'escape', 'certainty' => 'proven',
          'reason' => 'no catch handler covers this instruction'}]
      when 'UNKNOWN'
        [{'family' => 'UNKNOWN', 'action' => 'escape', 'certainty' => 'possible',
          'reason' => 'outcome may leave this IREP without a matching catch'}]
      else
        []
      end
    end
  end
end
