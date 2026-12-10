# frozen_string_literal: true
require_relative 'irep_frame_ir'
require_relative 'shared_frame_ir'
module ChiburuPrototype
  module ModuleIR
    # Interpreter envelope. Opcode handlers remain a separate emission boundary.
    # Addresses and execution modes are bound before emission; no WAT is stored.
    class VMInterpreter < IREPFrame
      attr_reader :method_aot
      def initialize(records:, continuation:, method_aot:, reference_backtrace: false)
        raise Invalid, 'invalid records address' unless records.is_a?(Integer) && (0...2**32).cover?(records)
        [continuation,method_aot].each { |v| raise Invalid, 'boolean interpreter mode required' unless v==true || v==false }
        @records,@continuation,@method_aot=records,continuation,method_aot
        @reference_backtrace=reference_backtrace
        @origin=ModuleIR.freeze_copy({'stage'=>'vm_interpreter'})
        @entry=build_entry.freeze;@guard=build_guard.freeze;@event=build_event.freeze
        freeze
      end
      # Typed handlers use the same named locals and enclosing run/event labels.
      def function(id:,handlers:,dispatch: [])
        raise Invalid, 'structured handlers required' unless (handlers+dispatch).all? { |n| n.instance_of?(IREPFlow::Node) }
        memory=Ref.new(:memory,'linear_memory')
        lower=lambda { |nodes,labels=[]| nodes.flat_map { |n| lower_node(n,SLOTS,labels.index(:event),memory,0,labels) } }
        run=[Instruction.new(:block,bodies:[lower.call(guard+handlers,[:event,:run])+[Instruction.new(:unreachable)]])]+lower.call(event,[:run])
        Function.new(id:id,params:PARAMS.values,locals:LOCALS.values,results:%i[i32 i64 i64],
          body:lower.call(dispatch+entry)+[Instruction.new(:loop,bodies:[run]),Instruction.new(:unreachable)],origin:origin)
      end
      private
      def store(base,value,offset=0,type=:i32) = node(:"#{type}_store",base,value,arguments:[offset,type==:i32 ? 4 : 8])
      def branch(condition,*body) = node(:if,condition,bodies:[body])
      def build_entry
        # The AOT envelope already defines the shared-entry and resume protocol.
        common=super.drop(1) # The interpreter never increments vm_aot_calls.
        return common if method_aot
        # Preserve the VM's allocation-before-array-expansion order.
        allocation=SharedFrame.new('vm_frame_enter',lexical_super:continuation).nodes[0...-1]
        fresh=allocation[0...3]+descriptor+allocation[3...-2]
        count=[[18,31],[13,31],[12,1],[7,31]].map { |shift,mask| node(:i32_and,node(:i32_shr_u,load32(get(:desc),28),i32(shift)),i32(mask)) }.reduce { |a,b| node(:i32_add,a,b) }
        fresh << branch(node(:i32_and,node(:i32_eqz,get(:strict)),node(:i32_eq,call('vm_positional_count',get(:argc)),i32(1))),
          branch(node(:i32_gt_u,count,i32(1)),branch(node(:i32_eq,call('vm_kind',node(:i64_load,get(:argv),arguments:[0,8])),i32(2)),
            set(:value,node(:i64_load,get(:argv),arguments:[0,8])),set(:argc,load32(node(:i32_wrap_i64,get(:value)),32)),set(:argv,call('vm_array_data',get(:value))))))
        fresh.concat(allocation[-2..])
        setup=continuation ? [node(:if,global('vm_resume_frame'),bodies:[common.first.bodies.first,fresh])] : fresh
        setup << call('vm_backref_frame_enter',get(:frame),get(:lexical))
        setup << call('wit_trace_enter',get(:id)) if @reference_backtrace
        setup
      end
      def build_guard
        [branch(node(:i32_ge_u,get(:pc),load32(get(:desc),4)),node(:unreachable)),increment('vm_steps',:i64),increment('vm_fallback_steps',:i64),
          branch(node(:i64_gt_u,global('vm_steps'),i64(1_000_000)),node(:unreachable)),set(:at,get(:pc)),
          *(@reference_backtrace ? [call('wit_trace_position',get(:at))] : []),
          set(:row,node(:i32_add,load32(get(:desc),8),node(:i32_mul,get(:pc),i32(16)))),set(:pc,node(:i32_add,get(:pc),i32(1))),
          *{op:0,a:4,b:8,c:12}.map { |name,offset| set(name,load32(get(:row),offset)) }]
      end
      def build_event
        return super if method_aot
        out=[]
        out << branch(node(:i32_eq,get(:status),i32(1)),call('wit_trace_capture',get(:value))) if @reference_backtrace
        out << branch(node(:i32_eq,get(:status),i32(7)),node(:return,i32(7),get(:value),call('vm_suspend_frame',*%i[frame id self argv argc block lexical strict at target].map { |n| get(n) }))) if continuation
        out+[set(:next,call('vm_unwind',*%i[desc frame status value target at].map { |n| get(n) })),
          branch(node(:i32_ge_s,get(:next),i32(0)),set(:pc,get(:next)),set(:pending,load32(get(:frame),20)),set(:status,i32(0)),node(:br,arguments:[:run])),
          branch(node(:i32_eq,get(:status),i32(5)),set(:pc,node(:i32_wrap_i64,get(:target))),set(:status,i32(0)),node(:br,arguments:[:run])),
          branch(node(:i32_or,node(:i32_eq,get(:status),i32(6)),node(:i32_and,node(:i32_eq,get(:status),i32(2)),node(:i64_eq,get(:target),node(:i64_extend_i32_u,get(:frame))))),set(:status,i32(0)),set(:target,i64(0))),
          store(get(:frame),i32(0)),put_global('vm_depth',node(:i32_sub,global('vm_depth'),i32(1))),node(:return,get(:status),get(:value),get(:target))]
      end
    end
    class VMInterpreterWatWriter < IREPFlowWatWriter
      def write(frame,id:'vm_exec',handlers:'{{handlers}}',dispatch:'{{aot_dispatch}}')
        raise Invalid, 'interpreter IR required' unless frame.instance_of?(VMInterpreter)
        raise Invalid, 'invalid function ID' unless /\A[A-Za-z_][A-Za-z0-9_]*\z/.match?(id)
        params=IREPFrame::PARAMS.map { |n,t| "(param $#{n} #{t})" }.join(' ')
        locals=IREPFrame::LOCALS.map { |n,t| "(local $#{n} #{t})" }.join(' ')
        "(func $#{id} #{params} (result i32 i64 i64) #{locals}\n#{dispatch}\n#{write_sequence(frame.entry)}\n(loop $run (block $event #{write_sequence(frame.guard)}\n#{handlers}\nunreachable)\n#{write_sequence(frame.event)}) unreachable)\n"
      end
    end
  end
end
