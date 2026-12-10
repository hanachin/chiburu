# frozen_string_literal: true
require_relative 'shared_frame_ir'
module ChiburuPrototype
  module ModuleIR
    class ExceptionRuntime < SharedFrame
      BINDINGS=%i[frozen_error_class uncaught_throw_class argument_error_class name_error_class method_error_class to_s_symbol runtime_error_class exception_class type_error_class call_symbol].freeze
      SIGNATURES={
        'vm_exception_new'=>[{class: :i32,message: :i64,explicit: :i32,name: :i64,args: :i64},{p: :i32},[:i64]],
        'vm_exception_initialize'=>[{self: :i64,argv: :i32,argc: :i32},{v: :i64,p: :i32,max: :i32},%i[i32 i64 i64]],
        'vm_exception_inspect'=>[{self: :i64},{p: :i32,name: :i64,message: :i64,out: :i32,n: :i32,m: :i32},[:i64]],
        'vm_exception_equal'=>[{self: :i64,other: :i64},{},[:i64]],
        'vm_missing_exception_reason'=>[{name: :i32,argv: :i32,argc: :i32,receiver: :i64,reason: :i32},{args: :i64,n: :i32,class: :i32},[:i64]],
        'vm_missing_exception'=>[{name: :i32,argv: :i32,argc: :i32,receiver: :i64},{},[:i64]],
        'vm_name_error'=>[{name: :i32},{},[:i64]],
        'vm_raise'=>[{argv: :i32,argc: :i32,parent: :i32},{v: :i64,kind: :i32,class: :i32,message: :i64,pending: :i32},%i[i32 i64 i64]],
        'vm_tag_same'=>[{a: :i64,b: :i64},{},[:i32]],
        'vm_catch'=>[{argv: :i32,argc: :i32,block: :i64,parent: :i32},{frame: :i32,tag: :i64,s: :i32,v: :i64,t: :i64},%i[i32 i64 i64]],
        'vm_throw'=>[{argv: :i32,argc: :i32},{tag: :i64,value: :i64,frame: :i32,text: :i64,s: :i32,t: :i64,p: :i32,n: :i32},%i[i32 i64 i64]],
        'vm_throw_message'=>[{tag: :i64},{s: :i32,text: :i64,t: :i64,p: :i32,n: :i32},[:i64]]
      }.transform_values { |v| v.each(&:freeze).freeze }.freeze
      def self.globals = [Global.new(id:'vm_catch_stack',type: :i32,mutable:true,value:0)].freeze
      def initialize(id,**bindings)
        @params,@locals,@results=SIGNATURES.fetch(id) { raise Invalid,'unknown exception helper' }
        raise Invalid,'exception bindings must be uint32 values' unless bindings.keys.sort==BINDINGS.sort && bindings.values.all? { |v| v.is_a?(Integer) && (0..0xffff_ffff).cover?(v) }
        @bindings=bindings.freeze;@id=id.dup.freeze
        @origin=ModuleIR.freeze_copy({'stage'=>'exception_runtime','helper'=>id})
        @nodes=send('build_'+id.delete_prefix('vm_')).freeze
        freeze
      end
      private
      def bind(n) = i32(@bindings.fetch(n))
      def ptr(v) = node(:i32_wrap_i64,v)
      def load64(v,o=0) = node(:i64_load,v,arguments:[o,8])
      def choose(c,a,b,type=:i64) = node(:if,c,bodies:[[a],[b]],results:[type])
      def error(k=:argument_error_class) = node(:return,i32(1),call('vm_error',bind(k)),i64(0))
      def kind(v,k) = node(:i32_eq,call('vm_kind',v),i32(k))
      def descendant(k) = call('vm_class_descendant',load(get(:p),8),bind(k))
      def symbol_name = node(:i64_or,node(:i64_shl,node(:i64_extend_i32_u,get(:name)),i64(3)),i64(3))
      def build_exception_new
        [branch(node(:i64_eqz,get(:message)),set(:message,call('vm_exception_class_name',get(:class))),set(:explicit,i32(0))),
          branch(node(:i32_ne,call('vm_kind',get(:message)),i32(1)),set(:message,call('vm_scalar_text',get(:message)))),
          set(:p,call('alloc',i32(72))),call('init_header',get(:p),i32(7),i32(40)),
          store(get(:p),get(:class),8),store(get(:p),get(:message),32,:i64),store(get(:p),get(:name),40,:i64),
          store(get(:p),get(:args),48,:i64),store(get(:p),get(:explicit),56),store(get(:p),i64(0),64,:i64),node(:i64_extend_i32_u,get(:p))]
      end
      def build_exception_initialize
        [set(:p,ptr(get(:self))),branch(node(:i32_and,load(get(:p),4),i32(1)),error(:frozen_error_class)),set(:max,i32(1)),
          branch(node(:i32_eq,load(get(:p),8),bind(:uncaught_throw_class)),
            branch(node(:i32_or,node(:i32_lt_u,get(:argc),i32(2)),node(:i32_gt_u,get(:argc),i32(3))),error),
            store(get(:p),load64(get(:argv)),40,:i64),store(get(:p),load64(get(:argv),8),48,:i64),
            store(get(:p),choose(node(:i32_eq,get(:argc),i32(3)),load64(get(:argv),16),call('vm_throw_message',load64(get(:argv)))),32,:i64),
            store(get(:p),i32(1),56),node(:return,i32(0),get(:self),i64(0))),
          branch(descendant(:name_error_class),set(:max,i32(2))),branch(descendant(:method_error_class),set(:max,i32(3))),
          branch(node(:i32_gt_u,get(:argc),get(:max)),error),set(:v,choose(get(:argc),load64(get(:argv)),i64(0))),
          store(get(:p),node(:i64_ne,get(:v),i64(0)),56),branch(node(:i64_eqz,get(:v)),set(:v,call('vm_exception_class_name',load(get(:p),8)))),
          branch(node(:i32_ne,call('vm_kind',get(:v)),i32(1)),call('vm_send',get(:v),bind(:to_s_symbol),i32(0),i32(0),i32(0),i64(0)),node(:drop),node(:local_set,arguments:[:v]),node(:drop)),
          store(get(:p),get(:v),32,:i64),
          branch(descendant(:name_error_class),store(get(:p),choose(node(:i32_ge_u,get(:argc),i32(2)),load64(get(:argv),8),i64(0)),40,:i64)),
          branch(descendant(:method_error_class),store(get(:p),choose(node(:i32_ge_u,get(:argc),i32(3)),load64(get(:argv),16),i64(0)),48,:i64),store(get(:p),i64(0),64,:i64)),
          i32(0),get(:self),i64(0)]
      end
      def build_exception_inspect
        total=node(:i32_add,node(:i32_add,get(:n),get(:m)),i32(5))
        [set(:p,ptr(get(:self))),set(:name,call('vm_exception_class_name',load(get(:p),8))),set(:message,load64(get(:p),32)),
          branch(node(:i32_eqz,load(ptr(get(:message)),32)),node(:return,get(:name))),set(:n,load(ptr(get(:name)),32)),set(:m,load(ptr(get(:message)),32)),
          set(:out,call('alloc',total)),node(:i32_store16,get(:out),i32(15395),arguments:[0,2]),
          node(:memory_copy,node(:i32_add,get(:out),i32(2)),call('vm_string_data',get(:name)),get(:n)),
          node(:i32_store16,node(:i32_add,get(:out),node(:i32_add,get(:n),i32(2))),i32(8250),arguments:[0,2]),
          node(:memory_copy,node(:i32_add,get(:out),node(:i32_add,get(:n),i32(4))),call('vm_string_data',get(:message)),get(:m)),
          node(:i32_store8,node(:i32_add,get(:out),node(:i32_add,node(:i32_add,get(:n),get(:m)),i32(4))),i32(62),arguments:[0,1]),call('string_copy',get(:out),total)]
      end
      def build_exception_equal
        [branch(node(:i32_ne,call('vm_kind',get(:other)),i32(7)),node(:return,i64(2))),
          branch(node(:i32_ne,load(ptr(get(:self)),8),load(ptr(get(:other)),8)),node(:return,i64(2))),
          call('value_eq',load64(ptr(get(:self)),32),load64(ptr(get(:other)),32))]
      end
      def build_missing_exception_reason
        [set(:n,positional),set(:args,call('new_array',get(:n))),node(:memory_copy,call('vm_array_data',get(:args)),get(:argv),node(:i32_mul,get(:n),i32(8))),
          set(:class,choose(node(:i32_eq,get(:reason),i32(3)),bind(:name_error_class),bind(:method_error_class),:i32)),
          set(:args,call('vm_exception_new',get(:class),call('vm_object_missing_message',get(:receiver),get(:name),get(:reason)),i32(1),symbol_name,get(:args))),
          store(ptr(get(:args)),get(:receiver),64,:i64),get(:args)]
      end
      def build_missing_exception
        [call('vm_missing_exception_reason',get(:name),get(:argv),get(:argc),get(:receiver),i32(0))]
      end
      def build_name_error
        [call('vm_exception_new',bind(:name_error_class),call('vm_exception_class_name',bind(:name_error_class)),i32(0),symbol_name,i64(0))]
      end
      def build_raise
        [branch(node(:i32_gt_u,get(:argc),i32(3)),error),branch(node(:i32_eqz,get(:argc)),
          branch(get(:parent),set(:pending,load(get(:parent),20)),set(:v,load64(get(:pending),8)),branch(kind(get(:v),7),node(:return,i32(1),get(:v),i64(0)))),error(:runtime_error_class)),
          set(:v,load64(get(:argv))),set(:kind,call('vm_kind',get(:v))),branch(node(:i32_eq,get(:kind),i32(7)),node(:return,i32(1),get(:v),i64(0))),
          branch(node(:i32_eq,get(:kind),i32(1)),node(:return,i32(1),call('vm_exception_new',bind(:runtime_error_class),get(:v),i32(1),i64(0),i64(0)),i64(0))),
          branch(node(:i32_eq,get(:kind),i32(11)),set(:class,load(ptr(get(:v)),32)),branch(call('vm_class_descendant',get(:class),bind(:exception_class)),
            set(:message,choose(node(:i32_ge_u,get(:argc),i32(2)),load64(get(:argv),8),i64(0))),
            node(:return,i32(1),call('vm_exception_new',get(:class),get(:message),i32(1),i64(0),i64(0)),i64(0)))),
          i32(1),call('vm_error',bind(:type_error_class)),i64(0)]
      end
      def build_tag_same
        [branch(node(:i64_eq,get(:a),get(:b)),node(:return,i32(1))),
          branch(node(:i32_and,kind(get(:a),12),kind(get(:b),12)),node(:return,node(:i64_eq,load64(ptr(get(:a)),32),load64(ptr(get(:b)),32)))),i32(0)]
      end
      def build_catch
        [branch(node(:i32_gt_u,get(:argc),i32(1)),error),branch(node(:i64_eqz,get(:block)),error(:method_error_class)),
          set(:tag,choose(get(:argc),load64(get(:argv)),call('vm_instance',i32(1)))),set(:frame,call('alloc',i32(24))),
          store(get(:frame),global('vm_catch_stack')),store(get(:frame),get(:tag),8,:i64),put_global('vm_catch_stack',get(:frame)),
          call('vm_send',get(:block),bind(:call_symbol),node(:i32_add,get(:frame),i32(8)),i32(1),get(:parent),i64(0)),
          *%i[t v s].map { |n| node(:local_set,arguments:[n]) },put_global('vm_catch_stack',load(get(:frame))),
          branch(node(:i32_and,node(:i32_eq,get(:s),i32(8)),call('vm_tag_same',get(:tag),get(:t))),node(:return,i32(0),get(:v),i64(0))),get(:s),get(:v),get(:t)]
      end
      def build_throw
        [branch(node(:i32_or,node(:i32_eqz,get(:argc)),node(:i32_gt_u,get(:argc),i32(2))),error),
          set(:tag,load64(get(:argv))),set(:value,choose(node(:i32_eq,get(:argc),i32(2)),load64(get(:argv),8),i64(0))),
          set(:frame,global('vm_catch_stack')),node(:loop,arguments:[:scope],bodies:[[branch(get(:frame),
            branch(call('vm_tag_same',get(:tag),load64(get(:frame),8)),node(:return,i32(8),get(:value),get(:tag))),
            set(:frame,load(get(:frame))),node(:br,arguments:[:scope]))]]),
          set(:text,call('vm_throw_message',get(:tag))),i32(1),call('vm_exception_new',bind(:uncaught_throw_class),get(:text),i32(1),get(:tag),get(:value)),i64(0)]
      end
      def build_throw_message
        [call('vm_inspect',get(:tag),i32(0)),*%i[t text s].map { |n| node(:local_set,arguments:[n]) },
          branch(get(:s),node(:return,call('vm_exception_class_name',bind(:uncaught_throw_class)))),set(:n,load(ptr(get(:text)),32)),
          set(:p,call('alloc',node(:i32_add,get(:n),i32(15)))),store(get(:p),i64(8388068059820289653),0,:i64),store(get(:p),i32(1919448096),8),
          node(:i32_store16,get(:p),i32(30575),arguments:[12,2]),node(:i32_store8,get(:p),i32(32),arguments:[14,1]),
          node(:memory_copy,node(:i32_add,get(:p),i32(15)),call('vm_string_data',get(:text)),get(:n)),call('string_copy',get(:p),node(:i32_add,get(:n),i32(15)))]
      end
    end
    class ExceptionRuntimeWatWriter < SharedFrameWatWriter
      def globals = ExceptionRuntime.globals.map { |g| "(global $#{g.id} (mut #{g.type}) (#{g.type}.const #{g.value}))" }.join("\n")
    end
  end
end
