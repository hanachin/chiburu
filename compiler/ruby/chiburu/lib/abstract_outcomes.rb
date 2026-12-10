# frozen_string_literal: true

module ChiburuPrototype
  UNCOMPUTED_SUMMARY = Object.new.freeze
  OutcomeKey = Data.define(:kind, :target, :context) do
    def self.immutable(value)
      case value
      when Hash then value.to_h{|key,item|[immutable(key),immutable(item)]}.freeze
      when Array then value.map{|item|immutable(item)}.freeze
      when String then value.dup.freeze
      else value
      end
    end
    def initialize(kind:, target:, context:)
      super(kind: self.class.immutable(kind), target: self.class.immutable(target), context: self.class.immutable(context))
    end
  end
  # Control is part of the abstract result, not a flag on a shared store.
  # Every key owns its entire domain state. Domain operations (TypeSet, heap,
  # ivars, provenance, effects) are supplied by the existing analyses.
  AbstractOutcome = Data.define(:kind, :target, :context, :value_types, :state, :effects) do
    def key = OutcomeKey.new(kind: kind, target: target, context: context)
    def normal? = kind == 'NORMAL'
    def with(**fields) = self.class.new(**to_h.merge(fields))
  end

  class OutcomeAlgebra
    def initialize(copy_state:, join_state:, join_values:, join_effects:)
      @copy_state, @join_state = copy_state, join_state
      @join_values, @join_effects = join_values, join_effects
    end

    def snapshot(outcome) = outcome.with(state: @copy_state.call(outcome.state))
    def join_payload(left, right)
      raise ArgumentError, 'different outcome identities cannot share a state' unless left.key == right.key
      left.with(value_types: @join_values.call(left.value_types, right.value_types),
        state: @join_state.call(left.state, right.state),
        effects: @join_effects.call(left.effects, right.effects))
    end

    def join(*families)
      map = {}
      families.flat_map(&:to_a).each do |outcome|
        map[outcome.key] = map.key?(outcome.key) ? join_payload(map.fetch(outcome.key), outcome) : snapshot(outcome)
      end
      Outcomes.new(self, map.values)
    end

    def singleton(outcome) = Outcomes.new(self, [snapshot(outcome)])
    def empty = Outcomes.new(self, [])

    # Only NORMAL has a continuation. Prior abrupt outcomes remain present.
    def sequence(family)
      join(*family.map do |outcome|
        if outcome.normal?
          continuation = yield snapshot(outcome)
          Outcomes.new(self, continuation.map{|next_outcome|next_outcome.with(effects: @join_effects.call(outcome.effects, next_outcome.effects))})
        else
          singleton(outcome)
        end
      end)
    end

    # Each alternative starts with the same input snapshot. No alternative
    # can observe an earlier alternative's writes before the keyed join.
    def branch(input, alternatives)
      join(*alternatives.map{|alternative|alternative.call(snapshot(input))})
    end

    # Cleanup's ordinary result never replaces the pending value/control.
    # Abrupt cleanup replaces control/value, but cannot erase prior effects.
    def ensure_cleanup(family)
      join(*family.map do |pending|
        cleanup = yield snapshot(pending).with(kind: 'NORMAL', target: nil)
        Outcomes.new(self, cleanup.map do |result|
          chosen = result.normal? ? pending.with(state: result.state) : result
          chosen.with(effects: @join_effects.call(pending.effects, result.effects))
        end)
      end)
    end

    def consume(family, kind:, target:, context: nil)
      join(Outcomes.new(self, family.map do |outcome|
        outcome.kind == kind && outcome.target == target ? outcome.with(kind: 'NORMAL', target: nil, context: context) : outcome
      end))
    end
  end

  class Outcomes
    include Enumerable
    attr_reader :algebra
    def initialize(algebra, outcomes)
      @algebra, @outcomes = algebra, outcomes.freeze
      freeze
    end
    def each(&block) = @outcomes.each(&block)
    def sequence(&block) = algebra.sequence(self, &block)
    def join(*others) = algebra.join(self, *others)
    def ensure_cleanup(&block) = algebra.ensure_cleanup(self, &block)
    def consume(**options) = algebra.consume(self, **options)
    def select_kind(kind) = self.class.new(algebra, select{|outcome|outcome.kind == kind})
  end
end
