# frozen_string_literal: true
require 'digest'
require 'json'

module ChiburuPrototype
  # Lossless, immutable high-level IR. IREP remains the instruction vocabulary.
  # Initializer and analyses can use the same IDs without losing pool, symbol,
  # exception, closure, debug or snapshot metadata. Unknown opcodes are retained;
  # importing them does not authorize lowering or deletion.
  module RubyIR
    class Invalid < StandardError; end
    def self.copy(value)
      case value
      when Hash then value.to_h { |key, child| [copy(key), copy(child)] }.freeze
      when Array then value.map { |child| copy(child) }.freeze
      when String then value.dup.freeze
      when Integer, Float, TrueClass, FalseClass, NilClass then value
      else raise Invalid, "unsupported snapshot value #{value.class}"
      end
    end
    def self.canonical(value)
      case value
      when Hash then value.keys.sort.to_h { |key| [key, canonical(value.fetch(key))] }
      when Array then value.map { |child| canonical(child) }
      else value
      end
    end
    # Internal fast path: callers must supply canonical(value). Do not retain
    # the canonical tree in Program; it is temporary construction workspace.
    def self.digest_canonical(value) = Digest::SHA256.hexdigest(JSON.generate(value))
    def self.digest(value) = digest_canonical(canonical(value))
    class Instruction
      attr_reader :irep_id, :record, :id
      def self.checked_pc(record)
        raise Invalid, 'invalid instruction' unless record.is_a?(Hash) && record['pc'].is_a?(Integer) && record['pc'] >= 0 && record['op'].is_a?(String) && record['args'].is_a?(Array)
        record.fetch('pc')
      end
      def initialize(irep_id, record)
        @irep_id, @record = irep_id, record
        @id = "irep/#{irep_id}/pc/#{Instruction.checked_pc(record)}".freeze
        freeze
      end
      def pc = record.fetch('pc')
      def opcode = record.fetch('op')
      def operands = record.fetch('args')
    end
    class Function
      attr_reader :record, :instructions, :id, :digest
      def self.checked_id(record)
        raise Invalid, 'invalid IREP ID' unless record['id'].is_a?(Integer) && record['id'] >= 0
        record.fetch('id')
      end
      def self.check_order(id, instructions)
        previous = -1
        instructions.each do |instruction|
          pc = yield instruction
          raise Invalid, "duplicate or unsorted PCs in irep/#{id}" if pc <= previous
          previous = pc
        end
      end
      def initialize(record, serialized_record: nil)
        @record, @id = record, "irep/#{Function.checked_id(record)}".freeze
        @instructions = record.fetch('instructions').map { |row| Instruction.new(record['id'], row) }.freeze
        Function.check_order(record['id'], instructions, &:pc)
        @digest = (serialized_record ? Digest::SHA256.hexdigest(serialized_record) : RubyIR.digest(record)).freeze
        freeze
      end
    end
    class Program
      attr_reader :snapshot, :functions, :instructions, :digest
      def self.check_children(records, ids)
        records.each do |record|
          record.fetch('children', []).each do |id|
            raise Invalid, "missing child IREP #{id}" unless ids.key?(id)
          end
        end
      end
      def initialize(snapshot)
        initialize_owned(RubyIR.copy(snapshot))
      end
      def initialize_owned(snapshot, previous: nil)
        @snapshot = snapshot
        @functions, @instructions, @dependencies = {}, {}, {}
        # Serialize each canonical record once. Keep compact JSON instead of
        # retaining a second full object graph throughout IR construction.
        # Keep JSON's original whole-snapshot depth limit (root + ireps).
        ireps_json = +'['
        @snapshot.fetch('ireps').each_with_index do |record, record_index|
          prior = previous&.functions&.[](record.fetch('id'))
          canonical_record = RubyIR.canonical(record)
          serialized_record = JSON.generate(canonical_record, max_nesting: 98)
          ireps_json << ',' unless record_index.zero?
          ireps_json << serialized_record
          function = prior && prior.record.equal?(record) ? prior : Function.new(record, serialized_record: serialized_record)
          raise Invalid, "duplicate #{function.id}" if @functions.key?(record['id'])
          @functions[record['id']] = function
          @dependencies[function.id] = function.digest
          function.instructions.each_with_index do |instruction, instruction_index|
            @instructions[instruction.id] = instruction
            # A symbol/pool/catch change invalidates instruction facts even when
            # opcode and operands themselves are unchanged.
            @dependencies[instruction.id] = function.equal?(prior) ? previous.dependency_digest(instruction.id) : RubyIR.digest_canonical([function.digest, canonical_record.fetch('instructions').fetch(instruction_index)]).freeze
          end
        end
        ireps_json << ']'
        Program.check_children(@snapshot.fetch('ireps'), @functions)
        serialized_fields = {}
        @snapshot.each do |key, value|
          serialized_fields[key] = key == 'ireps' ? ireps_json : JSON.generate(RubyIR.canonical(value), max_nesting: 99)
          dependency = "snapshot/#{key}"
          # Only Program-owned immutable identity proves this field unchanged.
          # Do not infer stability from a caller's mutable snapshot or a hash.
          @dependencies[dependency] = if previous && previous.snapshot.key?(key) && previous.snapshot[key].equal?(value)
            previous.dependency_digest(dependency)
          else
            Digest::SHA256.hexdigest(serialized_fields.fetch(key)).freeze
          end
        end
        # This is exactly JSON.generate(canonical(snapshot)), streamed by field.
        # Preserve sorted keys and the existing dependency iteration order.
        program_hash = Digest::SHA256.new
        program_hash.update('{')
        serialized_fields.keys.sort.each_with_index do |key, index|
          program_hash.update(',') unless index.zero?
          program_hash.update(JSON.generate(key)).update(':').update(serialized_fields.fetch(key))
        end
        program_hash.update('}')
        @digest = program_hash.hexdigest.freeze
        @functions.freeze; @instructions.freeze; @dependencies.freeze
        freeze
      end
      private :initialize_owned

      # Revisions own changed input and share only this Program's immutable
      # records. Editing an IR never grants permission to delete runtime bodies.
      def revise(replace_functions: [], remove_functions: [], snapshot_changes: {})
        raise Invalid, 'ireps must use function edits' if snapshot_changes.key?('ireps')
        replacements = replace_functions.to_h do |record|
          owned = RubyIR.copy(record)
          [owned.fetch('id'), owned]
        end
        raise Invalid, 'duplicate replacement ID' unless replacements.size == replace_functions.size
        removed = remove_functions.uniq
        raise Invalid, 'cannot replace and remove the same IREP' unless (removed & replacements.keys).empty?
        removed.each { |id| functions.fetch(id) }
        records = snapshot.fetch('ireps').filter_map do |record|
          id = record.fetch('id')
          next if removed.include?(id)
          replacement = replacements.delete(id)
          replacement && replacement != record ? replacement : record
        end
        records.concat(replacements.values)
        changes = RubyIR.copy(snapshot_changes)
        owned = snapshot.merge(changes).merge('ireps'=>records.freeze).freeze
        %w[methods core_methods].each do |key|
          map = owned[key]
          if map.is_a?(Hash) && map.values.any? { |id| removed.include?(id) }
            raise Invalid, 'removed IREP still referenced by method map'
          end
        end
        return self if owned == snapshot
        result = Program.allocate
        result.send(:initialize_owned, owned, previous: self)
        result
      end

      # Compatibility boundary for producers that still emit a snapshot.
      # Preserve exact field/IREP order and own only changed input. This is not
      # deletion authorization and does not make the producer itself IR-native.
      def update_snapshot(value)
        return self if value.equal?(snapshot) || value == snapshot
        owned = value.to_h do |key, child|
          next_child = if key == 'ireps'
            child.map do |record|
              prior = functions[record.fetch('id')]
              prior && prior.record == record ? prior.record : RubyIR.copy(record)
            end.freeze
          elsif snapshot.key?(key) && snapshot[key] == child
            snapshot[key]
          else
            RubyIR.copy(child)
          end
          [RubyIR.copy(key), next_child]
        end.freeze
        remaining = owned.fetch('ireps').map { |record| record.fetch('id') }
        removed = functions.keys - remaining
        %w[methods core_methods].each do |key|
          map = owned[key]
          if map.is_a?(Hash) && map.values.any? { |id| removed.include?(id) }
            raise Invalid, 'removed IREP still referenced by method map'
          end
        end
        result = Program.allocate
        result.send(:initialize_owned, owned, previous: self)
        result
      end

      def changed_dependencies(previous)
        keys = (@dependencies.keys + previous.instance_variable_get(:@dependencies).keys).uniq
        keys.select do |key|
          @dependencies[key] != previous.instance_variable_get(:@dependencies)[key]
        end.freeze
      end
      def instruction(irep_id, pc) = instructions.fetch("irep/#{irep_id}/pc/#{pc}")
      def dependency_digest(id) = @dependencies.fetch(id)
      def origin(irep_id, pc)
        node = instruction(irep_id, pc)
        {'ruby_ir_digest' => digest, 'node_id' => node.id, 'irep_id' => irep_id, 'pc' => pc}.freeze
      end
      def validate_origin!(origin)
        raise Invalid, 'lowering references another IR revision' unless origin['ruby_ir_digest'] == digest
        node = instruction(origin.fetch('irep_id'), origin.fetch('pc'))
        raise Invalid, 'lowering instruction ID mismatch' unless node.id == origin['node_id']
        true
      end
      def summary
        {'digest' => digest, 'ireps' => functions.size, 'instructions' => instructions.size,
         'lossless_snapshot' => true, 'deletion_authority' => false}.freeze
      end
    end

    # Analysis facts and initializer observations share addresses but retain
    # their distinct status. Consumers must ask explicitly for proved facts.
    # This ledger is not a replacement for compiler deletion authorization.
    class Facts
      def initialize = @entries = {}
      def record(program, subject:, name:, value:, dependencies:, evidence:)
        raise Invalid, 'unknown evidence category' unless %w[observed derived].include?(evidence)
        raise Invalid, 'explicit dependencies required' if dependencies.empty?
        bound = ([subject] + dependencies).uniq.to_h { |id| [id, program.dependency_digest(id)] }
        @entries[[subject, name]] = RubyIR.copy({'value' => value, 'evidence' => evidence, 'dependencies' => bound})
      end
      def fetch(program, subject:, name:, evidence: 'derived')
        entry = @entries[[subject, name]]
        return nil unless entry && entry['evidence'] == evidence
        return nil unless entry['dependencies'].all? do |id, hash|
          begin
            program.dependency_digest(id) == hash
          rescue KeyError
            false
          end
        end
        entry['value']
      end
    end
  end
end
