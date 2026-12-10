# frozen_string_literal: true
require_relative 'shared_frame_ir'

module ChiburuPrototype
  module ModuleIR
    # Suspension metadata, child-first replay and rescue/ensure selection.
    # The stored representation contains only bound semantic nodes.
    class FrameTransfer < SharedFrame
      SIGNATURES = {
        'vm_suspend_frame'=>[{frame: :i32,id: :i32,self: :i64,argv: :i32,argc: :i32,block: :i64,lexical: :i32,strict: :i32,at: :i32,child: :i64},{p: :i32},[:i64]],
        'vm_resume'=>[{frame: :i32},{p: :i32,s: :i32,v: :i64,t: :i64},%i[i32 i64 i64]],
        'vm_unwind'=>[{desc: :i32,frame: :i32,status: :i32,value: :i64,target: :i64,at: :i32},{i: :i32,h: :i32,selected: :i32,begin: :i32,end: :i32,best: :i32,best_end: :i32,pending: :i32},[:i32]]
      }.transform_values { |v| v.each(&:freeze).freeze }.freeze
      def initialize(id, lexical_super: false, native_callbacks: false, collection_enum: false)
        raise Invalid, 'boolean lexical_super required' unless [true,false].include?(lexical_super)
        raise Invalid, 'boolean native_callbacks required' unless [true,false].include?(native_callbacks)
        raise Invalid, 'boolean collection_enum required' unless [true,false].include?(collection_enum)
        @params,@locals,@results=SIGNATURES.fetch(id) { raise Invalid, 'unknown frame transfer helper' }
        @locals={lexical_super_old: :i64,**@locals}.freeze if id == 'vm_resume' && lexical_super
        @id=id.dup.freeze
        @collection_enum=collection_enum
        @origin=ModuleIR.freeze_copy({'stage'=>'frame_transfer','helper'=>id})
        @nodes=case id
        when 'vm_suspend_frame' then suspend
        when 'vm_resume' then resume(lexical_super,native_callbacks)
        when 'vm_unwind' then unwind
        end.freeze
        freeze
      end
      private
      def load64(base,offset=0) = node(:i64_load,base,arguments:[offset,8])
      def extend(value) = node(:i64_extend_i32_u,value)
      def wrap(value) = node(:i32_wrap_i64,value)
      def child_link(child)
        node(:select,i32(0),wrap(child),node(:i32_eq,get(:frame),wrap(child)))
      end
      def tuple_store = %i[t v s].map { |n| node(:local_set,arguments:[n]) }
      def suspend
        out=[set(:p,call('alloc',i32(48))),store(get(:frame),get(:p),12),store(get(:p),child_link(get(:child)))]
        {id:4,at:8,argc:12,lexical:16,strict:20,argv:24}.each { |n,offset| out << store(get(:p),get(n),offset) }
        out+[store(get(:p),get(:block),32,:i64),store(get(:p),get(:self),40,:i64),
          put_global('vm_depth',node(:i32_sub,global('vm_depth'),i32(1))),extend(get(:frame))]
      end
      def resume(lexical_super,native_callbacks)
        out=[set(:p,load(get(:frame),12))]
        if @collection_enum
          out << branch(node(:i32_eqz,load(get(:p))),set(:v,global('vm_collection_feed_value')),
            put_global('vm_collection_feed_value',i64(0)))
        end
        out += [
          branch(node(:i32_eq,load(get(:p),4),i32(-1)),node(:return,
            call('vm_hash_iteration',load64(get(:p),40),extend(load(get(:p),24)),load64(get(:p),32),load(get(:p),16),load(get(:p),8),get(:frame)))),
          *(native_callbacks ? native_resume_dispatch : []),
          branch(load(get(:p)),call('vm_resume',load(get(:p))),*tuple_store,
            branch(node(:i32_eq,get(:s),i32(7)),store(get(:p),child_link(get(:t))),node(:return,i32(7),get(:v),extend(get(:frame))))),
          put_global('vm_resume_status',get(:s)),put_global('vm_resume_value',get(:v)),put_global('vm_resume_target',get(:t)),
          put_global('vm_replay',i32(1)),put_global('vm_resume_frame',get(:frame))]
        out << set(:lexical_super_old,call('vm_lexical_super_enter',get(:frame))) if lexical_super
        out << call('vm_exec',load(get(:p),4),load64(get(:p),40),load(get(:p),24),load(get(:p),12),load64(get(:p),32),load(get(:p),16),load(get(:p),20))
        out.concat(tuple_store+[call('vm_lexical_super_restore',get(:lexical_super_old)),get(:s),get(:v),get(:t)]) if lexical_super
        out
      end
      def native_resume_dispatch
        [branch(node(:i32_eq,load(get(:p),4),i32(-4)),node(:return,call('vm_hash_collection',load64(get(:p),32),load(get(:p),24),get(:frame)))),
          branch(node(:i32_eq,load(get(:p),4),i32(-2)),node(:return,call('vm_array_fill',load64(get(:p),40),load(get(:p),12),load64(get(:p),32),i64(0),load(get(:p),8),get(:frame),load(get(:p),16)))),
          branch(node(:i32_eq,load(get(:p),4),i32(-3)),node(:return,call('vm_native_post_resume',get(:frame))))]
      end
      def unwind
        covers=node(:i32_and,node(:i32_and,node(:i32_ge_u,get(:at),get(:begin)),node(:i32_lt_u,get(:at),get(:end))),
          node(:i32_or,node(:i32_eq,get(:status),i32(1)),node(:i32_eq,load(get(:h)),i32(1))))
        exits=node(:i32_or,node(:i32_ne,get(:status),i32(5)),node(:i32_and,
          node(:i64_ne,get(:target),extend(load(get(:h),12))),node(:i32_or,node(:i64_lt_u,get(:target),extend(get(:begin))),node(:i64_ge_u,get(:target),extend(get(:end))))))
        nearer=node(:i32_or,node(:i32_eq,get(:selected),i32(-1)),node(:i32_or,node(:i32_gt_u,get(:begin),get(:best)),
          node(:i32_and,node(:i32_eq,get(:begin),get(:best)),node(:i32_lt_u,get(:end),get(:best_end)))))
        scan=[branch(node(:i32_ge_u,get(:i),load(get(:desc),16)),node(:br,arguments:[:scan_done])),
          set(:h,node(:i32_add,load(get(:desc),12),node(:i32_mul,get(:i),i32(16)))),
          set(:begin,load(get(:h),4)),set(:end,load(get(:h),8)),
          branch(covers,branch(exits,branch(nearer,set(:selected,get(:i)),set(:best,get(:begin)),set(:best_end,get(:end))))),
          set(:i,node(:i32_add,get(:i),i32(1))),node(:br,arguments:[:scan])]
        [set(:selected,i32(-1)),node(:block,arguments:[:scan_done],bodies:[[node(:loop,arguments:[:scan],bodies:[scan])]]),
          branch(node(:i32_eq,get(:selected),i32(-1)),node(:return,i32(-1))),
          set(:pending,node(:i32_add,load(get(:frame),16),node(:i32_mul,node(:i32_add,get(:selected),i32(1)),i32(24)))),
          store(get(:pending),get(:status)),store(get(:pending),get(:value),8,:i64),store(get(:pending),get(:target),16,:i64),
          store(get(:frame),get(:pending),20),load(node(:i32_add,load(get(:desc),12),node(:i32_mul,get(:selected),i32(16))),12)]
      end
    end
  end
end
