# Fail early if an incomplete restoration disables the pinned core RBS analysis.
require 'minitest/autorun'
require_relative '../../chiburu/lib/native_clone_receiver_flow'
class WITSourceProfileTest < Minitest::Test
  def test_original_core_rbs_and_native_sources_are_available_without_pin_changes
    catalog=ChiburuPrototype::StandardCoreRbsNormalReturns.catalog
    refute_nil catalog, 'restore the exact reference-source/rbs-3.10.0/core files from the full archive'
    assert_equal 84,catalog.fetch('source_files')
    profile=ChiburuPrototype::NativeCloneReceiverFlow.source_contract_profile
    assert profile['rbs_normal_return_self']
    assert profile['supported'],JSON.generate(profile['pinned_source_mismatches'])
  end
end
