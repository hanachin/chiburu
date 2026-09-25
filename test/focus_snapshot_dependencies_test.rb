# frozen_string_literal: true
require 'minitest/autorun'
require_relative '../lib/chiburu/focus/snapshot_dependencies'

class FocusSnapshotDependenciesTest < Minitest::Test
  def method_state(irep: 1, hash: 10, owner: 1, attr_ivar: 0, origin_hash: hash, origin_owner: owner)
    [
      [1, 0, 0, 0], [1, 0, 1, hash], [1, 0, 2, irep], [1, 0, 3, owner],
      [1, 0, 4, attr_ivar], [1, 0, 5, origin_hash], [1, 0, 6, origin_owner]
    ]
  end

  def test_plain_methods_do_not_force_attr_or_alias_snapshot_support
    roots = FocusSnapshot.dependencies(method_state)
    refute_includes roots, 'op_attr'
    refute_includes roots, 'op_alias'
    assert_includes roots, 'op_sclass'
  end

  def test_missing_optional_method_fields_do_not_force_attr_or_alias_support
    state = method_state.map { |row| row[2] >= 4 ? nil : row }.compact
    roots = FocusSnapshot.dependencies(state)
    refute_includes roots, 'op_attr'
    refute_includes roots, 'op_alias'
  end

  def test_captured_attr_method_keeps_attr_support
    roots = FocusSnapshot.dependencies(method_state(irep: 254, attr_ivar: 123))
    assert_includes roots, 'op_attr'
  end

  def test_captured_alias_keeps_alias_support
    roots = FocusSnapshot.dependencies(method_state(origin_hash: 11))
    assert_includes roots, 'op_alias'
  end
  def test_u16_attr_sentinel_selects_attr_dependency
    roots = FocusSnapshot.dependencies(method_state(irep: 65_534, attr_ivar: 123), irep_id_width: 16)
    assert_includes roots, 'op_attr'
    refute_includes FocusSnapshot.dependencies(method_state(irep: 254, attr_ivar: 123), irep_id_width: 16), 'op_attr'
  end

  def test_captured_array_keeps_storage_and_symbol_callbacks
    state = [[10, 0, 0, 0], [10, 0, 1, 1], [10, 0, 2, 1], [11, 0, 0, (123 + 1) * 8 + 6]]
    roots = FocusSnapshot.dependencies(state)
    assert_includes roots, 'op_array'
    assert_includes roots, 'chiburu_core_43'
  end

  def test_captured_hash_and_handler_closure_keep_runtime_support
    closure = (1 << (56 + 3)) | (3 << 3) | 3
    roots = FocusSnapshot.dependencies([[14, 0, 0, 0], [15, 0, 0, closure]])
    assert_includes roots, 'op_hash'
    assert_includes roots, 'op_closure'
    assert_includes roots, 'op_block_make'
  end

end
