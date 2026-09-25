# frozen_string_literal: true
require 'minitest/autorun'
require 'open3'
require_relative '../lib/chiburu/features'

class RangeSelectionTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)
  SPLIT = Chiburu::Features::RANGE_NATIVE_FEATURES

  def flags(source, range_ext: true)
    bytes, error, status = Open3.capture3(ENV.fetch('MRBC', 'mrbc'), '-o-', '-', stdin_data: source)
    raise error unless status.success?
    Chiburu::Features.new(bytes, range_ext: range_ext).configuration(File.join(ROOT, 'runtime'))
  end

  def selected(source, range_ext: true) = flags(source, range_ext: range_ext) & SPLIT

  def test_literal_keeps_only_requested_base_entry
    result = flags('r=1..3; r.begin')
    assert_equal ['op_range_begin'], result & SPLIT
    refute_includes result, 'op_range_ext'
    refute result.any? { |flag| flag.match?(/\Achiburu_core_27[0-8]\z/) }
  end

  def test_base_entries_are_independent
    {
      '(1..3).begin' => 'op_range_begin',
      '(1..3).end' => 'op_range_end',
      '(1...3).exclude_end?' => 'op_range_exclude_end',
      '(1..3).include?(2)' => 'op_range_include',
      '(1..3).member?(2)' => 'op_range_member',
      '(1..3) === 2' => 'op_range_case_equal'
    }.each do |source, expected|
      assert_equal [expected], selected(source), source
    end
  end

  def test_native_methods_are_independent
    {
      '(1..3)==(1..3)' => 'op_range_eq',
      '(1..3).eql?(1..3)' => 'op_range_eql',
      '(1..3).hash' => 'op_range_hash',
      '(1..3).dup' => 'op_range_dup',
      '(1..3).clone' => 'op_range_clone',
      '(1..3).to_s' => 'op_range_to_s',
      '(1..3).inspect' => 'op_range_inspect',
      '(1..3).to_a' => 'op_range_to_a',
      'Range.new(1,3)' => 'op_range_new'
    }.each do |source, expected|
      assert_equal [expected], selected(source), source
    end
  end

  def test_interpolation_selects_only_range_to_s
    assert_equal ['op_range_to_s'], selected('"#{1..3}"')
  end

  def test_range_to_s_reuses_text_helpers_without_old_bundle
    result = flags('(1..3).to_s')
    assert_includes result, 'op_range_to_s'
    refute_includes result, 'op_range_text'
    refute_includes result, 'op_string_access'
  end

  def test_range_extension_ireps_are_selected_per_method
    cases = {
      '(1..3).first' => %w[chiburu_core_268 chiburu_core_269],
      '(1..3).last' => %w[chiburu_core_270],
      '(1..3).min' => %w[chiburu_core_159 chiburu_core_271 chiburu_core_272],
      '(1..3).max' => %w[chiburu_core_160 chiburu_core_273 chiburu_core_274],
      '(1..3).cover?(2)' => %w[chiburu_core_275],
      '(1..3).overlap?(2..4)' => %w[chiburu_core_276 chiburu_core_277],
      '(1..3).size' => %w[chiburu_core_278]
    }
    range_cores = /\Achiburu_core_(?:159|160|26[8-9]|27[0-8])\z/
    cases.each do |source, expected|
      actual = flags(source).grep(range_cores)
      assert_equal expected, actual, source
      refute_includes flags(source), 'op_range_ext', source
    end
  end

  def test_include_is_base_range_not_extension_irep
    result = flags('(1..3).include?(2)')
    assert_includes result, 'op_range'
    assert_includes result, 'op_range_include'
    refute result.any? { |flag| flag.match?(/\Achiburu_core_27[0-8]\z/) }
  end

  def test_range_extension_selects_only_base_entries_it_uses
    result = flags('(1..3).cover?(2)')
    assert_includes result, 'op_range_begin'
    assert_includes result, 'op_range_end'
    assert_includes result, 'op_range_exclude_end'
    assert_includes result, 'op_range_case_equal'
    refute_includes result, 'op_range_include'
    refute_includes result, 'op_range_member'
  end

  def test_range_each_retains_its_body
    result = flags('(1..3).each { |x| x }')
    assert_includes result, 'op_range_each'
    assert_includes result, 'chiburu_core_65'
  end

  def test_range_extension_disabled_uses_native_first_last_independently
    first = flags('(1..3).first', range_ext: false)
    assert_includes first, 'op_range_first'
    refute_includes first, 'op_range_last'
    refute_includes first, 'chiburu_core_268'

    last = flags('(1..3).last', range_ext: false)
    assert_includes last, 'op_range_last'
    refute_includes last, 'op_range_first'
    refute_includes last, 'chiburu_core_270'
  end
end
