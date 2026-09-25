# frozen_string_literal: true
require 'set'
require_relative '../rite'

module Chiburu
  module FocusTypeDCE
    MUTATION_OPCODES = Set.new(%w[DEF TDEF SDEF ALIAS UNDEF SETCONST SETMCNST CLASS MODULE SCLASS]).freeze
    MUTATION_METHODS = Set.new(%w[
      define_method define_singleton_method alias_method remove_method undef_method
      const_set remove_const include prepend extend module_function
    ]).freeze
    PURE_SENDS = Set.new(%w[is_a? kind_of? instance_of? respond_to? size length]).freeze
    SEND_OPS = Chiburu::TypeVM::SEND_OPS

    module_function

    def run(bytes:, projection:, type_context:, rbs: nil)
      rite = Rite.new(projection, type_context: type_context, rbs: rbs)
      return unchanged(bytes, projection, 'not closed world') unless type_context[:closed_world]
      return unchanged(bytes, projection, 'captured builtin method table is mutable') unless type_context[:builtin_method_table_stable] || type_context[:builtin_lookup_stable]
      return unchanged(bytes, projection, 'runtime mutation present') unless safe_closed_world?(rite)

      outcomes = rite.branch_outcomes
      return unchanged(bytes, projection, 'no definite branches') if outcomes.empty?

      edits = []
      rite.records.each_with_index do |record, record_index|
        instructions = rite.send(:instructions_for, record)
        by_pc = instructions.to_h { |ins| [ins[:pc], ins] }
        send_calls = send_calls_by_pc(rite, record)
        typed_calls = rite.typed_calls_for(record).to_h { |call| [call[:pc], call] }
        send_calls = send_calls.transform_values do |call|
          call.merge(dce_context: type_context)
        end
        send_calls.each { |pc, call| call[:dce_receiver] = typed_calls.dig(pc, :receiver) }
        outcomes.each do |(position, branch_pc), outcome|
          next unless position == record[:position]
          producer_pc = producer_pc_from(outcome[:condition_origin])
          next unless producer_pc && by_pc[producer_pc]
          slice = removable_slice(rite, record, instructions, send_calls, producer_pc, branch_pc)
          next if slice.empty?
          dead = dead_else_slice(rite, record, instructions, branch_pc, outcome)
          edits << {
            record: record_index,
            branch: branch_pc - record[:code],
            successor: outcome.fetch(:successor) - record[:code],
            target: outcome.fetch(:target) - record[:code],
            fallthrough: outcome.fetch(:fallthrough) - record[:code],
            dead: dead.map { |pc| pc - record[:code] }.sort,
            remove: (slice + dead).uniq.map { |pc| pc - record[:code] }.sort
          }
        end
      end
      return unchanged(bytes, projection, 'no erasable branch producers') if edits.empty?

      rewritten_bytes = rewrite(bytes, edits)
      rewritten_projection = rewrite(projection, edits)
      {
        bytes: rewritten_bytes,
        projection: rewritten_projection,
        applied: true,
        edits: edits,
        removed_instructions: edits.sum { |edit| edit[:remove].size },
        reason: 'applied'
      }
    end

    def unchanged(bytes, projection, reason)
      {bytes: bytes, projection: projection, applied: false, edits: [], removed_instructions: 0, reason: reason}
    end

    def safe_closed_world?(rite)
      return false if rite.names.any? { |name| MUTATION_OPCODES.include?(name) }
      return false if rite.calls.any? do |call|
        effective = call[:dynamic_name] || call[:method]
        MUTATION_METHODS.include?(effective.to_s) ||
          (Rite::NAMED_METHOD_LOOKUPS.include?(call[:method].to_s) && call[:dynamic_name].nil?)
      end
      true
    end

    def producer_pc_from(origin)
      origin[1] if origin.is_a?(Array) && origin[0] == :result && origin[1].is_a?(Integer)
    end

    def send_calls_by_pc(rite, record)
      sends = rite.send(:instructions_for, record).select { |ins| SEND_OPS.include?(ins[:name]) }
      calls = rite.send(:calls_for, record)
      sends.zip(calls).to_h { |ins, call| [ins[:pc], call] }
    end

    def removable_slice(rite, record, instructions, send_calls, producer_pc, branch_pc)
      by_pc = instructions.to_h { |ins| [ins[:pc], ins] }
      producer = by_pc[producer_pc]
      return [] unless producer && pure_instruction?(rite, producer, send_calls[producer_pc])

      removed = Set[producer_pc]
      queue = read_registers(rite, producer, send_calls[producer_pc]).map { |reg| [reg, producer_pc] }
      while (item = queue.shift)
        reg, before_pc = item
        writer = previous_writer(rite, instructions, before_pc, reg)
        next unless writer && pure_instruction?(rite, writer, send_calls[writer[:pc]])
        next unless register_uses_are_internal?(rite, instructions, writer, reg, removed, branch_pc)
        next if removed.include?(writer[:pc])
        removed << writer[:pc]
        queue.concat(read_registers(rite, writer, send_calls[writer[:pc]]).map { |source| [source, writer[:pc]] })
      end
      removed.to_a
    end

    # mrbc emits an if/else as:
    #   JMPNOT condition, else
    #   <then>
    #   JMP join
    # else:
    #   <else>
    # join:
    # When the condition is definitely true, the else interval has no live
    # predecessor. NOP it in place so symbol/opcode feature selection does not
    # retain the unreachable implementation. Keep byte offsets unchanged.
    def dead_else_slice(rite, record, instructions, branch_pc, outcome)
      return [] unless outcome[:successor] == outcome[:fallthrough]
      fallthrough = outcome[:fallthrough]
      target = outcome[:target]
      return [] unless fallthrough < target

      live_then = instructions.select { |ins| ins[:pc] >= fallthrough && ins[:pc] < target }
      join_jump = live_then.reverse.find do |ins|
        ins[:name] == 'JMP' && jump_target(rite, record, ins) > target
      end
      return [] unless join_jump
      join = jump_target(rite, record, join_jump)
      return [] unless target < join && join <= record[:code] + record[:ilen]

      dead = instructions.select { |ins| ins[:pc] >= target && ins[:pc] < join }
      return [] if dead.empty?

      # Do not erase a region that another control-flow edge or catch table can
      # enter. The proving branch itself is the one allowed edge to `target`.
      dead_range = target...join
      external_edge = instructions.any? do |ins|
        next false if ins[:pc] == branch_pc || dead_range.cover?(ins[:pc])
        next false unless ins[:name].start_with?('JMP')
        dead_range.cover?(jump_target(rite, record, ins))
      end
      return [] if external_edge

      catch_boundary = record[:clen].times.any? do |index|
        row = rite.slice(record[:code] + record[:ilen] + index * 13, 13).unpack('CNNN')
        row.drop(1).map { |pc| record[:code] + pc }.any? { |pc| dead_range.cover?(pc) }
      end
      return [] if catch_boundary

      dead.map { |ins| ins[:pc] }
    end

    def jump_target(rite, record, ins)
      width = instruction_width(rite, record, ins[:pc])
      offset = rite.slice(ins[:pc] + width - 2, 2).unpack1('s>')
      ins[:pc] + width + offset
    end

    def previous_writer(rite, instructions, before_pc, reg)
      instructions.take_while { |ins| ins[:pc] < before_pc }.reverse.find do |ins|
        write_register(rite, ins) == reg
      end
    end

    def register_uses_are_internal?(rite, instructions, writer, reg, removed, branch_pc)
      started = false
      instructions.each do |ins|
        next if ins[:pc] <= writer[:pc]
        started = true
        break if write_register(rite, ins) == reg
        next unless read_registers(rite, ins, nil).include?(reg)
        next if removed.include?(ins[:pc]) || ins[:pc] == branch_pc
        return false
      end
      started
    end

    def pure_instruction?(rite, ins, call)
      case ins[:name]
      when 'MOVE', 'GETCONST', 'LOADI__1', 'LOADI_0', 'LOADI_1', 'LOADI_2', 'LOADI_3', 'LOADI_4', 'LOADI_5', 'LOADI_6', 'LOADI_7',
           'LOADI8', 'LOADINEG', 'LOADI16', 'LOADI32', 'LOADSYM', 'STRING', 'EQ'
        true
      when *SEND_OPS
        method = call&.fetch(:method, nil).to_s
        receivers = Array(call&.fetch(:dce_receiver, nil))
        PURE_SENDS.include?(method) && !receivers.empty? &&
          receivers.all? { |type| TypeVM::BUILTIN_VALUE_TYPES.include?(type.to_sym) } &&
          TypeVM.builtin_method_stable?(call.fetch(:dce_context, {}), method)
      else
        false
      end
    end

    def write_register(rite, ins)
      return nil if %w[JMP JMPIF JMPNOT JMPNIL JMPUW RETURN RETURN_BLK RETSELF RETNIL RETTRUE RETFALSE BREAK STOP].include?(ins[:name])
      case ins[:name]
      when 'MOVE', 'GETCONST', 'LOADI__1', 'LOADI_0', 'LOADI_1', 'LOADI_2', 'LOADI_3', 'LOADI_4', 'LOADI_5', 'LOADI_6', 'LOADI_7',
           'LOADI8', 'LOADINEG', 'LOADI16', 'LOADI32', 'LOADSYM', 'STRING', 'EQ', *SEND_OPS
        rite.bytes.getbyte(ins[:pc] + 1)
      end
    end

    def read_registers(rite, ins, call)
      pc = ins[:pc]
      a = rite.bytes.getbyte(pc + 1)
      case ins[:name]
      when 'MOVE'
        [rite.bytes.getbyte(pc + 2)]
      when 'EQ'
        [a, a + 1]
      when *SEND_OPS
        method_call_reads(rite, ins, call)
      when 'JMPIF', 'JMPNOT', 'JMPNIL'
        [a]
      else
        []
      end
    end

    def method_call_reads(rite, ins, call)
      pc = ins[:pc]
      a = rite.bytes.getbyte(pc + 1)
      opcode = ins[:name]
      argc = if opcode.end_with?('0')
        0
      else
        raw = rite.bytes.getbyte(pc + 3)
        raw && (raw & 15)
      end
      return [a] unless argc && argc < 15
      reads = []
      reads << a unless opcode.start_with?('SSEND')
      argc.times { |index| reads << a + 1 + index }
      reads
    end

    def rewrite(input, edits)
      bytes = input.dup
      rite = Rite.new(bytes)
      nop = opcode('NOP')
      jmp = opcode('JMP')
      edits.group_by { |edit| edit[:record] }.each do |record_index, record_edits|
        record = rite.records.fetch(record_index)
        record_edits.each do |edit|
          edit[:remove].each do |relative_pc|
            pc = record[:code] + relative_pc
            width = instruction_width(rite, record, pc)
            width.times { |offset| bytes.setbyte(pc + offset, nop) }
          end
          pc = record[:code] + edit[:branch]
          width = instruction_width(rite, record, pc)
          if edit[:successor] == edit[:fallthrough]
            width.times { |offset| bytes.setbyte(pc + offset, nop) }
          else
            target = record[:code] + edit[:target]
            offset = target - (pc + 3)
            raise ArgumentError, 'DCE jump offset overflow' unless (-32_768..32_767).cover?(offset)
            bytes.setbyte(pc, jmp)
            bytes[pc + 1, 2] = [offset].pack('s>')
            (3...width).each { |extra| bytes.setbyte(pc + extra, nop) }
          end
        end
      end
      bytes
    end

    def instruction_width(rite, record, pc)
      instructions = rite.send(:instructions_for, record)
      index = instructions.index { |ins| ins[:pc] == pc }
      raise ArgumentError, 'DCE instruction boundary changed' unless index
      following = instructions[index + 1]
      following ? following[:pc] - pc : record[:code] + record[:ilen] - pc
    end

    def opcode(name)
      @opcodes ||= Chiburu::OPCODES.each_with_index.to_h { |entry, index| [entry[0], index] }
      @opcodes.fetch(name)
    end
  end
end
