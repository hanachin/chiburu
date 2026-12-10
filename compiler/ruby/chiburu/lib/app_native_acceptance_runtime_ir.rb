# frozen_string_literal: true

require_relative 'shared_frame_ir'
require_relative 'closure_values'

module ChiburuPrototype
  module ModuleIR
    # Typed builders for the native app-closure acceptance lifecycle.
    class AppNativeAcceptanceRuntime < SharedFrame
      SIGNATURES={
        'app_native_accept_owner'=>[{owner: :i64,closure: :i64},{p: :i32,c: :i32},[:i32]],
        'app_native_accept_current_owner'=>[{owner: :i64},{},[]],
        'app_native_accept_record'=>[{token: :i64,owner: :i64,closure: :i64,c: :i32},{p: :i32},[]],
        'app_native_accept_begin'=>[{closure: :i64,owner: :i64},{c: :i32,token: :i64},[:i64]],
        'app_native_accept_validate'=>[{token: :i64,owner: :i64,closure: :i64},{c: :i32},[]],
        'app_native_accept_end'=>[{token: :i64,owner: :i64,closure: :i64,previous_break_owner: :i64,previous_flags: :i32},{c: :i32,previous: :i32},[]]
      }.transform_values { |entry| entry.map(&:freeze).freeze }.freeze

      def initialize(id)
        @params,@locals,@results=SIGNATURES.fetch(id) { raise Invalid,'unknown app native acceptance helper' }
        @id=id.dup.freeze
        @origin=ModuleIR.freeze_copy({'stage'=>'app_native_acceptance_runtime','helper'=>id,
          'closure_kind'=>ClosureValues::CLOSURE_KIND,'invocation_kind'=>ClosureValues::PROC_INVOCATION_KIND,
          'inactive_break'=>ClosureValues::INACTIVE_BREAK})
        @nodes=build_acceptance(id).freeze
        freeze
      end

      def function
        slots=(params.keys+locals.keys).each_with_index.to_h
        Function.new(id:id,params:params.values,locals:locals.values,results:results,
          body:lower(locals:slots),origin:origin)
      end

      def self.runtime_fields
        writer=SharedFrameWatWriter.new
        %w[app_native_accept_owner app_native_accept_current_owner app_native_accept_record app_native_accept_begin app_native_accept_validate app_native_accept_end].map do |id|
          writer.write(new(id))
        end.join("\n")
      end

      private
      def i32_load(base,offset=0) = node(:i32_load,base,arguments:[offset,4])
      def i64_load(base,offset=0) = node(:i64_load,base,arguments:[offset,8])
      def i32_store(base,value,offset=0) = node(:i32_store,base,value,arguments:[offset,4])
      def i64_store(base,value,offset=0) = node(:i64_store,base,value,arguments:[offset,8])
      def global(name) = node(:global_get,arguments:[Ref.new(:global,name)])
      def put_global(name,value) = node(:global_set,value,arguments:[Ref.new(:global,name)])
      def guard(condition) = node(:if,condition,bodies:[[node(:unreachable)]])
      def and_op(a,b) = node(:i32_and,a,b)

      def build_acceptance(id)
        case id
        when 'app_native_accept_owner'
          [set(:c,call('capture_validate_object',get(:closure),i32(ClosureValues::CLOSURE_KIND))),
           set(:p,call('find_activation',get(:owner))),
           guard(node(:i32_ne,i32_load(get(:p),12),i32(1))),
           guard(and_op(node(:i32_ne,i32_load(get(:p),8),i32(1)),node(:i32_ne,i32_load(get(:p),8),i32(ClosureValues::PROC_INVOCATION_KIND)))),
           guard(node(:i64_ne,i64_load(get(:p),40),i64_load(get(:c),40))),get(:c)]
        when 'app_native_accept_current_owner'
          current=node(:if,node(:i64_ne,global('current_proc_token'),i64(0)),
            bodies:[[global('current_proc_token')],[global('current_method_token')]],results:[:i64])
          [guard(node(:i64_ne,get(:owner),current))]
        when 'app_native_accept_record'
          [set(:p,call('find_activation',get(:token))),
           guard(or_op(node(:i32_ne,i32_load(get(:p),8),i32(2)),node(:i32_ne,i32_load(get(:p),12),i32(1)))),
           guard(or_op(node(:i64_ne,i64_load(get(:p),16),get(:closure)),node(:i64_ne,i64_load(get(:p),24),get(:owner)))),
           guard(node(:i32_ne,i32_load(get(:p),32),i32_load(get(:c),32))),
           guard(node(:i64_ne,i64_load(get(:p),40),i64_load(get(:c),40)))]
        when 'app_native_accept_begin'
          [set(:c,call('app_native_accept_owner',get(:owner),get(:closure))),
           call('app_native_accept_current_owner',get(:owner)),
           set(:token,global('block_next_token')),guard(node(:i64_eqz,get(:token))),
           put_global('block_next_token',node(:i64_add,get(:token),i64(1))),
           call('record_activation',get(:token),i32(2),get(:closure),get(:owner),i32_load(get(:c),32),i64_load(get(:c),40)),
           put_global('block_token_count',node(:i32_add,global('block_token_count'),i32(1))),
           i64_store(get(:c),get(:token),72),
           i32_store(get(:c),and_op(i32_load(get(:c),84),i32(~ClosureValues::INACTIVE_BREAK)),84),
           get(:token)]
        when 'app_native_accept_validate'
          [set(:c,call('app_native_accept_owner',get(:owner),get(:closure))),
           call('app_native_accept_record',get(:token),get(:owner),get(:closure),get(:c)),
           guard(node(:i64_ne,i64_load(get(:c),72),get(:token))),
           guard(and_op(i32_load(get(:c),84),i32(ClosureValues::INACTIVE_BREAK)))]
        when 'app_native_accept_end'
          [call('app_native_accept_validate',get(:token),get(:owner),get(:closure)),
           call('app_native_accept_current_owner',get(:owner)),
           set(:c,node(:i32_wrap_i64,get(:closure))),
           node(:if,node(:i32_eqz,and_op(get(:previous_flags),i32(ClosureValues::INACTIVE_BREAK))),bodies:[[
             guard(node(:i64_eq,get(:previous_break_owner),get(:token))),
             set(:previous,call('find_activation',get(:previous_break_owner))),
             node(:drop,call('app_native_accept_owner',i64_load(get(:previous),24),get(:closure))),
             call('app_native_accept_record',get(:previous_break_owner),i64_load(get(:previous),24),get(:closure),get(:c))
           ]]),
           i64_store(get(:c),get(:previous_break_owner),72),i32_store(get(:c),get(:previous_flags),84),
           call('retire_activation',get(:token))]
        end
      end
      def or_op(a,b) = node(:i32_or,a,b)
    end
  end
end
