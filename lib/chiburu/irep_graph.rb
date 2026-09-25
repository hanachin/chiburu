# frozen_string_literal: true
require 'digest'
require_relative 'rite'

module Chiburu
  # Diagnostic, position-independent body identities. An occurrence still owns
  # lexical context, method registration and reflection metadata. Equal IDs do
  # NOT authorize merging runtime IREPs or deleting method registrations.
  class IrepGraph
    DOMAIN = "chiburu/irep-body/v1/RITE0400\0".b.freeze
    Node = Struct.new(:id, :body, :children, keyword_init: true)
    attr_reader :nodes, :occurrences, :roots

    def initialize(rite)
      @nodes = {}
      @occurrences = Array.new(rite.records.size)
      @roots = []
      read = lambda do |index|
        record = rite.records.fetch(index)
        following = index + 1
        children = record.fetch(:rlen).times.map do
          raise ArgumentError, 'IREP child outside container' if following >= rite.records.size
          child, following = read.call(following)
          child
        end.freeze
        body = rite.slice(record[:position], record[:size]).dup.freeze
        # Fixed-size digests and explicit lengths avoid concatenation ambiguity.
        payload = DOMAIN + [body.bytesize].pack('N') + body + [children.size].pack('N') + children.map { |id| [id].pack('H*') }.join
        id = Digest::SHA256.hexdigest(payload).freeze
        node = Node.new(id: id, body: body, children: children).freeze
        existing = @nodes[id]
        raise 'IREP digest collision' if existing && (existing.body != body || existing.children != children)
        @nodes[id] ||= node
        @occurrences[index] = id
        [id, following]
      end
      index = 0
      while index < rite.records.size
        id, index = read.call(index)
        @roots << id
      end
      @nodes.freeze
      @occurrences.freeze
      @roots.freeze
      freeze
    end

    # Structural closure only. Dynamic call edges must be resolved separately
    # against an owner/visibility/world snapshot, including conservative fallback.
    def closure(roots)
      pending = roots.dup
      seen = {}
      until pending.empty?
        id = pending.pop
        next if seen.key?(id)
        node = nodes.fetch(id)
        seen[id] = true
        pending.concat(node.children)
      end
      seen.keys.sort.freeze
    end

    def report(indices)
      ids = indices.map { |index| occurrences.fetch(index) }
      unique = ids.uniq
      bytes = ids.sum { |id| nodes.fetch(id).body.bytesize }
      unique_bytes = unique.sum { |id| nodes.fetch(id).body.bytesize }
      {occurrences: ids.size, unique_bodies: unique.size,
       record_bytes: bytes, unique_record_bytes: unique_bytes,
       duplicate_record_bytes_upper_bound: bytes - unique_bytes,
       structural_closure_bodies: closure(ids).size,
       duplicate_groups: indices.group_by { |index| occurrences.fetch(index) }
         .select { |_id, group| group.size > 1 }}
    end
  end
end
