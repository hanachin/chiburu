# frozen_string_literal: true

require_relative 'return_control_ir'
require_relative 'closure_values'

module ChiburuPrototype
  module ModuleIR
    # Return-owner checks for saved Proc invocations, structurally encoded.
    class ProcReturnControl < ReturnControl
      EXTRA_SIGNATURES = {
        'validate_literal_return_owner' => [{owner: :i64, code: :i32, self: :i64}, {p: :i32}, []],
        'validate_saved_proc_return_target' => [{target: :i64, self: :i64}, {p: :i32, cursor: :i64}, []]
      }.transform_values { |entry| entry.map(&:freeze).freeze }.freeze

      def initialize(id)
        @params,@locals,@results=EXTRA_SIGNATURES.fetch(id) { raise Invalid, 'unknown Proc return-control helper' }
        @id=id.dup.freeze
        @origin=ModuleIR.freeze_copy({'stage'=>'proc_return_control','helper'=>id,
          'proc_invocation_kind'=>ClosureValues::PROC_INVOCATION_KIND})
        @nodes=build_proc_return(id).freeze
        freeze
      end

      private

      def i64_load(value,offset=0) = node(:i64_load,value,arguments:[offset,8])
      def guard(condition) = node(:if,condition,bodies:[[node(:unreachable)]])

      def build_proc_return(id)
        case id
        when 'validate_literal_return_owner'
          [set(:p,call('find_activation',get(:owner))),
           node(:if,node(:i32_eq,node(:i32_load,get(:p),arguments:[8,4]),i32(ClosureValues::PROC_INVOCATION_KIND)),
             bodies:[[guard(node(:i32_ne,node(:i32_load,get(:p),arguments:[32,4]),get(:code))),
               call('validate_saved_proc_return_target',get(:owner),get(:self))],
               [call('validate_return_owner',get(:owner),get(:code),get(:self))]])]
        when 'validate_saved_proc_return_target'
          [set(:p,call('find_activation',get(:target))),
           node(:if,node(:i32_eq,node(:i32_load,get(:p),arguments:[8,4]),i32(1)),
             bodies:[[call('validate_return_target',get(:target),get(:self)),node(:return)]]),
           guard(node(:i32_or,
             node(:i32_ne,node(:i32_load,get(:p),arguments:[8,4]),i32(ClosureValues::PROC_INVOCATION_KIND)),
             node(:i32_ne,node(:i32_load,get(:p),arguments:[12,4]),i32(1)))),
           guard(node(:i64_ne,i64_load(get(:p),40),get(:self))),
           set(:cursor,node(:global_get,arguments:[Ref.new(:global,'current_proc_token')])),
           node(:loop,arguments:[:ancestors],bodies:[[
             node(:if,node(:i64_eq,get(:cursor),get(:target)),bodies:[[node(:return)]]),
             guard(node(:i64_eqz,get(:cursor))),
             set(:cursor,call('proc_parent',get(:cursor))),
             node(:br,arguments:[:ancestors])
           ]])]
        end
      end
    end
  end
end
