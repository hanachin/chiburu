# frozen_string_literal: true
require_relative 'rite_lite'

module ChiburuPrototype
  # One RITE0400 container, with an independent top-level IREP per source.
  # The inert container root never eagerly executes dependencies. SourceLoader
  # starts entry_root and synchronously executes source_roots at loader calls.
  # Raw instruction/pool/catch blocks retain their original child operands.
  class RiteBundle
    attr_reader :bytes, :source_roots, :entry_root, :record_sources

    def initialize(units, entry_path:, source_path_map: {})
      raise ArgumentError, 'empty source bundle' if units.empty?
      raise ArgumentError, 'too many source units' if units.length > 65_535
      @source_roots = {}; @record_sources = {}
      @source_path_map = source_path_map.transform_keys { |path| File.expand_path(path) }.transform_values { |path| File.expand_path(path) }
      units = units.map { |path, bytes| [File.expand_path(path), bytes.b] }
      raise ArgumentError, 'duplicate source paths' unless units.map(&:first).uniq.length == units.length
      parsers = units.map { |_, bytes| RiteLite.new(bytes) }
      payload = ''.b; offset = 1
      units.zip(parsers).each do |(path, input), parser|
        @source_roots[path] = offset
        parser.records.each { |record| @record_sources[offset + record[:id]] = path }
        irep = sections(input).fetch('IREP')
        raise ArgumentError, 'expected IREP0400' unless irep.byteslice(8, 4) == '0400'
        payload << irep.byteslice(12..)
        offset += parser.records.length
      end
      @entry_root = @source_roots.fetch(File.expand_path(entry_path))
      stop = [Chiburu::OPCODES.index { |name, _| name == 'STOP' }].pack('C')
      root = [21, 1, 1, units.length, 0, stop.bytesize].pack('NnnnnN') + stop + [0, 0].pack('nn')
      body = section('IREP', '0400'.b + root + payload)
      body << merge_debug(units, parsers)
      body << merge_locals(units, parsers)
      body << section("END\0", ''.b)
      @bytes = 'RITE0400'.b + [20 + body.bytesize].pack('N') + 'MATZ0000'.b + body
      parsed = RiteLite.new(@bytes)
      raise ArgumentError, 'bundle record count mismatch' unless parsed.records.length == offset
    end

    private

    def section(name, payload) = name.b + [8 + payload.bytesize].pack('N') + payload
    def u16(bytes, pos) = bytes.byteslice(pos, 2).unpack1('n')
    def u32(bytes, pos) = bytes.byteslice(pos, 4).unpack1('N')

    def sections(input)
      pos = 20; result = {}
      while pos < input.bytesize
        size = u32(input, pos + 4)
        raise ArgumentError, 'invalid bundle input section' if size < 8 || pos + size > input.bytesize
        name = input.byteslice(pos, 4)
        raise ArgumentError, 'duplicate input section' if result.key?(name)
        result[name] = input.byteslice(pos, size)
        pos += size
      end
      raise ArgumentError, 'invalid binary size' unless u32(input, 8) == input.bytesize
      result
    end

    def merge_debug(units, parsers)
      files = []; blocks = [[6, 0].pack('Nn')]
      units.zip(parsers).each do |(_, input), parser|
        debug = sections(input)["DBG\0"]
        unless debug
          parser.records.each { blocks << [6, 0].pack('Nn') }
          next
        end
        count = u16(debug, 8); pos = 10
        mapping = Array.new(count) do
          length = u16(debug, pos); pos += 2
          file = debug.byteslice(pos, length); pos += length
          file = @source_path_map.fetch(File.expand_path(file.force_encoding(Encoding::UTF_8)), file.force_encoding(Encoding::UTF_8)).b
          index = files.index(file) || files.length
          files << file if index == files.length
          index
        end
        parser.records.each do
          size = u32(debug, pos); block = debug.byteslice(pos, size).dup
          cursor = 6
          u16(block, 4).times do
            block[cursor + 4, 2] = [mapping.fetch(u16(block, cursor + 4))].pack('n')
            entries = u32(block, cursor + 6); kind = block.getbyte(cursor + 10)
            width = {0 => 2, 1 => 6, 2 => 1}.fetch(kind)
            cursor += 11 + entries * width
          end
          raise ArgumentError, 'invalid debug block' unless cursor == size
          blocks << block; pos += size
        end
        raise ArgumentError, 'invalid debug section' unless pos == debug.bytesize
      end
      raise ArgumentError, 'too many debug filenames' if files.length > 65_535
      table = [files.length].pack('n') + files.map { |file| [file.bytesize].pack('n') + file }.join.b
      section("DBG\0", table + blocks.join.b)
    end

    def merge_locals(units, parsers)
      names = []; indices = []
      units.zip(parsers).each do |(_, input), parser|
        locals = sections(input)['LVAR']
        unless locals
          parser.records.each { |record| indices.concat(Array.new(record[:nlocals] - 1, 65_535)) }
          next
        end
        pos = 12
        mapping = Array.new(u32(locals, 8)) do
          length = u16(locals, pos); pos += 2
          name = locals.byteslice(pos, length); pos += length
          index = names.index(name) || names.length
          names << name if index == names.length
          index
        end
        parser.records.each do |record|
          (record[:nlocals] - 1).times do
            index = u16(locals, pos); pos += 2
            indices << (index == 65_535 ? index : mapping.fetch(index))
          end
        end
        raise ArgumentError, 'invalid local name section' unless pos == locals.bytesize
      end
      raise ArgumentError, 'too many local names' if names.length >= 65_535
      table = [names.length].pack('N') + names.map { |name| [name.bytesize].pack('n') + name }.join.b
      section('LVAR', table + indices.pack('n*'))
    end
  end
end
