# frozen_string_literal: true
require 'minitest/autorun'
require 'open3'
require_relative '../lib/chiburu/features'

class TimeSelectionTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)
  REQUIRED = Chiburu::Features::TIME_NATIVE_FEATURES
  OLD_BUNDLE = %w[
    op_float_class op_float_constants op_float_finite op_float_infinite op_float_nan op_float_text op_float_to_i op_integer_to_f op_float_to_f
    op_basic_dup op_basic_clone op_basic_to_i op_integer_abs op_float_abs op_basic_abs op_basic_empty op_array_empty op_string_empty op_hash_empty op_type_ancestors op_type_instance_of op_type_is_a op_reflect op_mixin
    op_string op_string_mut op_string_access op_string_index op_range op_message
    op_exception op_array op_splat_call
  ].freeze

  def flags(source)
    bytes, error, status = Open3.capture3(ENV.fetch('MRBC', 'mrbc'), '-o-', '-', stdin_data: source)
    raise error unless status.success?
    Chiburu::Features.new(bytes).configuration(File.join(ROOT, 'runtime'))
  end

  def test_time_constant_keeps_only_runtime_dependencies
    selected = flags('Time')
    REQUIRED.each { |flag| assert_includes selected, flag }
    OLD_BUNDLE.each { |flag| refute_includes selected, flag }
  end

  def test_float_constants_are_selected_only_when_used
    selected = flags('Time.at(Float::NAN)')
    assert_includes selected, 'op_float_constants'
  end

  def test_time_format_is_selected_only_when_used
    refute_includes flags('Time.now'), 'op_time_format'
    assert_includes flags(%q{Time.now.strftime('%Y')}), 'op_time_format'
  end
end
