require 'minitest/autorun'
require 'tmpdir'
require_relative '../../capture/project_capture'
require_relative '../compiler_entry'
require_relative '../initialization_peer'
class WITBootstrapCaptureTest < Minitest::Test
 def test_bootstrap_can_compile_atomic_regexp_before_entry
  Dir.mktmpdir do |dir|
   boot=File.join(dir,'boot.rb');entry=File.join(dir,'entry.rb')
   File.write(boot,"BOOT_REGEXP = /a(?>b(c))/\n")
   File.write(entry,"class App; def call(env); [200,{},['ok']]; end; end; Chiburu.run(App.new)\n")
   result=ChiburuWIT.capture_rack(entry,bootstrap_features:[boot])
   features=result.fetch('plan').fetch('initialization_features')
   assert_equal File.expand_path('../regexp.rb',__dir__),features[0]['path']
   assert_equal boot,features[1]['path']
   snapshot=result.fetch('program').snapshot
   assert_equal 'Host::Rack::Application',snapshot['objects'].find{|o|o['id']==snapshot['root_app_id']}['class']
  end
 end
 def test_empty_bootstrap_order_is_preserved
  Dir.mktmpdir do |dir|
   entry=File.join(dir,'entry.rb')
   File.write(entry,"class App; def call(env); [200,{},['ok']]; end; end; Chiburu.run(App.new)\n")
   result=ChiburuWIT.capture_rack(entry)
   assert_empty result.fetch('plan').fetch('initialization_features')
  end
 end
 def test_failed_initialization_closes_worker_and_restores_scope
  old_peer=Thread.current[:chiburu_wit_initialization_peers]
  old_entry=Thread.current[:chiburu_wit_rack_entry]
  marker=[]
  Thread.current[:chiburu_wit_initialization_peers]=marker
  Thread.current[:chiburu_wit_rack_entry]=:outer
  Dir.mktmpdir do |dir|
   entry=File.join(dir,'entry.rb')
   File.write(entry,"Regexp.new('(')\n")
   assert_raises(RegexpError){ChiburuWIT.capture_rack(entry)}
   assert_same marker,Thread.current[:chiburu_wit_initialization_peers]
   assert_equal :outer,Thread.current[:chiburu_wit_rack_entry]
   assert ObjectSpace.each_object(ChiburuWIT::InitializationPeer).all?{|peer|!peer.instance_variable_get(:@wait).alive?}
  end
 ensure
  Thread.current[:chiburu_wit_initialization_peers]=old_peer
  Thread.current[:chiburu_wit_rack_entry]=old_entry
 end

end
