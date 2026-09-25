# frozen_string_literal: true
require 'minitest/autorun'
require 'open3'
require_relative '../lib/chiburu/features'

class ObjectExtSelectionTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)
  CASES = {
    'Object.new.tap {}' => 'chiburu_core_218',
    'nil.to_a' => 'chiburu_core_219',
    'nil.to_h' => 'chiburu_core_220',
    'nil.to_i' => 'chiburu_core_221',
    'nil.to_f' => 'chiburu_core_222'
  }.freeze

  def flags(source)
    bytes, error, status = Open3.capture3(ENV.fetch('MRBC', 'mrbc'), '-o-', '-', stdin_data: source)
    raise error unless status.success?
    Chiburu::Features.new(bytes).configuration(File.join(ROOT, 'runtime'))
  end

  CASES.each do |source, feature|
    define_method("test_#{feature}") do
      all = flags(source)
      assert_includes all, feature
      assert_empty (all & CASES.values) - [feature]
      refute_includes all, 'op_object_ext'
    end
  end
end
