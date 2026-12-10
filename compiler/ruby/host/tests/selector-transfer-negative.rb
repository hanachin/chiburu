# A predecessor selector report alone must not grant WIT deletion authority.
require 'minitest/autorun'
require 'json'
require 'zlib'
class WITSelectorTransferNegativeTest < Minitest::Test
  def test_predecessor_candidate_omits_a_real_wit_callback
    exp=File.expand_path('..',__dir__)
    report=JSON.parse(File.read(File.join(exp,'reachability-results/predecessor-selector.json')))
    snapshot=JSON.parse(Zlib::GzipReader.open(File.join(exp,'size-results/wit-size.snapshot.json.gz'), &:read))
    target=snapshot.fetch('methods').fetch('SingletonClass:Host::Regexp#split_state')
    assert_equal true, report.fetch('complete')
    assert_includes report.fetch('candidate_removed_ireps'),target
    assert_equal false, report.fetch('wit_deletion_authority')
    current=JSON.parse(File.read(File.join(exp,'size-results/wit-size.manifest.json')))
    assert_includes current.fetch('body_release').fetch('retained_irep_bodies'),target
  end
end
