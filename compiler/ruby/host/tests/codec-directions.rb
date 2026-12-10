require 'minitest/autorun'
require_relative '../generate'
class CodecDirectionsTest < Minitest::Test
  def generator
    ChiburuWIT::GuestGenerator.new(nil,only:'test')
  end
  def test_recursive_direction_and_later_reverse
    g=generator
    t={'kind'=>'record','fields'=>{'items'=>{'kind'=>'list','args'=>[{'kind'=>'s64'}]}}}
    name=g.type(t,direction: :decode)
    defs=g.instance_variable_get(:@defs)
    assert_equal 3,defs.length
    assert defs.all?{|s|s.start_with?('def self.decode_')}
    assert_equal name,g.type(t,direction: :encode)
    assert_equal 6,defs.length
    g.type(t,direction: :encode)
    assert_equal 6,defs.length
  end
  def test_shared_scalar_is_identical_across_interfaces
    outputs=%w[json rack].map do |name|
      g=ChiburuWIT::GuestGenerator.new(nil,only:name,shared_scalars:true)
      assert_equal 'type_shared_string',g.type({'kind'=>'string'},direction: :encode)
      assert_empty g.instance_variable_get(:@defs)
      g.instance_variable_get(:@shared_defs)
    end
    assert_equal outputs[0],outputs[1]
  end
  def test_default_supports_bidirectional_test_codecs
    g=generator;g.type({'kind'=>'bool'})
    assert_equal 2,g.instance_variable_get(:@defs).length
  end
  def test_shared_generated_files_are_current
    root=File.expand_path('..',__dir__)
    contract=ChiburuWIT::Contract.new(File.read(File.join(root,'host.wit')))
    generators=contract.ir['interfaces'].keys.reject{|name|name=='time'}.map do |name|
      g=ChiburuWIT::GuestGenerator.new(contract,only:name,shared_scalars:true);g.ruby;g
    end
    app=ChiburuWIT::Contract.new(File.read(File.join(root,'application.wit'))).operations.fetch(0)
    g=ChiburuWIT::GuestGenerator.new(nil,only:'application',shared_scalars:true)
    g.type(app['params']['request'],direction: :decode);g.type(app['result']['args'][0],direction: :encode)
    generators<<g
    expected=generators.each_with_object({}) do |gen,all|
      gen.instance_variable_get(:@shared_defs).each{|name,definition|all[name+'.rb']="require_relative '../../wire'\nclass Host::Wire\n#{definition}\nend\n"}
    end
    actual=Dir[File.join(root,'generated/scalars/*.rb')].to_h{|path|[File.basename(path),File.read(path)]}
    assert_equal expected,actual
  end
  def test_generated_internal_references_have_definitions
    files=Dir[File.join(__dir__,'../generated/**/*.rb')]
    source=files.map{|p|File.read(p)}.join("\n")
    definitions=source.scan(/def self\.((?:encode|decode)_type_\w+)/).flatten.uniq
    references=source.scan(/\b((?:encode|decode)_type_\w+)\(/).flatten.uniq
    assert_empty references-definitions
  end
end
