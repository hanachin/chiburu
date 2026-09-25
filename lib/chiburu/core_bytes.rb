# frozen_string_literal: true

module Chiburu
  # Pack the internal RITE at Rust compile time, after chiburu_core_N is known.
  # Keep record headers and selected LVAR rows so Proc#parameters can still scan
  # the same container. No application-specific generated source is required.
  class CoreBytes
    def self.render(rite)
      new(rite).render
    end

    def initialize(rite)
      @rite = rite
      @records = rite.records.drop(1)
    end

    def selected_sum(values)
      values.each_with_index.map { |n, i| "(cfg!(chiburu_core_#{i}) as usize)*#{n}" }.join('+').then { |s| s.empty? ? '0' : s }
    end

    def lvar
      pos = 20
      while pos + 8 <= @rite.bytes.bytesize
        size = @rite.u32(pos + 4)
        if @rite.slice(pos, 4) == 'LVAR'
          finish = pos + size
          count = @rite.u32(pos + 8)
          at = pos + 12
          count.times { at += 2 + @rite.u16(at) }
          symbols = @rite.slice(pos + 8, at - pos - 8)
          rows = @rite.records.map do |record|
            bytes = (@rite.u16(record[:position] + 4) - 1) * 2
            raise ArgumentError, 'invalid internal LVAR record' if bytes.negative? || at + bytes > finish
            row = @rite.slice(at, bytes)
            row.unpack('n*').each { |index| raise ArgumentError, 'invalid internal LVAR symbol' unless index == 65535 || index < count }
            at += bytes
            row
          end
          raise ArgumentError, 'invalid internal LVAR length' unless at == finish
          return [symbols, rows.drop(1)]
        end
        pos += size
      end
      nil
    end

    def render
      sizes = @records.map { |record| record[:size] }
      metadata = lvar
      lines = ["const ITER_RECORD_OFFSETS:[usize;#{sizes.size}]={", "let mut offsets=[0;#{sizes.size}]; let mut at=52usize;"]
      sizes.each_with_index { |size, i| lines << "#[cfg(chiburu_core_#{i})] {offsets[#{i}]=at;at+=#{size};}" }
      lines += ['offsets};', "const ITER_IREP_SIZE:usize=32+#{selected_sum(sizes)};"]
      if metadata
        symbols, rows = metadata
        lines << "const ITER_LVAR_SIZE:usize=if cfg!(op_proc_parameters){#{8 + symbols.bytesize}+#{selected_sum(rows.map(&:bytesize))}}else{0};"
      else
        lines << 'const ITER_LVAR_SIZE:usize=0;'
      end
      lines += [
        'const ITER_BYTE_LEN:usize=20+ITER_IREP_SIZE+ITER_LVAR_SIZE+8;',
        'const fn iter_copy(out:&mut [u8],mut at:usize,bytes:&[u8])->usize{let mut i=0;while i<bytes.len(){out[at]=bytes[i];at+=1;i+=1;}at}',
        'const ITER_BYTES:&[u8]=&{let mut out=[0u8;ITER_BYTE_LEN];let mut at=0usize;',
        "at=iter_copy(&mut out,at,&#{@rite.slice(0,20).bytes.inspect});",
        'iter_copy(&mut out,8,&(ITER_BYTE_LEN as u32).to_be_bytes());',
        'at=iter_copy(&mut out,at,b"IREP");at=iter_copy(&mut out,at,&(ITER_IREP_SIZE as u32).to_be_bytes());at=iter_copy(&mut out,at,b"0400");',
        # Synthetic non-executed root: no code, symbols or locals. Its child
        # count is the number of selected roots (children form a closed set).
        'at=iter_copy(&mut out,at,&20u32.to_be_bytes());at=iter_copy(&mut out,at,&1u16.to_be_bytes());at=iter_copy(&mut out,at,&1u16.to_be_bytes());',
        "at=iter_copy(&mut out,at,&(((#{selected_sum(sizes.map { 1 })})-(#{selected_sum(@records.map { |r| r[:rlen] })})) as u16).to_be_bytes());",
        'at=iter_copy(&mut out,at,&[0u8;10]);'
      ]
      # Root after rlen: clen(2), ilen(4), plen(2), slen(2).
      @records.each_with_index do |record, i|
        lines << "#[cfg(chiburu_core_#{i})] {at=iter_copy(&mut out,at,&#{@rite.slice(record[:position], record[:size]).bytes.inspect});}"
      end
      if metadata
        lines << '#[cfg(op_proc_parameters)] {'
        lines << 'at=iter_copy(&mut out,at,b"LVAR");at=iter_copy(&mut out,at,&(ITER_LVAR_SIZE as u32).to_be_bytes());'
        lines << "at=iter_copy(&mut out,at,&#{symbols.bytes.inspect});"
        rows.each_with_index { |row, i| lines << "#[cfg(chiburu_core_#{i})] {at=iter_copy(&mut out,at,&#{row.bytes.inspect});}" }
        lines << '}'
      end
      lines += ['at=iter_copy(&mut out,at,&[69,78,68,0,0,0,0,8]);assert!(at==ITER_BYTE_LEN);out};']
      lines
    end
  end
end
