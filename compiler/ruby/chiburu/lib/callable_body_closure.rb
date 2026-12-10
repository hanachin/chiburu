# frozen_string_literal: true

require 'set'
require_relative 'opcodes'
require_relative 'closure_values'

module ChiburuPrototype
  # Intraprocedural reachability for callable-body producers. This is a
  # diagnostic candidate analysis only; it never authorizes selection or
  # deletion. Any uncertainty expands to every instruction and child in the
  # record, so callers can safely use it to avoid following only proven-dead
  # child producers.
  class CallableBodyClosure
    VERSION = 'callable-body-closure-v138'
    BRANCHES = %w[JMP JMPIF JMPNOT JMPNIL JMPUW].freeze
    TERMINATORS = %w[RETURN RETSELF RETNIL RETTRUE RETFALSE RETURN_BLK BREAK].freeze
    CHILD_OPERANDS = {
      'BLOCK' => 1, 'LAMBDA' => 1, 'METHOD' => 1, 'EXEC' => 1,
      'TDEF' => 2, 'SDEF' => 2
    }.freeze
    PRODUCER_KINDS = {
      'BLOCK' => 'closure_creation',
      'LAMBDA' => 'closure_creation',
      'METHOD' => 'method_value_body',
      'EXEC' => 'immediate_body_execution',
      'TDEF' => 'method_definition',
      'SDEF' => 'singleton_method_definition'
    }.freeze
    EXTRA_OPCODES = %w[CORECALL CORESELF FIXEDCALL FIXEDSELF FIXEDCALLB FIXEDSELFB].freeze
    KNOWN_OPCODES = (Chiburu::OPCODES.map(&:first) + EXTRA_OPCODES).uniq.freeze
    SEND_OPCODES = %w[SEND SEND0 SENDB SSEND SSEND0 SSENDB].freeze

    Result = Struct.new(:irep_id, :reachable_indices, :child_edges, :complete,
      :fallback_reason, :instruction_count, keyword_init: true) do
      def complete? = complete == true
      def full_record? = !complete?

      def to_h
        {
          'irep_id' => irep_id,
          'complete' => complete?,
          'fallback_reason' => fallback_reason,
          'instruction_count' => instruction_count,
          'reachable_instruction_count' => reachable_indices.length,
          'reachable_instruction_indices' => reachable_indices,
          'child_edges' => child_edges
        }
      end
    end

    def initialize(snapshot)
      @records = snapshot.fetch('ireps').to_h { |record| [record.fetch('id'), record] }
    end

    # Additional entry indices must be compiler-proved continuation resumes.
    # The selector currently uses this only under its source-bound host JSON
    # profile; ordinary/raw entry contracts continue to scan the full record.
    def analyze_record(record_or_id, additional_entry_indices: [])
      record = record_or_id.is_a?(Integer) ? @records[record_or_id] : record_or_id
      return fallback(record, 'record is missing') unless record.is_a?(Hash)

      instructions = record['instructions']
      children = record['children']
      return fallback(record, 'instruction or child table is malformed') unless
        instructions.is_a?(Array) && children.is_a?(Array)
      return fallback(record, 'record identity is malformed') unless
        record['id'].is_a?(Integer) && @records[record['id']].equal?(record)
      return fallback(record, 'additional entry indices are malformed') unless
        additional_entry_indices.is_a?(Array) && additional_entry_indices.all? do |index|
          index.is_a?(Integer) && index >= 0 && index < instructions.length
        end

      catalog = validate_record(record)
      return fallback(record, catalog) if catalog

      if record.fetch('catch_handlers', []).any?
        return fallback(record, 'handler-bearing record kept whole: exception, ensure, and nonlocal unwind resume targets are not locally closed')
      end

      cfg = reachable_indices(record, additional_entry_indices)
      return fallback(record, cfg[:error]) if cfg[:error]

      edges = []
      cfg[:indices].each do |index|
        instruction = instructions.fetch(index)
        opcode = instruction.fetch('op')
        child_operand = CHILD_OPERANDS[opcode]
        next unless child_operand

        args = instruction.fetch('args')
        child_index = args.fetch(child_operand)
        child_id = children[child_index]
        return fallback(record, "malformed #{opcode} child reference at pc #{instruction['pc']}") unless
          child_index.is_a?(Integer) && child_index >= 0 && child_index < children.length &&
            child_id.is_a?(Integer) && @records.key?(child_id)

        edges << {
          'irep_id' => record['id'],
          'pc' => instruction['pc'],
          'op' => opcode.dup.freeze,
          'child_index' => child_index,
          'target_irep' => child_id,
          'producer_kind' => PRODUCER_KINDS.fetch(opcode)
        }
      end

      Result.new(irep_id: record['id'], reachable_indices: cfg[:indices].freeze,
        child_edges: edges.map(&:freeze).freeze, complete: true, fallback_reason: nil,
        instruction_count: instructions.length).freeze
    rescue KeyError, TypeError, ArgumentError, IndexError => error
      fallback(record, "record analysis failed closed: #{error.class}")
    end

    def full_record(record_or_id, reason: 'caller lacks a source-bound entry-scope contract')
      record = record_or_id.is_a?(Integer) ? @records[record_or_id] : record_or_id
      fallback(record, reason)
    end

    private

    def validate_record(record)
      instructions = record['instructions']
      children = record['children']
      id = record['id']
      return 'record ID is outside the catalog' unless @records.key?(id)
      return 'invalid or missing IREP byte length' unless record['ilen'].is_a?(Integer) && record['ilen'] >= 0
      return 'empty instruction table has children' if instructions.empty? && !children.empty?

      pcs = []
      instructions.each do |instruction|
        return 'malformed instruction row' unless instruction.is_a?(Hash) &&
          instruction['pc'].is_a?(Integer) && instruction['op'].is_a?(String) &&
          instruction['args'].is_a?(Array) && instruction['args'].all? { |arg| arg.is_a?(Integer) }
        fixed_marker = !!instruction['core_fixed']
        operation_marker = !!instruction['core_operation']
        return 'instruction has conflicting core call markers' if fixed_marker && operation_marker
        if fixed_marker || operation_marker
          return 'core call marker appears on an unsupported opcode' unless SEND_OPCODES.include?(instruction['op'])
        end
        return "unknown opcode #{instruction['op']}" unless KNOWN_OPCODES.include?(instruction['op'])
        pcs << instruction['pc']
      end
      return 'instruction PCs are duplicated or unordered' unless pcs == pcs.uniq.sort
      return 'instruction PCs do not begin at zero' unless instructions.empty? || pcs.first.zero?
      return 'instruction PC is outside IREP byte length' if pcs.any? { |pc| pc.negative? || pc >= record['ilen'] }

      if instructions.any? && record['catch_handlers'].nil?
        return 'catch-handler table is malformed'
      end
      handlers = record.fetch('catch_handlers', [])
      return 'catch-handler table is malformed' unless handlers.is_a?(Array)
      pc_set = pcs.to_set
      handlers.each do |handler|
        return 'catch-handler row is malformed' unless handler.is_a?(Hash) &&
          [handler['begin'], handler['end'], handler['target']].all? { |pc| pc.is_a?(Integer) } &&
          [0, 1].include?(handler['type'])
        return 'catch-handler PC boundary is malformed' unless
          pc_set.include?(handler['begin']) &&
          (pc_set.include?(handler['end']) || handler['end'] == record['ilen']) &&
          pc_set.include?(handler['target']) && handler['begin'] < handler['end']
      end

      children.each do |child_id|
        return 'child table contains an invalid IREP ID' unless child_id.is_a?(Integer) && @records.key?(child_id)
      end

      instructions.each_with_index do |instruction, index|
        opcode = instruction['op']
        args = instruction['args']
        if BRANCHES.include?(opcode)
          offset_index = %w[JMP JMPUW].include?(opcode) ? 0 : 1
          return "#{opcode} has a malformed offset" unless args.length > offset_index && args[offset_index].between?(-32_768, 65_535)
          target = branch_target_pc(record, index, args[offset_index])
          return "#{opcode} target is not an instruction boundary" unless target == record['ilen'] || pc_set.include?(target)
        end
        next unless opcode == 'ENTER'

        return 'ENTER has a malformed argument specification' unless args.length == 1 && args[0].between?(0, 0x00ff_ffff)
        optional = ClosureValues::PositionalEntry.decode(args[0]).fetch(:optional)
        next if optional.zero?
        return 'ENTER optional jump table is incomplete' if index + optional + 1 >= instructions.length
        table = instructions[(index + 1)..(index + optional + 1)]
        return 'ENTER optional jump table is not a sequence of unconditional JMP instructions' unless
          table.length == optional + 1 && table.all? { |row| row['op'] == 'JMP' }
      end

      # Every child slot must have a recognized static reference somewhere in
      # the record. If a transformed/generated child is attached by an
      # unmodeled mechanism, the whole child list remains live.
      all_referenced = instructions.each_with_object(Set.new) do |instruction, indexes|
        operand = CHILD_OPERANDS[instruction['op']]
        next unless operand
        args = instruction['args']
        child_index = args[operand]
        return 'child opcode operand is malformed' unless child_index.is_a?(Integer) && child_index >= 0 && child_index < children.length
        indexes << child_index
      end
      return 'one or more child slots lack a recognized producer/consumer opcode' unless all_referenced.length == children.length
      nil
    rescue KeyError, TypeError, ArgumentError, IndexError
      'record structural validation failed'
    end

    def reachable_indices(record, additional_entry_indices)
      instructions = record.fetch('instructions')
      return {indices: []} if instructions.empty?

      by_pc = instructions.each_with_index.to_h { |instruction, index| [instruction.fetch('pc'), index] }
      by_pc[record.fetch('ilen')] = instructions.length
      entries = [0, *additional_entry_indices].uniq
      return {error: 'entry index is outside instruction table'} unless entries.all? { |index| index < instructions.length }
      states = Set.new(entries)
      queue = entries.dup

      until queue.empty?
        index = queue.shift
        next if index >= instructions.length
        instruction = instructions.fetch(index)
        opcode = instruction.fetch('op')
        args = instruction.fetch('args')
        destinations = successors(record, index, by_pc)
        return {error: destinations[:error]} if destinations[:error]

        destinations[:indices].each do |destination|
          next if destination >= instructions.length || states.include?(destination)
          states << destination
          queue << destination
        end
      end

      {indices: states.to_a.sort}
    rescue KeyError, TypeError, ArgumentError, IndexError
      {error: 'control-flow worklist failed closed'}
    end

    def successors(record, index, by_pc)
      instructions = record.fetch('instructions')
      instruction = instructions.fetch(index)
      opcode = instruction.fetch('op')
      args = instruction.fetch('args')
      fallthrough = index + 1 < instructions.length ? [index + 1] : []

      if opcode == 'ENTER'
        optional = ClosureValues::PositionalEntry.decode(args.fetch(0)).fetch(:optional)
        return {indices: fallthrough} if optional.zero?
        # vm_enter's optional count selects one of the opt+1 validated JMP
        # stubs emitted immediately after ENTER.
        return {indices: (1..(optional + 1)).map { |count| index + count }}
      end

      return {indices: []} if TERMINATORS.include?(opcode)
      return {indices: fallthrough} unless BRANCHES.include?(opcode)

      offset_index = %w[JMP JMPUW].include?(opcode) ? 0 : 1
      target_pc = branch_target_pc(record, index, args.fetch(offset_index))
      target_index = by_pc[target_pc]
      return {error: "#{opcode} target is outside validated PC map"} unless target_index
      target = target_index < instructions.length ? [target_index] : []
      return {indices: target} if %w[JMP JMPUW].include?(opcode)

      {indices: (target + fallthrough).uniq}
    end

    def branch_target_pc(record, index, raw_offset)
      instructions = record.fetch('instructions')
      next_pc = instructions[index + 1]&.fetch('pc') || record.fetch('ilen')
      displacement = raw_offset >= 32_768 ? raw_offset - 65_536 : raw_offset
      next_pc + displacement
    end

    def fallback(record, reason)
      record = {} unless record.is_a?(Hash)
      instructions = record['instructions'].is_a?(Array) ? record['instructions'] : []
      children = record['children'].is_a?(Array) ? record['children'] : []
      edges = children.each_with_index.map do |child_id, child_index|
        {'irep_id'=>record['id'].is_a?(Integer) ? record['id'] : nil,
          'pc'=>nil,'op'=>'<fallback>','child_index'=>child_index,
          'target_irep'=>child_id.is_a?(Integer) ? child_id : nil,
          'producer_kind'=>'conservative_all_child_fallback'}.freeze
      end
      Result.new(irep_id: record['id'].is_a?(Integer) ? record['id'] : nil,
        reachable_indices: (0...instructions.length).to_a.freeze,
        child_edges: edges.freeze, complete: false, fallback_reason: reason.to_s.dup.freeze,
        instruction_count: instructions.length).freeze
    end
  end
end
