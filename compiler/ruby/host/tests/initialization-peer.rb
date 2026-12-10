require 'minitest/autorun'
require_relative '../initialization_peer'
require_relative '../initialization_codec'
require_relative '../contract'
class InitializationPeerTest < Minitest::Test
 def test_typed_requests_reuse_service_and_preserve_errors_and_offsets
  ops=ChiburuWIT::Contract.new(File.read(File.expand_path('../host.wit',__dir__))).operations.select{|o|o['interface']=='regexp'}
  peer=ChiburuWIT::InitializationPeer.new(ENV.fetch('NODE'),File.expand_path('../initialize-host.mjs',__dir__))
  request=->(name,values){op=ops.find{|o|o['name']==name};bytes=ChiburuWIT::InitializationCodec.encode({'kind'=>'record','fields'=>op['params']},values);ChiburuWIT::InitializationCodec.decode(op['result']['args'][0],peer.call(ops.index(op),bytes))}
  info=request.call('metadata',{'source'=>'(?<x>a)','options'=>0});assert_equal ['x'],info['names']
  info['names'].clear
  assert_equal ['x'],request.call('metadata',{'source'=>'(?<x>a)','options'=>0})['names']
  assert_raises(ChiburuWIT::InitializationPeer::Error){request.call('metadata',{'source'=>'(','options'=>0})}
  values={'source'=>'a','options'=>0,'input'=>'aba','byte-offset'=>0}
  assert_equal [{'start'=>0,'end'=>1}],request.call('search',values)
  assert_nil request.call('search',values.merge('byte-offset'=>3))
  assert_equal [{'start'=>0,'end'=>1}],request.call('search',values)
  assert_equal true,request.call('test',{'source'=>'a','options'=>0,'input'=>'aba','position'=>0})
  split=request.call('split',{'source'=>',','options'=>0,'input'=>'a,b','limit'=>-1,'source-encoding'=>0,'input-encoding'=>0})
  assert_equal ['a','b'],split['fields']
  peer.close
  refute peer.instance_variable_get(:@wait).alive?
 ensure
  peer&.close
 end
end
