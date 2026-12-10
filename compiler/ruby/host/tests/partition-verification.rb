require 'minitest/autorun'
require_relative '../lowering'
require_relative '../release'
class WITPartitionVerificationTest < Minitest::Test
  IR=ChiburuWIT::IR
  def field(id)
    ChiburuWIT::WireIR.function(id,[],[],[],[])
  end
  def setup
    dispatch=IR::DirectDispatch.new(ids:[0,1],aliases:{},table:false,message_address:0,exception_class:1)
    @source=IR::Assembly.new([field('string_copy'),field('vm_exception_new'),field('vm_aot_0'),field('vm_aot_1'),
      IR::AssemblyField.new(:global,IR::Global.new(id:'heap',type: :i32,mutable:true,value:128)),
      IR::AssemblyField.new(:dispatch,dispatch,id:'vm_exec_object_body')])
    @partition=IR::AssemblyBodyPartition.apply(@source,all_ids:[0,1],keep_ids:[1])
    @release=ChiburuWIT::Release.allocate
    @release.instance_variable_set(:@partition,@partition)
  end
  def test_exact_selected_ir_is_accepted
    @release.validate_partition_output!(@partition.assembly)
    assert true
  end
  def test_heap_change_is_rejected
    fields=@partition.assembly.fields.map{|f|f.definition.id=='heap' ? IR::AssemblyField.new(:global,IR::Global.new(id:'heap',type: :i32,mutable:true,value:136)) : f}
    assert_raises(ChiburuWIT::Release::Rejected){@release.validate_partition_output!(IR::Assembly.new(fields))}
  end
  def test_retained_body_replacement_is_rejected
    fields=@partition.assembly.fields.map{|f|f.definition.id=='vm_aot_1' ? field('vm_aot_1') : f}
    assert_raises(ChiburuWIT::Release::Rejected){@release.validate_partition_output!(IR::Assembly.new(fields))}
  end
  def test_added_body_is_rejected
    assert_raises(ChiburuWIT::Release::Rejected){@release.validate_partition_output!(IR::Assembly.new(@partition.assembly.fields+[field('vm_aot_0')]))}
  end
end
