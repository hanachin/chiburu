# frozen_string_literal: true
require 'minitest/autorun'
require 'open3'
require_relative '../lib/chiburu/features'

class MethodListSelectionTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)
  SPLIT = Chiburu::Features::METHOD_LIST_ENTRY_FEATURES

  CASES = {
    'op_method_list_methods' => 'Object.new.methods',
    'op_method_list_private_methods' => 'Object.new.private_methods',
    'op_method_list_protected_methods' => 'Object.new.protected_methods',
    'op_method_list_public_methods' => 'Object.new.public_methods',
    'op_method_list_singleton_methods' => 'Object.new.singleton_methods',
    'op_method_list_instance_methods' => 'Class.new.instance_methods',
    'op_method_list_private_instance_methods' => 'Class.new.private_instance_methods',
    'op_method_list_protected_instance_methods' => 'Class.new.protected_instance_methods',
    'op_method_list_public_instance_methods' => 'Class.new.public_instance_methods'
  }.freeze

  def flags(source)
    bytes, error, status = Open3.capture3(ENV.fetch('MRBC', 'mrbc'), '-o-', '-', stdin_data: source)
    raise error unless status.success?
    Chiburu::Features.new(bytes).configuration(File.join(ROOT, 'runtime'))
  end

  CASES.each do |feature, source|
    define_method("test_#{feature}") do
      assert_equal [feature], flags(source) & SPLIT
    end
  end

  def test_old_bundle_is_not_emitted
    refute_includes flags('Object.new.methods'), 'op_method_lists'
  end
end
