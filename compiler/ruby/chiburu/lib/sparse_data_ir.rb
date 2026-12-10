# frozen_string_literal: true
require 'digest'
require_relative 'module_assembly_ir'

module ChiburuPrototype
  module ModuleIR
    # Transform active data definitions directly. Executable text is never read.
    module SparseDataIR
      module_function

      def apply(assembly, min_zero_run: 16, coalesce: false, max_coalesce_gap: 16)
        raise Invalid, 'module assembly required' unless assembly.instance_of?(Assembly)
        raise ArgumentError, 'min_zero_run must be a positive integer' unless min_zero_run.is_a?(Integer) && min_zero_run.positive?
        raise ArgumentError, 'coalesce must be boolean' unless [true, false].include?(coalesce)
        raise ArgumentError, 'max_coalesce_gap must be a non-negative integer' unless max_coalesce_gap.is_a?(Integer) && max_coalesce_gap >= 0
        memories=assembly.definitions.grep(Memory)
        raise ArgumentError, 'expected one defined memory declaration' unless memories.length==1
        memory=memories.first
        assembly.definitions.grep(Function).each do |function|
          function.each_instruction do |instruction|
            raise ArgumentError, 'data-index consumers are unsupported' if %i[memory_init data_drop].include?(instruction.op) || instruction.arguments.grep(Ref).any? { |ref| ref.kind==:data }
          end
        end
        segments=assembly.definitions.grep(Data)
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
          next [field] unless field.definition.is_a?(Data)
          source_index=index; index+=1
          by_source[source_index].each_with_index.map do |piece,number|
            AssemblyField.new(:data,Data.new(id:"sparse_data_#{source_index}_#{number}",memory:field.definition.memory,
              address:piece.fetch('address'),bytes:piece.fetch('bytes')))
          end
        end
        result=Assembly.new(fields)
        reconstructed="\0".b*extent
        result.definitions.grep(Data).each { |segment| reconstructed[segment.address,segment.bytes.bytesize]=segment.bytes }
        raise Invalid,'sparse emission changed initial memory image' unless reconstructed==original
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

      def coalesce_pieces(pieces,max_gap)
        result=[]
        pieces.sort_by { |piece| [piece.fetch('address'),piece.fetch('source_index')] }.each do |piece|
          previous=result.last
          if previous
            gap=piece.fetch('address')-previous.fetch('address')-previous.fetch('bytes').bytesize
            raise ArgumentError,'overlapping sparse data pieces' if gap.negative?
            saving=header_bytes(piece.fetch('address'),piece.fetch('bytes').bytesize)+
              unsigned_leb_bytes(previous.fetch('bytes').bytesize)-
              unsigned_leb_bytes(previous.fetch('bytes').bytesize+gap+piece.fetch('bytes').bytesize)-gap
            if gap<=max_gap && saving.positive?
              previous['bytes']=previous.fetch('bytes')+("\0".b*gap)+piece.fetch('bytes')
              previous['source_index']=[previous.fetch('source_index'),piece.fetch('source_index')].min
              previous['coalesced_gap_bytes']=previous.fetch('coalesced_gap_bytes',0)+gap
              previous['coalesced_encoded_bytes_saved']=previous.fetch('coalesced_encoded_bytes_saved',0)+saving
              next
            end
          end
          result << piece.dup
        end
        result
      end
      private_class_method :coalesce_pieces

      def unsigned_leb_bytes(value)
        bytes=1
        bytes+=1 while (value >>= 7).positive?
        bytes
      end
      private_class_method :unsigned_leb_bytes

      def header_bytes(address,length)
        value=address>=1<<31 ? address-(1<<32) : address
        bytes=0
        loop do
          byte=value&0x7f;value >>= 7;bytes+=1
          break if (value==0 && (byte&0x40).zero?) || (value==-1 && (byte&0x40).positive?)
        end
        3+bytes+unsigned_leb_bytes(length)
      end
      private_class_method :header_bytes
    end
  end
end
