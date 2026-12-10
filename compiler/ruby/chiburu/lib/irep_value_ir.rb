# frozen_string_literal: true
require_relative 'module_ir'; require_relative 'irep_operand_ir'
module ChiburuPrototype
  module ModuleIR
    # Bound IREP value operations. Neither operands nor bodies contain WAT.
    class IREPValue
      SUPPORTED = (%w[NOP DEBUG STOP MOVE LOADSELF LOADNIL LOADTRUE LOADFALSE LOADI__1 LOADI8 LOADINEG LOADI16 LOADI32 LOADL LOADSYM] + (0..7).map { |n| "LOADI_#{n}" }).freeze
      class Expression
        attr_reader :operation, :children
        def initialize(op, arguments, children, origin)
          @operation = Instruction.new(op, arguments: arguments, origin: origin)
          @children = children.freeze
          freeze
        end
        def lower = children.flat_map(&:lower) + [operation]
      end
      attr_reader :opcode, :operands, :origin
      def self.supported?(opcode) = SUPPORTED.include?(opcode)
      def initialize(opcode, operands, origin: {})
        raise Invalid, 'unsupported value operation' unless self.class.supported?(opcode)
        raise Invalid, 'invalid value operands' unless operands.size == 3 && operands.all? { |n| IREPOperand.valid?(n) }
        @opcode, @operands, @origin = opcode.dup.freeze, operands.dup.freeze, ModuleIR.freeze_copy(origin)
        freeze
      end
      def expression
        return @bound_expression if instance_variable_defined?(:@bound_expression)
        return nil if %w[NOP DEBUG STOP].include?(opcode)
        a, b, c = operands
        value = case opcode
        when 'MOVE' then load(:i64_load, address(b))
        when 'LOADSELF' then local(1)
        when 'LOADNIL' then constant(:i64, 0)
        when 'LOADTRUE' then constant(:i64, 6)
        when 'LOADFALSE' then constant(:i64, 2)
        when 'LOADI__1' then constant(:i64, -7)
        when /\ALOADI_([0-7])\z/ then constant(:i64, Regexp.last_match(1).to_i * 8 + 1)
        when 'LOADI8', 'LOADINEG', 'LOADI16', 'LOADI32'
          number = case opcode
          when 'LOADI16' then expr(:i32_shr_s, expr(:i32_shl, constant(:i32,b), constant(:i32,16)), constant(:i32,16))
          when 'LOADI32' then expr(:i32_or, expr(:i32_shl, constant(:i32,b), constant(:i32,16)), constant(:i32,c))
          when 'LOADINEG' then expr(:i32_sub, constant(:i32,0), constant(:i32,b))
          else constant(:i32,b)
          end
          expr(:i64_or, expr(:i64_shl, expr(:i64_extend_i32_s,number), constant(:i64,3)), constant(:i64,1))
        when 'LOADL'
          pool = load(:i32_load, local(2), offset:20)
          load(:i64_load, load(:i32_load, expr(:i32_add,pool,expr(:i32_mul,constant(:i32,b),constant(:i32,8)))))
        when 'LOADSYM'
          symbols = load(:i32_load,local(2),offset:24)
          symbol = load(:i32_load,expr(:i32_add,symbols,expr(:i32_mul,constant(:i32,b),constant(:i32,4))))
          expr(:i64_or,expr(:i64_shl,expr(:i64_extend_i32_u,symbol),constant(:i64,3)),constant(:i64,3))
        end
        Expression.new(:i64_store,[Ref.new(:memory,'linear_memory'),0,8],[address(a),value],origin)
      end
      def lower = expression&.lower || []
      def with_expression(tree)
        raise Invalid,'typed value expression required' unless tree.instance_of?(Expression)
        copy=dup
        copy.instance_variable_set(:@bound_expression,tree)
        copy.freeze
      end
      private
      def expr(op, *children) = Expression.new(op,[],children,origin)
      def constant(type, n) = type == :i32 && n.instance_of?(IREPOperand) ? local(3+IREPOperand::NAMES.index(n.name)) : Expression.new(:"#{type}_const",[n],[],origin)
      def local(index) = Expression.new(:local_get,[index],[],origin)
      def load(op, address, offset:0)
        Expression.new(op,[Ref.new(:memory,'linear_memory'),offset,Instruction::MEMORY.fetch(op)[1]],[address],origin)
      end
      def address(index) = expr(:i32_add,local(0),expr(:i32_mul,constant(:i32,index),constant(:i32,8)))
    end

    # Folded syntax for the legacy assembler; the same expression tree lowers
    # directly to ModuleIR instructions for the new module backend.
    class IREPValueWatWriter
      LOCALS = %w[regs self desc a b c].freeze
      def write(value)
        raise Invalid, 'bound IREP value required' unless value.instance_of?(IREPValue)
        tree = value.expression
        tree ? expression(tree) : ''
      end
      private
      def expression(tree)
        instruction = tree.operation
        op, arguments = instruction.op, instruction.arguments
        immediate = if op == :local_get
          ["$#{LOCALS.fetch(arguments.first)}"]
        elsif Instruction::MEMORY.key?(op)
          memory, offset, alignment = arguments
          raise Invalid, 'legacy register memory mismatch' unless memory.id == 'linear_memory' && alignment == Instruction::MEMORY.fetch(op)[1]
          offset.zero? ? [] : ["offset=#{offset}"]
        else arguments.map(&:to_s)
        end
        '(' + ([op.to_s.sub('_','.')] + immediate + tree.children.map { |child| expression(child) }).join(' ') + ')'
      end
    end
  end
end
