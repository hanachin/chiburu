# frozen_string_literal: true
require_relative 'irep_flow_ir'

module ChiburuPrototype
  module ModuleIR
    # Shared frame algorithms, independent of the text runtime template.
    class SharedFrame < IREPFlow
      SIGNATURES = {
        'vm_frame_enter'=>[{desc: :i32,self: :i64,argv: :i32,argc: :i32,lexical: :i32,block: :i64,strict: :i32},{frame: :i32,regs: :i32,pending: :i32},[:i32]],
        'vm_frame_event'=>[{desc: :i32,frame: :i32,status: :i32,value: :i64,target: :i64,at: :i32},{next: :i32},%i[i32 i32 i64 i64]],
        'vm_step'=>[{}, {}, []]
      }.transform_values { |v| v.each(&:freeze).freeze }.freeze
      attr_reader :id, :params, :locals, :results
      def initialize(id, lexical_super: false)
        raise Invalid, 'boolean lexical_super required' unless [true,false].include?(lexical_super)
        @params,@locals,@results=SIGNATURES.fetch(id) { raise Invalid, 'unknown frame helper' }
        @id=id.dup.freeze
        @origin=ModuleIR.freeze_copy({'stage'=>'shared_frame','helper'=>id})
        @nodes=case id
        when 'vm_frame_enter' then enter(lexical_super)
        when 'vm_frame_event' then event
        when 'vm_step' then step
        end.freeze
        freeze
      end
      def function
        slots=(params.keys+locals.keys).each_with_index.to_h
        Function.new(id:id,params:params.values,locals:locals.values,results:results,body:lower(locals:slots),origin:origin)
      end
      private
      def load(value,offset=0) = node(:i32_load,value,arguments:[offset,4])
      def store(base,value,offset=0,type=:i32) = node(:"#{type}_store",base,value,arguments:[offset,type == :i32 ? 4 : 8])
      def global(name) = node(:global_get,arguments:[Ref.new(:global,name)])
      def put_global(name,value) = node(:global_set,value,arguments:[Ref.new(:global,name)])
      def branch(condition,*body) = node(:if,condition,bodies:[body])
      def size
        node(:i32_add,i32(32),node(:i32_add,node(:i32_mul,load(get(:desc)),i32(8)),
          node(:i32_mul,node(:i32_add,load(get(:desc),16),i32(1)),i32(24))))
      end
      def positional = call('vm_positional_count',get(:argc))
      def enter(lexical_super)
        out=[branch(node(:i32_and,node(:i32_ge_s,get(:argc),i32(0)),node(:i32_eq,positional,i32(15))),node(:unreachable)),
          put_global('vm_depth',node(:i32_add,global('vm_depth'),i32(1))),
          branch(node(:i32_gt_u,global('vm_depth'),i32(128)),node(:unreachable)),
          set(:frame,call('alloc',size)),set(:regs,node(:i32_add,get(:frame),i32(32))),
          node(:memory_fill,get(:frame),i32(0),size),
          store(get(:frame),i32(1)),store(get(:frame),get(:regs),4),store(get(:frame),get(:lexical),8),store(get(:frame),get(:strict),12),
          set(:pending,node(:i32_add,get(:regs),node(:i32_mul,load(get(:desc)),i32(8)))),
          store(get(:frame),get(:pending),16),store(get(:frame),get(:pending),20),store(get(:frame),get(:block),24,:i64)]
        out << call('vm_lexical_super_save',get(:frame),call('vm_lexical_super_current')) if lexical_super
        count=node(:if,node(:i32_lt_u,positional,node(:i32_sub,load(get(:desc)),i32(1))),
          bodies:[[positional],[node(:i32_sub,load(get(:desc)),i32(1))]],results:[:i32])
        out+[store(get(:regs),get(:self),0,:i64),node(:memory_copy,node(:i32_add,get(:regs),i32(8)),get(:argv),node(:i32_mul,count,i32(8))),get(:frame)]
      end
      def event
        [set(:next,call('vm_unwind',*%i[desc frame status value target at].map { |n| get(n) })),
          branch(node(:i32_ge_s,get(:next),i32(0)),node(:return,get(:next),i32(0),get(:value),get(:target))),
          branch(node(:i32_eq,get(:status),i32(5)),node(:return,node(:i32_wrap_i64,get(:target)),i32(0),get(:value),get(:target))),
          branch(node(:i32_or,node(:i32_eq,get(:status),i32(6)),node(:i32_and,node(:i32_eq,get(:status),i32(2)),
            node(:i64_eq,get(:target),node(:i64_extend_i32_u,get(:frame))))),set(:status,i32(0)),set(:target,i64(0))),
          store(get(:frame),i32(0)),put_global('vm_depth',node(:i32_sub,global('vm_depth'),i32(1))),
          i32(-1),get(:status),get(:value),get(:target)]
      end
      def step
        [put_global('vm_steps',node(:i64_add,global('vm_steps'),i64(1))),
          branch(node(:i64_gt_u,global('vm_steps'),i64(1_000_000)),node(:unreachable))]
      end
    end
    class SharedFrameWatWriter < IREPFlowWatWriter
      def write(helper)
        raise Invalid, 'shared frame IR required' unless helper.is_a?(SharedFrame)
        params=helper.params.map { |n,t| "(param $#{n} #{t})" }.join(' ')
        locals=helper.locals.map { |n,t| "(local $#{n} #{t})" }.join(' ')
        result=helper.results.empty? ? '' : "(result #{helper.results.join(' ')})"
        "(func $#{helper.id} #{params} #{result} #{locals} #{write_sequence(helper.nodes)})"
      end
    end
  end
end
