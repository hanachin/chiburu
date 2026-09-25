# frozen_string_literal: true
require 'minitest/autorun'
require 'open3'
require_relative '../lib/chiburu/features'

class LexicalReflectionSelectionTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)
  SPLIT = Chiburu::Features::LEXICAL_REFLECTION_ENTRY_FEATURES

  def flags(source)
    bytes, error, status = Open3.capture3(ENV.fetch('MRBC', 'mrbc'), '-o-', '-', stdin_data: source)
    raise error unless status.success?
    Chiburu::Features.new(bytes).configuration(File.join(ROOT, 'runtime'))
  end

  def test_local_variables_is_individual
    all = flags('x = 1; local_variables')
    assert_equal ['op_local_variables'], all & SPLIT
    assert_includes all, 'op_lexical_reflect_state'
  end

  def test_module_nesting_is_individual
    all = flags('module M; Module.nesting; end')
    assert_equal ['op_module_nesting'], all & SPLIT
    assert_includes all, 'op_lexical_reflect_state'
  end

  def test_old_bundle_is_not_emitted
    refute_includes flags('local_variables'), 'op_lexical_reflect'
  end
end
