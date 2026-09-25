# frozen_string_literal: true
require 'minitest/autorun'
require 'open3'
require_relative '../lib/chiburu/features'

class EncodingSelectionTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)
  SPLIT = Chiburu::Features::ENCODING_NATIVE_FEATURES

  def flags(source)
    bytes, error, status = Open3.capture3(ENV.fetch('MRBC', 'mrbc'), '-o-', '-', stdin_data: source)
    raise error unless status.success?
    Chiburu::Features.new(bytes).configuration(File.join(ROOT, 'runtime'))
  end

  def selected(source) = flags(source) & SPLIT

  def test_encoding_literal_is_independent
    assert_equal ['op_encoding_literal'], selected('__ENCODING__')
  end

  def test_encoding_class_is_independent
    assert_equal ['op_encoding_class'], selected('Encoding')
  end

  def test_string_encoding_keeps_only_query
    assert_equal ['op_encoding_query'], selected(%q{'a'.encoding})
  end

  def test_force_encoding_keeps_only_mutator
    assert_equal ['op_encoding_force'], selected(%q{'a'.force_encoding('BINARY')})
  end

  def test_valid_encoding_keeps_only_validator
    assert_equal ['op_encoding_valid'], selected(%q{'a'.valid_encoding?})
  end

  def test_old_encoding_api_is_not_emitted
    refute_includes flags(%q{'a'.encoding}), 'op_encoding'
  end
end
