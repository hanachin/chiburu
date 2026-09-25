# frozen_string_literal: true
require 'minitest/autorun'
require 'open3'
require_relative '../lib/chiburu/features'

class ClassExtSelectionTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)
  SPLIT = Chiburu::Features::CLASS_EXT_ENTRY_FEATURES
  CASES = {
    'op_class_subclasses' => 'Class.new.subclasses',
    'op_class_attached_object' => 'Object.new.singleton_class.attached_object',
    'op_class_singleton_query' => 'Object.new.singleton_class.singleton_class?',
    'op_class_exec' => 'Class.new.class_exec {}',
    'op_module_exec' => 'Module.new.module_exec {}',
    'op_class_lt' => 'a=Class.new;b=Class.new(a);b < a',
    'op_class_le' => 'a=Class.new;b=Class.new(a);b <= a',
    'op_class_gt' => 'a=Class.new;b=Class.new(a);a > b',
    'op_class_ge' => 'a=Class.new;b=Class.new(a);a >= b',
    'op_class_cmp' => 'a=Class.new;b=Class.new(a);b <=> a'
  }.freeze

  def flags(source)
    bytes, error, status = Open3.capture3(ENV.fetch('MRBC', 'mrbc'), '-o-', '-', stdin_data: source)
    raise error unless status.success?
    Chiburu::Features.new(bytes).configuration(File.join(ROOT, 'runtime'))
  end

  CASES.each do |feature, source|
    define_method("test_#{feature}") do
      all = flags(source)
      assert_includes all, feature
      assert_empty (all & SPLIT) - [feature]
      refute_includes all, 'op_class_ext'
    end
  end
end
