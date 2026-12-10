# frozen_string_literal: true
require_relative 'frame_transfer_ir'

module ChiburuPrototype
  module ModuleIR
    class Coroutine < FrameTransfer
      SIGNATURES = {
        'vm_coroutine_next'=>[{p: :i32,name: :i32,parent: :i32},{tuple: :i64,callback: :i64,s: :i32,t: :i64,n: :i32,v: :i64},%i[i32 i64 i64]],
        'vm_hash_iteration'=>[{self: :i64,sequence: :i64,block: :i64,parent: :i32,cursor: :i32,resume: :i32},{old: :i32,guard: :i32,p: :i32,frame: :i32,s: :i32,v: :i64,t: :i64,tuple: :i64},%i[i32 i64 i64]]
      }.transform_values { |v| v.each(&:freeze).freeze }.freeze
      GLOBAL_TYPES={vm_resume_frame: :i32,vm_replay: :i32,vm_resume_status: :i32,vm_resume_value: :i64,vm_resume_target: :i64}.freeze
      def self.globals
        GLOBAL_TYPES.map { |id,type| Global.new(id:id.to_s,type:type,mutable:true,value:0) }.freeze
      end
      def initialize(id, symbols:, collection_enum: false)
        raise Invalid, 'boolean collection_enum required' unless [true,false].include?(collection_enum)
        @params,@locals,@results=SIGNATURES.fetch(id) { raise Invalid, 'unknown coroutine helper' }
        names=id == 'vm_coroutine_next' ? %w[peek peek_values next_values] : ['call']
        @symbols=names.to_h do |name|
          value=symbols.fetch(name) { raise Invalid, "missing coroutine symbol #{name}" }
          raise Invalid, 'invalid coroutine symbol' unless value.is_a?(Integer) && (0...2**32).cover?(value)
          [name,value]
        end.freeze
        @collection_enum=collection_enum
        @id=id.dup.freeze
        @origin=ModuleIR.freeze_copy({'stage'=>'coroutine','helper'=>id})
        @nodes=(id == 'vm_coroutine_next' ? advance : hash_iteration).freeze
        freeze
      end
      private
      def symbol(name) = i32(@symbols.fetch(name))
      def flag(bit) = node(:i32_and,load(get(:p),64),i32(bit))
      def tuple_result = %i[t tuple s].map { |n| node(:local_set,arguments:[n]) }
      def either_name(first,second)
        node(:i32_or,node(:i32_eq,get(:name),symbol(first)),node(:i32_eq,get(:name),symbol(second)))
      end
      def advance
        fresh=[set(:callback,call('vm_native_proc',extend(get(:p)))),store(wrap(get(:callback)),i32(2),40),store(wrap(get(:callback)),i32(-1),44),
          call('vm_send',load64(get(:p),32),call('vm_native_enum_name',load(get(:p),40)),call('vm_native_enum_argv',get(:p)),call('vm_native_enum_argc',get(:p)),get(:parent),get(:callback)),*tuple_result]
        resume=@collection_enum ? call('vm_collection_enum_resume',get(:p)) : call('vm_resume',wrap(load64(get(:p),48)))
        execute=[node(:if,flag(8),bodies:[[resume,*tuple_result],fresh]),
          branch(node(:i32_ne,get(:s),i32(7)),store(get(:p),node(:select,i32(0),i32(24),get(:s)),64),store(get(:p),i64(0),48,:i64),
            branch(get(:s),node(:return,get(:s),get(:tuple),get(:t))),node(:return,i32(1),call('vm_collection_enum_stop',get(:p),get(:tuple),i32(1)),i64(0))),
          store(get(:p),get(:t),48,:i64),store(get(:p),i32(8),64)]
        [branch(flag(16),node(:return,i32(1),call('vm_collection_enum_stop',get(:p),i64(0),i32(0)),i64(0))),
          node(:if,flag(4),bodies:[[set(:tuple,load64(get(:p),56))],execute]),
          node(:if,either_name('peek','peek_values'),bodies:[
            [store(get(:p),get(:tuple),56,:i64),store(get(:p),i32(12),64)],
            [store(get(:p),i64(0),56,:i64),store(get(:p),i32(8),64)]]),
          set(:n,load(wrap(get(:tuple)),32)),
          node(:if,either_name('next_values','peek_values'),bodies:[[],[
            branch(node(:i32_eqz,get(:n)),node(:return,i32(0),i64(0),i64(0))),
            branch(node(:i32_eq,get(:n),i32(1)),node(:return,i32(0),load64(call('vm_array_data',get(:tuple))),i64(0)))]]),
          set(:v,call('new_array',get(:n))),node(:memory_copy,call('vm_array_data',get(:v)),call('vm_array_data',get(:tuple)),node(:i32_mul,get(:n),i32(8))),
          i32(0),get(:v),i64(0)]
      end
      def hash_iteration
        increment=set(:cursor,node(:i32_add,get(:cursor),i32(1)))
        stop=node(:br_if,get(:s),arguments:[:done])
        resume=branch(get(:resume),set(:p,load(get(:resume),12)),
          branch(load(get(:p)),call('vm_resume',load(get(:p))),*tuple_store,stop),increment)
        items=branch(node(:i32_lt_u,get(:cursor),load(wrap(get(:sequence)),32)),
          set(:tuple,load64(node(:i32_add,call('vm_array_data',get(:sequence)),node(:i32_mul,get(:cursor),i32(8))))),
          call('vm_send',get(:block),symbol('call'),call('vm_array_data',get(:tuple)),i32(1),get(:parent),i64(0)),*tuple_store,
          stop,increment,node(:br,arguments:[:items]))
        [set(:old,global('vm_equal_path')),set(:guard,call('alloc',i32(32))),node(:memory_fill,get(:guard),i32(0),i32(32)),
          store(get(:guard),get(:old)),store(get(:guard),i32(-1),4),store(get(:guard),get(:self),8,:i64),store(get(:guard),i32(3),24),put_global('vm_equal_path',get(:guard)),
          node(:block,arguments:[:done],bodies:[[resume,node(:loop,arguments:[:items],bodies:[[items]])]]),put_global('vm_equal_path',get(:old)),
          branch(node(:i32_eq,get(:s),i32(7)),set(:frame,get(:resume)),
            branch(node(:i32_eqz,get(:frame)),set(:frame,call('alloc',i32(80))),node(:memory_fill,get(:frame),i32(0),i32(80)),store(get(:frame),node(:i32_add,get(:frame),i32(32)),12)),
            set(:p,load(get(:frame),12)),store(get(:p),wrap(get(:t))),store(get(:p),i32(-1),4),store(get(:p),get(:cursor),8),
            store(get(:p),get(:parent),16),store(get(:p),wrap(get(:sequence)),24),store(get(:p),get(:block),32,:i64),store(get(:p),get(:self),40,:i64),
            node(:return,i32(7),get(:v),extend(get(:frame)))),
          branch(get(:s),node(:return,get(:s),get(:v),get(:t))),i32(0),get(:self),i64(0)]
      end
    end
  end
end
