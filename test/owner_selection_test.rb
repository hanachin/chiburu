# frozen_string_literal: true
require 'minitest/autorun'
require 'open3'
require_relative '../lib/chiburu/features'

class OwnerSelectionTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)

  def flags(source)
    bytes, error, status = Open3.capture3(ENV.fetch('MRBC', 'mrbc'), '-o-', '-', stdin_data: source)
    raise error unless status.success?
    Chiburu::Features.new(bytes).configuration(File.join(ROOT, 'runtime'))
  end

  def core(source)
    flags(source).grep(/\Achiburu_core_/)
  end

  def test_delete_is_scoped_to_receiver_owner
    array = core('[1].delete(1)')
    assert_includes array, 'chiburu_core_30'
    refute_includes array, 'chiburu_core_37'

    hash = core('{a:1}.delete(:a)')
    assert_includes hash, 'chiburu_core_37'
    refute_includes hash, 'chiburu_core_30'

    string = core(%q{'abc'.delete('a')})
    refute_includes string, 'chiburu_core_30'
    refute_includes string, 'chiburu_core_37'
  end

  def test_operator_is_scoped_to_receiver_owner
    refute_includes core('1-2'), 'chiburu_core_78'
    assert_includes core('[1]-[2]'), 'chiburu_core_78'
  end

  def test_each_name_does_not_cross_to_range
    array = flags('[1].each{|x|x}')
    assert_includes array, 'chiburu_core_0'
    refute_includes array, 'chiburu_core_65'
    refute_includes array, 'op_enumerable'
    assert_includes core('(1..3).each{|x|x}'), 'chiburu_core_65'
  end

  def test_array_map_selects_iteration_body_without_enumerable_api
    array = flags('[1].map{|x|x}')
    assert_includes array, 'chiburu_core_2'
    refute_includes array, 'op_enumerable'
  end

  def test_enumerable_self_each_keeps_receiver_owner
    array = flags('[1,2].drop(1)')
    assert_includes array, 'chiburu_core_162'
    assert_includes array, 'chiburu_core_0'
    refute_includes array, 'chiburu_core_65'
    refute_includes array, 'op_range_each'

    range = flags('(1..3).drop(1)')
    assert_includes range, 'chiburu_core_162'
    assert_includes range, 'chiburu_core_65'
    assert_includes range, 'op_range_each'
  end

  def test_fixed_point_does_not_reseed_selected_core_without_owner
    selected = core('S=Struct.new(:x); [1,2].drop(1)')
    assert_includes selected, 'chiburu_core_162'
    assert_includes selected, 'chiburu_core_0'
    refute_includes selected, 'chiburu_core_238'
  end
end
