require_relative '../lib/chiburu/rack_entry'
# frozen_string_literal: true
require_relative 'opcode_selection_test'

class StringSelectionTest < Minitest::Test
  RUNTIME = OpcodeSelectionTest::RUNTIME

  def flags(source)
    bytes, error, status = Open3.capture3(ENV.fetch('MRBC', 'mrbc'), '-o-', '-', stdin_data: source)
    raise error unless status.success?
    Chiburu::Features.new(bytes).configuration(RUNTIME)
  end

  def test_suffix_query_does_not_keep_unrelated_native_transforms
    selected = flags('"abc".end_with?("c")')
    assert_includes selected, 'chiburu_core_140'
    refute_includes selected, 'op_string_ext'
    refute_includes selected, 'op_enumerable'
    Chiburu::Features::STRING_NATIVE_GROUPS.each_key { |flag| refute_includes selected, flag }
  end

  def test_closed_string_dup_does_not_keep_generic_object_copy
    bytes, error, status = Open3.capture3(ENV.fetch('MRBC', 'mrbc'), '-o-', '-', stdin_data: '"abc".dup')
    raise error unless status.success?
    selected = Chiburu::Features.new(bytes, type_context: {closed_world: true}).configuration(RUNTIME)
    assert_includes selected, 'op_string_dup'
    refute_includes selected, 'op_basic_dup'
    assert_includes Chiburu::Features.new(bytes).configuration(RUNTIME), 'op_basic_dup'
    bytes, error, status = Open3.capture3(ENV.fetch('MRBC', 'mrbc'), '-o-', '-', stdin_data: 'value.dup')
    raise error unless status.success?
    assert_includes Chiburu::Features.new(bytes, type_context: {closed_world: true}).configuration(RUNTIME), 'op_basic_dup'
  end

  def test_explicit_transforms_keep_only_their_native_method
    cases = {
      'swapcase' => 'op_string_swapcase',
      'swapcase!' => 'op_string_swapcase_bang',
      'casecmp("a")' => 'op_string_casecmp',
      'count("a")' => 'op_string_count_pattern',
      'delete("a")' => 'op_string_delete',
      'delete!("a")' => 'op_string_delete_bang',
      'squeeze("a")' => 'op_string_squeeze',
      'squeeze!("a")' => 'op_string_squeeze_bang',
      'tr("a", "b")' => 'op_string_tr',
      'tr!("a", "b")' => 'op_string_tr_bang',
      'tr_s("a", "b")' => 'op_string_tr_s',
      'tr_s!("a", "b")' => 'op_string_tr_s_bang',
      'succ' => 'op_string_succ',
      'succ!' => 'op_string_succ_bang',
      'dump' => 'op_string_dump'
    }
    groups = Chiburu::Features::STRING_NATIVE_GROUPS.keys
    cases.each do |call, expected|
      selected = flags("s=\"abc\"; s.#{call}")
      assert_includes selected, expected, call
      (groups - [expected]).each { |flag| refute_includes selected, flag, call }
    end
  end

  def test_internal_string_bodies_keep_native_dependencies
    selected = flags('"09".upto("11") { |s| s }')
    %w[nextchar decimal succ to_i].each { |group| assert_includes selected, "op_string_#{group}" }
    assert_includes flags('"a".ljust(3)'), 'op_string_repeat'
    assert_includes flags('"a".hex'), 'op_string_to_i'
  end

  def test_dynamic_method_names_and_blocks_keep_all_groups
    ['String; "a".send(name)', 'String; "a".methods',
     'String; ["a"].map(&name)'].each do |source|
      selected = flags(source)
      Chiburu::Features::STRING_NATIVE_GROUPS.each_key { |flag| assert_includes selected, flag }
      Chiburu::Features::STRING_EXTRA_GROUPS.each_key { |flag| assert_includes selected, flag }
      refute_includes selected, 'op_string_more'
    end
  end

  def test_dynamic_symbol_creation_alone_does_not_keep_all_string_native_groups
    selected = flags('String; name.to_sym')
    assert_includes selected, 'op_intern'
    Chiburu::Features::STRING_NATIVE_GROUPS.each_key { |flag| refute_includes selected, flag }
  end

  def test_literal_lookup_is_owner_aware_and_definitions_do_not_cross_classes
    assert_includes flags('String; "a".send(:dump)'), 'op_string_dump'
    refute_includes flags('class KV; def delete; end; end'), 'op_string_delete'
  end

  def test_disabled_dispatch_families_do_not_keep_internal_roots
    selected = flags('String; Integer; Array; "a".end_with?("a")')
    Chiburu::CoreSelection::ROOT_FEATURES.each do |indices, feature|
      refute_includes selected, feature
      indices.each { |index| refute_includes selected, "chiburu_core_#{index}" }
    end
  end

  def test_explicit_conversion_and_format_restore_internal_roots
    assert_includes flags('Integer("42")'), 'chiburu_core_226'
    assert_includes flags('sprintf("%s", "a")'), 'chiburu_core_236'
    assert_includes flags('"%s" % "a"'), 'chiburu_core_237'
  end
  def test_hash_only_does_not_select_search_and_substitution
    selected = flags('"abc".hash')
    assert_includes selected, 'op_string_hash'
    Chiburu::Features::STRING_SCAN_NATIVE_FEATURES.each { |flag| refute_includes selected, flag }
    Chiburu::Features::STRING_CORE_GROUPS.each_key { |flag| refute_includes selected, flag }
  end

  def test_search_selects_index_only
    selected = flags('"abc".index("b")')
    assert_includes selected, 'op_string_scan_index'
    (Chiburu::Features::STRING_SCAN_NATIVE_FEATURES - ['op_string_scan_index']).each { |flag| refute_includes selected, flag }
    refute_includes selected, 'op_string_scan'
    Chiburu::Features::STRING_CORE_GROUPS.each_key { |flag| refute_includes selected, flag }
  end

  def test_rindex_is_independent
    selected = flags('"abc".rindex("b")')
    assert_includes selected, 'op_string_scan_rindex'
    refute_includes selected, 'op_string_scan_index'
  end

  def test_each_line_and_sub_use_core_roots_and_native_helpers
    line = flags('"a\nb".each_line { |x| x }')
    assert_includes line, 'chiburu_core_32'
    assert_includes line, 'op_string_scan_line'
    assert_includes line, 'op_string_scan_piece'
    refute_includes line, 'op_string_scan_find'

    sub = flags('"abc".sub("b", "x")')
    assert_includes sub, 'chiburu_core_33'
    %w[mode piece find expand width].each { |name| assert_includes sub, "op_string_scan_#{name}" }
  end

  def test_internal_hash_keys_use_hash_without_scan_in_template
    root = File.expand_path('..', __dir__)
    source = Chiburu::RackEntry.combine(File.read(File.join(root, 'runtime/rack.rb')), File.read(File.join(root, 'app/template.rb')))
    selected = flags(source)
    assert_includes selected, 'op_string_hash'
    Chiburu::Features::STRING_SCAN_NATIVE_FEATURES.each { |flag| refute_includes selected, flag }
  end

  def test_dynamic_names_keep_scan_and_hash
    selected = flags('String; s.send(name)')
    Chiburu::Features::STRING_SCAN_NATIVE_FEATURES.each { |flag| assert_includes selected, flag }
    assert_includes selected, 'op_string_hash'
    refute_includes selected, 'op_string_scan'
  end

  def test_string_extra_groups_are_selected_independently
    cases = {
      '"abc".end_with?("c")' => 'op_string_end_with',
      '"abc".dup' => 'op_string_dup',
      '"abc".bytes' => 'op_string_bytes',
      '"1.5".to_f' => 'op_string_parse',
      '"abc".upcase' => 'op_string_upcase',
      's = "abc"; s.clear' => 'op_string_clear'
    }
    groups = Chiburu::Features::STRING_EXTRA_GROUPS.keys
    cases.each do |source, expected|
      selected = flags(source)
      assert_includes selected, expected, source
      (groups - [expected]).each { |flag| refute_includes selected, flag, source }
      refute_includes selected, 'op_string_more', source
    end
  end

  def test_string_core_methods_are_selected_independently
    {
      '"abc".reverse' => 'op_string_reverse',
      's="abc"; s.reverse!' => 'op_string_reverse_bang',
      '"abc".chop' => 'op_string_chop',
      's="abc"; s.chomp!' => 'op_string_chomp_bang'
    }.each do |source, expected|
      selected = flags(source)
      assert_includes selected, expected, source
      (Chiburu::Features::STRING_CORE_GROUPS.keys - [expected]).each { |flag| refute_includes selected, flag, source }
      refute_includes selected, 'op_string_core', source
    end
  end

  def test_string_access_methods_are_selected_independently
    {
      's="abc"; s[0]="x"' => 'op_string_set',
      '"abc".byteslice(0,1)' => 'op_string_byteslice',
      's="abc"; s.freeze' => 'op_string_freeze',
      's="abc"; s.frozen?' => 'op_string_frozen',
      '"abc".inspect' => 'op_string_inspect'
    }.each do |source, expected|
      selected = flags(source)
      assert_includes selected, expected, source
      (Chiburu::Features::STRING_ACCESS_GROUPS.keys - [expected]).each { |flag| refute_includes selected, flag, source }
      refute_includes selected, 'op_string_access', source
    end
  end

  def test_focused_byteslice_uses_observed_argument_types
    bytes, error, status = Open3.capture3(ENV.fetch('MRBC', 'mrbc'), '-o-', '-', stdin_data: '"abc".byteslice(0, 1)')
    raise error unless status.success?
    selected = Chiburu::Features.new(bytes, type_context: {closed_world: true}).configuration(RUNTIME)
    assert_includes selected, 'op_string_byteslice'
    refute_includes selected, 'op_range'
    refute_includes selected, 'op_float'
  end

  def test_string_compare_is_selected_independently
    plain = flags('"a".reverse')
    Chiburu::Features::STRING_COMPARE_GROUPS.each_key { |flag| refute_includes plain, flag }
    eql = flags('"a".eql?("a")')
    assert_includes eql, 'op_string_eql'
    refute_includes eql, 'op_string_ne'
    ne = flags('"a" != "b"')
    assert_includes ne, 'op_string_ne'
    refute_includes ne, 'op_string_eql'
    assert_includes flags('1.eql?(1)'), 'op_string_eql'
    [plain,eql,ne].each { |selected| refute_includes selected, 'op_string_compare' }
  end

  def test_string_init_is_selected_independently
    plain = flags('"a".reverse')
    Chiburu::Features::STRING_INIT_GROUPS.each_key { |flag| refute_includes plain, flag }
    assert_includes plain, 'op_string_reverse'
    init = flags('"a".__send__(:initialize, "b")')
    assert_includes init, 'op_string_initialize'
    refute_includes init, 'op_string_initialize_copy'
    copy = flags('"a".__send__(:initialize_copy, "b")')
    assert_includes copy, 'op_string_initialize_copy'
    refute_includes copy, 'op_string_initialize'
    [plain,init,copy].each { |selected| refute_includes selected, 'op_string_init' }
  end

  def test_string_replace_is_selected_independently
    plain = flags('"a".reverse')
    refute_includes plain, 'op_string_replace'
    assert_includes plain, 'op_string_reverse'
    assert_includes flags('"a".replace("b")'), 'op_string_replace'
    assert_includes flags('"prefix".delete_prefix!("pre")'), 'op_string_replace'
  end

  def test_string_aliases_select_the_canonical_feature
    assert_includes flags('"a".next'), 'op_string_succ'
    assert_includes flags('"a".succ'), 'op_string_succ'
    assert_includes flags('s="a"; s.next!'), 'op_string_succ_bang'
    assert_includes flags('s="a"; s.succ!'), 'op_string_succ_bang'
    assert_includes flags('s="a"; s.concat("b")'), 'op_string_append'
    concat = flags('s="a"; s.concat("b")')
    refute_includes concat, 'op_enumerable'
    refute_includes concat, 'op_iteration'
    refute_includes concat, 'op_array'
    assert_includes flags('s="a"; s << "b"'), 'op_string_append'
    each_codepoint = flags('"ab".each_codepoint')
    assert_includes each_codepoint, 'chiburu_core_135'
    refute_includes each_codepoint, 'chiburu_core_136'
  end

  def test_string_scalar_native_methods_are_selected_independently
    cases = {
      '"abc".getbyte(0)' => 'op_string_getbyte',
      '"abc".ord' => 'op_string_ord',
      '" abc".lstrip' => 'op_string_lstrip',
      '"abc ".rstrip' => 'op_string_rstrip',
      '" abc ".strip' => 'op_string_strip'
    }
    groups = %w[op_string_getbyte op_string_ord op_string_lstrip op_string_rstrip op_string_strip]
    cases.each do |source, expected|
      selected = flags(source)
      assert_includes selected, expected, source
      (groups - [expected]).each { |flag| refute_includes selected, flag, source }
      refute_includes selected, 'op_string_read', source
      refute_includes selected, 'op_string_unicode', source
    end
    assert_includes flags('"abc".chomp'), 'op_string_chomp'
    refute_includes flags('"abc".chomp'), 'op_string_read'
  end

  def test_hash_store_internal_frozen_check_does_not_select_string_frozen
    selected = flags('h = {}; h["x"] = 1')
    assert_includes selected, 'op_hash_frozen'
    refute_includes selected, 'op_string_frozen'
  end

end
