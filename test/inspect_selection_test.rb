# frozen_string_literal: true
require 'minitest/autorun'
require 'open3'
require_relative '../lib/chiburu/features'

class InspectSelectionTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)

  def flags(source, real_host: false)
    bytes, error, status = Open3.capture3(ENV.fetch('MRBC', 'mrbc'), '-o-', '-', stdin_data: source)
    raise error unless status.success?
    Chiburu::Features.new(bytes, real_host: real_host).configuration(File.join(ROOT, 'runtime'), real_host: real_host)
  end

  def test_real_host_does_not_force_symbol_inspect
    selected = flags('42', real_host: true)
    assert_includes selected, 'op_real_host'
    refute_includes selected, 'op_symbol_inspect'

    direct = flags(':hello.inspect', real_host: true)
    assert_includes direct, 'op_symbol_inspect'
  end

  def test_symbol_and_scalar_inspect_entries_are_independent
    symbol = flags(':hello.inspect')
    assert_includes symbol, 'op_symbol_inspect'
    refute_includes symbol, 'op_integer_inspect'
    refute_includes symbol, 'op_nil_inspect'
    refute_includes symbol, 'op_bool_inspect'

    {
      '1' => 'op_integer_inspect',
      'nil' => 'op_nil_inspect',
      'true' => 'op_bool_inspect',
      'false' => 'op_bool_inspect'
    }.each do |receiver, expected|
      basic = flags("#{receiver}.inspect")
      selected = basic & %w[op_integer_inspect op_nil_inspect op_bool_inspect]
      assert_equal [expected], selected, receiver
      refute_includes basic, 'op_symbol_inspect', receiver
    end
  end

  def test_string_inspect_keeps_neither_scalar_entry
    selected = flags('"hello".inspect')
    assert_includes selected, 'op_string_inspect'
    refute_includes selected, 'op_symbol_inspect'
    refute_includes selected, 'op_integer_inspect'
    refute_includes selected, 'op_nil_inspect'
    refute_includes selected, 'op_bool_inspect'
  end

  def test_unknown_receiver_keeps_all_scalar_entries
    selected = flags('def inspect_value(value); value.inspect; end; inspect_value(1)')
    assert_includes selected, 'op_symbol_inspect'
    assert_includes selected, 'op_integer_inspect'
    assert_includes selected, 'op_nil_inspect'
    assert_includes selected, 'op_bool_inspect'
  end

  def test_collection_text_keeps_symbol_helper_not_scalar_entries
    %w[[1].inspect ({a:1}).inspect].each do |source|
      selected = flags(source)
      assert_includes selected, 'op_symbol_inspect', source
      refute_includes selected, 'op_integer_inspect', source
      refute_includes selected, 'op_nil_inspect', source
      refute_includes selected, 'op_bool_inspect', source
    end
  end
end
