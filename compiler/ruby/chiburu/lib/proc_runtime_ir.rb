# frozen_string_literal: true
require_relative 'shared_frame_ir'
module ChiburuPrototype
  module ModuleIR
    # Proc runtime semantics. Bindings are numeric snapshot facts, never WAT.
    class ProcRuntime < SharedFrame
      BINDINGS=%i[records argument_error_class type_error_class local_jump_class object_lambda_text_pointer object_closing_text_pointer].freeze
      SIGNATURES={
        'vm_proc_strict_copy'=>[{original: :i64},{p: :i32},[:i64]],
        'vm_proc_arity'=>[{self: :i64},{spec: :i32,n: :i32,strict: :i32},[:i64]],
        'vm_proc_curry_wrapper'=>[{source: :i64,arguments: :i64,threshold: :i32},{p: :i32},[:i64]],
        'vm_proc_curry'=>[{self: :i64,argv: :i32,argc: :i32},{p: :i32,id: :i32,spec: :i32,required: :i32,optional: :i32,post: :i32,rest: :i32,threshold: :i32,maximum: :i32,strict: :i32,value: :i64,arguments: :i64},%i[i32 i64 i64]],
        'vm_proc_inspect'=>[{self: :i64},{out: :i64},[:i64]],
        'vm_proc_capture'=>[{self: :i64},{},[:i64]],
        'vm_proc_compose'=>[{self: :i64,other: :i64,left: :i32},{v: :i64,pair: :i64,first: :i64},[:i64]],
        'vm_proc_call'=>[{p: :i32,args: :i32,argc: :i32,block: :i64},{s: :i32,v: :i64,t: :i64,source: :i64,prior: :i64,prior_count: :i32,incoming_count: :i32,total: :i32,threshold: :i32,combined: :i64,data: :i32,i: :i32},%i[i32 i64 i64]]
      }.transform_values { |v| v.each(&:freeze).freeze }.freeze
      def initialize(id,lexical_super:false,**bindings)
        @params,@locals,@results=SIGNATURES.fetch(id) { raise Invalid,'unknown Proc helper' }
        raise Invalid,'Proc bindings must be uint32 values' unless bindings.keys.sort==BINDINGS.sort && bindings.values.all? { |v| v.is_a?(Integer) && (0..0xffff_ffff).cover?(v) }
        raise Invalid,'boolean lexical_super required' unless [true,false].include?(lexical_super)
        @bindings=bindings.freeze;@id=id.dup.freeze;@lexical_super=lexical_super
        @origin=ModuleIR.freeze_copy({'stage'=>'proc_runtime','helper'=>id})
        @nodes=send(id=='vm_proc_call' ? :proc_call_body : id.delete_prefix('vm_proc_')).freeze
        freeze
      end
      private
      def bind(name) = i32(@bindings.fetch(name))
      def ptr(value) = node(:i32_wrap_i64,value)
      def load64(value,offset=0) = node(:i64_load,value,arguments:[offset,8])
      def tagged(value) = node(:i64_or,node(:i64_shl,node(:i64_extend_i32_s,value),i64(3)),i64(1))
      def flags(value,mask) = node(:i32_and,load(value,36),i32(mask))
      def spec_field(shift,mask=31) = node(:i32_and,node(:i32_shr_u,get(:spec),i32(shift)),i32(mask))
      def spec_for(id) = load(node(:i32_add,bind(:records),node(:i32_mul,id,i32(32))),28)
      def identity
        [store(get(:p),global('next_object_id'),16,:i64),put_global('next_object_id',node(:i64_add,global('next_object_id'),i64(1)))]
      end
      def error(kind=:argument_error_class) = node(:return,i32(1),call('vm_error',bind(kind)),i64(0))
      def keywords = node(:i32_ne,node(:i32_and,node(:i32_shr_u,get(:argc),i32(4)),i32(15)),i32(0))
      def strict_copy
        copied=[set(:p,call('alloc',i32(104))),node(:memory_copy,get(:p),ptr(get(:original)),i32(104))]
        copied << call('vm_lexical_super_save',get(:p),call('vm_lexical_super_get',ptr(get(:original)))) if @lexical_super
        copied += [
          store(get(:p),node(:i32_or,load(get(:p),36),i32(1)),36),*identity,node(:i64_extend_i32_u,get(:p))]
        copied
      end
      def arity
        [branch(flags(ptr(get(:self)),4),node(:return,i64(-7))),
          set(:spec,spec_for(load(ptr(get(:self)),32))),set(:strict,flags(ptr(get(:self)),1)),
          set(:n,node(:i32_add,spec_field(18),spec_field(7))),
          branch(node(:i32_and,get(:spec),i32(124)),set(:n,node(:i32_add,get(:n),i32(1)))),
          branch(node(:i32_or,node(:i32_and,get(:spec),i32(4096)),node(:i32_and,get(:strict),node(:i32_ne,node(:i32_and,get(:spec),i32(253954)),i32(0)))),
            set(:n,node(:i32_sub,i32(-1),get(:n)))),tagged(get(:n))]
      end
      def curry_wrapper
        copied=[set(:p,call('alloc',i32(128))),node(:memory_copy,get(:p),ptr(get(:source)),i32(104))]
        copied << call('vm_lexical_super_save',get(:p),call('vm_lexical_super_get',ptr(get(:source)))) if @lexical_super
        copied += [
          store(get(:p),node(:i32_or,load(get(:p),36),i32(4)),36),
          store(get(:p),get(:source),104,:i64),store(get(:p),get(:arguments),112,:i64),store(get(:p),tagged(get(:threshold)),120,:i64),
          *identity,node(:i64_extend_i32_u,get(:p))]
        copied
      end
      def curry
        [branch(keywords,error),branch(node(:i32_gt_u,positional,i32(1)),error),set(:p,ptr(get(:self))),
          set(:id,load(get(:p),32)),set(:spec,spec_for(get(:id))),set(:required,node(:i32_add,spec_field(18),spec_field(7))),
          set(:optional,spec_field(13)),set(:post,spec_field(7)),set(:rest,spec_field(12,1)),
          set(:maximum,node(:i32_add,get(:required),get(:optional))),set(:threshold,get(:required)),set(:strict,flags(get(:p),1)),
          branch(node(:i32_eq,positional,i32(1)),set(:value,load64(get(:argv))),
            branch(node(:i64_ne,node(:i64_and,get(:value),i64(7)),i64(1)),error(:type_error_class)),
            set(:threshold,ptr(node(:i64_shr_s,get(:value),i64(3)))),branch(node(:i32_lt_s,get(:threshold),i32(0)),error)),
          branch(node(:i32_and,get(:strict),node(:i32_or,node(:i32_lt_s,get(:threshold),get(:required)),
            node(:i32_and,node(:i32_eqz,get(:rest)),node(:i32_gt_s,get(:threshold),get(:maximum))))),error),
          set(:arguments,call('new_array',i32(0))),i32(0),call('vm_proc_curry_wrapper',get(:self),get(:arguments),get(:threshold)),i64(0)]
      end
      def inspect
        [set(:out,call('vm_object_default_text',get(:self))),
          set(:out,call('string_copy',call('vm_string_data',get(:out)),node(:i32_sub,load(ptr(get(:out)),32),i32(1)))),
          set(:out,call('string_concat',get(:out),call('vm_inspect_location',load(ptr(get(:self)),32)))),
          branch(flags(ptr(get(:self)),1),set(:out,call('string_concat',get(:out),call('string_copy',bind(:object_lambda_text_pointer),i32(9))))),
          call('string_concat',get(:out),call('string_copy',bind(:object_closing_text_pointer),i32(1)))]
      end
      def capture
        [store(ptr(get(:self)),node(:i32_or,load(ptr(get(:self)),36),i32(2)),36),get(:self)]
      end
      def compose
        [set(:first,node(:select,get(:other),get(:self),get(:left))),set(:pair,call('new_array',i32(2))),
          store(call('vm_array_data',get(:pair)),get(:first),0,:i64),
          store(call('vm_array_data',get(:pair)),node(:select,get(:self),get(:other),get(:left)),8,:i64),
          set(:v,call('vm_native_proc',get(:pair))),store(ptr(get(:v)),i32(4),40),
          store(ptr(get(:v)),node(:if,node(:i32_eq,call('vm_kind',get(:first)),i32(10)),
            bodies:[[flags(ptr(get(:first)),1)],[i32(1)]],results:[:i32]),44),get(:v)]
      end
      def proc_call_body
        [branch(flags(get(:p),4),branch(keywords,error),set(:source,load64(get(:p),104)),set(:prior,load64(get(:p),112)),
          set(:prior_count,load(ptr(get(:prior)),32)),set(:incoming_count,positional),
          set(:total,node(:i32_add,get(:prior_count),get(:incoming_count))),set(:threshold,ptr(node(:i64_shr_s,load64(get(:p),120),i64(3)))),
          set(:combined,call('new_array',get(:total))),set(:data,call('vm_array_data',get(:combined))),
          node(:memory_copy,get(:data),call('vm_array_data',get(:prior)),node(:i32_mul,get(:prior_count),i32(8))),
          node(:memory_copy,node(:i32_add,get(:data),node(:i32_mul,get(:prior_count),i32(8))),get(:args),node(:i32_mul,get(:incoming_count),i32(8))),
          branch(node(:i32_ge_u,get(:total),get(:threshold)),node(:return,call('vm_object_call_closure',ptr(get(:source)),call('vm_array_data',get(:combined)),node(:i32_or,get(:total),i32(-2147483648)),get(:block)))),
          node(:return,i32(0),call('vm_proc_curry_wrapper',get(:source),get(:combined),get(:threshold)),i64(0))),
          call('vm_object_call_closure',get(:p),get(:args),get(:argc),get(:block)),*%i[t v s].map { |n| node(:local_set,arguments:[n]) },
          branch(node(:i32_and,node(:i32_eq,get(:s),i32(3)),node(:i32_ne,flags(get(:p),2),i32(0))),error(:local_jump_class)),
          branch(node(:i32_and,node(:i32_eq,get(:s),i32(2)),node(:i64_ne,get(:t),i64(0))),
            branch(node(:i32_eqz,load(ptr(get(:t)))),error(:local_jump_class))),get(:s),get(:v),get(:t)]
      end
    end
  end
end
