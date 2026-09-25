# frozen_string_literal: true
require "set"

module Chiburu
  # Abstractly executes RITE instructions with types instead of values.
  #
  # The output is a side table keyed by IREP/PC. It deliberately does not
  # rewrite RITE bytes: feature selection can consume the inferred receiver
  # owners while unsupported instructions fall back to the older conservative
  # scan.
  class TypeVM
    UNKNOWN = Object.new.freeze
    NO_LITERAL = Object.new.freeze
    EMPTY_ELEMENT = Object.new.freeze

    Value = Struct.new(:types, :literal, :origin, :elements, :element, :predicate, keyword_init: true) do
      def unknown? = types.equal?(UNKNOWN)
    end

    BOOL_METHODS = %w[
      nil? empty? key? has_key? include? member? frozen? exclude_end?
      block_given? is_a? kind_of? instance_of? respond_to? equal? eql?
      start_with? end_with? ascii_only? valid_encoding? zero? even? odd?
      finite? infinite? nan? positive? negative?
    ].freeze
    INTEGER_METHODS = %w[size length bytesize count hash object_id ord].freeze
    STRING_METHODS = %w[to_s inspect name].freeze
    SYMBOL_METHODS = %w[to_sym intern].freeze
    ARRAY_METHODS = %w[to_a keys values].freeze
    HASH_METHODS = %w[to_h to_hash].freeze
    RECEIVER_METHODS = %w[dup clone itself tap].freeze

    SEND_OPS = %w[SEND SEND0 SENDB SSEND SSEND0 SSENDB].freeze
    TERMINALS = %w[RETURN RETURN_BLK RETSELF RETNIL RETTRUE RETFALSE BREAK STOP].freeze
    CONDITIONAL_JUMPS = %w[JMPIF JMPNOT JMPNIL].freeze

    attr_reader :annotations, :branch_outcomes

    # A change to an unrelated method does not invalidate this builtin call.
    # Ambiguous lookup topology and missing snapshot facts remain conservative.
    def self.builtin_method_stable?(context, name)
      return true if context[:builtin_method_table_stable] && !context.key?(:changed_method_hashes)
      return false unless context[:builtin_lookup_stable] && context.key?(:changed_method_hashes)
      hash = name.to_s.bytes.reduce(2166136261) { |h, byte| ((h ^ byte) * 16777619) & 0xffffffff }
      !context[:changed_method_hashes].include?(hash)
    end

    def builtin_method_stable?(name)
      self.class.builtin_method_stable?(@context, name)
    end

    def initialize(rite, context: nil, rbs: nil)
      @rite = rite
      @rbs = rbs
      @context = context || {}
      @resolve_self = @context.fetch(:resolve_self, false)
      @entry_types = normalize_entry_types(@context.fetch(:entry_types, {}))
      @constant_types = @context.fetch(:constant_types, {})
      @scoped_constant_types = @context.fetch(:scoped_constant_types, {})
      @record_scopes = @context.fetch(:record_scopes, {})
      @scope_parents = @context.fetch(:scope_parents, {})
      @class_instances = @context.fetch(:class_instances, {})
      @call_targets = @context.fetch(:call_targets, {})
      @closed_world = @context.fetch(:closed_world, false)
      @target_methods = build_target_methods
      @track_upvars = @context.fetch(:track_upvars, true)
      @record_index_by_position = @rite.records.each_index.to_h { |index| [@rite.records[index][:position], index] }
      @children, @parents = build_irep_tree
      @upvar_reads = build_upvar_reads
      @upvar_types = {}
      @analysis = {}
      @annotations = {}
      @branch_outcomes = {}
      @return_values = {}
      @finalized = false
    end

    def receiver_method_usage
      finalize_analysis
      @merged_usage
    end

    def receiver_method_usage_for(record)
      finalize_analysis
      @analysis.fetch(record[:position]).fetch(:usage)
    end

    # Built-in value kinds proven to occur in the analyzed RITE. This is used
    # only with a focus closed-world context; unknown values are not silently
    # narrowed during ordinary builds.
    def observed_types
      finalize_analysis
      result = Set.new
      @annotations.each_value do |pcs|
        pcs.each_value do |row|
          row.fetch(:registers, {}).each_value { |types| result.merge(types) }
          result.merge(Array(row[:receiver]))
          Array(row[:arguments]).each { |types| result.merge(Array(types)) }
        end
      end
      @return_values.each_value do |value|
        result.merge(value.types) unless value.nil? || value.unknown?
      end
      result.delete(:unknown)
      result.freeze
    end

    # Types that can become keys of Ruby Hash values after the specialization
    # boundary. :unknown deliberately disables key-type specialization.
    def hash_key_types
      finalize_analysis
      merge_hash_key_annotations(@annotations.values).freeze
    end

    def hash_key_types_for(record)
      finalize_analysis
      merge_hash_key_annotations([@annotations.fetch(record[:position], {})]).freeze
    end

    private

    def merge_hash_key_annotations(annotation_sets)
      annotation_sets.each_with_object(Set.new) do |pcs, result|
        pcs.each_value { |row| result.merge(Array(row[:hash_keys])) }
      end
    end

    def finalize_analysis
      return if @finalized
      loop do
        @analysis = {}
        @annotations = {}
        @branch_outcomes = {}
        @propagated_entry_types = {}
        @propagated_upvar_types = {}
        @next_return_values = {}
        merged = Hash.new { |h, key| h[key] = Set.new }
        @rite.records.each do |record|
          analyze(record).fetch(:usage).each { |owner, names| merged[owner].merge(names) }
        end
        return_changed = !return_values_equal?(@return_values, @next_return_values)
        @return_values = @next_return_values
        entry_changed = merge_propagated_entry_types
        upvar_changed = merge_propagated_upvar_types
        changed = entry_changed || upvar_changed || return_changed
        unless changed
          @merged_usage = merged
          @finalized = true
          break
        end
      end
    end


    def build_target_methods
      @call_targets.each_with_object(Hash.new { |hash, key| hash[key] = [] }) do |((owner, method), index), result|
        record = @rite.records[index]
        result[record[:position]] << [owner, method] if record
      end
    end

    def build_irep_tree
      children = Hash.new { |h, key| h[key] = [] }
      parents = {}
      walk = nil
      walk = lambda do |index|
        following = index + 1
        @rite.records.fetch(index)[:rlen].times do
          child = following
          children[index] << child
          parents[child] = index
          following = walk.call(child)
        end
        following
      end
      index = 0
      index = walk.call(index) while index < @rite.records.size
      [children, parents]
    end

    def build_upvar_reads
      @rite.records.to_h do |record|
        reads = @rite.send(:instructions_for, record).filter_map do |ins|
          next unless ins[:name] == "GETUPVAR"
          [byte(ins[:pc] + 3), byte(ins[:pc] + 2)]
        end.uniq
        [record[:position], reads]
      end
    end

    def merge_propagated_upvar_types
      changed = false
      @propagated_upvar_types.each do |position, captures|
        current = (@upvar_types[position] ||= {})
        captures.each do |key, value|
          next if value.nil? || value.unknown?
          merged = current.key?(key) ? merge_values(current[key], value) : copy(value)
          next if current.key?(key) && value_equal?(current[key], merged)
          current[key] = merged
          changed = true
        end
      end
      changed
    end

    def propagate_block_capture(record, ins, regs, pc_annotations)
      return unless @track_upvars
      parent_index = @record_index_by_position[record[:position]]
      return unless parent_index
      ordinal = byte(ins[:pc] + 2)
      child_index = @children.fetch(parent_index, [])[ordinal]
      return unless child_index
      child = @rite.records.fetch(child_index)
      captures = (@propagated_upvar_types[child[:position]] ||= {})

      @upvar_reads.fetch(child[:position], []).each do |level, slot|
        value = if level.zero?
          regs[slot]
        else
          @upvar_types.dig(record[:position], [level - 1, slot])
        end
        merge_capture_value(captures, [level, slot], value)
      end

      known_slots = captures.filter_map do |(level, slot), value|
        next if value.nil? || value.unknown?
        [level, slot, value.types.to_a.sort]
      end
      pc_annotations[ins[:pc]][:block_capture_assumption] = {
        child_record: child_index, captured_slots: known_slots,
        capture_time_type: true, mutation_ignored: true
      }
    end

    def merge_capture_value(captures, key, value)
      return if value.nil? || value.unknown?
      if captures.key?(key)
        captures[key] = merge_values(captures[key], value)
      else
        captures[key] = copy(value)
      end
    end

    def normalize_entry_types(raw)
      raw.to_h do |record_index, registers|
        record = @rite.records.fetch(Integer(record_index))
        values = registers.to_h do |register, types|
          [Integer(register), Array(types).map(&:to_sym)]
        end
        [record[:position], values]
      end
    end

    def merge_propagated_entry_types
      changed = false
      @propagated_entry_types.each do |position, registers|
        current = (@entry_types[position] ||= {})
        registers.each do |register, value|
          next if value.unknown?
          incoming = value.types.to_a
          before = Array(current[register]).map(&:to_sym)
          after = (before | incoming).sort
          next if before.sort == after
          current[register] = after
          changed = true
        end
      end
      changed
    end

    def analyze(record)
      @analysis[record[:position]] ||= begin
        instructions = @rite.send(:instructions_for, record)
        if instructions.any? { |ins| ins[:name].start_with?("EXT") }
          {usage: @rite.legacy_receiver_method_usage_for(record), annotations: {}}
        else
          execute(record, instructions)
        end
      end
    end

    def execute(record, instructions)
      usage = Hash.new { |h, key| h[key] = Set.new }
      return {usage: usage, annotations: {}} if instructions.empty?

      by_pc = instructions.to_h { |ins| [ins[:pc], ins] }
      next_pc = {}
      instructions.each_with_index do |ins, index|
        next_pc[ins[:pc]] = instructions[index + 1]&.fetch(:pc, nil)
      end
      send_instructions = instructions.select { |ins| SEND_OPS.include?(ins[:name]) }
      send_calls = send_instructions.zip(@rite.send(:calls_for, record)).to_h { |ins, call| [ins[:pc], call] }

      initial = Array.new(record[:nregs]) { unknown }
      @entry_types.fetch(record[:position], {}).each do |register, types|
        next unless register < initial.length
        initial[register] = known(*types, origin: [:entry, record[:position], register])
      end
      in_states = {instructions.first[:pc] => initial}
      work = [instructions.first[:pc]]
      pc_annotations = {}

      until work.empty?
        pc = work.shift
        ins = by_pc.fetch(pc)
        input = in_states.fetch(pc)
        output = input.map { |value| copy(value) }
        pc_annotations[pc] ||= {registers: state_annotation(input)}
        transfer(record, ins, output, usage, send_calls[pc], pc_annotations)

        next_successors = successors(record, ins, next_pc[pc], send_calls[pc])
        if (outcome = definite_branch_outcome(record, ins, next_pc[pc], output))
          @branch_outcomes[[record[:position], pc]] = outcome
          next_successors = [outcome.fetch(:successor)]
        end
        next_successors.each do |successor|
          next unless by_pc.key?(successor)
          branch_output = output.map { |value| copy(value) }
          apply_branch_refinement(ins, successor, next_pc[pc], branch_output)
          merged = in_states.key?(successor) ? merge_states(in_states[successor], branch_output) : branch_output
          next if in_states.key?(successor) && state_equal?(merged, in_states[successor])
          in_states[successor] = merged
          work << successor unless work.include?(successor)
        end
      end

      @annotations[record[:position]] = pc_annotations
      {usage: usage, annotations: pc_annotations}
    end

    def transfer(record, ins, regs, usage, call, pc_annotations)
      op = ins[:name]
      pc = ins[:pc]
      a = byte(pc + 1)
      b = byte(pc + 2)

      case op
      when "MOVE"
        regs[a] = copy(regs[b])
      when "LOADL"
        regs[a] = known(:float)
      when "LOADI__1", "LOADI_0", "LOADI_1", "LOADI_2", "LOADI_3", "LOADI_4", "LOADI_5", "LOADI_6", "LOADI_7"
        regs[a] = known_with_literal(:integer, op == "LOADI__1" ? -1 : op.delete_prefix("LOADI_").to_i)
      when "LOADI8", "LOADINEG", "LOADI16", "LOADI32"
        regs[a] = known(:integer)
      when "LOADSYM", "SYMBOL"
        literal = symbol_literal(record, pc, op)
        regs[a] = literal ? known_with_literal(:symbol, literal) : known(:symbol)
      when "INTERN"
        regs[a] = known(:symbol)
      when "LOADSELF"
        regs[a] = self_value(record)
      when "LOADNIL"
        regs[a] = known_with_literal(:nil, nil)
      when "LOADTRUE"
        regs[a] = known_with_literal(:bool, true)
      when "LOADFALSE"
        regs[a] = known_with_literal(:bool, false)
      when "STRING"
        literal = pool_literal(record, pc)
        regs[a] = literal ? known_with_literal(:string, literal) : known(:string)
      when "STRCAT"
        pc_annotations[pc][:strcat_operand] = type_annotation(regs[a + 1])
        regs[a] = known(:string) if includes_only?(regs[a], :string)
      when "ARRAY"
        count = b
        elements = (0...count).to_h { |index| [index, copy(regs[a + index])] }
        regs[a] = known(:array, origin: [:array, record[:position], pc], elements: elements,
                        element: summarize_element_values(elements.values))
      when "ARRAY2"
        count = byte(pc + 3)
        elements = (0...count).to_h { |index| [index, copy(regs[b + index])] }
        regs[a] = known(:array, origin: [:array, record[:position], pc], elements: elements,
                        element: summarize_element_values(elements.values))
      when "ARYPUSH"
        if includes_only?(regs[a], :array)
          receiver = regs[a]
          values = (1..b).map { |offset| regs[a + offset] }
          updated = append_array_values(receiver, values)
          replace_array_aliases!(regs, receiver, updated)
          regs[a] = updated
        end
      when "ARYCAT"
        receiver = regs[a]
        updated = concat_array_value(receiver, regs[a + 1])
        replace_array_aliases!(regs, receiver, updated)
        regs[a] = updated
      when "ARYSPLAT"
        regs[a] = splat_array_value(regs[a])
      when "HASH"
        keys = b.times.map { |index| regs[a + index * 2] }
        pc_annotations[pc][:hash_keys] = summarized_types(keys)
        regs[a] = known(:hash)
      when "HASHADD"
        # HASHADD is uncommon in application RITE and its register window is
        # not modeled yet. Keep key specialization conservative when present.
        pc_annotations[pc][:hash_keys] = [:unknown]
        regs[a] = known(:hash) if includes_only?(regs[a], :hash)
      when "HASHCAT"
        # HASHCAT copies keys from another Hash (for example `{**other}`).
        # Until Value carries per-Hash key parameters, keep the global key
        # family conservative rather than assuming the copied Hash shares
        # keys with literals already seen in this RITE.
        pc_annotations[pc][:hash_keys] = [:unknown]
        regs[a] = known(:hash) if includes_only?(regs[a], :hash)
      when "RANGE_INC", "RANGE_EXC"
        regs[a] = known(:range)
      when "LAMBDA", "BLOCK"
        propagate_block_capture(record, ins, regs, pc_annotations)
        child = block_child_index(record, ins)
        regs[a] = known(:proc, origin: child && [:block, child])
      when "METHOD"
        regs[a] = known(:proc)
      when "GETCONST"
        regs[a] = builtin_constant(record, b)
      when "GETUPVAR"
        unless @track_upvars
          regs[a] = unknown(origin: [:upvar, record[:position], byte(pc + 3), b])
          return
        end
        level = byte(pc + 3)
        slot = b
        captured = @upvar_types.dig(record[:position], [level, slot])
        if captured
          regs[a] = reorigin(captured, [:upvar, record[:position], level, slot])
          pc_annotations[pc][:upvar_assumption] = {
            level: level, slot: slot, receiver_types: captured.types.to_a.sort,
            capture_time_type: true, mutation_ignored: true
          }
        else
          regs[a] = unknown(origin: [:upvar, record[:position], level, slot])
        end
      when "SETUPVAR"
        pc_annotations[pc][:upvar_assumption] = {
          level: byte(pc + 3), slot: b, write_ignored: true, mutation_ignored: true
        }
      when "SDEF"
        pc_annotations[pc][:sdef_receiver] = type_annotation(regs[a])
        regs[a] = known(:symbol)
      when "GETIV"
        name = @rite.send(:tables, record)[:symbols][b]
        owners = @target_methods[record[:position]].map(&:first).uniq
        shape = @rbs&.instance_variable_shape(owners, name) if name && !owners.empty?
        regs[a] = shape ? rbs_shape_value(shape, origin: [:ivar, record[:position], name]) : unknown
      when "OCLASS"
        regs[a] = known(:object_class)
      when "GETMCNST"
        name = @rite.send(:tables, record)[:symbols][b]
        owners = known_receiver?(regs[a]) ? regs[a].types.map { |type| @context.fetch(:qualified_constant_types, {}).dig(type, name) } : []
        regs[a] = !owners.empty? && owners.none?(&:nil?) ? known(*owners) : unknown
      when "GETGV", "GETSV", "GETCV", "EXCEPT", "RESCUE", "MATCHERR", "CLASS", "MODULE", "EXEC", "SCLASS", "TCLASS", "BLKPUSH", "ARGARY", "KARG", "KEY_P"
        regs[a] = unknown if a
      when "ADD", "SUB", "MUL", "DIV", "EQ", "LT", "LE", "GT", "GE"
        method = {"ADD"=>"+", "SUB"=>"-", "MUL"=>"*", "DIV"=>"/", "EQ"=>"==", "LT"=>"<", "LE"=>"<=", "GT"=>">", "GE"=>">="}.fetch(op)
        add_usage(usage, regs[a], method)
        pc_annotations[pc].merge!(annotation(regs[a], method))
        regs[a] = if op == "EQ" && (literal = literal_integer_equality(regs[a], regs[a + 1])) != :unknown
          known_with_literal(:bool, literal, origin: [:result, pc])
        elsif %w[EQ LT LE GT GE].include?(op)
          known(:bool, origin: [:result, pc])
        else
          arithmetic_result(regs[a], op)
        end
      when "ADDI", "SUBI", "ADDILV", "SUBILV"
        plus = %w[ADDI ADDILV].include?(op)
        add_usage(usage, regs[a], plus ? "+" : "-")
        pc_annotations[pc].merge!(annotation(regs[a], plus ? "+" : "-"))
        regs[a] = arithmetic_result(regs[a], plus ? "ADD" : "SUB")
      when "GETIDX"
        add_usage(usage, regs[a], "[]")
        pc_annotations[pc].merge!(annotation(regs[a], "[]", [regs[a + 1]]))
        regs[a] = index_result(regs[a], integer_literal(regs[a + 1]))
      when "GETIDX0"
        receiver = regs[b]
        add_usage(usage, receiver, "[]")
        pc_annotations[pc].merge!(annotation(receiver, "[]", [known_with_literal(:integer, 0)]))
        regs[a] = index_result(receiver, 0)
      when "SETIDX"
        receiver = regs[a]
        add_usage(usage, receiver, "[]=")
        pc_annotations[pc].merge!(annotation(receiver, "[]=", [regs[a + 1], regs[a + 2]]))
        if receiver.nil? || receiver.unknown?
          pc_annotations[pc][:hash_keys] = [:unknown]
        elsif receiver.types.include?(:hash)
          pc_annotations[pc][:hash_keys] = summarized_types([regs[a + 1]])
        end
        widen_array_element_for_store!(regs, receiver, regs[a + 2])
        regs[a] = copy(regs[a + 2])
      when *SEND_OPS
        receiver = op.start_with?("SSEND") ? self_value(record) : regs[a]
        effective = effective_method(call)
        if effective
          add_usage(usage, receiver, effective)
          argc = positional_argc(ins)
          arguments = argc && argc.times.map { |index| regs[a + 1 + index] }
          pc_annotations[pc].merge!(annotation(receiver, effective, arguments))
          propagate_call(receiver, effective, regs, a, ins)
          propagate_literal_block(receiver, effective, regs, a, ins, call)
          updated_receiver = apply_array_send_effect(receiver, effective, regs, a, ins)
          replace_array_aliases!(regs, receiver, updated_receiver)
          receiver = updated_receiver
          hash_keys = hash_key_effect(receiver, effective, regs, a, ins)
          pc_annotations[pc][:hash_keys] = hash_keys if hash_keys
        end
        result = send_result(receiver, effective, regs, a, call, pc, ins)
        if (rbs_keys = rbs_hash_key_types(receiver, effective, regs, a, ins))
          pc_annotations[pc][:hash_keys] = merge_type_lists(pc_annotations[pc][:hash_keys], rbs_keys)
        end
        regs[a] = result
      when "ENTER"
        apply_enter(record, regs, pc)
      when "RETURN"
        update_return_value(record, regs[a])
      when "RETNIL"
        update_return_value(record, known(:nil))
      when "RETTRUE", "RETFALSE"
        update_return_value(record, known(:bool))
      when "RETSELF"
        update_return_value(record, regs[0])
      when "BLKCALL"
        # BLKCALL returns into register A. Other caller registers survive the
        # call, so their value types remain valid even though the block body is
        # opaque to this analysis.
        regs[a] = unknown if a
      when "APOST", "SUPER", "CALL"
        regs.map! { unknown }
      else
        # Store/definition/control-flow opcodes do not create a new local type.
        unless %w[NOP DEBUG KEYEND SETGV SETSV SETIV SETCV SETUPVAR SETCONST SETMCNST ASET RETURN RETURN_BLK RETSELF RETNIL RETTRUE RETFALSE BREAK STOP JMP JMPIF JMPNOT JMPNIL JMPUW RAISEIF DEF TDEF SDEF ALIAS UNDEF].include?(op)
          regs[a] = unknown if a
        end
      end
    end

    def successors(record, ins, fallthrough, call = nil)
      op = ins[:name]
      return [] if TERMINALS.include?(op)
      return [] if op.start_with?("SSEND") && effective_method(call) == "raise"
      if op == "ENTER"
        enter_successors(ins, fallthrough)
      elsif op == "JMP" || op == "JMPUW"
        [jump_target(record, ins)]
      elsif CONDITIONAL_JUMPS.include?(op)
        [fallthrough, jump_target(record, ins)].compact.uniq
      else
        fallthrough ? [fallthrough] : []
      end
    end

    def definite_branch_outcome(record, ins, fallthrough, regs)
      return unless @closed_world && CONDITIONAL_JUMPS.include?(ins[:name])
      condition = regs[byte(ins[:pc] + 1)]
      return unless condition
      target = jump_target(record, ins)
      truth = definite_truthiness(condition, nil_only: ins[:name] == "JMPNIL")
      return if truth.nil?
      successor = case ins[:name]
      when "JMPIF" then truth ? target : fallthrough
      when "JMPNOT" then truth ? fallthrough : target
      when "JMPNIL" then truth ? target : fallthrough
      end
      return unless successor
      {successor: successor, target: target, fallthrough: fallthrough, condition_origin: condition.origin}
    end

    def definite_truthiness(value, nil_only: false)
      unless value.literal.equal?(NO_LITERAL)
        return value.literal.nil? if nil_only
        return !(value.literal.nil? || value.literal == false)
      end
      return if value.unknown?
      if nil_only
        return true if value.types == Set[:nil]
        return false unless value.types.include?(:nil)
      else
        return false if value.types == Set[:nil]
        return true if value.types.none? { |type| type == :nil || type == :bool }
      end
      nil
    end

    def apply_enter(record, regs, pc)
      incoming = regs.map { |value| copy(value) }
      raw = (byte(pc + 1) << 16) | (byte(pc + 2) << 8) | byte(pc + 3)
      m1 = (raw >> 18) & 31
      opt = (raw >> 13) & 31
      rest = (raw >> 12) & 1
      m2 = (raw >> 7) & 31
      kw = (raw >> 2) & 31
      kd = (raw >> 1) & 1
      blk = raw & 1

      regs.map!.with_index do |_value, reg|
        reg < record[:nlocals] ? unknown(origin: [:local, record[:position], reg]) : unknown
      end
      if regs[0]
        regs[0] = if incoming[0] && !incoming[0].unknown?
          reorigin(incoming[0], [:local, record[:position], 0])
        else
          known(:self, origin: [:local, record[:position], 0])
        end
      end
      (1...record[:nlocals]).each do |reg|
        next unless incoming[reg] && !incoming[reg].unknown?
        regs[reg] = reorigin(incoming[reg], [:local, record[:position], reg])
      end
      rest_reg = 1 + m1 + opt
      regs[rest_reg] = known(:array, origin: [:local, record[:position], rest_reg], elements: {}) if rest != 0 && regs[rest_reg]
      kwrest = 1 + m1 + opt + rest + m2
      regs[kwrest] = known(:hash) if kd != 0 && regs[kwrest]
      block_reg = kwrest + ((kw != 0 || kd != 0) ? 1 : 0)
      regs[block_reg] = known(:proc, :nil) if blk != 0 && regs[block_reg]
      apply_rbs_entry_contract(record, regs, m1: m1, opt: opt, rest: rest != 0, m2: m2)
    end

    def apply_rbs_entry_contract(record, regs, m1:, opt:, rest:, m2:)
      return unless @rbs
      targets = @target_methods[record[:position]]
      return if targets.empty?
      specs = targets.map { |owner, method| @rbs.parameter_types(owner, method) }
      return if specs.any?(&:nil?)

      max = specs.map { |spec| spec.fetch(:positionals).length }.max || 0
      positionals = Array.new(max) do |index|
        merge_rbs_type_results(specs.filter_map { |spec| spec.fetch(:positionals)[index] })
      end

      leading = m1 + opt
      leading.times do |index|
        types = positionals[index]
        next if types.nil? || types.equal?(RbsSignatures::UNKNOWN)
        register = index + 1
        next unless regs[register]
        contract = known(*types, origin: [:local, record[:position], register])
        regs[register] = merge_contract_value(regs[register], contract)
      end

      return unless rest
      # With trailing parameters the position of values around *rest depends on
      # arity. The current Rack methods do not use that shape; keep it unknown.
      return unless m2.zero?
      rest_results = positionals.drop(leading).compact
      specs.each { |spec| rest_results << spec[:rest] if spec[:rest] }
      return if rest_results.any? { |types| types.equal?(RbsSignatures::UNKNOWN) }

      rest_reg = 1 + leading
      element_types = merge_rbs_type_results(rest_results)
      element = if element_types.nil? || element_types.empty?
        EMPTY_ELEMENT
      else
        known(*element_types, origin: [:element, [:local, record[:position], rest_reg], nil])
      end
      contract = known(:array, origin: [:local, record[:position], rest_reg], element: element)
      regs[rest_reg] = contract if regs[rest_reg]
    end

    def merge_rbs_type_results(results)
      return nil if results.empty?
      return RbsSignatures::UNKNOWN if results.any? { |types| types.equal?(RbsSignatures::UNKNOWN) }
      results.flatten.uniq
    end

    def merge_contract_value(existing, contract)
      return contract if existing.nil? || existing.unknown?
      merge_values(existing, contract)
    end

    def enter_successors(ins, fallthrough)
      return [] unless fallthrough
      raw = (byte(ins[:pc] + 1) << 16) | (byte(ins[:pc] + 2) << 8) | byte(ins[:pc] + 3)
      opt = (raw >> 13) & 31
      (0..opt).map { |provided| fallthrough + provided * 3 }
    end

    def apply_branch_refinement(ins, successor, fallthrough, regs)
      return unless CONDITIONAL_JUMPS.include?(ins[:name])
      condition = regs[byte(ins[:pc] + 1)]
      return unless condition
      target = jump_target_for_instruction(ins)
      condition_truth = case ins[:name]
      when "JMPIF" then successor == target
      when "JMPNOT" then successor == fallthrough
      when "JMPNIL" then nil
      end
      return if condition_truth.nil?
      if condition_truth && known_receiver?(condition) && condition.types.include?(:nil) && condition.types.size > 1
        narrowed = copy(condition)
        narrowed.types = (condition.types - Set[:nil]).freeze
        regs.map!.with_index do |value, index|
          index == byte(ins[:pc] + 1) || (condition.origin && value.origin == condition.origin) ? copy(narrowed) : value
        end
      end
      return if condition.predicate.nil?

      case condition.predicate[0]
      when :is_a
        _kind, origin, type = condition.predicate
        refine_origin(regs, origin, known(type)) if condition_truth && type
      when :nil
        _kind, origin = condition.predicate
        refine_nil_origin(regs, origin, condition_truth)
      when :array_empty
        _kind, origin = condition.predicate
        refine_array_empty_origin(regs, origin) if condition_truth
      end
    end

    def jump_target_for_instruction(ins)
      opcode = @rite.bytes.getbyte(ins[:pc])
      width = Chiburu::LENGTHS.fetch(opcode)
      offset = @rite.slice(ins[:pc] + width - 2, 2).unpack1("s>")
      ins[:pc] + width + offset
    end

    def refine_origin(regs, origin, refined)
      if origin.is_a?(Array) && origin[0] == :element
        collection_origin, index = origin[1], origin[2]
        regs.each_with_index do |value, reg|
          next unless value.origin == collection_origin && !value.unknown?
          elements = (value.elements || {}).dup
          elements[index] = copy(refined)
          regs[reg] = Value.new(types: value.types, literal: value.literal, origin: value.origin,
                                elements: elements, element: value.element, predicate: value.predicate)
        end
      else
        regs.each_with_index do |value, reg|
          next unless value.origin == origin
          replacement = copy(refined)
          if !value.unknown? && !refined.unknown? && refined.types.subset?(value.types)
            replacement.literal = value.literal if value.types == refined.types
            replacement.elements = value.elements&.transform_values { |item| copy(item) }
            replacement.element = copy_element(value.element)
          end
          replacement.origin = origin
          regs[reg] = replacement
        end
      end
    end

    def refine_array_empty_origin(regs, origin)
      regs.each_with_index do |value, reg|
        next unless value.origin == origin && includes_only?(value, :array)
        replacement = copy(value)
        replacement.elements = {}
        replacement.element = EMPTY_ELEMENT
        regs[reg] = replacement
      end
    end

    def refine_nil_origin(regs, origin, is_nil)
      regs.each_with_index do |value, reg|
        next unless value.origin == origin
        if is_nil
          regs[reg] = known(:nil, origin: origin)
        elsif !value.unknown? && value.types.include?(:nil)
          remaining = value.types.to_a - [:nil]
          regs[reg] = remaining.empty? ? unknown(origin: origin) : known(*remaining, origin: origin)
        end
      end
    end

    def jump_target(record, ins)
      width = instruction_width(record, ins)
      offset = @rite.slice(ins[:pc] + width - 2, 2).unpack1("s>")
      ins[:pc] + width + offset
    end

    def instruction_width(record, ins)
      instructions = @rite.send(:instructions_for, record)
      index = instructions.index(ins)
      following = instructions[index + 1]
      following ? following[:pc] - ins[:pc] : record[:code] + record[:ilen] - ins[:pc]
    end

    def effective_method(call)
      return unless call
      if Rite::NAMED_METHOD_LOOKUPS.include?(call[:method]) && call[:dynamic_name]
        call[:dynamic_name]
      else
        call[:method]
      end
    end

    def send_result(receiver, method, regs, a, call, pc, ins)
      return unknown unless method

      if call&.fetch(:method, nil) == "respond_to?" && @closed_world &&
          %w[respond_to? respond_to_missing?].all? { |name| builtin_method_stable?(name) } &&
          call[:dynamic_name] && builtin_method_stable?(call[:dynamic_name])
        if (literal = exact_builtin_respond_to(receiver, call[:dynamic_name])) != :unknown
          return known_with_literal(:bool, literal, origin: [:result, pc])
        end
      end

      if %w[is_a? kind_of? instance_of?].include?(method) && receiver&.origin
        return unknown(origin: [:result, pc]) if @closed_world && !builtin_method_stable?(method)
        klass = regs[a + 1]
        if known_receiver?(klass)
          targets = klass.types.filter_map { |owner| Rite::CLASS_INSTANCE_OWNER[owner] }
          if targets.size == 1
            target = targets.first
            if @closed_world && builtin_method_stable?(method) && (literal = exact_builtin_type_test(receiver, target)) != :unknown
              return known_with_literal(:bool, literal, origin: [:result, pc], predicate: [:is_a, receiver.origin, target])
            end
            return known(:bool, origin: [:result, pc], predicate: [:is_a, receiver.origin, target])
          end
        end
      end
      if method == "===" && class_receiver?(receiver) && positional_argc(ins) == 1
        value = regs[a + 1]
        if value&.origin
          targets = receiver.types.filter_map { |owner| Rite::CLASS_INSTANCE_OWNER[owner] || @class_instances[owner] }
          return known(:bool, predicate: [:is_a, value.origin, targets.first]) if targets.size == 1
        end
      end
      if method == "nil?" && receiver&.origin
        return known(:bool, predicate: [:nil, receiver.origin])
      end
      if method == "empty?" && receiver&.origin && includes_only?(receiver, :array)
        return known(:bool, predicate: [:array_empty, receiver.origin])
      end

      if (rbs_result = rbs_send_result(receiver, method, regs, a, ins, pc))
        return rbs_result
      end

      if class_receiver?(receiver) && %w[new []].include?(method)
        instances = receiver.types.filter_map { |owner| Rite::CLASS_INSTANCE_OWNER[owner] || @class_instances[owner] }
        return known(*instances) unless instances.empty?
      end

      if (value = call_target_result(receiver, method))
        result = copy(value)
        result.origin = [:result, pc]
        return result
      end

      if @closed_world && builtin_method_stable?(method) && includes_only?(receiver, :array) && %w[size length].include?(method) && receiver.elements
        keys = receiver.elements.keys.sort
        if keys == (0...keys.length).to_a
          return known_with_literal(:integer, keys.length, origin: [:result, pc])
        end
      end

      if includes_only?(receiver, :array)
        if method == "to_a" || (method == "each" && call&.fetch(:literal_block, false)) ||
           %w[clear concat push append << unshift replace].include?(method)
          result = copy(receiver)
          result.origin = [:result, pc]
          return result
        end
      end

      return copy(receiver) if RECEIVER_METHODS.include?(method) && known_receiver?(receiver)
      return known(:integer) if includes_only?(receiver, :integer) && method == "%"
      return known(:integer) if INTEGER_METHODS.include?(method)
      return known(:string) if STRING_METHODS.include?(method)
      return known(:symbol) if SYMBOL_METHODS.include?(method)
      return known(:array) if ARRAY_METHODS.include?(method)
      return known(:hash) if HASH_METHODS.include?(method)
      return known(:bool) if BOOL_METHODS.include?(method)

      if known_receiver?(receiver)
        results = receiver.types.map { |owner| builtin_method_result(owner, method, call) }
        return unknown(origin: [:result, pc]) if results.any?(&:nil?)
        return known(*results.flatten.uniq, origin: [:result, pc])
      end
      unknown(origin: [:result, pc])
    end

    def builtin_method_result(owner, method, call)
      case owner
      when :string
        return :string if %w[clear concat replace chomp chop strip lstrip rstrip downcase upcase capitalize swapcase reverse].include?(method)
        return [:string, :nil] if %w[slice byteslice].include?(method)
      when :array
        return :array if %w[clear concat push append unshift replace reverse compact flatten rotate shuffle sort uniq].include?(method)
        return owner if method == "each" && call&.fetch(:literal_block, false)
      when :hash
        return :hash if %w[clear merge replace rehash].include?(method)
        return owner if method == "each" && call&.fetch(:literal_block, false)
      when :range
        return owner if method == "each" && call&.fetch(:literal_block, false)
        return :array if method == "to_a"
      when :integer
        return :integer if %w[abs ceil floor round truncate succ next gcd lcm].include?(method)
        return :float if %w[to_f fdiv].include?(method)
      when :float
        return :float if %w[abs ceil floor round truncate].include?(method)
        return :integer if method == "to_i"
      when :symbol
        return :string if method == "to_s"
      end
      nil
    end

    def arithmetic_result(receiver, op)
      return unknown unless known_receiver?(receiver)
      results = receiver.types.filter_map do |owner|
        case owner
        when :integer then op == "DIV" ? :integer : :integer
        when :float then :float
        when :string then op == "ADD" ? :string : nil
        when :array then op == "ADD" || op == "SUB" ? :array : nil
        end
      end
      results.size == receiver.types.size ? known(*results) : unknown
    end

    def index_result(receiver, index = nil)
      return unknown unless known_receiver?(receiver)
      if receiver.types == Set[:array]
        if !index.nil? && receiver.elements && receiver.elements[index]
          value = copy(receiver.elements[index])
          value.origin ||= [:element, receiver.origin, index] if receiver.origin
          return value
        end
        if receiver.element.equal?(EMPTY_ELEMENT)
          return known(:nil, origin: receiver.origin && [:element, receiver.origin, index])
        end
        if receiver.element.is_a?(Value)
          value = copy(receiver.element)
          value = merge_values(value, known(:nil))
          if known_receiver?(receiver.element) && receiver.element.types.include?(:array) && known_receiver?(value) && value.types.include?(:array)
            value.elements = receiver.element.elements&.transform_values { |item| copy(item) }
            value.element = copy_element(receiver.element.element)
          end
          value.origin = receiver.origin && [:element, receiver.origin, index]
          return value
        end
        return unknown(origin: [:element, receiver.origin, index]) if receiver.origin && !index.nil?
        return unknown
      end
      results = receiver.types.map do |owner|
        case owner
        when :string then [:string, :nil]
        else nil
        end
      end
      return unknown if results.any?(&:nil?)
      known(*results.flatten.uniq, origin: receiver.origin && [:index, receiver.origin, index])
    end

    def summarize_element_values(values)
      values = values.compact
      return EMPTY_ELEMENT if values.empty?
      values.map { |value| copy(value) }.reduce { |left, right| merge_values(left, right) }
    end

    def append_array_values(array, values)
      result = copy(array)
      incoming = summarize_element_values(values)
      result.element = merge_element_summaries(result.element, incoming)
      if result.elements
        next_index = result.elements.empty? ? 0 : result.elements.keys.max + 1
        values.each_with_index { |value, index| result.elements[next_index + index] = copy(value) }
      end
      result
    end

    def concat_array_value(destination, source)
      if includes_only?(destination, :nil) && includes_only?(source, :array)
        return copy(source)
      end
      return known(:array) unless includes_only?(destination, :array)
      return copy(destination) if includes_only?(source, :nil)
      return known(:array) unless includes_only?(source, :array)
      result = copy(destination)
      result.element = merge_element_summaries(result.element, source.element)
      if result.elements && source.elements
        offset = result.elements.empty? ? 0 : result.elements.keys.max + 1
        source.elements.each { |index, value| result.elements[offset + index] = copy(value) }
      else
        result.elements = nil
      end
      result
    end

    def splat_array_value(value)
      return copy(value) if includes_only?(value, :array)
      return known(:array, elements: {}, element: EMPTY_ELEMENT) if includes_only?(value, :nil)
      return known(:array, elements: {0 => copy(value)}, element: copy(value)) if known_receiver?(value)
      known(:array)
    end

    def apply_array_send_effect(receiver, method, regs, a, ins)
      return receiver unless includes_only?(receiver, :array)
      argc = positional_argc(ins)
      case method
      when "push", "append", "<<"
        return known(:array) if argc.nil?
        append_array_values(receiver, argc.times.map { |index| regs[a + 1 + index] })
      when "unshift"
        return known(:array) if argc.nil?
        values = argc.times.map { |index| regs[a + 1 + index] }
        result = copy(receiver)
        incoming = summarize_element_values(values)
        result.element = merge_element_summaries(result.element, incoming)
        if result.elements
          shifted = result.elements.to_h { |index, value| [index + values.length, copy(value)] }
          values.each_with_index { |value, index| shifted[index] = copy(value) }
          result.elements = shifted
        end
        result
      when "concat"
        return known(:array) if argc.nil?
        argc.times.reduce(copy(receiver)) { |value, index| concat_array_value(value, regs[a + 1 + index]) }
      when "replace"
        return known(:array) unless argc == 1 && includes_only?(regs[a + 1], :array)
        copy(regs[a + 1])
      when "clear"
        result = copy(receiver)
        result.elements = {}
        result.element = EMPTY_ELEMENT
        result
      when "map!", "collect!", "fill"
        result = copy(receiver)
        result.elements = nil
        result.element = nil
        result
      else
        receiver
      end
    end

    def replace_array_aliases!(regs, original, updated)
      return unless includes_only?(original, :array) && includes_only?(updated, :array)
      return unless original.origin
      regs.each_with_index do |value, index|
        next unless includes_only?(value, :array) && value.origin == original.origin
        replacement = copy(updated)
        replacement.origin = original.origin
        regs[index] = replacement
      end
    end

    def widen_array_element_for_store!(regs, receiver, stored)
      return unless includes_only?(receiver, :array)
      updated = copy(receiver)
      updated.elements = nil
      updated.element = merge_element_summaries(updated.element, copy(stored))
      if receiver.origin
        regs.each_with_index do |value, index|
          regs[index] = copy(updated) if value.origin == receiver.origin && includes_only?(value, :array)
        end
      end
    end

    def copy_element(element)
      return element if element.nil? || element.equal?(EMPTY_ELEMENT)
      copy(element)
    end

    def merge_element_summaries(left, right)
      return nil if left.nil? || right.nil?
      return EMPTY_ELEMENT if left.equal?(EMPTY_ELEMENT) && right.equal?(EMPTY_ELEMENT)
      return copy_element(right) if left.equal?(EMPTY_ELEMENT)
      return copy_element(left) if right.equal?(EMPTY_ELEMENT)
      merge_values(left, right)
    end

    def element_equal?(left, right)
      return true if left.equal?(right)
      return false if left.nil? || right.nil?
      return false if left.equal?(EMPTY_ELEMENT) || right.equal?(EMPTY_ELEMENT)
      value_equal?(left, right)
    end

    def integer_literal(value)
      return unless value && !value.unknown? && value.types == Set[:integer]
      value.literal if value.literal.is_a?(Integer)
    end

    def call_target_result(receiver, method)
      return unless known_receiver?(receiver)
      targets = receiver.types.filter_map { |owner| @call_targets[[owner, method]] }.uniq
      return unless targets.size == 1
      target = @rite.records[targets.first]
      target && @return_values[target[:position]]
    end

    def update_return_value(record, value)
      return if value.nil?
      position = record[:position]
      previous = @next_return_values[position]
      @next_return_values[position] = previous ? merge_values(previous, value) : copy(value)
    end

    def return_values_equal?(left, right)
      return false unless left.keys == right.keys
      left.all? { |position, value| value_equal?(value, right.fetch(position)) }
    end



    def self_value(record)
      if @resolve_self
        types = @entry_types.dig(record[:position], 0)
        return known(*Array(types).map(&:to_sym), origin: [:local, record[:position], 0]) if types && !Array(types).empty?
      end
      known(:self, origin: [:local, record[:position], 0])
    end

    def block_child_index(record, ins)
      parent_index = @record_index_by_position[record[:position]]
      return unless parent_index
      ordinal = byte(ins[:pc] + 2)
      @children.fetch(parent_index, [])[ordinal]
    end

    def propagate_literal_block(receiver, method, regs, a, ins, call)
      return unless call&.fetch(:literal_block, false)
      argc = positional_argc(ins)
      return if argc.nil?
      block = regs[a + 1 + argc]
      origin = block&.origin
      return unless origin.is_a?(Array) && origin[0] == :block
      target = @rite.records[origin[1]]
      return unless target

      values = case method
      when "times"
        includes_only?(receiver, :integer) ? [known(:integer)] : []
      when "each"
        if includes_only?(receiver, :array) && receiver.element.is_a?(Value) && !receiver.element.unknown?
          [copy(receiver.element)]
        else
          []
        end
      else
        []
      end
      return if values.empty?
      seeds = (@propagated_entry_types[target[:position]] ||= {})
      values.each_with_index { |value, index| merge_seed_value(seeds, index + 1, value) }
    end

    def propagate_call(receiver, method, regs, a, ins)
      return unless known_receiver?(receiver)
      targets = receiver.types.filter_map { |owner| @call_targets[[owner, method]] }.uniq
      return unless targets.size == 1
      argc = positional_argc(ins)
      return if argc.nil?
      target = @rite.records[targets.first]
      return unless target
      seeds = (@propagated_entry_types[target[:position]] ||= {})
      merge_seed_value(seeds, 0, receiver)
      argc.times { |index| merge_seed_value(seeds, index + 1, regs[a + 1 + index]) }
    end

    def positional_argc(ins)
      return 0 if %w[SEND0 SSEND0].include?(ins[:name])
      return nil unless %w[SEND SENDB SSEND SSENDB].include?(ins[:name])
      raw = byte(ins[:pc] + 3)
      argc = raw & 15
      keywords = raw >> 4
      return nil if argc == 15 || keywords != 0
      argc
    end

    def merge_seed_value(seeds, register, value)
      return if value.nil? || value.unknown?
      if seeds.key?(register)
        seeds[register] = merge_values(seeds[register], value)
      else
        seeds[register] = copy(value)
      end
    end

    def reorigin(value, origin)
      copied = copy(value)
      copied.origin = origin
      copied
    end

    def add_usage(usage, receiver, method)
      if receiver.nil? || receiver.unknown?
        usage[:unknown] << method
      else
        receiver.types.each { |owner| usage[owner] << method }
      end
    end

    def annotation(receiver, method, arguments = [])
      {
        method: method,
        receiver: type_annotation(receiver),
        arguments: arguments&.map { |value| type_annotation(value) },
        argument_literals: arguments&.map { |value| value && !value.literal.equal?(NO_LITERAL) ? value.literal : nil }
      }
    end

    def type_annotation(value)
      value.nil? || value.unknown? ? [:unknown] : value.types.to_a.sort
    end

    def state_annotation(regs)
      regs.each_with_index.filter_map do |value, index|
        next if value.unknown?
        [index, value.types.to_a.sort]
      end.to_h
    end

    def builtin_constant(record, index)
      symbol = @rite.send(:tables, record)[:symbols][index]
      owner = Rite::BUILTIN_OWNER_CONSTANTS[symbol] || scoped_constant_owner(record, symbol) ||
        @constant_types[symbol] || @rbs&.constant_owner(symbol)
      owner ? known(owner) : unknown
    end

    def scoped_constant_owner(record, symbol)
      scope = @record_scopes[record[:position]]
      return unless scope
      seen = Set.new
      until scope.nil? || seen.include?(scope)
        seen << scope
        owner = @scoped_constant_types.dig(scope, symbol)
        return owner if owner
        break if scope.zero?
        scope = @scope_parents[scope]
      end
      nil
    end

    HASH_KEY_MUTATORS = %w[[]= store].freeze
    HASH_KEY_UNKNOWN_MUTATORS = %w[
      transform_keys transform_keys! invert replace merge merge! update
    ].freeze

    def hash_key_effect(receiver, method, regs, a, ins)
      return unless method && receiver
      argc = positional_argc(ins)
      return unless argc
      arguments = argc.times.map { |index| regs[a + 1 + index] }

      if receiver.unknown?
        return [:unknown] if HASH_KEY_MUTATORS.include?(method) || HASH_KEY_UNKNOWN_MUTATORS.include?(method)
        return
      end
      if receiver.types.include?(:hash)
        return summarized_types(arguments.take(1)) if HASH_KEY_MUTATORS.include?(method)
        return [:unknown] if HASH_KEY_UNKNOWN_MUTATORS.include?(method)
      end
      if receiver.types.include?(:hash_class) && method == "[]"
        return [:unknown] if arguments.length == 1
        return summarized_types(arguments.each_slice(2).map(&:first)) if arguments.length.even?
      end
      nil
    end

    def rbs_hash_key_types(receiver, method, regs, a, ins)
      return unless @rbs && method && known_receiver?(receiver)
      argc = positional_argc(ins)
      return unless argc
      arguments = rbs_arguments(regs, a, argc)
      result = @rbs.return_hash_key_types(receiver.types.to_a, method, arguments)
      return [:unknown] if result.equal?(RbsSignatures::UNKNOWN)
      return if result.nil? || result.empty?
      result
    end

    def summarized_types(values)
      result = Set.new
      values.each do |value|
        return [:unknown] if value.nil? || value.unknown?
        result.merge(value.types)
      end
      result.to_a.sort
    end

    def merge_type_lists(left, right)
      return right unless left
      return [:unknown] if Array(left).include?(:unknown) || Array(right).include?(:unknown)
      (Array(left) | Array(right)).sort
    end

    def rbs_arguments(regs, a, argc)
      argc.times.map do |index|
        value = regs[a + 1 + index]
        {
          unknown: value.nil? || value.unknown?,
          types: value.nil? || value.unknown? ? [] : value.types.to_a,
          literal_known: value && !value.literal.equal?(NO_LITERAL),
          literal: value&.literal
        }
      end
    end

    def rbs_send_result(receiver, method, regs, a, ins, pc)
      return unless @rbs && known_receiver?(receiver)
      argc = positional_argc(ins)
      return unless argc
      arguments = rbs_arguments(regs, a, argc)
      types = @rbs.return_types(receiver.types.to_a, method, arguments)
      return if types.nil?
      return unknown(origin: [:result, pc]) if types.equal?(RbsSignatures::UNKNOWN)
      shape = @rbs.return_shape(receiver.types.to_a, method, arguments)
      return rbs_shape_value(shape, origin: [:result, pc]) if shape && shape[:types].sort == types.sort
      known(*types, origin: [:result, pc])
    end

    def rbs_shape_value(shape, origin: nil)
      elements = shape[:elements]&.to_h do |index, element_shape|
        [index, rbs_shape_value(element_shape)]
      end
      element = rbs_shape_value(shape[:element]) if shape[:element]
      known(*shape.fetch(:types), origin: origin, elements: elements, element: element)
    end

    def symbol_literal(record, pc, op)
      index = op == "INTERN" ? nil : byte(pc + 2)
      index && @rite.send(:tables, record)[:symbols][index]
    end

    def pool_literal(record, pc)
      index = byte(pc + 2)
      @rite.send(:tables, record)[:pool][index]
    end

    def byte(position) = @rite.bytes.getbyte(position)

    def known(*types, origin: nil, elements: nil, element: nil, predicate: nil)
      types = types.flatten.compact.uniq
      return unknown(origin: origin) if types.empty?
      literal = types.length == 1 && (types.first == :nil) ? nil : NO_LITERAL
      Value.new(types: types.to_set.freeze, literal: literal, origin: origin, elements: elements, element: element, predicate: predicate)
    end

    def known_with_literal(type, literal, origin: nil, predicate: nil)
      Value.new(types: Set[type].freeze, literal: literal, origin: origin, elements: nil, element: nil, predicate: predicate)
    end

    BUILTIN_VALUE_TYPES = Set[:nil, :bool, :integer, :float, :string, :symbol, :array, :hash, :range, :proc].freeze

    EXACT_BUILTIN_RESPOND_TO = {
      array: {"each" => true, "close" => false}.freeze
    }.freeze

    def exact_builtin_respond_to(receiver, method)
      return :unknown unless known_receiver?(receiver) && receiver.types.size == 1 && method
      table = EXACT_BUILTIN_RESPOND_TO[receiver.types.first]
      return :unknown unless table&.key?(method.to_s)
      table.fetch(method.to_s)
    end

    def exact_builtin_type_test(receiver, target)
      return :unknown unless known_receiver?(receiver) && BUILTIN_VALUE_TYPES.include?(target)
      return :unknown unless receiver.types.all? { |type| BUILTIN_VALUE_TYPES.include?(type) }
      return true if receiver.types == Set[target]
      return false unless receiver.types.include?(target)
      :unknown
    end

    def literal_integer_equality(left, right)
      return :unknown unless @closed_world && builtin_method_stable?('==') && includes_only?(left, :integer) && includes_only?(right, :integer)
      return :unknown if left.literal.equal?(NO_LITERAL) || right.literal.equal?(NO_LITERAL)
      left.literal == right.literal
    end

    def unknown(origin: nil)
      Value.new(types: UNKNOWN, literal: NO_LITERAL, origin: origin, elements: nil, element: nil, predicate: nil)
    end

    def copy(value)
      Value.new(types: value.types, literal: value.literal, origin: value.origin,
                elements: value.elements&.transform_values { |item| copy(item) },
                element: copy_element(value.element), predicate: value.predicate)
    end

    def known_receiver?(value) = value && !value.unknown?
    def class_receiver?(value) = known_receiver?(value) && value.types.all? { |type| Rite::CLASS_INSTANCE_OWNER.key?(type) || @class_instances.key?(type) }
    def includes_only?(value, type) = known_receiver?(value) && value.types == Set[type]

    def merge_states(left, right)
      left.zip(right).map { |a, b| merge_values(a, b) }
    end

    def merge_values(left, right)
      if left.unknown? || right.unknown?
        origin = merge_origin(left.origin, right.origin)
        return unknown(origin: origin)
      end
      literal = left.literal.eql?(right.literal) ? left.literal : NO_LITERAL
      origin = merge_origin(left.origin, right.origin)
      predicate = left.predicate == right.predicate ? left.predicate : nil
      elements = merge_elements(left, right, origin)
      element = merge_element_summaries(left.element, right.element)
      Value.new(types: (left.types | right.types).freeze, literal: literal, origin: origin,
                elements: elements, element: element, predicate: predicate)
    end

    def merge_origin(left, right)
      return left if left == right
      return left if local_origin?(left) && right.nil?
      return right if local_origin?(right) && left.nil?
      nil
    end

    def local_origin?(origin)
      origin.is_a?(Array) && origin[0] == :local
    end

    def merge_elements(left, right, origin)
      return nil unless origin && left.elements && right.elements
      keys = left.elements.keys & right.elements.keys
      merged = keys.to_h do |key|
        [key, merge_values(left.elements.fetch(key), right.elements.fetch(key))]
      end
      if right.element.equal?(EMPTY_ELEMENT)
        (left.elements.keys - right.elements.keys).each do |key|
          merged[key] = merge_values(left.elements.fetch(key), known(:nil))
        end
      end
      if left.element.equal?(EMPTY_ELEMENT)
        (right.elements.keys - left.elements.keys).each do |key|
          merged[key] = merge_values(known(:nil), right.elements.fetch(key))
        end
      end
      merged
    end

    def state_equal?(left, right)
      left.zip(right).all? do |a, b|
        value_equal?(a, b)
      end
    end

    def value_equal?(a, b)
      a.types == b.types && a.literal.eql?(b.literal) && a.origin == b.origin &&
        a.predicate == b.predicate && elements_equal?(a.elements, b.elements) && element_equal?(a.element, b.element)
    end

    def elements_equal?(left, right)
      return true if left.nil? && right.nil?
      return false unless left && right && left.keys == right.keys
      left.all? { |key, value| state_equal?([value], [right.fetch(key)]) }
    end
  end
end
