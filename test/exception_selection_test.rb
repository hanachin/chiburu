# frozen_string_literal: true
require 'minitest/autorun'
require 'open3'
require_relative '../lib/chiburu/features'

class ExceptionSelectionTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)
  SPLIT = Chiburu::Features::EXCEPTION_NATIVE_FEATURES

  def flags(source)
    bytes, error, status = Open3.capture3(ENV.fetch('MRBC', 'mrbc'), '-o-', '-', stdin_data: source)
    raise error unless status.success?
    Chiburu::Features.new(bytes).configuration(File.join(ROOT, 'runtime'))
  end

  def selected(source) = flags(source) & SPLIT

  def test_exception_details_do_not_keep_backtrace_tracking
    assert_equal ['op_exception_details'], selected('Exception.new.inspect')
  end

  def test_name_error_keeps_details_only
    assert_equal ['op_exception_details'], selected('NameError.new("x", :name).name')
  end

  def test_backtrace_keeps_tracking_and_details
    assert_equal SPLIT.sort, selected('begin; raise "x"; rescue => e; e.backtrace; end').sort
  end

  def test_old_exception_api_is_not_emitted
    refute_includes flags('Exception.new.inspect'), 'op_exception_api'
  end
end
