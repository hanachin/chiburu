require 'minitest/autorun'
require_relative '../lowering'
class WITCompileOptionsTest < Minitest::Test
  def test_unsupported_indirect_tables_fail_before_preparation
    error=assert_raises(ArgumentError){ChiburuWIT.compile(nil,app_rite:nil,full_direct_dispatch_table:true)}
    assert_match(/indirect calls/,error.message)
  end
  def test_unknown_selection_backend_fails_before_preparation
    assert_raises(ArgumentError){ChiburuWIT.compile(nil,app_rite:nil,selection_backend: :unknown)}
  end
end
