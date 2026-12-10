# frozen_string_literal: true

module ChiburuPrototype
  # User-authorized nominal return types for common Ruby conversion protocols.
  # This module deliberately operates on a value fact only. It does not model
  # method lookup, callability, NORMAL reachability, raises, callbacks, world
  # changes, heap effects, or any other part of a call outcome.
  module RubyConversionReturnContract
    CONTRACTS = {
      'to_s' => {'return_class' => 'String', 'allows_subclasses' => true},
      'to_str' => {'return_class' => 'String', 'allows_subclasses' => true},
      'to_i' => {'return_class' => 'Integer', 'allows_subclasses' => true},
      'to_int' => {'return_class' => 'Integer', 'allows_subclasses' => true},
      'to_f' => {'return_class' => 'Float', 'allows_subclasses' => true}
    }.transform_values(&:freeze).freeze

    module_function

    # Constrain only the possible NORMAL return value of +selector+.
    #
    # +fact+ is the query's { "values" => [...], "unknowns" => [...] } value
    # fact. +subtype_of+ must return true/false when the saved class hierarchy
    # proves the relation, and nil when ancestry is unavailable. A false
    # relation is a contract violation only when it proves incompatibility;
    # unknown ancestry never becomes a fabricated result type or violation.
    #
    # Return statuses are "applied", "contract_violation", and
    # "not_applicable". The returned hash intentionally contains no control,
    # dispatch, world, heap, callback, exception, or effect evidence.
    def apply(selector:, fact:, subtype_of: nil)
      selector_name = selector.to_s
      contract = CONTRACTS[selector_name]
      return result('not_applicable', selector_name, fact, reason: 'selector has no authorized return-type contract') unless contract
      unless fact.is_a?(Hash) && fact['values'].is_a?(Array) && fact['unknowns'].is_a?(Array)
        return result('not_applicable', selector_name, fact, contract: contract,
          reason: 'value fact has an unsupported shape')
      end

      values = fact['values']
      unknowns = fact['unknowns']
      type_unknowns = unknowns.select { |item| item.is_a?(Hash) && item['kind'] == 'type' }
      return result('not_applicable', selector_name, fact, contract: contract,
        reason: 'there is no possible normal return value to constrain') if values.empty? && unknowns.empty?

      relation = validate_known_values(values, contract.fetch('return_class'), subtype_of)
      if relation[:status] == :violation
        return result('contract_violation', selector_name, fact, contract: contract,
          reason: relation[:reason], conflicting_values: relation[:conflicting_values])
      end
      if relation[:status] == :unresolved
        return result('not_applicable', selector_name, fact, contract: contract,
          reason: relation[:reason])
      end

      constrained = copy_fact(fact)
      if !type_unknowns.empty? || relation[:needs_bound]
        constrained['unknowns'] = unknowns.reject { |item| item.is_a?(Hash) && item['kind'] == 'type' }
        constrained['values'] = relation.fetch(:values)
        # A typed alternative plus an independent open type alternative still
        # needs the nominal bound: the open alternative may be any valid
        # contract return, including a subclass.
        constrained['values'] << nominal_bound(selector_name, contract) if relation[:needs_bound] || !type_unknowns.empty?
        constrained['values'].uniq!
      end

      result('applied', selector_name, constrained, contract: contract,
        reason: 'user-authorized normal-return type contract applied')
    end

    def validate_known_values(values, expected, subtype_of)
      normalized = []
      needs_bound = values.empty?

      values.each do |value|
        unless value.is_a?(Hash) && value['class'].is_a?(String)
          return {status: :unresolved,
            reason: 'known return alternative has no concrete class for contract validation'}
        end

        actual = value['class']
        upper_bound = value['class_upper_bound'] == true
        relation = subtype_relation(subtype_of, actual, expected)
        if relation == true
          normalized << value
          next
        end

        if upper_bound
          reverse_relation = subtype_relation(subtype_of, expected, actual)
          if reverse_relation == true
            # The observed type is a broad upper bound containing the
            # contract type. Intersect it with the contract instead of
            # retaining an unnecessarily broad value.
            needs_bound = true
            next
          end
          if relation == false && reverse_relation == false
            return {status: :violation, values: values,
              conflicting_values: [value],
              reason: "known upper bound #{actual} is disjoint from #{expected}"}
          end
          return {status: :unresolved,
            reason: "ancestry of upper bound #{actual} and #{expected} is not established"}
        end

        if relation == false
          return {status: :violation, values: values,
            conflicting_values: [value],
            reason: "known return class #{actual} is not a subtype of #{expected}"}
        end

        return {status: :unresolved,
          reason: "ancestry of known return class #{actual} and #{expected} is not established"}
      end

      {status: :compatible, values: normalized, needs_bound: needs_bound}
    end
    private_class_method :validate_known_values

    def subtype_relation(subtype_of, actual, expected)
      return true if actual == expected
      return nil unless subtype_of.respond_to?(:call)

      value = subtype_of.call(actual, expected)
      value == true ? true : value == false ? false : nil
    rescue StandardError
      nil
    end
    private_class_method :subtype_relation

    def nominal_bound(selector, contract)
      value = {'class' => contract.fetch('return_class'), 'kind' => 'instance'}
      value['class_upper_bound'] = true if contract.fetch('allows_subclasses')
      value['conversion_return_contract'] = selector
      value
    end
    private_class_method :nominal_bound

    def copy_fact(fact)
      fact.merge('values' => fact.fetch('values').dup, 'unknowns' => fact.fetch('unknowns').dup)
    end
    private_class_method :copy_fact

    def result(status, selector, fact, contract: nil, reason:, conflicting_values: nil)
      answer = {'status' => status, 'selector' => selector, 'fact' => fact, 'reason' => reason}
      answer['return_class'] = contract.fetch('return_class') if contract
      answer['assumption'] = 'explicit_user_authorized_normal_return_type' if contract && status == 'applied'
      answer['conflicting_values'] = conflicting_values if conflicting_values
      answer
    end
    private_class_method :result
  end
end
