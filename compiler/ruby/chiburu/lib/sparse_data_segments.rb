# frozen_string_literal: true
require 'digest'
require_relative 'sparse_data_ir'

module ChiburuPrototype
  # Omits long zero runs from active data segments. WebAssembly linear memory
  # starts zero-filled; this is safe only when active segments do not overlap.
  module SparseDataSegments
    MIN_ZERO_RUN = 16
    DATA_SEGMENT = /\(data\s+\(i32\.const\s+(\d+)\)\s+"((?:\\[0-9a-fA-F]{2})*)"\s*\)/

    module_function

    def apply(wat, min_zero_run: MIN_ZERO_RUN, coalesce: false, max_coalesce_gap: 16)
      if defined?(ModuleIR::AssemblyEmission) && wat.instance_of?(ModuleIR::AssemblyEmission)
        assembly,proof=ModuleIR::SparseDataIR.apply(wat.checked_assembly,min_zero_run:min_zero_run,
          coalesce:coalesce,max_coalesce_gap:max_coalesce_gap)
        return [ModuleIR::AssemblyEmission.new(ModuleIR::AssemblyWatWriter.new.write(assembly),assembly:assembly),proof]
      end
      raise ArgumentError, 'min_zero_run must be a positive integer' unless min_zero_run.is_a?(Integer) && min_zero_run.positive?
      raise ArgumentError, 'coalesce must be boolean' unless [true, false].include?(coalesce)
      raise ArgumentError, 'max_coalesce_gap must be a non-negative integer' unless max_coalesce_gap.is_a?(Integer) && max_coalesce_gap >= 0

      source = String(wat).b
      parsed = strip_comments(source)
      imports = parsed.scan(/\(import\b/).length
      function_imports = parsed.scan(/\(import\s+"[^"\\]*(?:\\.[^"\\]*)*"\s+"[^"\\]*(?:\\.[^"\\]*)*"\s+\(func\b/).length
      raise ArgumentError, 'only canonical function imports are supported' unless imports == function_imports
      raise ArgumentError, 'data-index consumers are unsupported' if parsed.match?(/\b(?:memory\.init|data\.drop)\b/)
      memory_matches = parsed.to_enum(:scan, /\(memory\s+(?:\(export\s+"[^"]*"\)\s+)?(\d+)(?:\s+(\d+))?\s*\)/).map { Regexp.last_match.dup }
      declared_memories = parsed.scan(/\(memory(?:\s|\$)/).length
      raise ArgumentError, 'expected one defined memory declaration' unless memory_matches.length == 1 && declared_memories == 1
      initial_pages = Integer(memory_matches.first[1], 10)
      maximum_pages = memory_matches.first[2] && Integer(memory_matches.first[2], 10)
      raise ArgumentError, 'memory limits exceed wasm32' if initial_pages > 65_536 || (maximum_pages && maximum_pages > 65_536)
      raise ArgumentError, 'memory maximum is below initial pages' if maximum_pages && maximum_pages < initial_pages
      initial_memory_bytes = initial_pages * 65_536

      matches = parsed.to_enum(:scan, DATA_SEGMENT).map { Regexp.last_match.dup }
      declared = parsed.scan(/\(data\b/).length
      raise ArgumentError, "unrecognized active data segment form (#{matches.length}/#{declared})" unless matches.length == declared

      segments = matches.map do |match|
        address = Integer(match[1], 10)
        bytes = decode(match[2])
        raise ArgumentError, 'data segment address exceeds wasm32' if address >= 2**32 || address + bytes.bytesize > 2**32
        raise ArgumentError, 'data segment address exceeds initial memory bounds' if address + bytes.bytesize > initial_memory_bytes
        { 'address'=>address, 'bytes'=>bytes, 'begin'=>match.begin(0), 'end'=>match.end(0) }
      end
      nonempty = segments.select { |segment| !segment['bytes'].empty? }.sort_by { |segment| segment['address'] }
      nonempty.each_cons(2) do |left, right|
        if left['address'] + left['bytes'].bytesize > right['address']
          raise ArgumentError, "overlapping active data segments at #{left['address']} and #{right['address']}"
        end
      end

      extent = segments.map { |segment| segment['address'] + segment['bytes'].bytesize }.max || 0
      original = "\0".b * extent
      segments.each { |segment| original[segment['address'], segment['bytes'].bytesize] = segment['bytes'] }

      pieces_by_segment = segments.each_with_index.map do |segment, source_index|
        bytes = segment['bytes']
        pieces = []
        position = 0
        bytes.to_enum(:scan, /\0{#{min_zero_run},}/n).each do
          run = Regexp.last_match
          pieces << [position, bytes.byteslice(position, run.begin(0) - position)] if run.begin(0) > position
          position = run.end(0)
        end
        pieces << [position, bytes.byteslice(position, bytes.bytesize - position)] if position < bytes.bytesize
        pieces.filter_map do |offset, piece|
          left = piece.index(/[^\0]/n)
          next unless left
          right = piece.rindex(/[^\0]/n)
          payload = piece.byteslice(left, right - left + 1)
          address = segment['address'] + offset + left
          { 'address'=>address, 'bytes'=>payload, 'source_index'=>source_index }
        end
      end

      pieces = pieces_by_segment.flatten
      coalesced_zero_gap_bytes = 0
      estimated_encoded_bytes_saved = 0
      if coalesce
        pieces = coalesce_pieces(pieces, max_gap: max_coalesce_gap).tap do |result|
          coalesced_zero_gap_bytes = result.sum { |piece| piece.fetch('coalesced_gap_bytes', 0) }
          estimated_encoded_bytes_saved = result.sum { |piece| piece.fetch('coalesced_encoded_bytes_saved', 0) }
        end
      end

      output = +''
      cursor = 0
      emitted_by_segment = Array.new(segments.length) { [] }
      pieces.each do |piece|
        emitted_by_segment[piece.fetch('source_index')] << piece
      end
      segments.each_with_index do |segment, index|
        output << source.byteslice(cursor, segment['begin'] - cursor)
        emitted_by_segment[index].each do |piece|
          output << "(data (i32.const #{piece.fetch('address')}) \"#{encode(piece.fetch('bytes'))}\")"
        end
        cursor = segment['end']
      end
      output << source.byteslice(cursor, source.bytesize - cursor)

      reconstructed = "\0".b * extent
      output.to_enum(:scan, DATA_SEGMENT).each do
        match = Regexp.last_match
        bytes = decode(match[2])
        reconstructed[Integer(match[1], 10), bytes.bytesize] = bytes
      end
      raise ArgumentError, 'sparse emission changed initial memory image' unless reconstructed == original

      original_payload = segments.sum { |segment| segment['bytes'].bytesize }
      emitted_payload = pieces.sum { |piece| piece.fetch('bytes').bytesize }
      [output, {
        'enabled'=>true, 'minimum_zero_run'=>min_zero_run,
        'original_segment_count'=>segments.length, 'emitted_segment_count'=>pieces.length,
        'original_payload_bytes'=>original_payload,
        'emitted_payload_bytes'=>emitted_payload,
        'omitted_zero_bytes'=>original_payload - emitted_payload,
        'segment_coalescing_enabled'=>coalesce,
        'maximum_coalesced_zero_gap'=>coalesce ? max_coalesce_gap : nil,
        'coalesced_segment_count'=>coalesce ? (pieces_by_segment.sum(&:length) - pieces.length) : 0,
        'coalesced_zero_gap_bytes'=>coalesced_zero_gap_bytes,
        'estimated_encoded_bytes_saved_excluding_vector_count'=>estimated_encoded_bytes_saved,
        'initial_memory_bytes_checked'=>extent,
        'memory_initial_pages'=>initial_pages,
        'memory_maximum_pages'=>maximum_pages,
        'initial_memory_sha256'=>Digest::SHA256.hexdigest(original),
        'segments_non_overlapping'=>true, 'image_identical'=>true
      }]
    end

    def coalesce_pieces(pieces, max_gap:)
      sorted = pieces.sort_by { |piece| [piece.fetch('address'), piece.fetch('source_index')] }
      result = []
      sorted.each do |piece|
        previous = result.last
        if previous
          gap = piece.fetch('address') - previous.fetch('address') - previous.fetch('bytes').bytesize
          raise ArgumentError, 'overlapping sparse data pieces' if gap.negative?
          saving = segment_header_bytes(piece.fetch('address'), piece.fetch('bytes').bytesize) +
            unsigned_leb_bytes(previous.fetch('bytes').bytesize) -
            unsigned_leb_bytes(previous.fetch('bytes').bytesize + gap + piece.fetch('bytes').bytesize) - gap
          if gap <= max_gap && saving.positive?
            previous['bytes'] = previous.fetch('bytes') + ("\0".b * gap) + piece.fetch('bytes')
            previous['source_index'] = [previous.fetch('source_index'), piece.fetch('source_index')].min
            previous['coalesced_gap_bytes'] = previous.fetch('coalesced_gap_bytes', 0) + gap
            previous['coalesced_encoded_bytes_saved'] = previous.fetch('coalesced_encoded_bytes_saved', 0) + saving
            next
          end
        end
        result << piece.dup
      end
      result
    end
    private_class_method :coalesce_pieces

    def segment_header_bytes(address, payload_length)
      # Active memory-0 segment: flags + i32.const + signed LEB offset + end + length LEB.
      3 + signed_i32_leb_bytes(address) + unsigned_leb_bytes(payload_length)
    end
    private_class_method :segment_header_bytes

    def unsigned_leb_bytes(value)
      bytes = 1
      bytes += 1 while (value >>= 7).positive?
      bytes
    end
    private_class_method :unsigned_leb_bytes

    def signed_i32_leb_bytes(value)
      value = value >= (1 << 31) ? value - (1 << 32) : value
      bytes = 0
      loop do
        byte = value & 0x7f
        value >>= 7
        done = (value == 0 && (byte & 0x40).zero?) || (value == -1 && (byte & 0x40).positive?)
        bytes += 1
        break if done
      end
      bytes
    end
    private_class_method :signed_i32_leb_bytes

    def decode(hex)
      [hex.gsub('\\', '')].pack('H*')
    end
    private_class_method :decode

    def strip_comments(source)
      output = source.dup
      index = 0
      string = false
      while index < source.bytesize
        byte = source.getbyte(index)
        if string
          if byte == 0x5c # backslash escape: WAT data strings use \hh.
            escape = source.byteslice(index + 1, 2)
            index += escape&.match?(/\A[0-9a-fA-F]{2}\z/n) ? 3 : 2
          elsif byte == 0x22
            string = false
            index += 1
          else
            index += 1
          end
        elsif byte == 0x22
          string = true
          index += 1
        elsif source.byteslice(index, 2) == ';;'
          finish = source.index("\n", index) || source.bytesize
          (index...finish).each { |position| output.setbyte(position, 0x20) }
          index = finish
        elsif source.byteslice(index, 2) == '(;'
          depth = 1
          finish = index + 2
          while finish < source.bytesize && depth.positive?
            pair = source.byteslice(finish, 2)
            if pair == '(;'
              depth += 1
              finish += 2
            elsif pair == ';)'
              depth -= 1
              finish += 2
            else
              finish += 1
            end
          end
          raise ArgumentError, 'unterminated WAT block comment' if depth.positive?
          (index...finish).each do |position|
            output.setbyte(position, 0x20) unless [0x0a, 0x0d].include?(source.getbyte(position))
          end
          index = finish
        else
          index += 1
        end
      end
      output
    end
    private_class_method :strip_comments

    def encode(bytes)
      bytes.bytes.map { |byte| format('\\%02x', byte) }.join
    end
    private_class_method :encode
  end
end
