# frozen_string_literal: true
require 'minitest/autorun'
require 'open3'
require_relative '../lib/chiburu/features'

class ModuleSelectionTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)
  SPLIT = Chiburu::Features::MODULE_NATIVE_FEATURES

  def flags(source)
    bytes, error, status = Open3.capture3(ENV.fetch('MRBC', 'mrbc'), '-o-', '-', stdin_data: source)
    raise error unless status.success?
    Chiburu::Features.new(bytes).configuration(File.join(ROOT, 'runtime'))
  end

  def selected(source) = flags(source) & SPLIT

  def test_include_is_individual
    all = flags('module M; end; class C; include M; end')
    assert_equal ['op_module_include'], all & Chiburu::Features::MODULE_MIXIN_ENTRY_FEATURES
    assert_includes all, 'chiburu_core_61'
  end

  def test_prepend_is_individual
    all = flags('module M; end; class C; prepend M; end')
    assert_equal ['op_module_prepend'], all & Chiburu::Features::MODULE_MIXIN_ENTRY_FEATURES
    assert_includes all, 'chiburu_core_62'
  end

  def test_include_query_is_individual
    chosen = selected('module M; end; class C; end; C.include?(M)')
    assert_equal ['op_module_include_query'], chosen
  end

  def test_array_include_query_does_not_select_module_query
    refute_includes selected('[1].include?(1)'), 'op_module_include_query'
  end

  def test_string_prepend_does_not_select_module_prepend
    refute_includes selected(%q{'b'.prepend('a')}), 'op_module_prepend'
  end

  def test_private_is_individual
    all = flags('class C; private; def x; 1; end; end')
    assert_equal ['op_method_private'], all & Chiburu::Features::METHOD_VISIBILITY_ENTRY_FEATURES
    assert_includes all, 'op_method_visibility_state'
  end

  def test_protected_is_individual
    all = flags('class C; protected; def x; 1; end; end')
    assert_equal ['op_method_protected'], all & Chiburu::Features::METHOD_VISIBILITY_ENTRY_FEATURES
  end

  def test_public_is_individual
    all = flags('class C; private; public; def x; 1; end; end')
    assert_equal ['op_method_private', 'op_method_public'], all & Chiburu::Features::METHOD_VISIBILITY_ENTRY_FEATURES
  end

  def test_module_function_is_individual
    all = flags('module M; def x; 1; end; module_function :x; end')
    assert_equal ['op_method_module_function'], all & Chiburu::Features::METHOD_VISIBILITY_ENTRY_FEATURES
  end

  def test_remove_method_is_individual
    all = flags('class C; def x; 1; end; remove_method :x; end')
    assert_equal ['op_method_remove'], all & Chiburu::Features::METHOD_REMOVAL_ENTRY_FEATURES
    assert_includes all, 'chiburu_core_245'
  end

  def test_undef_method_is_individual
    all = flags('class A; def x; 1; end; end; class C < A; undef_method :x; end')
    assert_equal ['op_method_undef'], all & Chiburu::Features::METHOD_REMOVAL_ENTRY_FEATURES
    assert_includes all, 'chiburu_core_247'
  end

  def test_direct_visibility_does_not_require_mixin_entries
    all = flags('class C; private; end')
    assert_empty all & Chiburu::Features::MODULE_MIXIN_ENTRY_FEATURES
    refute_includes all, 'op_method_visibility'
  end

  def test_constants_is_individual
    all = flags('module M; X = 1; end; M.constants(false)')
    assert_equal ['op_module_constants'], all & Chiburu::Features::MODULE_LIST_ENTRY_FEATURES
  end

  def test_included_modules_is_individual
    all = flags('module M; end; class C; include M; end; C.included_modules')
    assert_equal ['op_module_included_modules'], all & Chiburu::Features::MODULE_LIST_ENTRY_FEATURES
  end

  def test_old_module_lists_bundle_is_not_emitted
    refute_includes flags('module M; X = 1; end; M.constants'), 'op_module_lists'
  end

  def test_old_module_mixins_bundle_is_not_emitted
    refute_includes flags('module M; end; class C; include M; end'), 'op_module_mixins'
  end
end
