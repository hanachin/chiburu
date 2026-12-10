# frozen_string_literal: true
require_relative 'module_ir'
module ChiburuPrototype
  module ModuleIR
    # The only component in this experiment that knows WAT syntax.
    class WatWriter
      def self.import_field(function)
        raise Invalid, 'import function required' unless function.instance_of?(Function) && function.import
        raise Invalid, 'unsupported import ID' unless /\A[A-Za-z_][A-Za-z0-9_]*\z/.match?(function.id)
        strings = function.import.map do |value|
          '"' + value.b.bytes.map { |byte| (32..126).cover?(byte) && ![34, 92].include?(byte) ? byte.chr : format('\\%02x', byte) }.join + '"'
        end
        params = function.params.empty? ? '' : " (param #{function.params.join(' ')})"
        results = function.results.empty? ? '' : " (result #{function.results.join(' ')})"
        "(import #{strings.join(' ')} (func $#{function.id}#{params}#{results}))"
      end
      # Used at the legacy module assembly boundary during migration. The
      # memory limits have already been decided in IR; no text rewrite follows.
      def self.memory_field(memory, export_name:)
        raise Invalid, 'memory definition required' unless memory.instance_of?(Memory)
        raise Invalid, 'unsupported memory export name' unless export_name.is_a?(String) && /\A[A-Za-z_][A-Za-z0-9_]*\z/.match?(export_name)
        %((memory (export "#{export_name}") #{memory.minimum} #{memory.maximum}))
      end
      def write(program)
        @program = program
        @names = {}
        program.definitions.each_with_index do |definition, index|
          @names[[definition.kind, definition.id]] = "$n#{index}"
        end
        lines = program.definitions.sort_by { |d| d.is_a?(FunctionType) ? 0 : d.is_a?(Function) && d.import ? 1 : 2 }.map { |d| definition(d) }
        program.exports.each do |external, ref|
          kind = ref.kind == :function ? 'func' : ref.kind.to_s
          lines << "(export #{string(external)} (#{kind} #{name(ref)}))"
        end
        lines << "(start #{name(program.start)})" if program.start
        "(module\n#{lines.join("\n")}\n)\n"
      ensure
        @program = @names = nil
      end
      private
      def name(ref) = @names.fetch([ref.kind, ref.id])
      def string(bytes) = '"' + bytes.b.bytes.map { |byte| format('\\%02x', byte) }.join + '"'
      def types(tag, values) = values.empty? ? '' : "(#{tag} #{values.join(' ')})"
      def definition(item)
        id = name(Ref.new(item.kind, item.id))
        case item
        when Function
          header = "(func #{id} #{types('param', item.params)} #{types('result', item.results)}"
          if item.import
            "(import #{string(item.import[0])} #{string(item.import[1])} #{header}))"
          else
            "#{header} #{types('local', item.locals)}\n#{sequence(item.body)}\n)"
          end
        when FunctionType
          "(type #{id} (func #{types('param', item.params)} #{types('result', item.results)}))"
        when Table
          table = "(table #{id} #{item.minimum} #{item.maximum} funcref)"
          return table if item.elements.empty?
          table + "\n(elem (table #{id}) (i32.const 0) func #{item.elements.map { |ref| name(ref) }.join(' ')})"
        when Global
          type = item.mutable ? "(mut #{item.type})" : item.type
          "(global #{id} #{type} (#{item.type}.const #{item.value}))"
        when Memory then "(memory #{id} #{item.minimum} #{item.maximum})"
        when Data
          "(data (memory #{name(item.memory)}) (i32.const #{item.address}) #{string(item.bytes)})"
        else raise Invalid, 'unknown definition'
        end
      end
      def float_literal(bits, width)
        fraction_bits, exponent_bits, bias = width == 32 ? [23, 8, 127] : [52, 11, 1023]
        sign = bits[width - 1] == 1 ? '-' : ''
        fraction = bits & ((1 << fraction_bits) - 1)
        exponent = (bits >> fraction_bits) & ((1 << exponent_bits) - 1)
        if exponent == (1 << exponent_bits) - 1
          return sign + (fraction.zero? ? 'inf' : "nan:0x#{fraction.to_s(16)}")
        end
        digits = (fraction_bits + 3) / 4
        hex = (fraction << (digits * 4 - fraction_bits)).to_s(16).rjust(digits, '0')
        leading = exponent.zero? ? 0 : 1
        power = exponent.zero? ? 1 - bias : exponent - bias
        "#{sign}0x#{leading}.#{hex}p#{power}"
      end
      def sequence(instructions) = instructions.map { |i| instruction(i) }.join("\n")
      def instruction(item)
        op = item.op
        if Instruction::CONTROL.include?(op)
          middle = op == :if ? item.bodies.map { |b| sequence(b) }.join("\nelse\n") : sequence(item.bodies.fetch(0))
          "#{op} #{types('result', item.results)}\n#{middle}\nend"
        elsif op == :call_indirect
          signature, table = item.arguments
          "call_indirect #{name(table)} (type #{name(signature)})"
        elsif Instruction::FLOAT_BITS.include?(op)
          width = op == :f32_bits ? 32 : 64
          "f#{width}.const #{float_literal(item.arguments.fetch(0), width)}"
        elsif Instruction::MEMORY.key?(op)
          memory, offset, alignment = item.arguments
          "#{op.to_s.sub('_', '.')} #{name(memory)} offset=#{offset} align=#{alignment}"
        elsif Instruction::BULK_MEMORY.include?(op)
          "#{op.to_s.sub('_', '.')} #{item.arguments.map { |ref| name(ref) }.join(' ')}"
        elsif op == :data_address
          "i32.const #{@program.fetch(item.arguments.fetch(0)).address}"
        else
          mnemonic = if Instruction::INDEXED.include?(op) && op.to_s.start_with?('local_') || op.to_s.start_with?('global_', 'memory_')
            op.to_s.sub('_', '.')
          elsif Instruction::NUMERIC.include?(op) || Instruction::CONVERSIONS.key?(op)
            op.to_s.sub('_', '.')
          else
            op.to_s
          end
          arguments = item.arguments.map { |arg| arg.is_a?(Ref) ? name(arg) : arg.to_s }
          ([mnemonic] + arguments).join(' ')
        end
      end
    end
  end
end
