# frozen_string_literal: true
require_relative 'program'
require_relative '../chiburu/lib/callable_body_closure'
require_relative '../chiburu/lib/opcode_register_effects'
module ChiburuPrototype
  module RubyIR
    # Existing IREP analyses consume the IR's actual immutable records. This
    # avoids a second record vocabulary while the rest of the compiler migrates.
    # Results remain advisory; native entry/effect contracts are still required.
    class AnalysisIndex
      attr_reader :program
      def initialize(program)
        @program = program
        # Bypass scoped constructor adapters: this is the cache's underlying
        # evaluator, otherwise a lookup would recursively call itself.
        @closure = CallableBodyClosure.allocate
        @closure.instance_variable_set(:@records, program.functions.transform_values(&:record).freeze)
        @body_results = {}
        @raw_bodies = {}
        @hits = 0
        @misses = 0
        @semantic_methods = semantic_methods
        @effects = {}
      end
      def body(irep_id, additional_entry_indices: [])
        refresh_semantics!
        entries = additional_entry_indices.dup.freeze
        key = [irep_id, entries].freeze
        @body_results[key] ||= begin
          function = program.functions.fetch(irep_id)
          result = raw_body(irep_id, additional_entry_indices: entries)
          record = result.to_h
          record['reachable_instruction_ids'] = result.reachable_indices.map { |index| function.instructions.fetch(index).id }
          record['ruby_ir_digest'] = program.digest
          record['deletion_authority'] = false
          RubyIR.copy(record)
        end
      end
      def semantic_methods
        names = (CallableBodyClosure.instance_methods(false) + CallableBodyClosure.private_instance_methods(false)).uniq.sort
        names.flat_map do |name|
          chain = []
          method = CallableBodyClosure.instance_method(name)
          while method
            chain << method
            method = method.super_method
          end
          chain
        end
      end
      def refresh_semantics!
        current_methods = semantic_methods
        return if current_methods == @semantic_methods
        @raw_bodies.clear
        @body_results.clear
        @semantic_methods = current_methods
      end
      def raw_body(irep_id, additional_entry_indices: [])
        refresh_semantics!
        key = [irep_id, additional_entry_indices.dup.freeze].freeze
        if @raw_bodies.key?(key)
          @hits += 1
          return @raw_bodies.fetch(key)
        end
        @misses += 1
        @raw_bodies[key] = @closure.analyze_record(program.functions.fetch(irep_id).record,
          additional_entry_indices: key[1])
      end
      def cache_summary = {'hits'=>@hits, 'misses'=>@misses, 'entries'=>@raw_bodies.size}
      # Register effects read only one complete IREP record. Body reachability
      # also reads child catalog membership; reuse requires the same catalog.
      def for_program(revision)
        return self if revision.equal?(program)
        index = self.class.new(revision)
        index.instance_variable_set(:@semantic_methods, @semantic_methods)
        # Callable CFG reads the whole function (including symbols/pool/catches)
        # and catalog membership, but does not inspect child bodies.
        if revision.functions.keys.sort == program.functions.keys.sort
          target = index.instance_variable_get(:@raw_bodies)
          @raw_bodies.each do |key, result|
            id = key.first
            target[key] = result if revision.functions[id]&.digest == program.functions[id]&.digest
          end
        end
        effects = index.instance_variable_get(:@effects)
        @effects.each do |id, value|
          begin
            next unless revision.dependency_digest(id) == program.dependency_digest(id)
            effects[id] = RubyIR.copy(value.merge('ruby_ir_digest'=>revision.digest))
          rescue KeyError
            # Removed instructions must not retain facts.
          end
        end
        index
      end
      def effect(irep_id, pc)
        node = program.instruction(irep_id, pc)
        @effects[node.id] ||= begin
          effect = OpcodeRegisterEffects.describe(program.functions.fetch(irep_id).record, node.record)
          value = effect.to_h.transform_keys(&:to_s).transform_values do |item|
            case item
            when Symbol then item.to_s
            when Array then item.map { |v| v.is_a?(Symbol) ? v.to_s : v }
            else item
            end
          end
          RubyIR.copy(value.merge('instruction_id' => node.id, 'ruby_ir_digest' => program.digest,
                                  'scope' => 'normal-successor register effects; exception edges not discharged'))
        end
      end
    end
  end
end
