# frozen_string_literal: true
require_relative 'module_ir'

module ChiburuPrototype
  module ModuleIR
    # IREP control layout before instruction lowering. Explicit continuation
    # entries are supplied by the current continuation analysis. Exception
    # handler targets remain entries; this layout does not prove effects absent.
    class IREPControl
      JUMPS = %w[JMP JMPUW JMPIF JMPNOT JMPNIL].freeze
      TERMINALS = %w[RETURN RETSELF RETNIL RETTRUE RETFALSE RETURN_BLK BREAK].freeze
      attr_reader :irep_id, :instructions, :starts, :blocks, :dispatch_targets, :handler_entries

      def initialize(record, rows:, continuation_entries: [], opcode_names: nil)
        @irep_id = record.fetch('id')
        source = record.fetch('instructions')
        raise Invalid, 'IREP row count mismatch' unless source.size == rows.size
        @instructions = source.each_with_index.map do |instruction, index|
          row = rows.fetch(index)
          raise Invalid, 'invalid normalized IREP row' unless row.is_a?(Array) && row.size == 4 && row.all? { |v| v.is_a?(Integer) }
          ModuleIR.freeze_copy({index: index, pc: instruction.fetch('pc'), opcode: opcode_names ? opcode_names.fetch(row.first) { instruction.fetch('op') } : instruction.fetch('op'), source_opcode: instruction.fetch('op'),
            operands: row.drop(1), node_id: "irep/#{irep_id}/pc/#{instruction.fetch('pc')}"})
        end.freeze
        pcs = instructions.to_h { |instruction| [instruction.fetch(:pc), instruction.fetch(:index)] }
        raise Invalid, 'duplicate IREP PCs' unless pcs.size == instructions.size
        boundaries = [0] + continuation_entries
        source.each_with_index do |instruction, index|
          op = instruction.fetch('op')
          if JUMPS.include?(op)
            boundaries << rows[index][%w[JMP JMPUW].include?(op) ? 1 : 2]
            boundaries << index + 1
          elsif op == 'ENTER'
            optional = (instruction.fetch('args').fetch(0) >> 13) & 31
            boundaries.concat((index + 1..index + 1 + optional).to_a)
          elsif TERMINALS.include?(op)
            boundaries << index + 1
          end
        end
        @handler_entries = record.fetch('catch_handlers', []).map { |handler| pcs.fetch(handler.fetch('target')) }.uniq.freeze
        boundaries.concat(handler_entries)
        raise Invalid, 'invalid continuation entry' unless boundaries.all? { |index| index.is_a?(Integer) && index >= 0 }
        @starts = boundaries.uniq.sort.select { |index| index < instructions.size }.freeze
        entries = starts.to_set
        @dispatch_targets = instructions.each_index.map { |index| entries.include?(index) ? index : nil }.freeze
        @blocks = starts.each_with_index.map do |first, index|
          ModuleIR.freeze_copy({first: first, finish: starts[index + 1] || instructions.size,
            handler_entry: handler_entries.include?(first)})
        end.freeze
        freeze
      end

      # Lower dispatch structure with already-lowered instruction blocks. Each
      # case is outside its target label, matching a jump into a basic block.
      # Empty or non-entry PCs branch to the invalid-PC block and trap.
      def lower_dispatch(pc_local:, case_bodies:)
        raise Invalid, 'case coverage mismatch' unless case_bodies.keys.sort == starts
        depths = starts.each_with_index.to_h
        targets = dispatch_targets.map { |target| target.nil? ? starts.size : depths.fetch(target) }
        body = [Instruction.new(:local_get, arguments: [pc_local]),
          Instruction.new(:br_table, arguments: targets + [starts.size])]
        blocks.each do |block|
          body = [Instruction.new(:block, bodies: [body])] + case_bodies.fetch(block.fetch(:first))
        end
        [Instruction.new(:block, bodies: [body]), Instruction.new(:unreachable)]
      end
    end
  end
end
