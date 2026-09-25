# frozen_string_literal: true
require 'minitest/autorun'
require_relative '../lib/chiburu/rite'

class RiteTest < Minitest::Test
  def decode(code)
    record = [20 + code.size, 1, 2, 0, 0, code.size].pack('NnnnnN') + code.pack('C*') + [0, 0].pack('nn')
    section = 'IREP' + [12 + record.bytesize].pack('N') + '0400' + record
    Chiburu::Rite.new('RITE0400' + "\0" * 12 + section)
  end

  def test_extended_operands_preserve_instruction_boundaries
    # EXT1 LOADI16 B,S; EXT2 METHOD B,B; EXT3 MOVE B,B; STOP.
    code = [115, 14, 1, 0, 0, 1, 116, 99, 1, 1, 0, 117, 1, 1, 0, 1, 1, 118]
    rite = decode(code)
    assert_equal %w[EXT1 LOADI16 EXT2 METHOD EXT3 MOVE STOP], rite.names
    assert_equal [0, 1, 6, 7, 11, 12, 17], rite.instructions.map { |i| i[:pc] - rite.records.first[:code] }
  end

  def test_bigint_pool_entry_preserves_following_symbol_table
    code = [118]
    bigint = [7, 12, 10].pack('C*') + '210866760000'
    pool = [1].pack('n') + bigint
    symbols = [1, 3].pack('nn') + 'foo' + "\0"
    size = 16 + code.size + pool.bytesize + symbols.bytesize
    record = [size, 1, 2, 0, 0, code.size].pack('NnnnnN') + code.pack('C*') + pool + symbols
    section = 'IREP' + [12 + record.bytesize].pack('N') + '0400' + record
    rite = Chiburu::Rite.new('RITE0400' + "\0" * 12 + section)

    assert_includes rite.symbols, 'foo'
  end

  def test_truncated_extended_operand_is_rejected
    assert_raises(ArgumentError) { decode([116, 99, 1, 1]) }
    assert_raises(ArgumentError) { decode([115]) }
  end
end
