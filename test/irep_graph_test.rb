# frozen_string_literal: true
require 'minitest/autorun'
require_relative '../lib/chiburu/irep_graph'

class IrepGraphTest < Minitest::Test
  def record(children: 0, regs: 1, code: ''.b)
    [20 + code.bytesize, 1, regs, children, 0, code.bytesize].pack('NnnnnN') + code + [0, 0].pack('nn')
  end

  def graph(*records)
    body = 'IREP' + [12 + records.join.bytesize].pack('N') + '0400' + records.join
    header = 'RITE0400' + [20 + body.bytesize + 8].pack('N') + "\0" * 8
    Chiburu::IrepGraph.new(Chiburu::Rite.new(header + body + "END\0" + [8].pack('N')))
  end

  def test_identity_is_independent_of_record_position
    a = graph(record, record(regs: 2))
    b = graph(record(regs: 2), record)
    assert_equal a.occurrences, b.occurrences.reverse
  end

  def test_children_are_ordered_and_change_parent_identity
    a = graph(record(children: 2), record, record(regs: 2))
    b = graph(record(children: 2), record(regs: 2), record)
    refute_equal a.roots, b.roots
    assert_equal 3, a.closure(a.roots).size
  end

  def test_duplicate_bodies_keep_distinct_occurrences
    g = graph(record(children: 2), record, record)
    assert_equal 3, g.occurrences.size
    assert_equal 2, g.nodes.size
    assert_equal 20, g.report([1, 2])[:duplicate_record_bytes_upper_bound]
    assert_raises(FrozenError) { g.nodes.clear }
    assert_raises(FrozenError) { g.nodes.values.first.body << 'x' }
    assert_raises(FrozenError) { g.nodes.values.first.children << 'x' }
  end

  def test_missing_child_and_unknown_closure_root_are_rejected
    assert_raises(ArgumentError) { graph(record(children: 1)) }
    assert_raises(KeyError) { graph(record).closure(['missing']) }
  end
end
