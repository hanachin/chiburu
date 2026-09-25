# frozen_string_literal: true
require 'minitest/autorun'
require 'tmpdir'
require_relative '../lib/chiburu/native_focus_build'

class NativeFocusBuildTest < Minitest::Test
  class UnsupportedCapture < Chiburu::NativeFocusBuild
    def capture(*) = raise(Unsupported, 'unsupported test state')
  end
  class BrokenCapture < Chiburu::NativeFocusBuild
    def capture(*) = raise('compiler failed')
  end
  def with_mode(mode)
    old = ENV['CHIBURU_FOCUS']; ENV['CHIBURU_FOCUS'] = mode
    yield
  ensure
    ENV['CHIBURU_FOCUS'] = old
  end
  def build(klass, source = 'Chiburu.focus')
    Dir.mktmpdir do |root|
      klass.new(root).run(source: source, bytecode: 'ordinary.mrb', work: File.join(root, 'focus'), compiler: nil)
    end
  end
  def test_auto_falls_back_but_required_does_not
    with_mode('auto') do
      result = nil
      capture_io { result = build(UnsupportedCapture) }
      assert_equal 'fallback', result[:status]
      assert_equal 'ordinary.mrb', result[:rite_path]
    end
    with_mode('required') { assert_raises(Chiburu::FocusBuild::Unsupported) { build(UnsupportedCapture) } }
  end
  def test_compile_error_is_not_hidden
    with_mode('auto') { assert_raises(RuntimeError) { build(BrokenCapture) } }
  end
  def test_off_and_absent_boundary
    with_mode('off') { assert_equal 'ordinary', build(BrokenCapture)[:status] }
    with_mode('auto') { assert_equal 'ordinary', build(BrokenCapture, 'n=1')[:status] }
    with_mode('required') { assert_raises(Chiburu::FocusBuild::Unsupported) { build(BrokenCapture, 'n=1') } }
  end
  def test_invalid_mode_is_rejected
    with_mode('unknown') { assert_raises(ArgumentError) { build(BrokenCapture) } }
  end
end
