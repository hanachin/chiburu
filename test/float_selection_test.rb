# frozen_string_literal: true
require 'minitest/autorun'
require 'open3'
require_relative '../lib/chiburu/features'

class FloatSelectionTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)
  SPLIT = Chiburu::Features::FLOAT_NATIVE_FEATURES

  def flags(source)
    bytes, error, status = Open3.capture3(ENV.fetch('MRBC', 'mrbc'), '-o-', '-', stdin_data: source)
    raise error unless status.success?
    Chiburu::Features.new(bytes).configuration(File.join(ROOT, 'runtime'))
  end

  def selected(source) = flags(source) & SPLIT

  def test_predicates_are_selected_independently
    cases = {
      'def f(x); x.finite?; end; f(1.0)' => 'op_float_finite',
      'def f(x); x.infinite?; end; f(1.0)' => 'op_float_infinite',
      'def f(x); x.nan?; end; f(0.0)' => 'op_float_nan'
    }
    cases.each do |source, expected|
      assert_equal [expected], selected(source), source
      refute_includes flags(source), 'op_float_predicates', source
    end
  end

  def test_float_constant_keeps_only_class_group
    assert_equal ['op_float_class'], selected('Float')
  end

  def test_float_value_constants_keep_class_and_constants
    assert_equal %w[op_float_class op_float_constants], selected('Float::INFINITY').sort
  end

  def test_old_float_api_is_not_emitted
    refute_includes flags('def f(x); x.nan?; end; f(0.0)'), 'op_float_api'
  end
end
