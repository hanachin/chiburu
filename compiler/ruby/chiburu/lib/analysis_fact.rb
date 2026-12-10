# frozen_string_literal: true
module ChiburuPrototype
  # Value precision and analysis completion are independent. Reachability and
  # Ruby's NilClass belong to the consumer, not to the waiting marker.
  class AnalysisFact
    attr_reader :values, :complete, :dependencies, :causes
    def initialize(values:, complete:, dependencies: [], causes: [])
      @values=values&.map{|v|v.is_a?(Hash) ? v.dup.freeze : v}&.uniq&.sort_by(&:to_s)&.freeze
      @complete=complete;@dependencies=dependencies.uniq.sort.freeze;@causes=causes.uniq.sort.freeze
      freeze
    end
    def self.known(values) = new(values: values,complete: true)
    def self.unknown(cause) = new(values: nil,complete: true,causes: [cause])
    def self.pending(dependency) = new(values: [],complete: false,dependencies: [dependency])
    def unknown? = values.nil?
    def pending? = !complete
    def join(other)
      joined=unknown? || other.unknown? ? nil : (values+other.values).uniq.sort_by(&:to_s)
      self.class.new(values: joined,complete: complete && other.complete,
        dependencies: dependencies+other.dependencies,causes: causes+other.causes)
    end
    # A transfer which cannot run until its input is supplied. Unknown is a
    # completed result, not a promise that later iterations will discover it.
    def map
      return self if pending? || unknown?
      result=yield values
      raise ArgumentError,'transfer must return AnalysisFact' unless result.is_a?(self.class)
      result
    end
    def self.from_receiver(value,pending_marker:,dependency:,unknown_cause:)
      return unknown(unknown_cause) if value.nil?
      if value.any?{|v|v['kind']=='analysis-pending'}
        concrete=value.reject{|v|v['kind']=='analysis-pending'}
        return known(concrete).join(pending(dependency))
      end
      known(value)
    end
    # Migration bridge: existing recursion uses concrete lower approximations.
    # Completion must not be inferred from this lossy representation.
    def to_receiver(pending_marker:)
      return nil if unknown?
      return pending_marker if pending? && values.empty?
      values
    end
    def ==(other)
      other.is_a?(self.class) && [values,complete,dependencies,causes]==[other.values,other.complete,other.dependencies,other.causes]
    end
    def with_dependencies(*facts)
      self.class.new(values: values,complete: complete && facts.all?(&:complete),
        dependencies: dependencies+facts.flat_map(&:dependencies),causes: causes+facts.flat_map(&:causes))
    end
    def project
      return self if unknown? || (pending? && values.empty?)
      result=yield values
      raise ArgumentError,'projection must return AnalysisFact' unless result.is_a?(self.class)
      result.with_dependencies(self)
    end
    def resolved
      self.class.new(values: values,complete: true,causes: causes)
    end
    def manifest
      {'state'=>unknown? ? 'unknown' : pending? ? 'pending' : values.empty? ? 'absent' : 'known',
        'values'=>values,'complete'=>complete,'dependencies'=>dependencies,'causes'=>causes}
    end
  end
end
