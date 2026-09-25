# frozen_string_literal: true
require 'minitest/autorun'
require_relative '../lib/chiburu/focus_build'
class FocusBuildTest < Minitest::Test
  class UnsupportedCapture < Chiburu::FocusBuild
    def capture(*) = raise(Unsupported, 'unsupported test state')
  end
  class BrokenCapture < Chiburu::FocusBuild
    def capture(*) = raise('compiler failed')
  end
  def with_mode(mode)
    old=ENV['CHIBURU_FOCUS'];ENV['CHIBURU_FOCUS']=mode;yield
  ensure
    ENV['CHIBURU_FOCUS']=old
  end
  def run_build(klass, source='Chiburu.focus')
    require 'tmpdir'
    Dir.mktmpdir{|root|klass.new(root).run(source:source,bytecode:'ordinary.mrb',wasm:'ordinary.wasm')}
  end
  def test_unsupported_state_falls_back_only_in_auto_mode
    with_mode('auto') do
      result=nil
      _,err=capture_io{result=run_build(UnsupportedCapture)}
      assert_equal 'fallback',result[:status]
      assert_equal 'ordinary.mrb',result[:rite_path]
      assert_includes err,'unsupported test state'
    end
    with_mode('required'){assert_raises(Chiburu::FocusBuild::Unsupported){run_build(UnsupportedCapture)}}
  end
  def test_compile_failures_are_not_hidden_by_fallback
    with_mode('auto'){assert_raises(RuntimeError){run_build(BrokenCapture)}}
  end
  def test_off_and_absent_marker_skip_capture
    with_mode('off'){assert_equal 'ordinary',run_build(BrokenCapture)[:status]}
    with_mode('auto'){assert_equal 'ordinary',run_build(BrokenCapture,'n=1')[:status]}
    with_mode('required'){assert_raises(Chiburu::FocusBuild::Unsupported){run_build(BrokenCapture,'n=1')}}
  end

  def test_capture_accepts_stateless_core_and_opcode_features
    unsupported=Chiburu::FocusBuild.unsupported_capture_features(
      %w[chiburu_core_2 chiburu_core_100 op_string_scan_find op_object],
      %w[op_object],
      []
    )
    assert_empty unsupported
    assert_equal ['op_data'],Chiburu::FocusBuild.unsupported_capture_features(%w[op_data],[],[])
  end
  def test_same_name_does_not_cross_feature_gated_owner
    require_relative '../lib/chiburu/core_selection'
    runtime=File.expand_path('../runtime',__dir__)
    rite=Struct.new(:bytes,:names).new([4].pack('n') + "each\0",[])
    without_range=Chiburu::CoreSelection.flags(rite,runtime,Set['op_enumerable'])
    assert_includes without_range,'chiburu_core_0'
    refute_includes without_range,'chiburu_core_65'
    with_range=Chiburu::CoreSelection.flags(rite,runtime,Set['op_enumerable','op_range_each'])
    assert_includes with_range,'chiburu_core_65'
  end

  def test_explicit_internal_root_closes_over_children
    require_relative '../lib/chiburu/core_selection'
    runtime=File.expand_path('../runtime',__dir__)
    graph=JSON.parse(File.read(File.join(runtime,'core/iteration-enumerable-calls.json')))
    index=graph.index{|node|!node.fetch('children').empty?}
    rite=Struct.new(:bytes,:names).new(''.b,[])
    selected=Chiburu::CoreSelection.flags(rite,runtime,Set["chiburu_core_#{index}"])
    [index,*graph.fetch(index).fetch('children')].each{|i|assert_includes selected,"chiburu_core_#{i}"}
  end

  def test_closed_world_unknown_call_only_selects_observed_owners
    require_relative '../lib/chiburu/core_selection'
    runtime=File.expand_path('../runtime',__dir__)
    rite=Struct.new(:bytes,:names).new([2].pack('n') + "[]\0",[])
    conservative=Chiburu::CoreSelection.flags(rite,runtime,Set.new)
    assert_includes conservative,'chiburu_core_112'
    selected=Chiburu::CoreSelection.flags(rite,runtime,Set.new,application_owners:[:array])
    refute_includes selected,'chiburu_core_112'
  end

end
