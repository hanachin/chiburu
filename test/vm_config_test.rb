# frozen_string_literal: true
require 'minitest/autorun'
require_relative '../lib/chiburu/vm_config'
class VMConfigTest < Minitest::Test
  def setup
    @saved = ENV.to_h.select { |key, _| key.start_with?('CHIBURU_') }
    @saved.each_key { |key| ENV.delete(key) }
  end
  def teardown
    ENV.keys.grep(/^CHIBURU_/).each { |key| ENV.delete(key) }
    ENV.update(@saved)
  end
  def test_default_and_explicit_profile
    assert_equal({arena_bytes: 8192, memory_max_bytes: 33_554_432, max_program: nil, max_strings: 4_194_304, max_floats: 32, max_arrays: 1024, array_elems: 4_194_304, hash_elems: 4_194_304, max_hashes: 1024, max_times: 256, max_enum_contexts: 8, max_envs: 16, max_frames: 16, max_objects: 32, max_ivars: 128, max_classes: 16, max_ireps: nil, max_regs: 32, stack_bytes: 131072}, Chiburu::VMConfig.settings)
    ENV['CHIBURU_VM_PROFILE'] = 'mruby-test'
    assert_equal 256, Chiburu::VMConfig.settings[:max_arrays]
    assert_equal 65, Chiburu::VMConfig.settings[:max_regs]
    ENV['CHIBURU_MAX_CLASSES'] = '32'
    Chiburu::VMConfig.apply!
    assert_equal '32', ENV['CHIBURU_MAX_CLASSES']
    assert_equal '2048', ENV['CHIBURU_ARRAY_ELEMS']
    assert_equal '128', ENV['CHIBURU_MAX_IREPS']
  end
  def test_expanded_limits_and_overflow
    {arena_bytes: 65536, max_program: 16_777_216, max_strings: 268_435_455, max_floats: 1000, max_hashes: 1024, max_times: 65536, max_enum_contexts: 32, max_envs: 4096, max_frames: 128, max_objects: 63, max_ivars: 1024, max_arrays: 1024, array_elems: 268_435_455, max_classes: 16_383}.each do |key, limit|
      variable=Chiburu::VMConfig::LIMITS.fetch(key).first
      ENV[variable]=limit.to_s
      assert_equal limit, Chiburu::VMConfig.settings.fetch(key)
      ENV[variable]=(limit+1).to_s
      assert_raises(ArgumentError){Chiburu::VMConfig.settings}
      ENV.delete(variable)
    end
  end
  def test_cli_memory_policy
    ENV["CHIBURU_VM_PROFILE"] = "cli"
    assert_equal 0, Chiburu::VMConfig.settings[:memory_max_bytes]
    assert_equal 8192, Chiburu::VMConfig.settings[:arena_bytes]
    assert_equal 268_435_455, Chiburu::VMConfig.settings[:array_elems]
  end
  def test_invalid_limits
    %w[0 16384 -1 abc].each do |value|
      ENV['CHIBURU_MAX_CLASSES'] = value
      assert_raises(ArgumentError) { Chiburu::VMConfig.settings }
    end
    ENV.delete('CHIBURU_MAX_CLASSES')
    ENV['CHIBURU_HASH_ELEMS'] = '268435456'
    assert_raises(ArgumentError) { Chiburu::VMConfig.settings }
    ENV['CHIBURU_HASH_ELEMS'] = '512'
    assert_equal 512, Chiburu::VMConfig.settings[:hash_elems]
    ENV.delete('CHIBURU_HASH_ELEMS')
    %w[0 256 -1 abc].each do |value|
      ENV['CHIBURU_MAX_REGS'] = value
      assert_raises(ArgumentError) { Chiburu::VMConfig.settings }
    end
    ENV.delete('CHIBURU_MAX_REGS')
    %w[0 4294967291 abc].each do |value|
      ENV['CHIBURU_MAX_IREPS'] = value
      assert_raises(ArgumentError) { Chiburu::VMConfig.settings }
    end
  end
end
