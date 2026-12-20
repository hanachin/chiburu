require 'minitest/autorun'
require 'rbs'
require_relative 'generate'
class WITContractTest < Minitest::Test
  ROOT=__dir__
  def test_generated_contract_and_signatures_are_current
    c=ChiburuWIT::Contract.new(File.read(File.join(ROOT,'host.wit')))
    assert_equal c.ir.merge('operations'=>c.operations),JSON.parse(File.read(File.join(ROOT,'generated/boundary-ir.json')))
    assert_equal ChiburuWIT.rbs(c),File.read(File.join(ROOT,'generated/host.rbs'))
    c.ir['interfaces'].keys.reject{|name|name=='time'}.each do |name|
      assert_equal ChiburuWIT::GuestGenerator.new(c,only:name,shared_scalars:true).native_ruby,File.read(File.join(ROOT,'generated',name+'.rb'))
    end
    expected=File.read(File.join(ROOT,'facades.rbs')).sub('Array[value] | Hash[String, value]','Array[untyped] | Hash[String, untyped]')
    assert_equal expected,File.read(File.join(ROOT,'generated/facades-analysis.rbs'))
    %w[generated/host.rbs facades.rbs generated/facades-analysis.rbs].each{|name|refute_nil RBS::Parser.parse_signature(File.read(File.join(ROOT,name)))}
  end
  def test_application_has_typed_export
    c=ChiburuWIT::Contract.new(File.read(File.join(ROOT,'application.wit')))
    assert_equal ['application'],c.ir['exports']
    op=c.operations.fetch(0)
    assert_equal 'record',op['params']['request']['kind']
    assert_equal %w[status headers body],op['result']['args'][0]['fields'].keys
    assert_equal c.ir.merge('operations'=>c.operations),JSON.parse(File.read(File.join(ROOT,'generated/application.json')))
    signature=File.read(File.join(ROOT,'generated/application.rbs'))
    assert_equal ChiburuWIT.application_rbs(c),signature
    refute_nil RBS::Parser.parse_signature(signature)
  end
  def test_unsupported_contract_fails_closed
    text=File.read(File.join(ROOT,'host.wit'))
    assert_raises(RuntimeError){ChiburuWIT::Contract.new(text.sub('import rack;', 'import missing;'))}
    assert_raises(RuntimeError){ChiburuWIT::Contract.new(text.sub('import rack;', 'import rack; import rack;'))}
    assert_raises(RuntimeError){ChiburuWIT::Contract.new(text.sub('limit: u32', 'limit: resource'))}
    assert_raises(RuntimeError){ChiburuWIT::Contract.new(text+' unsupported')}
  end
  def test_multipart_adapter_uses_the_declared_wire_order_for_both_arms
    source = File.read(File.join(ROOT, 'multipart.wit'))
    assert_raises(RuntimeError) { ChiburuWIT::Contract.new(source) }
    contract = ChiburuWIT::Contract.new(source, delegated: true)
    path = File.expand_path('../../../src/contracts/rack_multipart.json', ROOT)
    expected = JSON.parse(File.read(path)).fetch('operations').fetch(0)
    actual = contract.operations.fetch(0).except('id')
    actual['module'] = actual['module'].delete_suffix("+#{contract.ir.fetch('abi_id')}")
    assert_equal expected, actual
    %w[params result].each do |key|
      assert_equal JSON.generate(expected.fetch(key)), JSON.generate(actual.fetch(key))
    end
  end
end
