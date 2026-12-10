require 'minitest/autorun'
require_relative '../lowering'
class NativeClosureTest < Minitest::Test
  def function(name,calls=[],exports=[])
    ChiburuWIT::WireIR.function(name,[],[],[],calls.map{|target|ChiburuWIT::WireIR.call(target)},exports)
  end
  def test_export_closure_retains_called_helpers
    ir=ChiburuWIT::IR
    a=ir::Assembly.new([function('entry',['live'],['wit_call']),function('live'),function('dead')])
    result,report=ChiburuWIT::NativeClosure.apply(a)
    assert_equal ['$dead'],report['removed_functions']
    assert_equal %w[entry live],result.definitions.grep(ir::Function).map(&:id)
  end
  def test_unreachable_irep_is_not_silently_removed
    a=ChiburuWIT::IR::Assembly.new([function('entry',[],['wit_call']),function('vm_aot_123')])
    assert_raises(RuntimeError){ChiburuWIT::NativeClosure.apply(a)}
  end
  def test_unexported_recursive_cycle_is_removed
    a=ChiburuWIT::IR::Assembly.new([function('entry',[],['wit_call']),function('a',['b']),function('b',['a'])])
    _,report=ChiburuWIT::NativeClosure.apply(a)
    assert_equal ['$a','$b'],report['removed_functions']
  end
  def test_only_unreferenced_imports_are_removed
    ir=ChiburuWIT::IR
    imports=%w[live dead].map{|name|ir::AssemblyField.new(:import,ir::Function.new(id:name,params:[],results:[],import:['test',name]))}
    a=ir::Assembly.new(imports+[function('entry',['live'],['wit_call'])])
    result,report=ChiburuWIT::NativeClosure.apply(a)
    assert_equal ['dead'],report['removed_unused_imports']
    assert_equal ['live'],result.definitions.grep(ir::Function).select(&:import).map(&:id)
  end
end
