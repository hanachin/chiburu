# frozen_string_literal: true
require_relative 'compilation_ir'

module ChiburuPrototype
  module EmissionIR
    BYTE_ESCAPES = Array.new(256) { |byte| format('\\%02x', byte).freeze }.freeze
    def self.escape_bytes(bytes)
      output = String.new(capacity: bytes.bytesize * 3)
      bytes.each_byte { |byte| output << BYTE_ESCAPES[byte] }
      output
    end
    # Small first lowering domain: data addresses, constants and direct calls.
    # Calls retain unknown effects. This is not a whole-program effect proof.
    class DataSegment
      attr_reader :id, :address, :bytes
      def initialize(id, address, bytes)
        @id = id.freeze
        @address = Integer(address)
        @bytes = bytes.b.dup.freeze
        encoded = EmissionIR.escape_bytes(@bytes)
        @wat = %( (data (i32.const #{@address}) "#{encoded}")).freeze
        freeze
      end
      def to_wat = @wat
    end

    class Expression
      attr_reader :id, :op, :operands, :data
      def initialize(id, op, operands, data: nil)
        @id, @op = id.freeze, op.freeze
        @operands = operands.map { |v| v.is_a?(String) ? v.dup.freeze : v }.freeze
        @data = data
        @wat = case op
               when 'i32.const' then "(i32.const #{Integer(operands.fetch(0))})"
               when 'data.address' then "(i32.const #{data.address})"
               when 'call'
                 target, *args = operands
                 raise ArgumentError, 'unsupported function name' unless /\A\$[a-zA-Z_][a-zA-Z0-9_]*\z/.match?(target)
                 "(call #{target} #{args.map(&:to_wat).join(' ')})"
               else raise ArgumentError, "unsupported IR operation #{op}"
               end.freeze
        freeze
      end
      def to_wat = @wat
    end

    class Document
      attr_reader :graph
      def initialize
        @graph = CompilationIR.new
        @data = []
        @expressions = []
        @roots = []
      end
      def data = @data.dup.freeze
      def roots = @roots.dup.freeze
      def add_data(address, bytes)
        node = DataSegment.new("emission:data:#{@data.length}", address, bytes)
        @data << node
        @graph.put(node.id, kind: 'emission_data', payload: {'address' => address, 'hex' => bytes.b.unpack1('H*')})
        node
      end
      def expression(op, operands = [], data: nil, origin: nil)
        node = Expression.new("emission:expr:#{@expressions.length}", op, operands, data: data)
        @expressions << node
        @graph.put(node.id, kind: 'emission_expression', payload: {
          'op' => op, 'operands' => operands.map { |v| v.is_a?(Expression) ? v.id : v },
          'effect' => op == 'call' ? 'unknown' : 'none',
          'data' => data&.id, 'origin' => origin
        })
        operands.grep(Expression).each { |arg| @graph.connect(node.id, arg.id, kind: 'value_dependency') }
        @graph.connect(node.id, data.id, kind: 'data_dependency') if data
        node
      end
      def text(segment, origin:)
        address = expression('data.address', data: segment)
        length = expression('i32.const', [segment.bytes.bytesize])
        call = expression('call', ['$vm_text', address, length], origin: origin)
        @roots << {'id' => call.id, 'origin' => origin}.freeze
        call
      end
      def backward_slice(id)
        ids = @graph.reachable([id])
        all = @graph.nodes
        {'criterion' => id, 'nodes' => ids.to_h { |key| [key, all.fetch(key)] },
         'scope' => 'expression operands and data only; call effects and caller control flow unresolved',
         'deletion_authority' => false}
      end
      def summary
        {'data_segments' => @data.size, 'expressions' => @expressions.size,
         'text_expressions' => @roots.size, 'deletion_authority' => false}
      end
    end
  end
end
