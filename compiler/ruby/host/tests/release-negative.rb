require 'minitest/autorun'
require_relative '../lowering'
require_relative '../release'
class WITReleaseNegativeTest < Minitest::Test
  R=ChiburuWIT::Release
  IR=ChiburuWIT::IR
  def assembly(argument,entry:'raw')
    field=ChiburuWIT::WireIR.function(entry,[],[],[],[ChiburuWIT::WireIR.call('vm_exec',ChiburuWIT::WireIR.c(argument))])
    target=ChiburuWIT::WireIR.function('vm_exec',[['id','i32']],[],[],[])
    IR::Assembly.new([field,target])
  end
  def test_reentry_operand_change_is_detected_even_when_call_counts_match
    reader=R.allocate;reader.instance_variable_set(:@raw_entry,'raw')
    before=reader.entry_operands(assembly(1))
    after=reader.entry_operands(assembly(2))
    assert_equal before.values.sum,after.values.sum
    refute_equal before,after
    refute after.all?{|key,count|count<=before.fetch(key,0)}
  end
  def test_rename_of_private_entry_does_not_change_operand_provenance
    reader=R.allocate;reader.instance_variable_set(:@raw_entry,'raw')
    assert_equal reader.entry_operands(assembly(1)),reader.entry_operands(assembly(1,entry:'wit_raw_app'))
  end
  def test_serialized_or_fake_generator_cannot_issue_proof
    assert_raises(ChiburuPrototype::NativeRuntimeEdgeAudit::AuditRejected){R.new(Object.new)}
  end
  def test_raw_entry_rename_requires_identical_typed_body
    reader=R.allocate
    assert_equal reader.raw_entry_key(assembly(1),'raw'),reader.raw_entry_key(assembly(1,entry:'wit_raw_app'),'wit_raw_app')
    refute_equal reader.raw_entry_key(assembly(1),'raw'),reader.raw_entry_key(assembly(2,entry:'wit_raw_app'),'wit_raw_app')
  end
  def test_diagnostic_nominal_type_copy_preserves_partition_and_rejects_unknown_objects
    reader=R.allocate
    type=ChiburuPrototype::InstanceType.nominal('Array',[ChiburuPrototype::InstanceType.nominal('String')])
    source={'retained_ireps'=>[1,2], 'candidate_removed_ireps'=>[3], 'diagnostic'=>{'type'=>type,'seconds'=>1.25}}
    copy=reader.freeze_report(source)
    assert_equal source['retained_ireps'],copy['retained_ireps']
    assert_equal source['candidate_removed_ireps'],copy['candidate_removed_ireps']
    assert_equal type.to_h,copy.dig('diagnostic','type')
    assert copy.frozen?
    assert_equal 1.25,copy.dig('diagnostic','seconds')
    assert_raises(R::Rejected){reader.freeze_report(Float::NAN)}
    assert_raises(R::Rejected){reader.freeze_report(Float::INFINITY)}
    assert_raises(R::Rejected){reader.freeze_report({'unknown'=>Object.new})}
  end
  def test_unreviewed_emitter_method_is_rejected
    reader=R.allocate
    mod=ChiburuWIT::Builtins
    begin
      mod.module_eval { def foreign_method; end }
      assert_raises(R::Rejected){reader.implementation_binding}
    ensure
      mod.send(:remove_method,:foreign_method)
    end
  end
end
