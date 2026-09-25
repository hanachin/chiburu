# frozen_string_literal: true
require 'minitest/autorun'
require 'open3'
require_relative '../lib/chiburu/features'

class ArraySelectionTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)
  SPLIT = Chiburu::Features::ARRAY_NATIVE_FEATURES + Chiburu::Features::ARRAY_EXTRA_FEATURES

  def flags(source)
    bytes, error, status = Open3.capture3(ENV.fetch('MRBC', 'mrbc'), '-o-', '-', stdin_data: source)
    raise error unless status.success?
    Chiburu::Features.new(bytes).configuration(File.join(ROOT, 'runtime'))
  end

  def selected(source) = flags(source) & SPLIT

  def focused_flags(source, hash_heap_empty: true)
    bytes, error, status = Open3.capture3(ENV.fetch('MRBC', 'mrbc'), '-o-', '-', stdin_data: source)
    raise error unless status.success?
    Chiburu::Features.new(bytes, type_context: {closed_world: true, hash_heap_empty: hash_heap_empty}).configuration(File.join(ROOT, 'runtime'))
  end

  def test_literal_does_not_keep_native_method_groups
    assert_empty selected('a=[1,2]; a.length')
  end

  def test_local_or_string_named_first_does_not_select_array_edge
    assert_empty selected('def f(first=nil); first; end') & ['op_array_first']
    assert_empty selected('x = "first"; x') & ['op_array_first']
  end

  def test_actual_first_symbol_or_call_still_selects_array_edge
    assert_includes selected(':first'), 'op_array_first'
    assert_includes selected('[1].first'), 'op_array_first'
    assert_includes selected('[1].public_send("first")'), 'op_array_first'
  end

  def test_independent_array_native_groups
    {
      '[1].freeze' => 'op_array_freeze',
      '[1].frozen?' => 'op_array_frozen',
      'Array.new(2)' => 'op_array_initialize',
      '[1].eql?([1])' => 'op_array_eql',
      '[1].hash' => 'op_array_hash',
      'a=[]; a.push(1,2)' => 'op_array_push'
    }.each do |source, expected|
      assert_equal [expected], selected(source), source
    end
  end

  def test_focused_string_copy_does_not_keep_collection_copy_or_generic_freeze
    selected=focused_flags('s="a"; s.dup.freeze')
    assert_includes selected, 'op_string_dup'
    assert_includes selected, 'op_string_freeze'
    %w[op_array_copy op_hash_copy op_array_freeze op_hash_freeze op_class_vars].each do |flag|
      refute_includes selected, flag
    end
  end

  def test_independent_array_extra_groups
    {
      '[1].at(0)' => 'op_array_at',
      'a=[]; a.clear' => 'op_array_clear',
      'a=[1]; a.delete_at(0)' => 'op_array_delete_at',
      '[1].last(1)' => 'op_array_last',
      'a=[1]; a.pop' => 'op_array_pop',
      'a=[1]; a.shift' => 'op_array_shift',
      'a=[1]; a.unshift(0)' => 'op_array_unshift',
      '[1].dup' => 'op_array_copy',
      'a=[[1]]; a.flatten!' => 'op_array_flatten_bang',
      '[1].public_send(:==,[1])' => 'op_array_equal',
      '[1].public_send(:+,[2])' => 'op_array_concat'
    }.each do |source, expected|
      assert_equal [expected], selected(source), source
    end
    assert_equal ['op_array_query'], selected('[1].include?(1)') & Chiburu::Features::ARRAY_EXTRA_FEATURES
  end

  def test_string_clear_does_not_keep_array_clear
    refute_includes flags('s = "x"; s.clear'), 'op_array_clear'
  end

  def test_array_set_operation_entrypoints_are_independent
    group = ['op_array_set', *Chiburu::Features::ARRAY_SET_OPERATION_FEATURES]
    {
      'def f(i); a=[1]; a[i]=2; end' => 'op_array_set',
      '[1,2] & [2]' => 'op_array_and',
      '[1,2] | [2,3]' => 'op_array_or',
      'a=[1,1]; a.uniq!' => 'op_array_uniq_bang'
    }.each do |source, expected|
      assert_equal [expected], selected(source) & group, source
    end
  end

  def test_array_extrema_are_independent
    assert_equal ['op_array_min'], selected('[1].min')
    assert_equal ['op_array_max'], selected('[1].max')
    assert_includes selected('[1].minmax'), 'op_array_minmax'
    refute_includes selected('[1].min'), 'op_array_max'
    refute_includes selected('[1].max'), 'op_array_min'
  end

  def test_generic_and_existing_core_paths_replace_old_array_tools
    assert_empty selected('[1][0]')
    assert_empty selected('[1].object_id')
    flags = self.flags('[[1]].flatten')
    assert_includes flags, 'chiburu_core_85'
    refute_includes flags, 'op_array_ext'
    refute_includes flags, 'op_array_flatten_bang'
  end

  def test_array_class_literal_has_its_own_entrypoint
    assert_includes selected('Array[1,2]'), 'op_array_class_index'
  end

  def test_array_aliases_select_the_canonical_feature
    assert_includes selected('[1].slice(0)'), 'op_array_get'
    assert_equal ['op_array_push'], selected('a=[]; a.append(1)')
    assert_includes selected('a=[1]; a.prepend(0)'), 'op_array_unshift'
  end

  def test_hash_and_extension_closures_do_not_keep_unrelated_array_groups
    {
      'h={}; h[:a]=1' => %w[op_array_freeze op_array_frozen op_array_class_index op_array_class_include],
      '[1,1].uniq' => %w[op_array_freeze op_array_frozen op_array_class_index op_array_class_include op_array_initialize],
      '->(x){x} << ->(x){x}' => SPLIT
    }.each do |source, unwanted|
      assert_empty selected(source) & unwanted, source
    end
  end

  def test_focused_hash_key_types_control_array_key_dependencies
    string_keys = focused_flags('h={"a"=>1}; h["a"]')
    assert_empty string_keys & %w[op_array_eql op_array_hash op_float chiburu_core_54 chiburu_core_58]

    array_keys = focused_flags('h={[1]=>1}; h[[1]]')
    %w[op_array_eql op_array_hash op_float chiburu_core_54 chiburu_core_58].each do |feature|
      assert_includes array_keys, feature
    end

    unknown_keys = focused_flags('h={}; h[Object.new.unknown]=1')
    %w[op_array_eql op_array_hash op_float].each { |feature| assert_includes unknown_keys, feature }
  end

  def test_focused_hash_key_specialization_requires_empty_snapshot_hash_heap
    flags = focused_flags('h={"a"=>1}; h["a"]', hash_heap_empty: false)
    %w[op_array_eql op_array_hash op_float].each { |feature| assert_includes flags, feature }
  end

  def test_internal_hash_key_producers_restore_conservative_dependencies
    flags = focused_flags('pairs=[[:a,1]]; h=pairs.to_h; h[:a]')
    assert_includes flags, 'chiburu_core_99'
    %w[op_array_eql op_array_hash op_float].each { |feature| assert_includes flags, feature }
  end

  def test_typed_index_features_separate_integer_range_and_float_paths
    integer = flags('a=[1,2]; a[0]')
    refute_includes integer, 'op_array_get'
    refute_includes integer, 'op_array_index_range'
    refute_includes integer, 'op_array_index_float'

    span = flags('a=[1,2]; a.[](0, 1)')
    assert_includes span, 'op_array_get'
    refute_includes span, 'op_array_index_range'
    refute_includes span, 'op_array_index_float'

    range = flags('a=[1,2]; a[0..1]')
    assert_includes range, 'op_array_get'
    assert_includes range, 'op_array_index_range'
    assert_includes range, 'op_array_index_float'

    float = flags('a=[1,2]; a[0.0]')
    assert_includes float, 'op_array_get'
    refute_includes float, 'op_array_index_range'
    assert_includes float, 'op_array_index_float'
  end
end
