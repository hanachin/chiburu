# frozen_string_literal: true

require 'set'
require 'digest'
require 'json'
require_relative 'callable_body_closure'

module ChiburuPrototype
  # Validates a normal-entry prefix that ends before the first protected catch
  # range. A receipt proves only facts at one reachable site; it never marks the
  # containing IREP or its handler-bearing CFG complete.
  class HandlerFreePrefix
    VERSION = 'handler-free-prefix-site-v148'.freeze
    BRANCHES = CallableBodyClosure::BRANCHES

    Region = Struct.new(:irep_id, :boundary_pc, :instructions, :reachable_indices,
      :successors, :by_pc, :handler_count, :record_digest, :handler_digest,
      :prefix_edge_digest, :failure_reason, keyword_init: true) do
      def valid? = failure_reason.nil?

      def site_receipt(pc)
        return unless valid? && pc.is_a?(Integer) && pc < boundary_pc
        index = by_pc[pc]
        return unless index && reachable_indices.include?(index)
        {'version'=>VERSION, 'status'=>'validated_site_prefix',
          'scope'=>'normal entry paths that reach this site before the first protected range',
          'irep_id'=>irep_id, 'site_pc'=>pc,
          'site_op'=>instructions.fetch(index).fetch('op'), 'prefix_end_pc'=>boundary_pc,
          'handler_count'=>handler_count,
          'record_digest'=>record_digest, 'handler_table_digest'=>handler_digest,
          'normal_prefix_edge_digest'=>prefix_edge_digest,
          'site_outside_protected_ranges'=>true,
          'handler_targets_do_not_enter_prefix'=>true,
          'later_normal_edges_do_not_reenter_prefix'=>true,
          'whole_irep_complete'=>false, 'selection_authorized'=>false,
          'retention_authorized'=>false}.freeze
      rescue StandardError
        nil
      end
    end

    def initialize(snapshot)
      rows = snapshot.is_a?(Hash) ? snapshot['ireps'] : nil
      @closure = CallableBodyClosure.new('ireps'=>rows.is_a?(Array) ? rows : [])
    end

    def analyze(record)
      return invalid(record, 'IREP record is malformed') unless record.is_a?(Hash)
      instructions = record['instructions']
      handlers = record['catch_handlers']
      return invalid(record, 'handler-free prefix requires a nonempty handler table') unless
        handlers.is_a?(Array) && !handlers.empty?
      return invalid(record, 'record structural validation failed') unless
        @closure.send(:validate_record, record).nil?

      boundary_pc = handlers.map { |handler| handler.fetch('begin') }.min
      by_pc = instructions.each_with_index.to_h { |instruction, index| [instruction.fetch('pc'), index] }
      boundary_index = by_pc[boundary_pc]
      return invalid(record, 'first protected range does not begin at an instruction boundary') unless
        boundary_index.is_a?(Integer)
      return invalid(record, 'a handler target re-enters the candidate prefix') if
        handlers.any? { |handler| handler.fetch('target') < boundary_pc }

      instructions.each_with_index do |instruction, index|
        next unless BRANCHES.include?(instruction.fetch('op'))
        offset_index = %w[JMP JMPUW].include?(instruction.fetch('op')) ? 0 : 1
        target_pc = @closure.send(:branch_target_pc, record, index,
          instruction.fetch('args').fetch(offset_index))
        if instruction.fetch('pc') >= boundary_pc && target_pc < boundary_pc
          return invalid(record, 'a later normal branch re-enters the candidate prefix')
        end
      end

      by_pc[record.fetch('ilen')] = instructions.length
      prefix_indices = (0...boundary_index).to_a
      reachable = Set.new
      queue = []
      if prefix_indices.include?(0)
        reachable << 0
        queue << 0
      end
      successors = {}
      until queue.empty?
        index = queue.shift
        next unless prefix_indices.include?(index)
        edges = @closure.send(:successors, record, index, by_pc)
        return invalid(record, 'normal prefix successor construction failed') if edges[:error]
        targets = edges.fetch(:indices).select do |target|
          target < instructions.length && target < boundary_index
        end
        successors[index] = targets.freeze
        targets.each do |target|
          next unless reachable.add?(target)
          queue << target
        end
      end

      instruction_rows = instructions.map do |instruction|
        [instruction.fetch('pc'), instruction.fetch('op'), instruction.fetch('args')]
      end
      handler_rows = handlers.map do |handler|
        [handler.fetch('type'), handler.fetch('begin'), handler.fetch('end'), handler.fetch('target')]
      end
      record_digest = Digest::SHA256.hexdigest(JSON.generate(instruction_rows))
      handler_digest = Digest::SHA256.hexdigest(JSON.generate(handler_rows))
      edge_rows = successors.flat_map do |source, targets|
        targets.map { |target| [instructions.fetch(source).fetch('pc'), instructions.fetch(target).fetch('pc')] }
      end.sort
      prefix_edge_digest = Digest::SHA256.hexdigest(JSON.generate(edge_rows))

      Region.new(irep_id: record['id'], boundary_pc: boundary_pc,
        instructions: instructions, reachable_indices: reachable.freeze,
        successors: successors.freeze, by_pc: by_pc.freeze,
        handler_count: handlers.length, record_digest: record_digest.freeze,
        handler_digest: handler_digest.freeze, prefix_edge_digest: prefix_edge_digest.freeze,
        failure_reason: nil).freeze
    rescue StandardError, SystemStackError => error
      invalid(record, "handler-free prefix validation failed: #{error.class}")
    end

    private

    def invalid(record, reason)
      Region.new(irep_id: record.is_a?(Hash) ? record['id'] : nil,
        boundary_pc: nil, instructions: [], reachable_indices: Set.new.freeze,
        successors: {}.freeze, by_pc: {}.freeze, handler_count: 0,
        record_digest: nil, handler_digest: nil, prefix_edge_digest: nil,
        failure_reason: reason.to_s.freeze).freeze
    end
  end
end
