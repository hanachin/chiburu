# frozen_string_literal: true
require_relative '../chiburu/lib/sparse_data_ir'
module ChiburuPrototype
  # Preserve the pinned sparse-data algorithm and every preflight check.
  # Avoid allocating an opcode array and a filtered argument array per node.
  module SparseDataScanIR
      def apply(assembly, min_zero_run: 16, coalesce: false, max_coalesce_gap: 16)
        raise ModuleIR::Invalid, 'module assembly required' unless assembly.instance_of?(ModuleIR::Assembly)
        raise ArgumentError, 'min_zero_run must be a positive integer' unless min_zero_run.is_a?(Integer) && min_zero_run.positive?
        raise ArgumentError, 'coalesce must be boolean' unless [true, false].include?(coalesce)
        raise ArgumentError, 'max_coalesce_gap must be a non-negative integer' unless max_coalesce_gap.is_a?(Integer) && max_coalesce_gap >= 0
        memories=assembly.definitions.grep(ModuleIR::Memory)
        raise ArgumentError, 'expected one defined memory declaration' unless memories.length==1
        memory=memories.first
        assembly.definitions.grep(ModuleIR::Function).each do |function|
          function.each_instruction do |instruction|
            op=instruction.op
            raise ArgumentError, 'data-index consumers are unsupported' if op==:memory_init || op==:data_drop || instruction.arguments.any? { |ref| ModuleIR::Ref===ref && ref.kind==:data }
          end
        end
        segments=assembly.definitions.grep(ModuleIR::Data)
        segments.each do |segment|
          raise ArgumentError, 'data segment address exceeds wasm32' if segment.address+segment.bytes.bytesize>2**32
          raise ArgumentError, 'data segment refers to another memory' unless segment.memory.id==memory.id
        end
        segments.reject { |segment| segment.bytes.empty? }.sort_by(&:address).each_cons(2) do |left,right|
          raise ArgumentError, "overlapping active data segments at #{left.address} and #{right.address}" if left.address+left.bytes.bytesize>right.address
        end
        extent=segments.map { |segment| segment.address+segment.bytes.bytesize }.max || 0
        original="\0".b*extent
        segments.each { |segment| original[segment.address,segment.bytes.bytesize]=segment.bytes }
        groups=segments.each_with_index.map do |segment,source_index|
          bytes=segment.bytes
          runs=[]; position=0
          bytes.to_enum(:scan,/\0{#{min_zero_run},}/n).each do
            run=Regexp.last_match
            runs << [position,bytes.byteslice(position,run.begin(0)-position)] if run.begin(0)>position
            position=run.end(0)
          end
          runs << [position,bytes.byteslice(position,bytes.bytesize-position)] if position<bytes.bytesize
          runs.filter_map do |offset,part|
            left=part.index(/[^\0]/n)
            next unless left
            right=part.rindex(/[^\0]/n)
            {'address'=>segment.address+offset+left,'bytes'=>part.byteslice(left,right-left+1),'source_index'=>source_index}
          end
        end
        pieces=groups.flatten
        pieces=coalesce_pieces(pieces,max_coalesce_gap) if coalesce
        by_source=Array.new(segments.length) { [] }
        pieces.each { |piece| by_source[piece.fetch('source_index')] << piece }
        index=0
        fields=assembly.fields.flat_map do |field|
          next [field] unless field.definition.is_a?(ModuleIR::Data)
          source_index=index; index+=1
          by_source[source_index].each_with_index.map do |piece,number|
            ModuleIR::AssemblyField.new(:data,ModuleIR::Data.new(id:"sparse_data_#{source_index}_#{number}",memory:field.definition.memory,
              address:piece.fetch('address'),bytes:piece.fetch('bytes')))
          end
        end
        result=ModuleIR::Assembly.new(fields)
        reconstructed="\0".b*extent
        result.definitions.grep(ModuleIR::Data).each { |segment| reconstructed[segment.address,segment.bytes.bytesize]=segment.bytes }
        raise ModuleIR::Invalid,'sparse emission changed initial memory image' unless reconstructed==original
        original_payload=segments.sum { |segment| segment.bytes.bytesize }
        emitted_payload=pieces.sum { |piece| piece.fetch('bytes').bytesize }
        [result,{'enabled'=>true,'minimum_zero_run'=>min_zero_run,
          'original_segment_count'=>segments.length,'emitted_segment_count'=>pieces.length,
          'original_payload_bytes'=>original_payload,'emitted_payload_bytes'=>emitted_payload,
          'omitted_zero_bytes'=>original_payload-emitted_payload,'segment_coalescing_enabled'=>coalesce,
          'maximum_coalesced_zero_gap'=>coalesce ? max_coalesce_gap : nil,
          'coalesced_segment_count'=>coalesce ? groups.sum(&:length)-pieces.length : 0,
          'coalesced_zero_gap_bytes'=>pieces.sum { |piece| piece.fetch('coalesced_gap_bytes',0) },
          'estimated_encoded_bytes_saved_excluding_vector_count'=>pieces.sum { |piece| piece.fetch('coalesced_encoded_bytes_saved',0) },
          'initial_memory_bytes_checked'=>extent,'memory_initial_pages'=>memory.minimum,'memory_maximum_pages'=>memory.maximum,
          'initial_memory_sha256'=>Digest::SHA256.hexdigest(original),'segments_non_overlapping'=>true,'image_identical'=>true,
          'backend'=>'module_ir_sparse_data'}]
      end

  end
  ModuleIR::SparseDataIR.singleton_class.prepend(SparseDataScanIR)
end
