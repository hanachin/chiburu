require 'minitest/autorun'
require_relative '../lowering'
class PackGuardTest < Minitest::Test
  def producer(candidate)
    Class.new do
      define_method(:initialize){|value|@value=value}
      define_method(:apply){|snapshot|@value || snapshot}
      prepend ChiburuWIT::PackGuard
    end.new(candidate)
  end
  def test_original_is_preserved
    original={'ireps'=>[{'children'=>[1]},{'children'=>[]}]}
    assert_same original,producer(nil).apply(original)
  end
  def test_childless_replacement_is_declined
    original={'ireps'=>[{'children'=>[1]},{'children'=>[]}]}
    invalid={'ireps'=>[{'children'=>[]},{'children'=>[]}]}
    assert_same original,producer(invalid).apply(original)
  end
  def test_valid_specialization_is_retained
    original={'ireps'=>[{'children'=>[1]},{'children'=>[]}]}
    valid={'ireps'=>[{'children'=>[1]},{'children'=>[],'optimized'=>true}]}
    assert_same valid,producer(valid).apply(original)
  end
  def test_foreign_backref_producer_is_rejected
    assert_raises(RuntimeError){ChiburuWIT::BackrefIndex.apply([])}
  end
end
