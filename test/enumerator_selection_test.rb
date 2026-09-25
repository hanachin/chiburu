# frozen_string_literal: true
require 'minitest/autorun'
require 'tempfile'
require 'open3'
require_relative '../lib/chiburu/features'

class EnumeratorSelectionTest < Minitest::Test
  def flags(source)
    Tempfile.create(['enumerator-selection', '.rb']) do |file|
      file.write(source); file.flush
      bytes, error, status=Open3.capture3(ENV.fetch('MRBC','mrbc'), '-o-', file.path)
      raise error unless status.success?
      Chiburu::Features.new(bytes).configuration(File.expand_path('../runtime',__dir__))
    end
  end

  def test_literal_block_needs_no_enumerator
    selected=flags('[1,2].each { |x| x + 1 }')
    refute_includes selected, 'op_enumerator'
    refute_includes selected, 'op_enum_external'
    refute_includes selected, 'op_enum_auto'
  end

  def test_no_block_retains_return_path_but_no_suspension
    selected=flags('[1,2].each.to_a')
    assert_includes selected, 'op_enumerator'
    assert_includes selected, 'op_enum_return_343580968' # each
    assert_includes selected, 'op_enum_auto'
    refute_includes selected, 'op_enum_external'
  end


  def test_explicit_enumerator_does_not_retain_automatic_wrap
    selected=flags('Enumerator.new { |y| y << 1 }')
    assert_includes selected, 'op_enumerator'
    refute_includes selected, 'op_enum_auto'
    refute_includes selected, 'chiburu_core_394'
  end

  def test_to_enum_retains_automatic_wrap
    selected=flags('[1].to_enum')
    assert_includes selected, 'op_enumerator'
    assert_includes selected, 'op_enum_auto'
    assert_includes selected, 'chiburu_core_394'
  end

  def test_external_iteration_retains_suspension
    assert_includes flags('[1,2].each.next'), 'op_enum_external'
  end

  def test_unrelated_literal_send_does_not_pull_in_enumerator
    refute_includes flags('queue.send("events", "message")'), 'op_enumerator'
    refute_includes flags('[1].each { |chunk| chunk }'), 'op_enumerator'
    assert_includes flags('[1].__send__(:each).to_a'), 'op_enumerator'
  end

  def test_unknown_block_and_dynamic_send_are_conservative
    assert_includes flags('def f(block); [1].each(&block); end'), 'op_enumerator'
    assert_includes flags('[1].__send__(ARGV[0])'), 'op_enumerator'
  end
end
