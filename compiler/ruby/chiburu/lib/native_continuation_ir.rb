# frozen_string_literal: true
require_relative 'frame_transfer_ir'

module ChiburuPrototype
  module ModuleIR
    # Pending native work after a Ruby callback. All selectors and classes are
    # bound before emission; no source text or generator is retained.
    class NativeContinuation < FrameTransfer
      SIGNATURES = {
        'vm_native_frame'=>[{frame: :i32,child: :i64,kind: :i32},{p: :i32},[:i32]],
        'vm_array_fill'=>[{array: :i64,n: :i32,block: :i64,fill: :i64,cursor: :i32,resume: :i32,incremental: :i32},{frame: :i32,p: :i32,scratch: :i32,s: :i32,v: :i64,t: :i64},%i[i32 i64 i64]],
        'vm_native_post'=>[{s: :i32,v: :i64,t: :i64,context: :i64,mode: :i32,kind: :i32},{frame: :i32,p: :i32,args: :i32},%i[i32 i64 i64]],
        'vm_native_post_resume'=>[{frame: :i32},{p: :i32,s: :i32,v: :i64,t: :i64},%i[i32 i64 i64]],
        'vm_hash_collection'=>[{v: :i64,path: :i32,resume: :i32},{kind: :i32,n: :i32,i: :i32,j: :i32,stage: :i32,hash: :i64,pairhash: :i64,item: :i64,part: :i64,s: :i32,t: :i64,frame: :i32,p: :i32,replay: :i32},%i[i32 i64 i64]]
      }.transform_values { |v| v.each(&:freeze).freeze }.freeze
      BINDINGS = {'vm_native_frame'=>[], 'vm_array_fill'=>%w[call frozen_error_class],
        'vm_native_post'=>%w[type_error_class], 'vm_native_post_resume'=>[], 'vm_hash_collection'=>%w[hash __to_int]}.transform_values(&:freeze).freeze
      def initialize(id, bindings: {})
        @params,@locals,@results=SIGNATURES.fetch(id) { raise Invalid, 'unknown native continuation' }
        @bindings=BINDINGS.fetch(id).to_h do |name|
          value=bindings.fetch(name) { raise Invalid, "missing native continuation binding #{name}" }
          raise Invalid, 'invalid native continuation binding' unless value.is_a?(Integer) && (0...2**32).cover?(value)
          [name,value]
        end.freeze
        @id=id.dup.freeze
        @origin=ModuleIR.freeze_copy({'stage'=>'native_continuation','helper'=>id})
        @nodes=case id
        when 'vm_native_frame' then native_frame
        when 'vm_array_fill' then array_fill
        when 'vm_native_post' then native_post
        when 'vm_native_post_resume' then native_post_resume
        when 'vm_hash_collection' then hash_collection
        end.freeze
        freeze
      end
      private
      def bound(name) = i32(@bindings.fetch(name))
      def inc(name) = set(name,node(:i32_add,get(name),i32(1)))
      def success(value) = node(:return,i32(0),value,i64(0))
      def error(name) = node(:return,i32(1),call('vm_error',bound(name)),i64(0))
      def suspended(value) = node(:return,i32(7),get(value),extend(get(:frame)))
      def pending_tuple = node(:return,get(:s),get(:v),get(:t))
      def stop = node(:br_if,get(:s),arguments:[:suspend])
      def allocate_frame(bytes)
        branch(node(:i32_eqz,get(:frame)),set(:frame,call('alloc',i32(bytes))),node(:memory_fill,get(:frame),i32(0),i32(bytes)),
          store(get(:frame),node(:i32_add,get(:frame),i32(32)),12))
      end
      def save_fields(fields,type=:i32)
        fields.map { |name,offset| store(get(:p),get(name),offset,type) }
      end
      def native_frame
        [allocate_frame(80),set(:p,load(get(:frame),12)),store(get(:p),wrap(get(:child))),store(get(:p),get(:kind),4),get(:frame)]
      end
      def fill_store(value)
        branch(call('vm_array_fill_store',get(:array),get(:cursor),get(value),get(:incremental)),error('frozen_error_class'))
      end
      def array_fill
        resume=branch(get(:resume),branch(load(get(:p)),call('vm_resume',load(get(:p))),*tuple_store),stop,fill_store(:v),inc(:cursor))
        items=branch(node(:i32_lt_u,get(:cursor),get(:n)),
          branch(node(:i64_ne,get(:block),i64(0)),store(get(:scratch),node(:i64_or,node(:i64_shl,extend(get(:cursor)),i64(3)),i64(1)),0,:i64),
            call('vm_send',get(:block),bound('call'),get(:scratch),i32(1),i32(0),i64(0)),*tuple_store,stop,set(:fill,get(:v))),
          fill_store(:fill),inc(:cursor),node(:br,arguments:[:items]))
        [node(:if,get(:resume),bodies:[[set(:p,load(get(:resume),12)),set(:scratch,load(get(:p),24))],[set(:scratch,call('alloc',i32(8)))]]),
          node(:block,arguments:[:suspend],bodies:[[resume,node(:loop,arguments:[:items],bodies:[[items]])]]),
          branch(node(:i32_eq,get(:s),i32(7)),set(:frame,call('vm_native_frame',get(:resume),get(:t),i32(-2))),set(:p,load(get(:frame),12)),
            *save_fields({cursor:8,n:12,incremental:16,scratch:24}),*save_fields({block:32,array:40},:i64),suspended(:v)),
          branch(get(:s),branch(node(:i32_eq,get(:s),i32(3)),success(get(:v))),pending_tuple),i32(0),get(:array),i64(0)]
      end
      def native_post
        mismatch=node(:if,get(:kind),bodies:[[node(:i32_ne,call('vm_kind',get(:v)),get(:kind))],
          [node(:i64_ne,node(:i64_and,get(:v),i64(7)),i64(1))]],results:[:i32])
        [branch(node(:i32_eq,get(:s),i32(7)),set(:frame,call('vm_native_frame',i32(0),get(:t),i32(-3))),set(:p,load(get(:frame),12)),
            *save_fields({mode:8,kind:12}),store(get(:p),get(:context),40,:i64),suspended(:v)),
          branch(get(:s),pending_tuple),branch(node(:i32_eqz,get(:mode)),success(get(:context))),
          branch(node(:i32_eq,get(:mode),i32(4)),node(:drop,call('vm_string_replace',get(:context),get(:v))),success(get(:context))),
          branch(node(:i32_and,node(:i32_eq,get(:mode),i32(2)),node(:i64_eqz,get(:v))),success(i64(0))),
          branch(mismatch,error('type_error_class')),i32(0),get(:v),i64(0)]
      end
      def native_post_resume
        [set(:p,load(get(:frame),12)),branch(load(get(:p)),call('vm_resume',load(get(:p))),*tuple_store),
          branch(node(:i32_eq,get(:s),i32(7)),store(get(:p),wrap(get(:t))),suspended(:v)),
          call('vm_native_post',get(:s),get(:v),get(:t),load64(get(:p),40),load(get(:p),8),load(get(:p),12))]
      end
      def part_store = %i[t part s].map { |n| node(:local_set,arguments:[n]) }
      def array_kind = node(:i32_eq,get(:kind),i32(2))
      def replay_part
        [set(:replay,i32(0)),call('vm_resume',load(get(:p))),*part_store]
      end
      def hash_collection
        resume=[set(:p,load(get(:resume),12))]
        {i:8,n:12,j:16,stage:20,path:24,kind:28}.each { |name,offset| resume << set(name,load(get(:p),offset)) }
        resume.concat([set(:hash,load64(get(:p),40)),set(:pairhash,load64(get(:p),48)),set(:replay,i32(1))])
        cycle=node(:return,i32(0),i64(9),i64(1))
        fresh=[branch(call('vm_path_has',get(:path),get(:v)),cycle),set(:path,call('vm_path_push',get(:path),get(:v))),set(:kind,call('vm_kind',get(:v))),
          set(:hash,node(:select,i64(1469598103934665603),i64(0),array_kind)),set(:n,load(wrap(get(:v)),32))]
        address=node(:if,array_kind,bodies:[
          [node(:i32_add,call('vm_array_data',get(:v)),node(:i32_mul,get(:i),i32(8)))],
          [node(:i32_add,call('vm_hash_data',get(:v)),node(:i32_add,node(:i32_mul,get(:i),i32(16)),node(:i32_mul,get(:j),i32(8))))]],results:[:i32])
        dispatch=[set(:item,load64(address)),node(:if,node(:i32_ge_s,call('vm_lookup',call('vm_class',get(:item)),bound('hash')),i32(0)),
          bodies:[[call('vm_send',get(:item),bound('hash'),i32(0),i32(0),i32(0),i64(0))],[call('vm_hash',get(:item),get(:path))]],results:%i[i32 i64 i64]),*part_store]
        pairs=branch(node(:i32_lt_u,get(:j),node(:select,i32(1),i32(2),array_kind)),
          branch(node(:i32_eqz,get(:stage)),node(:if,get(:replay),bodies:[replay_part,dispatch]),stop,branch(node(:i64_eq,get(:t),i64(1)),cycle),set(:stage,i32(1))),
          node(:if,get(:replay),bodies:[replay_part+[stop],[branch(node(:i64_ne,node(:i64_and,get(:part),i64(7)),i64(1)),
            call('vm_send',get(:part),bound('__to_int'),i32(0),i32(0),i32(0),i64(0)),*part_store,stop)]]),
          node(:if,array_kind,bodies:[[set(:hash,node(:i64_mul,node(:i64_xor,get(:hash),node(:i64_shr_s,get(:part),i64(3))),i64(1099511628211)))],
            [set(:pairhash,node(:i64_xor,get(:pairhash),node(:i64_shr_s,get(:part),i64(3))))]]),
          set(:stage,i32(0)),inc(:j),node(:br,arguments:[:pair]))
        entries=branch(node(:i32_lt_u,get(:i),get(:n)),node(:loop,arguments:[:pair],bodies:[[pairs]]),
          branch(node(:i32_eq,get(:kind),i32(3)),set(:hash,node(:i64_xor,get(:hash),node(:i64_mul,get(:pairhash),i64(1099511628211))))),
          set(:pairhash,i64(0)),set(:j,i32(0)),inc(:i),node(:br,arguments:[:entries]))
        [node(:if,get(:resume),bodies:[resume,fresh]),node(:block,arguments:[:suspend],bodies:[[node(:loop,arguments:[:entries],bodies:[[entries]])]]),
          branch(node(:i32_eq,get(:s),i32(7)),set(:frame,get(:resume)),allocate_frame(96),node(:drop,call('vm_native_frame',get(:frame),get(:t),i32(-4))),
            set(:p,load(get(:frame),12)),*save_fields({i:8,n:12,j:16,stage:20,path:24,kind:28}),*save_fields({v:32,hash:40,pairhash:48},:i64),suspended(:part)),
          branch(get(:s),node(:return,get(:s),get(:part),get(:t))),i32(0),
          node(:i64_or,node(:i64_shl,node(:i64_and,get(:hash),i64(1152921504606846975)),i64(3)),i64(1)),i64(0)]
      end
    end
  end
end
