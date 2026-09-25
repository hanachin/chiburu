# frozen_string_literal: true
require 'minitest/autorun'
require 'open3'
require_relative '../lib/chiburu/features'

class ProcSelectionTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)
  SPLIT = Chiburu::Features::PROC_ENTRY_FEATURES

  COMPOSE = {
    'curry' => 'chiburu_core_228',
    '<<' => 'chiburu_core_232',
    '>>' => 'chiburu_core_234'
  }.freeze

  CASES = {
    'op_proc_lambda_query' => 'p = -> {}; p.lambda?',
    'op_proc_to_proc' => 'p = -> {}; p.to_proc',
    'op_proc_call_alias' => 'p = ->(x) { x }; p.yield(1)',
    'op_proc_inspect' => 'p = -> {}; p.inspect',
    'op_kernel_proc' => 'proc {}'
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


  COMPOSE.each do |method_name, feature|
    define_method("test_compose_#{method_name.gsub(/\W/, '_')}") do
      source = if method_name == 'curry'
        'p = ->(x) { x }; p.curry'
      else
        "p = ->(x) { x }; q = ->(x) { x }; p #{method_name} q"
      end
      all = flags(source)
      assert_includes all, feature
      refute_includes all, 'op_proc_compose'
      other = COMPOSE.values - [feature]
      assert_empty all & other
    end
  end

  def test_case_equal_shares_call_alias_gate
    assert_equal ['op_proc_call_alias'], flags('p = ->(x) { x }; p === 1') & SPLIT
  end

  def test_to_s_shares_inspect_gate
    assert_equal ['op_proc_inspect'], flags('p = -> {}; p.to_s') & SPLIT
  end

  def test_lambda_does_not_enable_proc_entry_bundle
    assert_empty flags('lambda {}') & SPLIT
  end

  def test_old_bundle_is_not_emitted
    refute_includes flags('p = -> {}; p.lambda?'), 'op_proc_ext'
  end
end
