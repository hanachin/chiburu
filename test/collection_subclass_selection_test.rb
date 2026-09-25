# frozen_string_literal: true
require 'minitest/autorun'
require 'open3'
require_relative '../lib/chiburu/features'

class CollectionSubclassSelectionTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)

  def flags(source)
    bytes, error, status = Open3.capture3(ENV.fetch('MRBC', 'mrbc'), '-o-', '-', stdin_data: source)
    raise error unless status.success?
    Chiburu::Features.new(bytes).configuration(File.join(ROOT, 'runtime'))
  end

  def test_direct_array_and_hash_subclasses_keep_collection_subclass_support
    assert_includes flags('class A < Array; end'), 'op_collection_subclass'
    assert_includes flags('class H < Hash; end'), 'op_collection_subclass'
  end

  def test_unrelated_class_definition_does_not_become_collection_subclass
    selected = flags('class App; end; Array; value = {}')
    refute_includes selected, 'op_collection_subclass'
  end

  def test_unknown_superclass_remains_conservative
    assert_includes flags('base = Array; class C < base; end'), 'op_collection_subclass'
  end

  def test_closed_snapshot_without_collection_subclasses_does_not_keep_copy_support
    bytes, error, status = Open3.capture3(ENV.fetch('MRBC', 'mrbc'), '-o-', '-', stdin_data: 'value = "x".dup')
    raise error unless status.success?
    selected = Chiburu::Features.new(bytes, type_context: {
      closed_world: true, collection_subclasses: false
    }).configuration(File.join(ROOT, 'runtime'))
    refute_includes selected, 'op_collection_subclass'
    refute_includes selected, 'op_native_class_copy'
  end
end
