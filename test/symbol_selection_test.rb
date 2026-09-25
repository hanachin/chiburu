# frozen_string_literal: true
require 'minitest/autorun'
require 'open3'
require_relative '../lib/chiburu/features'

class SymbolSelectionTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)
  SPLIT = Chiburu::Features::SYMBOL_NATIVE_FEATURES
  CASE_FEATURES = (279..283).map { |index| "chiburu_core_#{index}" }.freeze

  def flags(source)
    bytes, error, status = Open3.capture3(ENV.fetch('MRBC', 'mrbc'), '-o-', '-', stdin_data: source)
    raise error unless status.success?
    Chiburu::Features.new(bytes).configuration(File.join(ROOT, 'runtime'))
  end

  def selected(source) = flags(source) & SPLIT

  def test_symbol_class_reference_keeps_only_class_group
    assert_equal ['op_symbol_class'], selected('Symbol')
    refute_includes flags('Symbol'), 'op_enumerable'
    refute_includes flags('Symbol'), 'op_string_ext'
  end

  def test_all_symbols_is_independent_from_case_methods
    assert_equal %w[op_symbol_all_symbols op_symbol_class], selected('Symbol.all_symbols').sort
    all = flags('Symbol.all_symbols')
    assert_includes all, 'op_intern'
    CASE_FEATURES.each { |flag| refute_includes all, flag }
    refute_includes all, 'op_symbol_case'
    refute_includes all, 'op_string_ext'
  end

  def test_case_methods_select_individual_core_roots
    {
      'capitalize' => ['chiburu_core_279'],
      'downcase' => ['chiburu_core_280'],
      'upcase' => ['chiburu_core_281'],
      'casecmp' => ['chiburu_core_282'],
      'casecmp?' => ['chiburu_core_282', 'chiburu_core_283']
    }.each do |name, expected|
      source = name.start_with?('casecmp') ? ":hello.#{name}(:HELLO)" : ":hello.#{name}"
      all = flags(source)
      assert_includes all, 'op_symbol_class', name
      expected.each { |flag| assert_includes all, flag, name }
      (CASE_FEATURES - expected).each { |flag| refute_includes all, flag, name }
      refute_includes all, 'op_symbol_case', name
    end
  end

  def test_length_empty_and_intern_stay_in_independent_features
    assert_empty selected(':hello.size')
    size = flags(':hello.size')
    assert_includes size, 'op_symbol_length'
    refute_includes size, 'op_symbol_empty'
    empty = flags(':"".empty?')
    assert_includes empty, 'op_symbol_empty'
    refute_includes empty, 'op_symbol_length'
    assert_empty selected(':hello.to_sym')
    intern = flags(':hello.to_sym')
    assert_includes intern, 'op_intern'
    refute_includes intern, 'op_string_ext'
  end

  def test_legacy_symbol_ext_is_not_emitted
    %w[Symbol Symbol.all_symbols :hello.capitalize :hello.size :hello.to_sym].each do |source|
      refute_includes flags(source), 'op_symbol_ext', source
      refute_includes flags(source), 'op_symbol_size', source
    end
  end
end
