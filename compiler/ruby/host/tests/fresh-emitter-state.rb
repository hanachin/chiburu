require 'minitest/autorun'
require_relative '../fresh_emitter_state'
class WITFreshEmitterStateTest < Minitest::Test
  State=Struct.new(:left,:right)
  Witness=ChiburuWIT::FreshEmitterState
  def test_equal_fresh_state_is_accepted_without_restoring_serialized_state
    a=State.new(['a'],[1]);b=State.new(['a'],[1])
    receipt=Witness.new(a).verify!(b)
    assert receipt['applied']
    assert_equal false,receipt['state_restored_from_serialization']
  end
  def test_changed_data_and_foreign_class_are_rejected
    witness=Witness.new(State.new(['a'],[1]))
    assert_raises(Witness::Rejected){witness.verify!(State.new(['b'],[1]))}
    assert_raises(Witness::Rejected){witness.verify!({'left'=>['a'],'right'=>[1]})}
  end
  def test_reference_sharing_is_part_of_state
    shared=['a'];a=State.new(shared,shared);b=State.new(['a'],['a'])
    assert_equal a,b
    assert_raises(Witness::Rejected){Witness.new(a).verify!(b)}
  end
  def test_frozen_flags_are_checked_in_addition_to_marshal_bytes
    a=State.new(['a'],[1]);b=State.new(['a'].freeze,[1])
    assert_equal Marshal.dump(a),Marshal.dump(b)
    assert_raises(Witness::Rejected){Witness.new(a).verify!(b)}
  end
  def test_cycles_preserve_aliases
    a=State.new([],nil);a.right=a
    b=State.new([],nil);b.right=b
    assert Witness.new(a).verify!(b)['applied']
  end
end
