# frozen_string_literal: true
require_relative 'module_ir'; require_relative 'irep_operand_ir'

module ChiburuPrototype
  module ModuleIR
    # Bound control operations. Local slots and enclosing event labels are
    # resolved when embedding in a function, never by substituting WAT text.
    class IREPFlow
      SUPPORTED = %w[JMP JMPNIL JMPIF JMPNOT JMPUW RETURN RETSELF RETNIL RETTRUE RETFALSE RETURN_BLK BREAK].freeze
      LOCAL_TYPES = {regs: :i32, self: :i64, pc: :i32, status: :i32,
        target: :i64, value: :i64, strict: :i32, lexical: :i32, frame: :i32}.freeze
      Node = Struct.new(:op, :arguments, :children, :bodies, :results, keyword_init: true) do
        def initialize(**args)
          super
          arguments.freeze; children.freeze; bodies.each(&:freeze); bodies.freeze; results.freeze
          freeze
        end
      end
      attr_reader :opcode, :operands, :origin, :nodes
      def self.supported?(op) = SUPPORTED.include?(op)
      def initialize(opcode, operands, origin: {})
        raise Invalid, 'unsupported flow operation' unless self.class.supported?(opcode)
        raise Invalid, 'invalid flow operands' unless operands.size == 3 && operands.all? { |n| IREPOperand.valid?(n) }
        @opcode, @operands, @origin = opcode.dup.freeze, operands.dup.freeze, ModuleIR.freeze_copy(origin)
        @nodes = build.freeze
        freeze
      end
      def lower(locals:, event_depth: nil, memory: Ref.new(:memory, 'linear_memory'))
        raise Invalid, 'invalid event depth' unless event_depth.nil? || (event_depth.is_a?(Integer) && event_depth >= 0)
        nodes.flat_map { |node| lower_node(node, locals, event_depth, memory, 0) }
      end
      # These are continuation-placement properties, not a purity proof.
      # Memory traps and Ruby effects must be modeled separately before DCE.
      def continuation_effects
        effects={replay:false,status:false,position:false,transfer:false,call:false,run:false}
        visit = lambda do |entry|
          effects[:replay]=true if entry.op == :global_get && entry.arguments.first.id == 'vm_replay'
          effects[:status]=true if entry.op == :local_set && entry.arguments == [:status]
          effects[:position]=true if %i[local_get local_set].include?(entry.op) && %i[pc at].include?(entry.arguments.first)
          effects[:transfer]=true if %i[br br_if br_table return unreachable].include?(entry.op)
          effects[:call]=true if entry.op == :call
          entry.children.each(&visit)
          entry.bodies.each { |body| body.each(&visit) }
        end
        nodes.each(&visit)
        effects.freeze
      end
      private
      def node(op, *children, arguments: [], bodies: [], results: [])
        Node.new(op:op, arguments:arguments, children:children, bodies:bodies, results:results)
      end
      def i32(value) = value.instance_of?(IREPOperand) ? get(value.name) : node(:i32_const, arguments:[value])
      def i64(value) = node(:i64_const, arguments:[value])
      def get(name) = node(:local_get, arguments:[name])
      def set(name, value) = node(:local_set, value, arguments:[name])
      def call(name, *args) = node(:call, *args, arguments:[Ref.new(:function,name)])
      def reg(index)
        node(:i64_load, node(:i32_add,get(:regs),node(:i32_mul,i32(index),i32(8))), arguments:[0,8])
      end
      def build
        a,b = operands
        case opcode
        when 'JMP' then [set(:pc,i32(a))]
        when 'JMPNIL','JMPIF','JMPNOT'
          condition = opcode == 'JMPNIL' ? node(:i64_eqz,reg(a)) : call('false_value',reg(a))
          condition = node(:i32_eqz,condition) if opcode == 'JMPIF'
          [node(:if,condition,bodies:[[set(:pc,i32(b))]])]
        when 'JMPUW'
          [set(:status,i32(5)),set(:target,node(:i64_extend_i32_u,i32(a))),node(:br,arguments:[:event])]
        else
          value = case opcode
          when 'RETURN','RETURN_BLK','BREAK' then reg(a)
          when 'RETSELF' then get(:self)
          else i64({'RETNIL'=>0,'RETTRUE'=>6,'RETFALSE'=>2}.fetch(opcode))
          end
          status = {'RETURN_BLK'=>2,'BREAK'=>3}.fetch(opcode,6)
          out = [set(:value,value),set(:status,i32(status))]
          if opcode == 'RETURN_BLK'
            target = node(:if,node(:i32_or,get(:strict),node(:i32_eqz,get(:lexical))),
              bodies:[[get(:frame)],[call('vm_lexical_root',get(:lexical))]],results:[:i32])
            out << set(:target,node(:i64_extend_i32_u,target))
          end
          out << node(:br,arguments:[:event])
        end
      end
      def lower_node(node, locals, event_depth, memory, nesting, labels = [])
        arguments = case node.op
        when :local_get,:local_set
          index = locals.fetch(node.arguments.first) { raise Invalid, "missing local #{node.arguments.first}" }
          raise Invalid, 'invalid local index' unless index.is_a?(Integer) && index >= 0
          [index]
        when :br,:br_if
          if node.arguments.first == :event
            raise Invalid, 'missing event label' if event_depth.nil?
            [event_depth + nesting]
          else
            depth=labels.index(node.arguments.first)
            raise Invalid, 'unknown branch label' unless depth
            [depth]
          end
        when :loop,:block then []
        when *Instruction::MEMORY.keys then [memory,*node.arguments]
        when :memory_copy then [memory,memory]
        when :memory_fill then [memory]
        else node.arguments
        end
        children = node.children.flat_map { |child| lower_node(child,locals,event_depth,memory,nesting,labels) }
        bodies = node.bodies.map { |body| body.flat_map { |child| lower_node(child,locals,event_depth,memory,nesting+1,[node.arguments.first,*labels]) } }
        children + [Instruction.new(node.op,arguments:arguments,bodies:bodies,results:node.results,origin:origin)]
      end
    end

    # Temporary folded writer for the remaining legacy function assembler.
    class IREPFlowWatWriter
      def write(flow)
        raise Invalid, 'bound IREP flow required' unless flow.is_a?(IREPFlow)
        parts = flow.nodes.map { |node| write_node(node) }
        # Preserve the old writer's empty optional return-target field.
        parts.insert(2,'') if %w[RETURN RETSELF RETNIL RETTRUE RETFALSE BREAK].include?(flow.opcode)
        parts.join(' ')
      end
      private
      def write_node(node)
        op = node.op == :br_if ? 'br_if' : node.op.to_s.sub('_','.')
        arguments = case node.op
        when :local_get,:local_set,:br,:br_if,:loop,:block then node.arguments.map { |name| "$#{name}" }
        when :call,:global_get,:global_set then node.arguments.map { |ref| "$#{ref.id}" }
        when *Instruction::MEMORY.keys then node.arguments.first.zero? ? [] : ["offset=#{node.arguments.first}"]
        else node.arguments.map(&:to_s)
        end
        parts = [op,*arguments]
        parts << "(result #{node.results.join(' ')})" unless node.results.empty?
        parts.concat(node.children.map { |child| write_node(child) })
        node.bodies.each_with_index do |body,index|
          parts << if %i[loop block].include?(node.op)
            write_sequence(body)
          else
            "(#{index.zero? ? 'then' : 'else'} #{write_sequence(body)})"
          end
        end
        '(' + parts.join(' ') + ')'
      end
      def write_sequence(nodes) = nodes.map { |child| write_node(child) }.join(' ')
    end
  end
end
