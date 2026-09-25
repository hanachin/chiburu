# frozen_string_literal: true
require 'minitest/autorun'
require 'open3'
require_relative '../lib/chiburu/features'

class IvarSelectionTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)
  SPLIT = Chiburu::Features::IVAR_REFLECTION_ENTRY_FEATURES
  CASES = {
    'op_instance_variable_get' => 'Object.new.instance_variable_get(:@x)',
    'op_instance_variable_set' => 'Object.new.instance_variable_set(:@x, 1)',
    'op_instance_variable_defined' => 'Object.new.instance_variable_defined?(:@x)',
    'op_instance_variables' => 'Object.new.instance_variables'
  }.freeze

  def flags(source)
    bytes, error, status = Open3.capture3(ENV.fetch('MRBC', 'mrbc'), '-o-', '-', stdin_data: source)
    raise error unless status.success?
    Chiburu::Features.new(bytes).configuration(File.join(ROOT, 'runtime'))
  end

  CASES.each do |feature, source|
    define_method("test_#{feature}") { assert_equal [feature], flags(source) & SPLIT }
  end

  def test_old_bundle_is_not_emitted
    refute_includes flags('Object.new.instance_variable_defined?(:@x)'), 'op_metaprog'
  end
end
