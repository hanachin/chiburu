require 'minitest/autorun'
require_relative '../lowering'
require_relative '../release'
class FinalEmissionTest < Minitest::Test
  IR=ChiburuWIT::IR
  def assembly
    IR::Assembly.new([ChiburuWIT::WireIR.function('f',[],[],[],[])])
  end
  def test_only_identical_checked_final_assembly_can_be_reused
    release=ChiburuWIT::Release.allocate
    a=assembly
    assert_raises(ChiburuWIT::Release::Rejected){release.final_emission(a)}
    emitted=IR::AssemblyEmission.new(IR::AssemblyWatWriter.new.write(a),assembly:a)
    release.instance_variable_set(:@final_emission,emitted)
    assert_same emitted,release.final_emission(a)
    assert_raises(ChiburuWIT::Release::Rejected){release.final_emission(assembly)}
  end
end
