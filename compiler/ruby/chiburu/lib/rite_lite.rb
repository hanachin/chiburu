# frozen_string_literal: true
require_relative 'opcodes'

# RITE0400 subset reader. Opcode ordering is from upstream lib/chiburu/opcodes.rb.
# Retains all IREPs, even ones not reached by the initialization VM.
module ChiburuPrototype
  class RiteLite
    EXTENSION_FORMATS = {
      'EXT1' => {
        'Z'=>'Z', 'B'=>'S', 'BB'=>'SB', 'BBB'=>'SBB',
        'BS'=>'SS', 'BSS'=>'SSS', 'S'=>'S', 'W'=>'W'
      },
      'EXT2' => {
        'Z'=>'Z', 'B'=>'B', 'BB'=>'BS', 'BBB'=>'BSB',
        'BS'=>'BS', 'BSS'=>'BSS', 'S'=>'S', 'W'=>'W'
      },
      'EXT3' => {
        'Z'=>'Z', 'B'=>'B', 'BB'=>'SS', 'BBB'=>'SSB',
        'BS'=>'SS', 'BSS'=>'SSS', 'S'=>'S', 'W'=>'W'
      }
    }.freeze
    EXTENSION_OPCODES = %w[EXT1 EXT2 EXT3].freeze
    OPERAND_WIDTHS = %w[Z B BB BBB BS BSS S W SB SBB SS SSS BSB BSS SSB]
      .uniq.to_h { |format| [format, format == 'Z' ? [].freeze : format.chars.map { |kind| {'B'=>1, 'S'=>2, 'W'=>3}.fetch(kind) }.freeze] }
      .freeze

    attr_reader :bytes, :records

    def initialize(bytes)
      @bytes = bytes.b
      raise ArgumentError, 'expected RITE0400' unless @bytes.start_with?('RITE0400')
      @records = []
      pos = 20
      while pos + 8 <= bytes.bytesize
        kind = slice(pos, 4)
        size = u32(pos + 4)
        raise ArgumentError, 'bad section size' if size < 8 || pos + size > bytes.bytesize
        read_records(pos + 12, pos + size) if kind == 'IREP'
        read_local_names(pos + 8, pos + size) if kind == 'LVAR'
        read_source_locations(pos + 8, pos + size) if kind == "DBG\0"
        pos += size
        break if kind.start_with?('END')
      end
      raise ArgumentError, 'no IREP' if @records.empty?
      # IREPs are pre-order; child index operands address each record's immediate children.
      cursor = 0
      link = lambda do
        index = cursor
        cursor += 1
        @records.fetch(index)[:children] = Array.new(@records[index][:rlen]) { link.call }
        index
      end
      link.call
      raise ArgumentError, 'orphan IREP' unless cursor == @records.length
    end

    def read_local_names(pos, finish)
      count=u32(pos);pos+=4
      names=Array.new(count) do
        length=u16(pos);pos+=2
        name=slice(pos,length).force_encoding(Encoding::UTF_8);pos+=length;name
      end
      @records.each do |record|
        record[:local_names]=Array.new(record[:nlocals]-1) do
          index=u16(pos);pos+=2
          index==65535 ? nil : names.fetch(index)
        end
      end
      raise ArgumentError,'bad LVAR length' unless pos==finish
    end

    def slice(pos, len)
      raise ArgumentError, 'RITE bounds' if pos < 0 || len < 0 || pos + len > @bytes.bytesize
      @bytes.byteslice(pos, len)
    end

    def u16(pos) = slice(pos, 2).unpack1('n')
    def u32(pos) = slice(pos, 4).unpack1('N')

    def read_records(pos, finish)
      while pos < finish
        record_size = u32(pos)
        raise ArgumentError, 'bad IREP size' if record_size < 16 || pos + record_size > finish
        record = { id: @records.length, position: pos, nlocals: u16(pos + 4),
                   nregs: u16(pos + 6), rlen: u16(pos + 8), clen: u16(pos + 10),
                   ilen: u32(pos + 12) }
        code = pos + 16
        raise ArgumentError, 'bad instruction length' if code + record[:ilen] > pos + record_size
        record[:instructions] = []
        pc = code
        while pc < code + record[:ilen]
          start_pc = pc
          opcode = @bytes.getbyte(pc)
          name, format = opcode_name_format(opcode, pc - code)
          extension = nil
          if EXTENSION_OPCODES.include?(name)
            extension = name
            opcode_pc = pc + 1
            raise ArgumentError, "truncated #{extension} prefix at PC #{start_pc - code}" if opcode_pc >= code + record[:ilen]
            opcode = @bytes.getbyte(opcode_pc)
            name, format = opcode_name_format(opcode, opcode_pc - code)
            if EXTENSION_OPCODES.include?(name)
              raise ArgumentError, "repeated #{extension} prefix before #{name} at PC #{start_pc - code}"
            end
            pc = opcode_pc
          end

          operand_format = extension ? EXTENSION_FORMATS.fetch(extension).fetch(format) : format
          widths = OPERAND_WIDTHS.fetch(operand_format)
          instruction_size = 1 + widths.sum
          raise ArgumentError, "instruction bounds at PC #{start_pc - code}" if pc + instruction_size > code + record[:ilen]
          operands = decode_operands(pc + 1, widths)
          instruction = { pc: start_pc - code, op: name, args: operands }
          instruction[:extension] = extension if extension
          record[:instructions] << instruction
          pc += instruction_size
        end
        catch_table = code + record[:ilen]
        record[:catch_handlers] = Array.new(record[:clen]) do |index|
          entry = catch_table + index * 13
          { type: @bytes.getbyte(entry), begin: u32(entry + 1),
            end: u32(entry + 5), target: u32(entry + 9) }
        end
        table = catch_table + record[:clen] * 13
        pool_count = u16(table)
        table += 2
        record[:pool] = Array.new(pool_count) do
          type = @bytes.getbyte(table)
          table += 1
          case type
          when 0, 2
            len = u16(table)
            value = slice(table + 2, len)
            table += 3 + len
            { type: type, bytes: value.unpack1('H*') }
          when 7
            len=@bytes.getbyte(table);base=slice(table+1,1).unpack1('c')
            raise ArgumentError,'invalid BIGINT literal base' unless (2..36).cover?(base.abs)
            digits=slice(table+2,len)
            value=Integer(digits,base.abs);value=-value if base<0
            table+=len+2
            {type:type,integer:value,bigint_base:base,bigint_digits:digits}
          when 5
            value=slice(table,8); table+=8
            {type: type, float: value.unpack1('E'), float_bits: value.unpack1('Q<')}
          when 1, 3
            width=type==1 ? 4 : 8
            value=slice(table,width).unpack1(type==1 ? 'l>' : 'q>')
            table+=width
            {type: type, integer: value}
          else
            raise ArgumentError, "unsupported pool type #{type} at IREP #{record[:id]}"
          end
        end
        count = u16(table)
        table += 2
        record[:symbols] = Array.new(count) do
          len = u16(table)
          table += 2
          if len == 65_535
            nil
          else
            value = slice(table, len)
            table += len + 1
            value.force_encoding(Encoding::UTF_8)
          end
        end
        @records << record
        pos += record_size
      end
    end

    def opcode_name_format(opcode, pc)
      entry = Chiburu::OPCODES[opcode]
      raise ArgumentError, "unknown opcode #{opcode.inspect} at PC #{pc}" unless entry
      entry
    end

    def decode_operands(pos, widths)
      widths.map do |width|
        value = case width
                when 1 then @bytes.getbyte(pos)
                when 2 then u16(pos)
                when 3
                  (u16(pos) << 8) | @bytes.getbyte(pos + 2)
                else raise ArgumentError, "unsupported operand width #{width}"
                end
        pos += width
        value
      end
    end
  end
end

require_relative "rite_source_locations"
