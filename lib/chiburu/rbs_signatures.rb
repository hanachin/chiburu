# frozen_string_literal: true
require "rbs"

module Chiburu
  class RbsSignatures
    UNKNOWN = Object.new.freeze

    BUILTIN_INSTANCES = {
      "Array" => :array,
      "Hash" => :hash,
      "String" => :string,
      "Range" => :range,
      "Integer" => :integer,
      "Float" => :float,
      "Symbol" => :symbol,
      "Proc" => :proc,
      "Set" => :set,
      "Enumerator" => :enumerator
    }.freeze
    BUILTIN_SINGLETONS = BUILTIN_INSTANCES.to_h { |name, owner| [name, :"#{owner}_class"] }.freeze

    MethodContract = Struct.new(:owner_name, :kind, :name, :function, :namespace, keyword_init: true)

    def initialize(sources)
      @methods = Hash.new { |hash, key| hash[key] = [] }
      @constants = {}
      @aliases = {}
      @instance_variables = {}
      Array(sources).each { |source| parse(source) }
    end

    def constant_owner(name)
      @constants[name.to_s]
    end

    def return_types(receiver_types, method, arguments)
      receiver_types = Array(receiver_types)
      return nil if receiver_types.empty?

      results = receiver_types.map do |receiver|
        owner = receiver_identity(receiver)
        return nil unless owner
        contracts = method_contracts(owner, method)
        return nil if contracts.empty?
        result_for_contracts(contracts, arguments, receiver)
      end
      return nil if results.any?(&:nil?)
      return UNKNOWN if results.any? { |result| result.equal?(UNKNOWN) }
      results.flatten.uniq
    end

    # Preserve finite Array element and tuple shapes in addition to the
    # top-level owners returned by return_types. Ambiguous contracts fall back
    # to the existing owner-only result.
    def return_shape(receiver_types, method, arguments)
      shapes = Array(receiver_types).map do |receiver|
        owner = receiver_identity(receiver)
        return nil unless owner
        selected = selected_contracts(method_contracts(owner, method), arguments)
        return nil if selected.empty?
        selected.map { |contract| type_shape(contract.function.return_type, contract.namespace, receiver) }
      end.flatten
      return nil if shapes.empty? || shapes.any?(&:nil?)
      shapes.reduce { |left, right| merge_shapes(left, right) }
    end

    def instance_variable_shape(receiver_types, name)
      shapes = Array(receiver_types).map do |receiver|
        owner = receiver_identity(receiver)
        return nil unless owner && owner[:kind] == :instance
        type = @instance_variables[[owner[:name], name.to_s]]
        return nil unless type
        type_shape(type, owner[:name], receiver)
      end
      return nil if shapes.empty? || shapes.any?(&:nil?)
      shapes.reduce { |left, right| merge_shapes(left, right) }
    end

    # Key types for Hash values admitted by the selected return overloads.
    # Non-Hash union members contribute nothing; an untyped Hash key keeps the
    # result conservative. This lets focus-time selection distinguish JSON
    # Hash[String, ...] values from arbitrary Ruby Hash keys.
    def return_hash_key_types(receiver_types, method, arguments)
      receiver_types = Array(receiver_types)
      return nil if receiver_types.empty?

      results = receiver_types.map do |receiver|
        owner = receiver_identity(receiver)
        return nil unless owner
        contracts = method_contracts(owner, method)
        return nil if contracts.empty?
        hash_key_result_for_contracts(contracts, arguments, receiver)
      end
      return nil if results.any?(&:nil?)
      return UNKNOWN if results.any? { |result| result.equal?(UNKNOWN) }
      results.flatten.uniq
    end

    # Returns the positional parameter types admitted by every overload. Missing
    # positions do not add a type; `untyped` makes only that position unknown.
    # The TypeVM uses this as an entry contract for methods retained after focus.
    def parameter_types(receiver, method)
      owner = receiver_identity(receiver)
      return nil unless owner
      contracts = method_contracts(owner, method)
      return nil if contracts.empty?
      parameter_types_for_contracts(contracts, receiver)
    end

    private

    def parse(source)
      parsed = RBS::Parser.parse_signature(source.to_s)
      declarations = if parsed.is_a?(Array) && parsed.size == 3 && parsed.first.is_a?(RBS::Buffer)
        parsed[2]
      else
        parsed
      end
      collect_aliases(declarations, nil)
      collect_declarations(declarations, nil)
    end

    def collect_aliases(declarations, namespace)
      declarations.each do |declaration|
        case declaration
        when RBS::AST::Declarations::TypeAlias
          name = qualified_name(declaration.name, namespace)
          @aliases[name] = [declaration.type, namespace]
        when RBS::AST::Declarations::Class, RBS::AST::Declarations::Module
          name = qualified_name(declaration.name, namespace)
          nested = declaration.members.select { |member| declaration_node?(member) }
          collect_aliases(nested, name)
        end
      end
    end

    def collect_declarations(declarations, namespace)
      declarations.each do |declaration|
        next unless declaration.is_a?(RBS::AST::Declarations::Class) || declaration.is_a?(RBS::AST::Declarations::Module)
        name = qualified_name(declaration.name, namespace)
        @constants[name] = singleton_owner(name)
        declaration.members.each do |member|
          if member.is_a?(RBS::AST::Members::MethodDefinition)
            kinds = member.kind == :singleton_instance ? %i[singleton instance] : [member.kind]
            kinds.each do |kind|
              member.overloads.each do |overload|
                method_type = overload.respond_to?(:method_type) ? overload.method_type : overload
                function = method_type.respond_to?(:type) ? method_type.type : method_type
                @methods[[name, kind, member.name.to_s]] << MethodContract.new(
                  owner_name: name, kind: kind, name: member.name.to_s,
                  function: function, namespace: name
                )
              end
            end
          elsif member.is_a?(RBS::AST::Members::InstanceVariable)
            @instance_variables[[name, member.name.to_s]] = member.type
          elsif declaration_node?(member)
            collect_declarations([member], name)
          end
        end
      end
    end

    def declaration_node?(node)
      node.is_a?(RBS::AST::Declarations::Class) || node.is_a?(RBS::AST::Declarations::Module) ||
        node.is_a?(RBS::AST::Declarations::TypeAlias)
    end

    def qualified_name(type_name, namespace)
      text = type_name.to_s.sub(/\A::/, "")
      return text if type_name.namespace.absolute? || !type_name.namespace.path.empty? || namespace.nil? || namespace.empty?
      "#{namespace}::#{text}"
    end

    def singleton_owner(name)
      BUILTIN_SINGLETONS.fetch(name) { :"rbs_singleton:#{name}" }
    end

    def instance_owner(name)
      BUILTIN_INSTANCES.fetch(name) { :"rbs:#{name}" }
    end

    def receiver_identity(owner)
      if (name = BUILTIN_INSTANCES.key(owner))
        {name: name, kind: :instance}
      elsif (name = BUILTIN_SINGLETONS.key(owner))
        {name: name, kind: :singleton}
      else
        text = owner.to_s
        case text
        when /\Auser_class:(.+)\z/, /\Arbs_singleton:(.+)\z/
          name = Regexp.last_match(1)
          return nil if name.start_with?("#")
          {name: name, kind: :singleton}
        when /\Auser:(.+)\z/, /\Arbs:(.+)\z/
          name = Regexp.last_match(1)
          return nil if name.start_with?("#")
          {name: name, kind: :instance}
        end
      end
    end

    def method_contracts(owner, method)
      key = [owner.fetch(:name), owner.fetch(:kind), method.to_s]
      exact = @methods[key]
      return exact unless exact.empty?

      # Snapshot user-class identities currently store only the local constant
      # name (for example `Input`, not `Chiburu::Input`). Accept a unique RBS
      # suffix match, but never guess when more than one namespace matches.
      suffix = "::#{owner.fetch(:name)}"
      candidates = @methods.filter_map do |(name, kind, candidate_method), contracts|
        next unless kind == owner.fetch(:kind) && candidate_method == method.to_s
        contracts if name.end_with?(suffix)
      end
      candidates.size == 1 ? candidates.first : []
    end

    def result_for_contracts(contracts, arguments, receiver)
      selected = selected_contracts(contracts, arguments)
      return nil if selected.empty?
      returns = selected.map do |contract|
        type_result(contract.function.return_type, contract.namespace, receiver)
      end
      return UNKNOWN if returns.any? { |result| result.equal?(UNKNOWN) }
      returns.flatten.uniq
    end

    def hash_key_result_for_contracts(contracts, arguments, receiver)
      selected = selected_contracts(contracts, arguments)
      return nil if selected.empty?
      returns = selected.map do |contract|
        hash_key_type_result(contract.function.return_type, contract.namespace, receiver)
      end
      return UNKNOWN if returns.any? { |result| result.equal?(UNKNOWN) }
      returns.flatten.uniq
    end

    def selected_contracts(contracts, arguments)
      matches = contracts.filter_map do |contract|
        score = function_match_score(contract.function, arguments, contract.namespace)
        score && [score, contract]
      end
      return [] if matches.empty?
      best = matches.map(&:first).max
      matches.select { |score, _contract| score == best }.map(&:last)
    end

    def parameter_types_for_contracts(contracts, receiver)
      rows = contracts.filter_map do |contract|
        function = contract.function
        # Mapping trailing parameters around a rest parameter needs the target
        # bytecode arity. Stay conservative until TypeVM asks for that shape.
        next if function.rest_positionals && !function.trailing_positionals.empty?
        leading = function.required_positionals + function.optional_positionals
        trailing = function.rest_positionals ? [] : function.trailing_positionals
        positionals = (leading + trailing).map do |param|
          type_result(param.type, contract.namespace, receiver)
        end
        rest = function.rest_positionals && type_result(function.rest_positionals.type, contract.namespace, receiver)
        {positionals: positionals, rest: rest}
      end
      return nil if rows.empty?

      max = rows.map { |row| row.fetch(:positionals).length }.max || 0
      positionals = Array.new(max) do |index|
        present = rows.filter_map { |row| row.fetch(:positionals)[index] }
        merge_parameter_results(present) unless present.empty?
      end
      rests = rows.filter_map { |row| row.fetch(:rest) }
      {positionals: positionals, rest: rests.empty? ? nil : merge_parameter_results(rests)}
    end

    def merge_parameter_results(results)
      return UNKNOWN if results.any? { |result| result.equal?(UNKNOWN) }
      results.flatten.uniq
    end

    def function_match_score(function, arguments, namespace)
      required = function.required_positionals
      optional = function.optional_positionals
      trailing = function.trailing_positionals
      rest = function.rest_positionals
      minimum = required.length + trailing.length
      maximum = rest ? nil : minimum + optional.length
      return nil if arguments.length < minimum || (maximum && arguments.length > maximum)
      return nil unless function.required_keywords.empty? && function.optional_keywords.empty? && function.rest_keywords.nil?

      score = 0
      required.each_with_index do |param, index|
        matched = argument_match_score(param.type, arguments[index], namespace)
        return nil unless matched
        score += matched
      end

      optional_count = [arguments.length - required.length - trailing.length, optional.length].min
      optional_count.times do |offset|
        matched = argument_match_score(optional[offset].type, arguments[required.length + offset], namespace)
        return nil unless matched
        score += matched
      end

      if rest
        rest_start = required.length + optional_count
        rest_end = arguments.length - trailing.length
        (rest_start...rest_end).each do |index|
          matched = argument_match_score(rest.type, arguments[index], namespace)
          return nil unless matched
          score += matched
        end
      end

      trailing.each_with_index do |param, offset|
        index = arguments.length - trailing.length + offset
        matched = argument_match_score(param.type, arguments[index], namespace)
        return nil unless matched
        score += matched
      end
      score
    end

    def argument_match_score(type, argument, namespace)
      return 0 if any_type?(type)

      case type
      when RBS::Types::Literal
        return nil unless argument[:literal_known] && argument[:literal] == type.literal
        100
      when RBS::Types::Optional
        scores = [argument_match_score(type.type, argument, namespace)]
        scores << argument_match_score(RBS::Types::Bases::Nil.new(location: nil), argument, namespace)
        scores.compact.max
      when RBS::Types::Union
        type.types.filter_map { |member| argument_match_score(member, argument, namespace) }.max
      when RBS::Types::Bases::Nil
        known_argument_type_score(argument, :nil, 30)
      when RBS::Types::Bases::Bool
        known_argument_type_score(argument, :bool, 30)
      when RBS::Types::ClassInstance
        known_argument_type_score(argument, instance_owner(resolve_type_name(type.name, namespace)), 20)
      when RBS::Types::ClassSingleton
        known_argument_type_score(argument, singleton_owner(resolve_type_name(type.name, namespace)), 20)
      when RBS::Types::Tuple
        known_argument_type_score(argument, :array, 20)
      when RBS::Types::Record
        known_argument_type_score(argument, :hash, 20)
      when RBS::Types::Alias
        aliased = resolve_alias(type.name, namespace)
        aliased && argument_match_score(aliased[0], argument, aliased[1])
      else
        nil
      end
    end

    def known_argument_type_score(argument, expected, score)
      return 1 if argument[:unknown]
      actual = Array(argument[:types])
      return nil if actual.empty? || !actual.all? { |type| type == expected }
      score
    end

    def type_shape(type, namespace, receiver, depth = 0)
      return nil if depth > 8
      case type
      when RBS::Types::Optional
        merge_shapes(type_shape(type.type, namespace, receiver, depth + 1), {types: [:nil]})
      when RBS::Types::Union
        type.types.map { |member| type_shape(member, namespace, receiver, depth + 1) }
            .reduce { |left, right| merge_shapes(left, right) }
      when RBS::Types::Tuple
        elements = type.types.each_with_index.to_h do |member, index|
          [index, type_shape(member, namespace, receiver, depth + 1)]
        end
        return nil if elements.value?(nil)
        {types: [:array], elements: elements}
      when RBS::Types::ClassInstance
        name = resolve_type_name(type.name, namespace)
        if name == 'Array' && type.args.size == 1
          element = type_shape(type.args.first, namespace, receiver, depth + 1)
          return nil unless element
          {types: [:array], element: element}
        else
          types = type_result(type, namespace, receiver)
          types.equal?(UNKNOWN) ? nil : {types: types}
        end
      when RBS::Types::Alias
        aliased = resolve_alias(type.name, namespace)
        aliased && type_shape(aliased[0], aliased[1], receiver, depth + 1)
      else
        types = type_result(type, namespace, receiver)
        types.equal?(UNKNOWN) ? nil : {types: types}
      end
    end

    def merge_shapes(left, right)
      return nil unless left && right
      types = (left.fetch(:types) | right.fetch(:types))
      arrays = [left, right].select { |shape| shape.fetch(:types).include?(:array) }
      result = {types: types}
      if arrays.size == 1
        result[:elements] = arrays[0][:elements] if arrays[0].key?(:elements)
        result[:element] = arrays[0][:element] if arrays[0].key?(:element)
      elsif arrays.size == 2
        if arrays.all? { |shape| shape[:elements] && shape[:elements].keys == arrays[0][:elements].keys }
          result[:elements] = arrays[0][:elements].to_h do |index, value|
            [index, merge_shapes(value, arrays[1][:elements][index])]
          end
          return nil if result[:elements].value?(nil)
        end
        result[:element] = merge_shapes(arrays[0][:element], arrays[1][:element]) if arrays.all? { |shape| shape[:element] }
      end
      result
    end

    def type_result(type, namespace, receiver)
      return UNKNOWN if any_type?(type) || type.is_a?(RBS::Types::Bases::Void) ||
        type.is_a?(RBS::Types::Bases::Top) || type.is_a?(RBS::Types::Bases::Bottom)

      case type
      when RBS::Types::Optional
        merge_type_results(type_result(type.type, namespace, receiver), [:nil])
      when RBS::Types::Union
        type.types.reduce([]) do |result, member|
          merge_type_results(result, type_result(member, namespace, receiver))
        end
      when RBS::Types::Bases::Nil
        [:nil]
      when RBS::Types::Bases::Bool
        [:bool]
      when RBS::Types::Bases::Self
        [receiver]
      when RBS::Types::Literal
        [literal_owner(type.literal)]
      when RBS::Types::ClassInstance
        [instance_owner(resolve_type_name(type.name, namespace))]
      when RBS::Types::ClassSingleton
        [singleton_owner(resolve_type_name(type.name, namespace))]
      when RBS::Types::Tuple
        [:array]
      when RBS::Types::Record
        [:hash]
      when RBS::Types::Alias
        aliased = resolve_alias(type.name, namespace)
        aliased ? type_result(aliased[0], aliased[1], receiver) : UNKNOWN
      else
        UNKNOWN
      end
    end


    def hash_key_type_result(type, namespace, receiver)
      return UNKNOWN if any_type?(type)

      case type
      when RBS::Types::Optional
        hash_key_type_result(type.type, namespace, receiver)
      when RBS::Types::Union
        results = type.types.map { |member| hash_key_type_result(member, namespace, receiver) }
        return UNKNOWN if results.any? { |result| result.equal?(UNKNOWN) }
        results.flatten.uniq
      when RBS::Types::ClassInstance
        name = resolve_type_name(type.name, namespace)
        return [] unless name == "Hash"
        key = type.args.first
        return UNKNOWN unless key
        type_result(key, namespace, receiver)
      when RBS::Types::Record
        [:symbol]
      when RBS::Types::Alias
        aliased = resolve_alias(type.name, namespace)
        aliased ? hash_key_type_result(aliased[0], aliased[1], receiver) : UNKNOWN
      else
        []
      end
    end

    def merge_type_results(left, right)
      return UNKNOWN if left.equal?(UNKNOWN) || right.equal?(UNKNOWN)
      Array(left) | Array(right)
    end

    def any_type?(type)
      type.is_a?(RBS::Types::Bases::Any)
    end

    def literal_owner(literal)
      case literal
      when String then :string
      when Integer then :integer
      when Symbol then :symbol
      when true, false then :bool
      when nil then :nil
      else UNKNOWN
      end
    end

    def resolve_type_name(type_name, namespace)
      text = type_name.to_s.sub(/\A::/, "")
      return text if type_name.namespace.absolute? || !type_name.namespace.path.empty? || namespace.nil?
      candidate = "#{namespace}::#{text}"
      @constants.key?(candidate) ? candidate : text
    end

    def resolve_alias(type_name, namespace)
      name = resolve_type_name(type_name, namespace)
      @aliases[name] || @aliases[type_name.to_s.sub(/\A::/, "")]
    end
  end
end
