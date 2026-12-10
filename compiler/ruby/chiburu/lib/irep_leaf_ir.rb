# frozen_string_literal: true
require_relative 'irep_flow_ir'
module ChiburuPrototype
  module ModuleIR
    # The zero-argument literal-only fast path has no frame or VM registers.
    class IREPLeaf < IREPFlow
      attr_reader :register_count, :function_id
      def initialize(record,records:,argument_error_class:)
        @register_count=record.fetch('nregs');id=record.fetch('id')
        raise Invalid,'invalid leaf binding' unless [register_count,id,records,argument_error_class].all? { |n| n.is_a?(Integer) && (0...2**32).cover?(n) } && register_count>0
        @function_id="vm_aot_#{id}".freeze
        @origin=ModuleIR.freeze_copy({'stage'=>'irep_leaf','irep_id'=>id})
        instructions=record.fetch('instructions')
        raise Invalid,'invalid leaf envelope' unless instructions.first['op']=='ENTER' && instructions.first['args']==[0] && instructions.last['op']=='RETURN'
        @nodes=[node(:global_set,node(:i64_add,node(:global_get,arguments:[Ref.new(:global,'vm_aot_calls')]),i64(1)),arguments:[Ref.new(:global,'vm_aot_calls')]),
          node(:if,get(:argc),bodies:[[node(:return,i32(1),call('vm_error',i32(argument_error_class)),i64(0))]])]
        assigned=[]
        instructions[1...-1].each do |ins|
          op=ins.fetch('op');a,b=ins.fetch('args');slot=slot(a)
          value=case op
          when 'STRING'
            raise Invalid,'invalid string index' unless b.is_a?(Integer) && b>=0
            call('vm_string',i32(records+id*32),i32(b))
          when 'MOVE'
            raise Invalid,'uninitialized leaf register' unless assigned.include?(b)
            get(slot(b))
          when 'LOADNIL' then i64(0)
          when 'LOADTRUE' then i64(6)
          when 'LOADFALSE' then i64(2)
          when 'LOADI8'
            raise Invalid,'invalid leaf integer' unless b.is_a?(Integer) && (-128..255).cover?(b)
            i64(b*8+1)
          when /\ALOADI_([0-7])\z/ then i64(Regexp.last_match(1).to_i*8+1)
          else raise Invalid,"unsupported leaf opcode #{op}"
          end
          @nodes<<set(slot,value);assigned<<a
        end
        result=instructions.last.fetch('args').first
        raise Invalid,'undefined leaf return' unless assigned.include?(result)
        @nodes.concat([node(:return,i32(0),get(slot(result)),i64(0)),node(:unreachable)]).freeze
        freeze
      end
      def function
        locals=[:self,:argc,*register_count.times.map { |n| slot(n) }].each_with_index.to_h
        Function.new(id:function_id,params:%i[i64 i32],results:%i[i32 i64 i64],locals:Array.new(register_count,:i64),body:lower(locals:locals),origin:origin)
      end
      private
      def slot(index)
        raise Invalid,'invalid leaf register' unless index.is_a?(Integer) && (0...register_count).cover?(index)
        :"a#{index}"
      end
    end
    class IREPLeafWatWriter < IREPFlowWatWriter
      def write(leaf)
        raise Invalid,'leaf IR required' unless leaf.instance_of?(IREPLeaf)
        locals=leaf.register_count.times.map { |n| "(local $a#{n} i64)" }.join(' ')
        "(func $#{leaf.function_id} (param $self i64) (param $argc i32) (result i32 i64 i64) #{locals} #{write_sequence(leaf.nodes)})"
      end
    end
  end
end
