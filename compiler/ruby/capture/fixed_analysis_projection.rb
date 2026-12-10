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
        methods = program.snapshot.fetch('methods').dup
        changed = program.functions.values.filter_map do |function|
          record = function.record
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
        program.revise(replace_functions:changed, snapshot_changes:{'methods'=>methods})
      end
    end
  end
end
