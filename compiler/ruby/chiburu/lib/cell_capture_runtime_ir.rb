# frozen_string_literal: true

require_relative 'shared_frame_ir'

module ChiburuPrototype
  module ModuleIR
    # Typed implementations of the core cell/environment arena operations.
    # The layout values are explicit IR inputs, matching CaptureLayout v1.
    class CellCaptureRuntime < SharedFrame
      LAYOUT={cell_kind:8,env_kind:9,header_bytes:32,cell_bytes:40,cell_value:32,
        env_base_bytes:48,env_parent:32,env_owner:40,env_count:44,entry_bytes:16,entry_cell:8,binding_bytes:16}.freeze
      SIGNATURES={
        'capture_validate_object'=>[{ref: :i64,kind: :i32},{p: :i32},[:i32]],
        'capture_new_cell'=>[{}, {p: :i32}, [:i64]],
        'capture_cell_get'=>[{ref: :i64},{},[:i64]],
        'capture_cell_set'=>[{ref: :i64,value: :i64},{},[]],
        'capture_new_env'=>[{parent: :i64,owner: :i32,count: :i32},{p: :i32,bytes: :i32},[:i64]],
        'capture_init_slot'=>[{env: :i64,index: :i32,slot: :i32},{p: :i32,entry: :i32},[]],
        'capture_close_env'=>[{env: :i64},{p: :i32},[]],
        'capture_find_cell'=>[{env: :i64,depth: :i32,owner: :i32,slot: :i32},{p: :i32,i: :i32,entry: :i32},[:i64]],
        'capture_bind_closure'=>[{token: :i64,env: :i64,owner: :i32},{r: :i32,p: :i32,cursor: :i32},[]],
        'capture_closure_env'=>[{token: :i64,owner: :i32},{r: :i32,p: :i32,env: :i64},[:i64]]
      }.transform_values { |entry| entry.map(&:freeze).freeze }.freeze

      def initialize(id)
        @params,@locals,@results=SIGNATURES.fetch(id) { raise Invalid,'unknown cell capture runtime helper' }
        @id=id.dup.freeze
        @origin=ModuleIR.freeze_copy({'stage'=>'cell_capture_runtime','helper'=>id,'layout'=>LAYOUT.transform_keys(&:to_s)})
        @nodes=build_cell_runtime(id).freeze
        freeze
      end

      def function
        slots=(params.keys+locals.keys).each_with_index.to_h
        Function.new(id:id,params:params.values,locals:locals.values,results:results,
          body:lower(locals:slots),origin:origin)
      end

      def self.globals
        [Global.new(id:'capture_cell_count',type: :i32,mutable:true,value:0),
         Global.new(id:'capture_env_count',type: :i32,mutable:true,value:0),
         Global.new(id:'capture_open_env_count',type: :i32,mutable:true,value:0),
         Global.new(id:'capture_last_env',type: :i64,mutable:true,value:0)].freeze
      end

      def self.runtime_fields
        exports={
          '_gate36_cell_read'=>'capture_cell_get', '_gate36_cell_write'=>'capture_cell_set',
          '_gate36_env_cell'=>'capture_find_cell', '_gate36_closure_env_probe'=>'capture_closure_env',
          '_gate36_bind_probe'=>'capture_bind_closure'
        }.map { |name,id| %((export "#{name}" (func $#{id}))) }
        globals=[
          '(global $capture_binding_head (export "_gate36_binding_head") (mut i32) (i32.const 0))',
          '(global $capture_env_count (export "_gate36_env_count") (mut i32) (i32.const 0))',
          '(global $capture_open_env_count (export "_gate36_open_env_count") (mut i32) (i32.const 0))',
          '(global $capture_cell_count (export "_gate36_cell_count") (mut i32) (i32.const 0))',
          '(global $capture_last_env (export "_gate36_last_env") (mut i64) (i64.const 0))'
        ]
        ids=%w[capture_validate_object capture_new_cell capture_cell_get capture_cell_set capture_new_env capture_init_slot capture_find_cell capture_close_env capture_bind_closure capture_closure_env]
        writer=SharedFrameWatWriter.new
        (exports+globals+ids.map { |id| writer.write(new(id)) }).join("\n")
      end

      private
      def i32_load(base,offset=0) = node(:i32_load,base,arguments:[offset,4])
      def i64_load(base,offset=0) = node(:i64_load,base,arguments:[offset,8])
      def i32_store(base,value,offset=0) = node(:i32_store,base,value,arguments:[offset,4])
      def i64_store(base,value,offset=0) = node(:i64_store,base,value,arguments:[offset,8])
      def global(name) = node(:global_get,arguments:[Ref.new(:global,name)])
      def put_global(name,value) = node(:global_set,value,arguments:[Ref.new(:global,name)])
      def guard(condition) = node(:if,condition,bodies:[[node(:unreachable)]])

      def build_cell_runtime(id)
        l=LAYOUT
        case id
        when 'capture_validate_object'
          [guard(node(:i64_eqz,get(:ref))),
           guard(node(:i64_ne,node(:i64_and,get(:ref),i64(7)),i64(0))),
           guard(node(:i64_gt_u,get(:ref),node(:i64_extend_i32_u,global('heap')))),
           set(:p,node(:i32_wrap_i64,get(:ref))),
           guard(node(:i32_ne,i32_load(get(:p)),get(:kind))),get(:p)]
        when 'capture_new_cell'
          [set(:p,call('alloc',i32(l[:cell_bytes]))),
           call('init_header',get(:p),i32(l[:cell_kind]),i32(8)),
           i64_store(get(:p),i64(0),l[:cell_value]),
           put_global('capture_cell_count',node(:i32_add,global('capture_cell_count'),i32(1))),
           node(:i64_extend_i32_u,get(:p))]
        when 'capture_cell_get'
          [i64_load(call('capture_validate_object',get(:ref),i32(l[:cell_kind])),l[:cell_value])]
        when 'capture_cell_set'
          [i64_store(call('capture_validate_object',get(:ref),i32(l[:cell_kind])),get(:value),l[:cell_value])]
        when 'capture_new_env'
          bytes=node(:i32_add,i32(l[:env_base_bytes]),node(:i32_mul,get(:count),i32(l[:entry_bytes])))
          [guard(node(:i32_gt_u,get(:count),i32(255))),
           node(:if,node(:i64_ne,get(:parent),i64(0)),bodies:[[node(:drop,call('capture_validate_object',get(:parent),i32(l[:env_kind])))]]),
           set(:bytes,bytes),set(:p,call('alloc',get(:bytes))),
           call('init_header',get(:p),i32(l[:env_kind]),node(:i32_sub,get(:bytes),i32(l[:header_bytes]))),
           i64_store(get(:p),get(:parent),l[:env_parent]),i32_store(get(:p),get(:owner),l[:env_owner]),
           i32_store(get(:p),get(:count),l[:env_count]),
           put_global('capture_env_count',node(:i32_add,global('capture_env_count'),i32(1))),
           put_global('capture_open_env_count',node(:i32_add,global('capture_open_env_count'),i32(1))),
           put_global('capture_last_env',node(:i64_extend_i32_u,get(:p))),node(:i64_extend_i32_u,get(:p))]
        when 'capture_init_slot'
          entry=node(:i32_add,get(:p),node(:i32_add,i32(l[:env_base_bytes]),node(:i32_mul,get(:index),i32(l[:entry_bytes]))))
          [set(:p,call('capture_validate_object',get(:env),i32(l[:env_kind]))),
           guard(node(:i32_ge_u,get(:index),i32_load(get(:p),l[:env_count]))),set(:entry,entry),
           guard(node(:i64_ne,i64_load(get(:entry),l[:entry_cell]),i64(0))),
           i32_store(get(:entry),get(:slot)),
           i64_store(get(:entry),call('capture_new_cell'),l[:entry_cell])]
        when 'capture_close_env'
          [set(:p,call('capture_validate_object',get(:env),i32(l[:env_kind]))),
           guard(node(:i32_ne,i32_load(get(:p),4),i32(0))),
           i32_store(get(:p),i32(1),4),
           put_global('capture_open_env_count',node(:i32_sub,global('capture_open_env_count'),i32(1)))]
        when 'capture_find_cell'
          entry=node(:i32_add,get(:p),node(:i32_add,i32(l[:env_base_bytes]),node(:i32_mul,get(:i),i32(l[:entry_bytes]))))
          [guard(node(:i32_gt_u,get(:depth),i32(255))),
           node(:block,arguments:[:ancestors_done],bodies:[[node(:loop,arguments:[:ancestors],bodies:[[
             set(:p,call('capture_validate_object',get(:env),i32(l[:env_kind]))),
             node(:br_if, node(:i32_eqz,get(:depth)),arguments:[:ancestors_done]),
             set(:env,i64_load(get(:p),l[:env_parent])),set(:depth,node(:i32_sub,get(:depth),i32(1))),
             node(:br,arguments:[:ancestors])
           ]])]]),
           guard(node(:i32_ne,i32_load(get(:p),l[:env_owner]),get(:owner))),
           node(:block,arguments:[:slots_done],bodies:[[node(:loop,arguments:[:slots],bodies:[[
             node(:br_if,node(:i32_ge_u,get(:i),i32_load(get(:p),l[:env_count])),arguments:[:slots_done]),
             set(:entry,entry),
             node(:if,node(:i32_eq,i32_load(get(:entry)),get(:slot)),bodies:[[node(:return,i64_load(get(:entry),l[:entry_cell]))]]),
             set(:i,node(:i32_add,get(:i),i32(1))),node(:br,arguments:[:slots])
           ]])]]),node(:unreachable)]
        when 'capture_bind_closure'
          [set(:r,call('find_activation',get(:token))),
           guard(node(:i32_ne,i32_load(get(:r),8),i32(3))),guard(node(:i32_ne,i32_load(get(:r),12),i32(1))),
           set(:p,call('capture_validate_object',get(:env),i32(l[:env_kind]))),
           guard(node(:i32_ne,i32_load(get(:p),l[:env_owner]),get(:owner))),guard(node(:i32_ne,i32_load(get(:p),4),i32(0))),
           set(:cursor,global('capture_binding_head')),
           node(:block,arguments:[:scan_done],bodies:[[node(:loop,arguments:[:scan],bodies:[[
             node(:br_if,node(:i32_eqz,get(:cursor)),arguments:[:scan_done]),
             guard(node(:i64_eq,i64_load(get(:cursor)),get(:token))),
             set(:cursor,i32_load(get(:cursor),12)),node(:br,arguments:[:scan])
           ]])]]),
           set(:p,call('alloc',i32(l[:binding_bytes]))),i64_store(get(:p),get(:token)),
           i32_store(get(:p),node(:i32_wrap_i64,get(:env)),8),
           i32_store(get(:p),global('capture_binding_head'),12),put_global('capture_binding_head',get(:p))]
        when 'capture_closure_env'
          [set(:r,call('find_activation',get(:token))),guard(node(:i32_ne,i32_load(get(:r),8),i32(3))),
           guard(node(:i32_ne,i32_load(get(:r),12),i32(1))),set(:p,global('capture_binding_head')),
           node(:block,arguments:[:not_found],bodies:[[node(:loop,arguments:[:scan],bodies:[[
             node(:br_if,node(:i32_eqz,get(:p)),arguments:[:not_found]),
             node(:if,node(:i64_eq,i64_load(get(:p)),get(:token)),bodies:[[
               set(:env,node(:i64_extend_i32_u,i32_load(get(:p),8))),
               set(:r,call('capture_validate_object',get(:env),i32(l[:env_kind]))),
               guard(node(:i32_ne,i32_load(get(:r),l[:env_owner]),get(:owner))),
               guard(node(:i32_ne,i32_load(get(:r),4),i32(0))),node(:return,get(:env))
             ]]),set(:p,i32_load(get(:p),12)),node(:br,arguments:[:scan])
           ]])]]),node(:unreachable)]
        end
      end
    end
  end
end
