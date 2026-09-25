# frozen_string_literal: true
require 'minitest/autorun'
require 'open3'
require_relative '../lib/chiburu/features'

class ClassVariableSelectionTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)
  SPLIT = Chiburu::Features::CV_NATIVE_FEATURES

  def flags(source)
    bytes, error, status = Open3.capture3(ENV.fetch('MRBC', 'mrbc'), '-o-', '-', stdin_data: source)
    raise error unless status.success?
    Chiburu::Features.new(bytes).configuration(File.join(ROOT, 'runtime'))
  end

  def selected(source) = flags(source) & SPLIT

  def test_defined_is_independent
    assert_equal ['op_cv_defined'], selected('class C; end; C.class_variable_defined?(:@@x)')
  end

  def test_get_is_independent
    assert_equal ['op_cv_get'], selected('class C; end; C.class_variable_get(:@@x)')
  end

  def test_set_is_independent
    assert_equal ['op_cv_set'], selected('class C; end; C.class_variable_set(:@@x, 1)')
  end

  def test_list_is_independent
    assert_equal ['op_cv_list'], selected('class C; end; C.class_variables')
  end

  def test_remove_is_independent
    assert_equal ['op_cv_remove'], selected('class C; @@x = 1; end; C.remove_class_variable(:@@x)')
  end

  def test_old_bundle_is_not_emitted
    refute_includes flags('class C; end; C.class_variable_get(:@@x)'), 'op_cv_reflect'
  end
end
