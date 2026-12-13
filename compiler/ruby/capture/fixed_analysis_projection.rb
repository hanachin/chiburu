# frozen_string_literal: true
require_relative 'program'
module ChiburuPrototype
  module RubyIR
    # Core fixed-call selector projection. Only edited functions and method
    # mappings change; heap, class, loader and unrelated function data are shared.
    module FixedAnalysisProjection
      def self.apply(program)
        raise ArgumentError, 'Program required' unless program.instance_of?(Program)
        return program if program.snapshot.fetch('core_fixed_definitions',{}).empty?
        methods, changed = changes(program.snapshot)
        program.revise(replace_functions:changed, snapshot_changes:{'methods'=>methods})
      end

      # Preparation needs only the projected values, without dependency indexes.
      def self.view(snapshot)
        return snapshot if snapshot.fetch('core_fixed_definitions',{}).empty?
        methods, changed = changes(snapshot)
        replacements = changed.to_h { |record| [record.fetch('id'), RubyIR.copy(record)] }
        records = snapshot.fetch('ireps').map { |record| replacements.fetch(record.fetch('id'), record) }
        snapshot.merge('methods'=>methods.freeze, 'ireps'=>records.freeze).freeze
      end

      def self.changes(snapshot)
        methods = snapshot.fetch('methods').dup
        changed = snapshot.fetch('ireps').filter_map do |record|
          next unless record.fetch('instructions').any? { |row| row['core_fixed'] }
          symbols = record.fetch('symbols').dup
          instructions = record.fetch('instructions').map do |row|
            next row unless (target = row['core_fixed'])
            name = "\0fixed:#{target['id']}"
            symbols << name
            args = row.fetch('args').dup
            args[1] = symbols.length - 1
            methods[target['owner']+'#'+name] = target['id']
            row.merge('args'=>args)
          end
          record.merge('symbols'=>symbols, 'instructions'=>instructions)
        end
        [methods, changed]
      end
      private_class_method :changes
    end
  end
end
