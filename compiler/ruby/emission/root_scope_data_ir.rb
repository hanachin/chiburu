# frozen_string_literal: true
require_relative '../chiburu/lib/method_implementation_root_scope'
require_relative 'native_runtime_edge_audit_ir'

module ChiburuPrototype
  # Read the existing lookup-table proof input from the exact audited data
  # definitions. This adapter changes no candidate, descriptor or source gate.
  module RootScopeDataIR
    module_function

    def decode(input_assembly:, assembly:, document:, serialized_segments:, addresses:)
      return nil unless input_assembly.instance_of?(ModuleIR::Assembly) &&
        assembly.instance_of?(ModuleIR::Assembly) && document.instance_of?(EmissionIR::Document) &&
        serialized_segments.is_a?(Array) && addresses.is_a?(Array) && addresses.length == 2 &&
        addresses.uniq.length == 2 && addresses.all? { |address| address.is_a?(Integer) && address.between?(0, MethodImplementationRootScope::MAX_U32) }

      # Host entry adaptation must preserve the precise data objects and their
      # order. An equal independently reconstructed module is not this input.
      original = input_assembly.definitions.grep(ModuleIR::Data)
      emitted = assembly.definitions.grep(ModuleIR::Data)
      return nil unless original.length == emitted.length && original.each_with_index.all? { |segment, index| segment.equal?(emitted[index]) }
      memories = assembly.definitions.grep(ModuleIR::Memory)
      return nil unless memories.length == 1 && emitted.all? { |segment| segment.memory.id == memories.first.id }

      sources = document.data
      return nil unless sources.length == serialized_segments.length && sources.each_with_index.all? do |segment, index|
        segment.instance_of?(EmissionIR::DataSegment) && segment.frozen? &&
          serialized_segments[index].is_a?(String) && serialized_segments[index] == segment.to_wat
      end

      wanted = addresses.to_set
      selected = {}
      spans = []
      sources.each_with_index do |segment, index|
        address = segment.address
        length = segment.bytes.bytesize
        return nil unless address.is_a?(Integer) && address.between?(0, MethodImplementationRootScope::MAX_U32) &&
          length <= MethodImplementationRootScope::MAX_TABLE_BYTES && address + length <= MethodImplementationRootScope::MAX_U32 + 1
        spans << [index, address, address + length]
        next unless wanted.include?(address)
        return nil if selected.key?(address)
        matches = emitted.each_index.select { |position| emitted[position].address == address }
        return nil unless matches.one? && emitted[matches.first].bytes == segment.bytes
        selected[address] = {bytes: segment.bytes, source_index: index,
          emitted_index: matches.first, finish: address + length}
      end
      return nil unless selected.keys.to_set == wanted

      selected.each do |address, entry|
        # Preserve the original source-segment overlap rule even when a data
        # cleanup omitted an unrelated source segment. Also inspect every
        # actual emitted segment, including restored object-graph memory.
        return nil if spans.any? { |index, start, finish| index > entry[:source_index] && start < entry[:finish] && finish > address }
        return nil if emitted.each_with_index.any? do |segment, index|
          index > entry[:emitted_index] && segment.address < entry[:finish] && segment.address + segment.bytes.bytesize > address
        end
      end
      selected.transform_values { |entry| entry.fetch(:bytes) }.freeze
    rescue StandardError
      nil
    end

    module Assessment
      private

      def lookup_table
        # The independent legacy String API remains an external oracle. A
        # structural emission that lost its binding must fail closed instead.
        return super if @audit&.emitted_wat.instance_of?(String)
        return super unless @generator.instance_of?(GenericGenerator) || @generator.respond_to?(:module_assembly_ir)
        structural = @generator.module_assembly_ir

        enabled = ENV['CHIBURU_METHOD_LOOKUP_TABLES'] == '1'
        layout = @generator.instance_variable_get(:@object_method_lookup_layout)
        addresses = layout.is_a?(Hash) ? [layout[:rows], layout[:directory]] : nil
        assembly = NativeRuntimeEdgeAuditIR.index_for(@audit&.emitted_wat)&.assembly
        decoded_segments = RootScopeDataIR.decode(input_assembly: structural, assembly: assembly,
          document: @generator.instance_variable_get(:@emission_ir),
          serialized_segments: @generator.instance_variable_get(:@data), addresses: addresses)
        max_class_id = @snapshot.fetch('classes', {}).values.filter_map do |klass|
          klass['id'] if klass.is_a?(Hash) && klass['id'].is_a?(Integer)
        end.max || 0
        parsed = MethodImplementationRootScope.__send__(:decode_method_lookup_layout,
          layout: layout, data_segments: decoded_segments,
          class_count_limit: [max_class_id + 1, 1].max)
        candidates_match = parsed && @candidate_rows.all? do |candidate|
          candidate_descriptor_matches?(candidate, parsed)
        end
        @lookup_report = {
          'feature_enabled_by_standard_configuration'=>enabled,
          'layout_already_emitted_and_cached'=>layout.is_a?(Hash),
          'data_segments_bound_to_audited_wat'=>decoded_segments.is_a?(Hash),
          'layout_decoded'=>!parsed.nil?,
          'candidate_row_body_pairs_match'=>candidates_match == true,
          'class_count'=>parsed && parsed['class_count'],
          'row_count'=>parsed && parsed['row_count']
        }
        valid = enabled && layout.is_a?(Hash) && layout[:class_count] == max_class_id + 1 &&
          layout[:rows] != layout[:directory] && decoded_segments.is_a?(Hash) &&
          parsed && candidates_match == true
        condition('actual_emitted_lookup_table_matches_every_candidate', valid,
          'CHIBURU_METHOD_LOOKUP_TABLES=1 and the already-emitted audited method lookup table must match every candidate IREP/body pair')
      rescue StandardError
        @lookup_report = {'feature_enabled_by_standard_configuration'=>ENV['CHIBURU_METHOD_LOOKUP_TABLES'] == '1',
          'layout_already_emitted_and_cached'=>false, 'data_segments_bound_to_audited_wat'=>false,
          'layout_decoded'=>false, 'candidate_row_body_pairs_match'=>false}
        condition('actual_emitted_lookup_table_matches_every_candidate', false,
          'CHIBURU_METHOD_LOOKUP_TABLES=1 and the already-emitted audited method lookup table must match every candidate IREP/body pair')
      end
    end
  end
  MethodImplementationRootScope.const_get(:Assessment, false).prepend(RootScopeDataIR::Assessment)
  NativeRuntimeEdgeAuditIR.bind_adapter(RootScopeDataIR, path: __FILE__)
  NativeRuntimeEdgeAuditIR.bind_adapter(RootScopeDataIR::Assessment, path: __FILE__)
end
