# frozen_string_literal: true
require 'json'
require 'digest'
require 'set'

module ChiburuPrototype
  # Experimental, advisory IR. Observation is never completeness evidence.
  # No production compiler or deletion gate consumes this graph yet.
  class CompilationIR
    VERSION = 'compilation-ir-experiment-1'
    def nodes = @nodes.dup.freeze
    def edges = @edges.dup.freeze

    def initialize
      @nodes = {}
      @edges = Set.new
      @facts = {}
    end

    def put(id, kind:, payload:)
      record = immutable({'kind' => kind, 'payload' => payload})
      @nodes[id.to_s.freeze] = record
      record
    end

    def connect(source, target, kind:, evidence: 'structural')
      raise ArgumentError, 'unknown evidence' unless %w[structural observed possible].include?(evidence)
      raise KeyError, source unless @nodes.key?(source)
      raise KeyError, target unless @nodes.key?(target)
      @edges.add(immutable({'source' => source, 'target' => target,
                            'kind' => kind, 'evidence' => evidence}))
    end

    # Every attached fact is bound to content, not only a mutable node ID.
    # Callers must include all assumptions, e.g. lookup tables and world state.
    def attach(subject, name, value:, dependencies:)
      raise KeyError, subject unless @nodes.key?(subject)
      raise ArgumentError, 'dependencies required' if dependencies.empty?
      ids = (dependencies + [subject]).uniq
      @facts[[subject, name]] = immutable({
        'value' => value, 'dependencies' => ids.to_h { |id| [id, digest(id)] }
      })
    end

    def fact(subject, name)
      record = @facts[[subject, name]]
      return nil unless record
      return nil unless record['dependencies'].all? { |id, hash| @nodes.key?(id) && digest(id) == hash }
      record['value']
    end

    def reachable(roots, evidence: %w[structural possible])
      roots.each { |id| @nodes.fetch(id) }
      outgoing = @edges.select { |edge| evidence.include?(edge['evidence']) }
                       .group_by { |edge| edge['source'] }
      seen = Set.new
      queue = roots.dup
      until queue.empty?
        id = queue.pop
        next unless seen.add?(id)
        queue.concat(outgoing.fetch(id, []).map { |edge| edge['target'] })
      end
      seen
    end

    def summary
      {'version' => VERSION, 'node_count' => @nodes.size, 'edge_count' => @edges.size,
       'kinds' => @nodes.values.group_by { |node| node['kind'] }.transform_values(&:size),
       'deletion_authority' => false, 'native_emission_connected' => false}
    end

    private

    def digest(id)
      outgoing = @edges.select { |edge| edge['source'] == id }
                       .sort_by { |edge| [edge['target'], edge['kind'], edge['evidence']] }
      Digest::SHA256.hexdigest(JSON.generate([@nodes.fetch(id), outgoing]))
    end

    def immutable(value)
      copy = Marshal.load(Marshal.dump(value))
      freeze_tree = lambda do |item|
        case item
        when Hash then item.each { |key, child| freeze_tree.call(key); freeze_tree.call(child) }
        when Array then item.each { |child| freeze_tree.call(child) }
        end
        item.freeze
      end
      freeze_tree.call(copy)
    end
  end
end
