# frozen_string_literal: true
require_relative 'irep_body_ir'

module ChiburuPrototype
  module ModuleIR
    # Function envelope. All addresses/options are bound at construction; no
    # generator, WAT, or template callback is retained. Helpers still own the
    # frame allocation and rescue/ensure unwinding algorithms.
    class IREPFrame < IREPFlow
      PARAMS = {id: :i32, self: :i64, argv: :i32, argc: :i32, block: :i64, lexical: :i32, strict: :i32}.freeze
      LOCALS = {desc: :i32, frame: :i32, regs: :i32, pc: :i32, at: :i32,
        row: :i32, op: :i32, a: :i32, b: :i32, c: :i32, status: :i32,
        value: :i64, target: :i64, pending: :i32, next: :i32, scratch: :i32, hash_literal: :i64}.freeze
      SLOTS = (PARAMS.keys + LOCALS.keys).each_with_index.to_h.freeze
      attr_reader :records, :instruction_count, :continuation, :full_direct, :outlined,
        :entry, :guard, :event, :body
      def initialize(records:, instruction_count:, continuation:, full_direct:, body: nil, outlined: false)
        [records,instruction_count].each { |n| raise Invalid, 'invalid frame binding' unless n.is_a?(Integer) && (0...2**32).cover?(n) }
        [continuation,full_direct,outlined].each { |v| raise Invalid, 'boolean frame option required' unless v == true || v == false }
        raise Invalid, 'structured body required' unless body.nil? || body.instance_of?(IREPBody)
        raise Invalid, 'frame/body instruction count mismatch' if body && body.control.instructions.size != instruction_count
        @records,@instruction_count,@continuation,@full_direct,@body,@outlined=records,instruction_count,continuation,full_direct,body,outlined
        @origin=ModuleIR.freeze_copy({'stage'=>'irep_frame'})
        @entry=build_entry.freeze; @guard=build_guard.freeze; @event=build_event.freeze
        freeze
      end
      def function(id:)
        session=defined?(AssemblyRenderSession) && Thread.current[AssemblyRenderSession::KEY]
        return session.function(self,id) { build_function(id:id) } if session && frozen?
        build_function(id:id)
      end
      private def build_function(id:)
        raise Invalid, 'function requires structured dispatch body' unless body
        memory=Ref.new(:memory,'linear_memory')
        lower=lambda { |nodes,labels=[]| nodes.flat_map { |n| lower_node(n,SLOTS,nil,memory,0,labels) } }
        dispatch=lower.call(guard)+body.lower(locals:SLOTS,event_depth:0,run_depth:1)
        loop_body=[Instruction.new(:block,bodies:[dispatch])]+lower.call(event,[:run])
        Function.new(id:id,params:PARAMS.values,locals:LOCALS.values,results:%i[i32 i64 i64],
          body:lower.call(entry)+[Instruction.new(:loop,bodies:[loop_body]),Instruction.new(:unreachable)],origin:origin)
      end
      private
      def load32(value,offset=0) = node(:i32_load,value,arguments:[offset,4])
      def global(name) = node(:global_get,arguments:[Ref.new(:global,name)])
      def put_global(name,value) = node(:global_set,value,arguments:[Ref.new(:global,name)])
      def increment(name,type)
        put_global(name,node(:"#{type}_add",global(name),node(:"#{type}_const",arguments:[1])))
      end
      def descriptor
        [set(:desc,node(:i32_add,i32(records),node(:i32_mul,get(:id),i32(32)))),
         node(:if,node(:i32_eqz,node(:i32_and,load32(get(:desc),28),i32(126))),bodies:[[
           call('vm_promote_keywords',get(:argv),get(:argc)),node(:local_set,arguments:[:argc]),node(:local_set,arguments:[:argv])]])]
      end
      def registers
        [set(:regs,node(:i32_add,get(:frame),i32(32))),set(:pending,load32(get(:frame),20))]
      end
      def build_entry
        count=[[18,31],[13,31],[12,1],[7,31]].map { |shift,mask| node(:i32_and,node(:i32_shr_u,load32(get(:desc),28),i32(shift)),i32(mask)) }.reduce { |a,b| node(:i32_add,a,b) }
        expand=node(:if,node(:i32_and,node(:i32_eqz,get(:strict)),node(:i32_eq,call('vm_positional_count',get(:argc)),i32(1))),bodies:[[
          node(:if,node(:i32_gt_u,count,i32(1)),bodies:[[
            node(:if,node(:i32_eq,call('vm_kind',node(:i64_load,get(:argv),arguments:[0,8])),i32(2)),bodies:[[
              set(:value,node(:i64_load,get(:argv),arguments:[0,8])),
              set(:argc,load32(node(:i32_wrap_i64,get(:value)),32)),set(:argv,call('vm_array_data',get(:value)))
            ]])
          ]])
        ]])
        fresh=descriptor+[expand,set(:frame,call('vm_frame_enter',*%i[desc self argv argc lexical block strict].map { |n| get(n) }))]+registers
        setup=if continuation
          resume=[set(:frame,global('vm_resume_frame')),put_global('vm_resume_frame',i32(0))]+descriptor+registers+[
            set(:pc,load32(load32(get(:frame),12),8)),node(:i32_store,get(:frame),get(:strict),arguments:[12,4]),increment('vm_depth',:i32)]
          [node(:if,global('vm_resume_frame'),bodies:[resume,fresh])]
        else
          fresh
        end
        [increment('vm_aot_calls',:i64)]+setup+[call('vm_backref_frame_enter',get(:frame),get(:lexical))]
      end
      def build_guard
        bound=full_direct ? i32(instruction_count) : load32(get(:desc),4)
        [node(:if,node(:i32_ge_u,get(:pc),bound),bodies:[[node(:unreachable)]]),increment('vm_steps',:i64),
         node(:if,node(:i64_gt_u,global('vm_steps'),i64(1_000_000)),bodies:[[node(:unreachable)]])]
      end
      def build_event
        out=[]
        if outlined
          out << call('vm_aot_finish_event',*%i[desc frame status value target id self argv argc block lexical strict at].map { |n| get(n) })
          out.concat(%i[next target value status].map { |n| node(:local_set,arguments:[n]) })
        else
          if continuation
            out << node(:if,node(:i32_eq,get(:status),i32(7)),bodies:[[
              node(:return,i32(7),get(:value),call('vm_suspend_frame',*%i[frame id self argv argc block lexical strict at target].map { |n| get(n) }))]])
          end
          out << call('vm_frame_event',*%i[desc frame status value target at].map { |n| get(n) })
          out.concat(%i[target value status next].map { |n| node(:local_set,arguments:[n]) })
        end
        out << node(:if,node(:i32_ge_s,get(:next),i32(0)),bodies:[[
          set(:pc,get(:next)),set(:pending,load32(get(:frame),20)),node(:br,arguments:[:run])]])
        out << node(:return,get(:status),get(:value),get(:target))
        out
      end
    end

    # Boundary adapter for the remaining text module assembler. Legacy site
    # bodies may be supplied here, but can never enter IREPFrame/Function IR.
    class IREPFrameWatWriter < IREPFlowWatWriter
      def write(frame,id:,cases: nil)
        raise Invalid, 'frame IR required' unless frame.instance_of?(IREPFrame)
        raise Invalid, 'invalid function ID' unless /\A[A-Za-z_][A-Za-z0-9_]*\z/.match?(id)
        cases ||= IREPBodyWatWriter.new.write(frame.body)
        params=IREPFrame::PARAMS.map { |n,t| "(param $#{n} #{t})" }.join(' ')
        locals=IREPFrame::LOCALS.map { |n,t| "(local $#{n} #{t})" }.join(' ')
        "(func $#{id} #{params} (result i32 i64 i64)\n #{locals}\n #{write_sequence(frame.entry)}\n (loop $run (block $event #{write_sequence(frame.guard)}\n#{cases}\n unreachable)\n#{write_sequence(frame.event)}) unreachable)\n"
      end
    end
  end
end
