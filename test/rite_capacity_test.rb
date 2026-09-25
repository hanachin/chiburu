# frozen_string_literal: true
require 'minitest/autorun'
require 'tempfile'
require_relative '../lib/chiburu/tasks'

class RiteCapacityTest < Minitest::Test
  def rite_bytes(code, nregs: 2)
    data = [0, 0].pack('nn')
    record = [16 + code.bytesize + data.bytesize, 1, nregs, 0, 0, code.bytesize].pack('NnnnnN') + code + data
    section = 'IREP' + [12 + record.bytesize].pack('N') + '0400' + record
    'RITE0400' + "\0" * 12 + section
  end

  def opcode(name)
    Chiburu::OPCODES.index { |entry| entry.first == name }
  end

  def with_bytecode(bytes)
    Tempfile.create(['capacity', '.mrb']) do |file|
      file.binmode
      file.write(bytes)
      file.flush
      yield file.path
    end
  end

  def test_capacities_come_from_rite_shape
    class_op = [opcode('CLASS'), 0, 0].pack('C*')
    code = class_op * 20 + ([opcode('NOP')].pack('C') * 5_000) + [opcode('STOP')].pack('C')
    bytes = rite_bytes(code, nregs: 77)
    with_bytecode(bytes) do |path|
      capacities = Chiburu::Tasks.required_rite_capacities(path, ['op_object'])
      assert_equal bytes.bytesize, capacities[:max_program]
      assert_equal 1, capacities[:max_ireps]
      assert_equal 77, capacities[:max_regs]
      assert_equal 20, capacities[:max_classes]
    end
  end

  def test_existing_program_floor_is_kept_for_small_rite
    bytes = rite_bytes([opcode('STOP')].pack('C'))
    with_bytecode(bytes) do |path|
      assert_equal 4_096, Chiburu::Tasks.required_rite_capacities(path, [])[:max_program]
      assert_equal 16_384, Chiburu::Tasks.required_rite_capacities(path, ['op_real_host'])[:max_program]
    end
  end

  def test_static_class_requirement_accepts_roundhouse_scale_and_reports_hard_limit
    class_op = [opcode('CLASS'), 0, 0].pack('C*')
    with_bytecode(rite_bytes(class_op * 245 + [opcode('STOP')].pack('C'))) do |path|
      assert_equal 245, Chiburu::Tasks.required_rite_capacities(path, ['op_object'])[:max_classes]
    end
    with_bytecode(rite_bytes(class_op * 16_384 + [opcode('STOP')].pack('C'))) do |path|
      error = assert_raises(RuntimeError) { Chiburu::Tasks.required_rite_capacities(path, ['op_object']) }
      assert_match(/required max_classes capacity 16384 exceeds 16383/, error.message)
    end
  end

  def test_capacity_environment_is_scoped_and_keeps_larger_override
    class_op = [opcode('CLASS'), 0, 0].pack('C*')
    bytes = rite_bytes(class_op * 20 + [opcode('STOP')].pack('C'), nregs: 40)
    saved = ENV.to_h.select { |key, _| key.start_with?('CHIBURU_MAX_') }
    ENV['CHIBURU_MAX_CLASSES'] = '32'
    with_bytecode(bytes) do |path|
      Chiburu::Tasks.with_rite_capacities(path, ['op_object']) do |flags|
        assert_equal '4096', ENV['CHIBURU_MAX_PROGRAM']
        assert_equal '1', ENV['CHIBURU_MAX_IREPS']
        assert_equal '40', ENV['CHIBURU_MAX_REGS']
        assert_equal '32', ENV['CHIBURU_MAX_CLASSES']
        assert_equal ['--cfg', 'chiburu_irep_id_u8'], flags
      end
    end
    assert_nil ENV['CHIBURU_MAX_PROGRAM']
    assert_nil ENV['CHIBURU_MAX_IREPS']
    assert_nil ENV['CHIBURU_MAX_REGS']
    assert_equal '32', ENV['CHIBURU_MAX_CLASSES']
  ensure
    ENV.keys.grep(/^CHIBURU_MAX_/).each { |key| ENV.delete(key) }
    ENV.update(saved || {})
  end
end
