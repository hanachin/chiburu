# frozen_string_literal: true
require 'minitest/autorun'
require 'open3'
require_relative '../lib/chiburu/features'

class SingletonSelectionTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)

  def flags(source)
    bytes, error, status = Open3.capture3(ENV.fetch('MRBC', 'mrbc'), '-o-', '-', stdin_data: source)
    raise error unless status.success?
    Chiburu::Features.new(bytes).configuration(File.join(ROOT, 'runtime'))
  end

  def test_hash_presence_does_not_force_hash_singleton_for_string_sdef
    selected = flags('h = {}; h["x"] = 1; s = ""; def s.answer; 42; end')
    assert_includes selected, 'op_hash'
    assert_includes selected, 'op_sclass'
    refute_includes selected, 'op_hash_singleton'
  end

  def test_hash_sdef_selects_hash_singleton
    selected = flags('h = {}; def h.answer; 42; end; h.answer')
    assert_includes selected, 'op_hash_singleton'
  end
end
