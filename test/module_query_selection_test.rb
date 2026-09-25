# frozen_string_literal: true
require 'minitest/autorun'
require 'open3'
require_relative '../lib/chiburu/features'

class ModuleQuerySelectionTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)
  SPLIT = Chiburu::Features::MODULE_QUERY_FEATURES

  def flags(source)
    bytes, error, status = Open3.capture3(ENV.fetch('MRBC', 'mrbc'), '-o-', '-', stdin_data: source)
    raise error unless status.success?
    Chiburu::Features.new(bytes).configuration(File.join(ROOT, 'runtime'))
  end

  def selected(source) = flags(source) & SPLIT

  {
    'const_defined?' => 'op_module_const_defined',
    'const_get' => 'op_module_const_get',
    'const_set' => 'op_module_const_set',
    'remove_const' => 'op_module_remove_const',
    'method_defined?' => 'op_module_method_defined'
  }.each do |method, flag|
    define_method("test_#{flag}") do
      source = case method
      when 'const_set' then 'Module.new.const_set(:X, 1)'
      when 'remove_const' then 'm=Module.new; m.const_set(:X,1); m.remove_const(:X)'
      else "Module.new.#{method}(:X)"
      end
      assert_includes selected(source), flag
    end
  end

  def test_old_bundle_is_not_emitted
    refute_includes flags('Module.new.const_get(:X)'), 'op_module_query'
  end
end
