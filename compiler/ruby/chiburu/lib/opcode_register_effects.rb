# frozen_string_literal: true
require_relative 'opcodes'

module ChiburuPrototype
  # Normal-successor register effects. These declarations do not prove that
  # an exceptional edge is absent or that an arbitrary Ruby call is pure.
  # Unreviewed opcodes have unknown reads/writes and all side effects enabled.
  module OpcodeRegisterEffects
    VERSION = 'opcode-register-effects-v163'
    FORMATS = Chiburu::OPCODES.to_h.freeze
    ARITIES = {'Z'=>0,'B'=>1,'BB'=>2,'BBB'=>3,'BS'=>2,'BSS'=>3,'S'=>1,'W'=>1}.freeze
    Spec = Struct.new(:reads, :writes, :may_raise, :heap_effect, :result, keyword_init: true)
    Effect = Struct.new(:known, :reads, :writes, :may_callback, :may_raise,
      :heap_effect, :may_mutate_world, :result, :reason, keyword_init: true) do
      def local_normal?
        known && !may_callback && !may_mutate_world && %i[none allocate intern].include?(heap_effect)
      end
    end
    specs = {}
    add = lambda do |names, reads: [], writes: [], raises: false, heap: :none, result: nil|
      names.each do |name|
        specs[name] = Spec.new(reads: reads.freeze, writes: writes.freeze,
          may_raise: raises, heap_effect: heap, result: result).freeze
      end
    end
    add.call(%w[NOP JMP DEBUG RETNIL RETTRUE RETFALSE STOP])
    add.call(%w[JMPIF JMPNOT JMPNIL RETURN RETURN_BLK BREAK], reads: [0])
    add.call(%w[RETSELF], reads: [:self])
    add.call(%w[MOVE], reads: [1], writes: [0])
    add.call(%w[LOADSELF], reads: [:self], writes: [0])
    add.call(%w[LOADNIL LOADTRUE LOADFALSE LOADI8 LOADINEG LOADI__1 LOADI_0
      LOADI_1 LOADI_2 LOADI_3 LOADI_4 LOADI_5 LOADI_6 LOADI_7 LOADI16 LOADI32], writes: [0])
    add.call(%w[LOADSYM], writes: [0], result: :symbol_table)
    add.call(%w[SYMBOL], writes: [0], raises: true, heap: :intern, result: :symbol_pool)
    add.call(%w[STRING LOADL], writes: [0], raises: true, heap: :allocate)
    add.call(%w[GETUPVAR], writes: [0])
    # The reviewed native RESCUE path writes B, not A. EXCEPT also changes
    # pending-unwind state and is deliberately left to each specialized pass.
    add.call(%w[RESCUE], reads: [0,1], writes: [1])
    TABLE = specs.freeze
    private_constant :Spec

    module_function

    def describe(record, instruction)
      return unknown('malformed instruction') unless record.is_a?(Hash) && instruction.is_a?(Hash)
      return unknown('compiler-specialized instruction') if instruction.key?('core_operation') || instruction.key?('core_fixed')
      op = instruction['op']; args = instruction['args']; spec = TABLE[op]
      return unknown('unreviewed opcode effects') unless spec
      nregs = record['nregs']
      return unknown('malformed operands') unless nregs.is_a?(Integer) && nregs.positive? &&
        args.is_a?(Array) && args.length == ARITIES[FORMATS[op]] && args.all? { |a| a.is_a?(Integer) }
      indices = (spec.reads + spec.writes).reject { |r| r == :self }
      return unknown('register outside frame') unless indices.all? { |r| args[r].between?(0, nregs - 1) }
      return unknown('malformed immediate') unless valid_immediates?(record, op, args)
      reads = spec.reads.map { |r| r == :self ? :self : args[r] }.freeze
      writes = spec.writes.map { |r| args[r] }.freeze
      Effect.new(known: true, reads: reads, writes: writes, may_callback: false,
        may_raise: spec.may_raise, heap_effect: spec.heap_effect,
        may_mutate_world: false, result: spec.result).freeze
    rescue StandardError
      unknown('opcode effects failed closed')
    end

    def literal_symbol(record, instruction)
      effect = describe(record, instruction)
      return unless effect.local_normal?
      index = instruction['args'][1]
      name = case effect.result
      when :symbol_table then record['symbols'][index]
      when :symbol_pool
        [record['pool'][index]['bytes']].pack('H*').force_encoding(Encoding::UTF_8)
      end
      name.dup.freeze if name.is_a?(String) && name.valid_encoding?
    rescue StandardError
      nil
    end

    def unknown(reason)
      Effect.new(known: false, reads: nil, writes: nil, may_callback: true,
        may_raise: true, heap_effect: :unknown, may_mutate_world: true, reason: reason).freeze
    end

    def valid_immediates?(record, op, args)
      if %w[LOADSYM SYMBOL STRING LOADL].include?(op)
        index = args[1]
        return false unless index.is_a?(Integer) && index >= 0
        if op == 'LOADSYM'
          return record['symbols'].is_a?(Array) && record['symbols'][index].is_a?(String) && record['symbols'][index].valid_encoding?
        end
        return false unless record['pool'].is_a?(Array) && index < record['pool'].length
        entry = record['pool'][index]
        return entry.is_a?(Hash) if op == 'LOADL'
        return false unless entry.is_a?(Hash) && entry['type'] == 0 && entry['bytes'].is_a?(String) &&
          entry['bytes'].match?(/\A(?:[0-9a-fA-F]{2})*\z/)
        return [entry['bytes']].pack('H*').force_encoding(Encoding::UTF_8).valid_encoding? if op == 'SYMBOL'
      elsif op == 'GETUPVAR'
        return args[1].between?(0,255) && args[2].between?(0,255)
      elsif %w[JMP JMPIF JMPNOT JMPNIL].include?(op)
        return args.last.between?(-32_768,65_535)
      end
      true
    end
    private_class_method :valid_immediates?
  end
end
