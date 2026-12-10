# frozen_string_literal: true

require_relative 'shared_frame_ir'

module ChiburuPrototype
  module ModuleIR
    # Structural forms of the four dynamic return-owner validation functions.
    # Their operands are explicit IREPFlow nodes and their WAT is emitted only
    # through SharedFrameWatWriter.
    class ReturnControl < SharedFrame
      SIGNATURES = {
        'bind_method_activation' => [{id: :i64, method: :i32, parent: :i64}, {p: :i32}, []],
        'validate_return_owner' => [{id: :i64, method: :i32, self: :i64}, {p: :i32, cursor: :i64}, []],
        'validate_closure_return_owner' => [{closure: :i64, owner: :i64, method: :i32, self: :i64}, {p: :i32}, []],
        'validate_return_target' => [{id: :i64, self: :i64}, {p: :i32}, []]
      }.transform_values { |entry| entry.map(&:freeze).freeze }.freeze

      def initialize(id, literal_return: false)
        @params, @locals, @results = SIGNATURES.fetch(id) { raise Invalid, 'unknown return-control helper' }
        raise Invalid, 'literal_return must be boolean' unless [true, false].include?(literal_return)
        @id = id.dup.freeze
        @origin = ModuleIR.freeze_copy({'stage'=>'return_control','helper'=>id})
        @nodes = build(id, literal_return).freeze
        freeze
      end

      def function
        slots = (params.keys + locals.keys).each_with_index.to_h
        Function.new(id:id, params:params.values, locals:locals.values, results:results,
          body:lower(locals:slots), origin:origin)
      end

      def self.runtime_fields(literal_return: false)
        writer=ReturnControlWatWriter.new
        exports=['(export "_gate35_target_probe" (func $validate_return_owner))',
          '(export "_gate35_closure_owner_probe" (func $validate_closure_return_owner))']
        functions=%w[bind_method_activation validate_return_owner validate_closure_return_owner validate_return_target].map do |id|
          writer.write(new(id,literal_return:id=='validate_closure_return_owner' && literal_return))
        end
        (exports+functions).join("\n")
      end

      private

      def i64_load(value, offset=0) = node(:i64_load,value,arguments:[offset,8])
      def i32_store(base,value,offset=0) = node(:i32_store,base,value,arguments:[offset,4])
      def i64_store(base,value,offset=0) = node(:i64_store,base,value,arguments:[offset,8])
      def guard(condition) = node(:if,condition,bodies:[[node(:unreachable)]])
      def valid_activation(pointer)
        node(:i32_or,
          node(:i32_ne,node(:i32_load,pointer,arguments:[8,4]),i32(1)),
          node(:i32_ne,node(:i32_load,get(:p),arguments:[12,4]),i32(1)))
      end

      def build(id, literal_return)
        case id
        when 'bind_method_activation'
          [set(:p,call('find_activation',get(:id))),
           guard(valid_activation(get(:p))),
           guard(node(:i32_ne,node(:i32_load,get(:p),arguments:[52,4]),i32(0))),
           i32_store(get(:p),get(:method),52),i64_store(get(:p),get(:parent),56)]
        when 'validate_return_owner'
          [set(:p,call('find_activation',get(:id))),
           guard(valid_activation(get(:p))),
           guard(node(:i32_ne,node(:i32_load,get(:p),arguments:[52,4]),get(:method))),
           guard(node(:i64_ne,i64_load(get(:p),40),get(:self))),
           set(:cursor,node(:global_get,arguments:[Ref.new(:global,'current_method_token')])),
           node(:loop,arguments:[:owner_chain],bodies:[[
             guard(node(:i64_eqz,get(:cursor))),
             node(:if,node(:i64_eq,get(:cursor),get(:id)),bodies:[[node(:return)]]),
             set(:p,call('find_activation',get(:cursor))),
             guard(valid_activation(get(:p))),
             set(:cursor,i64_load(get(:p),56)),
             node(:br,arguments:[:owner_chain])
           ]])]
        when 'validate_closure_return_owner'
          owner_validation=literal_return ? 'validate_literal_return_owner' : 'validate_return_owner'
          [set(:p,call('find_activation',get(:closure))),
           guard(node(:i32_or,
             node(:i32_ne,node(:i32_load,get(:p),arguments:[8,4]),i32(3)),
             node(:i32_ne,node(:i32_load,get(:p),arguments:[12,4]),i32(1)))),
           guard(node(:i64_ne,i64_load(get(:p),24),get(:owner))),
           guard(node(:i64_ne,i64_load(get(:p),40),get(:self))),
           call(owner_validation,get(:owner),get(:method),get(:self))]
        when 'validate_return_target'
          [set(:p,call('find_activation',get(:id))),
           call('validate_return_owner',get(:id),node(:i32_load,get(:p),arguments:[52,4]),get(:self))]
        end
      end
    end

    class ReturnControlWatWriter < SharedFrameWatWriter
      def write(helper)
        raise Invalid, 'return control IR required' unless helper.is_a?(ReturnControl)
        params=helper.params.map { |n,t| "(param $#{n} #{t})" }.join(' ')
        locals=helper.locals.map { |n,t| "(local $#{n} #{t})" }.join(' ')
        result=helper.results.empty? ? '' : "(result #{helper.results.join(' ')})"
        "(func $#{helper.id} #{params} #{result} #{locals} #{write_sequence(helper.nodes)})"
      end
    end
  end
end
