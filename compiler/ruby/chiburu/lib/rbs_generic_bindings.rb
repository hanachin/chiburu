# frozen_string_literal: true
require_relative 'instance_type'

module ChiburuPrototype
  # Substitutions belong to one value. They never modify the RBS catalog.
  # Unsupported syntax/overloads and unknown actuals do not invent a binding.
  class RbsGenericBindings
    def initialize(types, classes:)
      @types = types
      @classes = classes
    end

    def construct(owner, actuals)
      params = @types.type_parameters(owner)
      return InstanceType.nominal(owner) if params.nil? || params.empty?
      return InstanceType.nominal(owner, params.map { nil }) if @types.type_parameter_bounds(owner)&.any?
      rows = @types.methods["#{owner}#initialize"]
      return InstanceType.nominal(owner, params.map { nil }) unless rows && !rows.empty?
      values = rows.map do |mt|
        fn = mt.type
        next unless mt.type_params.empty? && fn.required_positionals.length == actuals.length &&
          fn.optional_positionals.empty? && fn.rest_positionals.nil? && fn.trailing_positionals.empty? &&
          fn.required_keywords.empty? && fn.optional_keywords.empty? && fn.rest_keywords.nil?
        env = {}
        fn.required_positionals.zip(actuals).each do |formal, actual|
          next unless formal.type.is_a?(RBS::Types::Variable) && params.include?(formal.type.name.to_s)
          key = formal.type.name.to_s
          env[key] = env.key?(key) ? env[key]&.join(actual) : actual
        end
        next unless fn.required_positionals.zip(actuals).all? do |formal, actual|
          accepts?(formal.type, actual, scope: owner, env: env, variables: params)
        end
        params.map { |key| env[key] }
      end
      # Do not choose an overload by convenient type evidence.
      args = values.first if values.all? && values.all? { |v| v == values.first }
      InstanceType.nominal(owner, args || params.map { nil })
    end

    def field(value, owner, field)
      return unless value.is_a?(InstanceType)
      params = @types.type_parameters(owner)
      return unless params
      rows = value.alternatives.map do |row|
        # Generic superclass substitution needs a separate ancestry relation.
        next unless row['name'] == owner && row['args'].length == params.length
        resolve(@types.field_type(owner, field), scope: owner, env: params.zip(row['args']).to_h)
      end
      return unless rows.all?
      rows.reduce { |left, right| left&.join(right) }
    end

    def resolve(type, scope:, env: {})
      case type
      when RBS::Types::Variable then env[type.name.to_s]
      when RBS::Types::ClassInstance
        name = type.name.to_s.delete_prefix('::')
        candidates = type.name.namespace.absolute? ? [name] :
          scope.split('::').length.downto(0).map { |i| (scope.split('::').take(i) + [name]).join('::') }
        name = candidates.find { |n| @classes.key?(n) }
        return unless name
        InstanceType.nominal(name, type.args.map { |arg| resolve(arg, scope: scope, env: env) })
      when RBS::Types::Union
        rows = type.types.map { |t| resolve(t, scope: scope, env: env) }
        rows.reduce { |a, b| a&.join(b) } if rows.all?
      when RBS::Types::Optional
        resolve(type.type, scope: scope, env: env)&.join(InstanceType.nominal('NilClass')) if @classes.key?('NilClass')
      when RBS::Types::Bases::Nil
        InstanceType.nominal('NilClass') if @classes.key?('NilClass')
      end
    end

    def method_return(mapping, receiver, actuals)
      owner = mapping.split('#',2).first
      params = @types.type_parameters(owner) || []
      return unless receiver.is_a?(InstanceType)
      alternatives = receiver.alternatives.map do |row|
        next unless row['name'] == owner && row['args'].length == params.length
        overloads = @types.call_contract(mapping, positional_count: actuals.length,
          block_presence: 'known_nil', keywords: 'none').overloads
        next if overloads.empty?
        results = overloads.map do |mt|
          fn = mt.type
          next unless mt.type_params.all? { |p| p.upper_bound_type.nil? } &&
            fn.required_positionals.length == actuals.length && fn.optional_positionals.empty? &&
            fn.rest_positionals.nil? && fn.trailing_positionals.empty? && fn.required_keywords.empty? &&
            fn.optional_keywords.empty? && fn.rest_keywords.nil?
          env = params.zip(row['args']).to_h
          method_params = mt.type_params.map { |p| p.name.to_s }
          method_params.each { |name| env[name] = nil }
          assigned = {}
          fn.required_positionals.zip(actuals).each do |formal, actual|
            next unless formal.type.is_a?(RBS::Types::Variable) && method_params.include?(formal.type.name.to_s)
            key = formal.type.name.to_s
            env[key] = assigned[key] ? env[key]&.join(actual) : actual
            assigned[key] = true
          end
          next unless fn.required_positionals.zip(actuals).all? do |formal, actual|
            accepts?(formal.type, actual, scope: owner, env: env, variables: method_params)
          end
          resolve(fn.return_type, scope: owner, env: env)
        end
        results.reduce { |left,right| left&.join(right) } if results.all?
      end
      alternatives.reduce { |left,right| left&.join(right) } if alternatives.all?
    end

    private

    def accepts?(formal, actual, scope:, env:, variables:)
      return true if formal.is_a?(RBS::Types::Variable) && variables.include?(formal.name.to_s)
      return true if formal.is_a?(RBS::Types::Bases::Any)
      expected = resolve(formal, scope: scope, env: env)
      actual && expected && complete_type?(expected) && actual == expected
    end

    def complete_type?(type)
      type.alternatives.all? { |row| row['args'].all? { |arg| arg && complete_type?(arg) } }
    end
  end
end
