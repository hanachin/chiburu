# frozen_string_literal: true
require 'minitest/autorun'
require 'open3'
require_relative '../lib/chiburu/features'
require_relative '../lib/chiburu/focus/type_dce'

class FocusTypeDCETest < Minitest::Test
  def compile(source)
    bytes, error, status = Open3.capture3(ENV.fetch('MRBC', 'mrbc'), '-o-', '-', stdin_data: source)
    raise error unless status.success?
    bytes
  end

  def test_closed_world_eliminates_exact_array_response_guards
    bytes = compile(<<~RUBY)
      result = [200, {}, ["ok"]]
      raise TypeError unless result.is_a?(Array) && result.size == 3
      result[0]
    RUBY
    context = {closed_world: true, builtin_method_table_stable: true}
    result = Chiburu::FocusTypeDCE.run(bytes: bytes, projection: bytes, type_context: context)

    assert result[:applied]
    assert_equal 2, result[:edits].size
    assert_operator result[:removed_instructions], :>=, 4

    typed_context = context.merge(used_symbols_only: true, extra_symbols: [])
    before = Chiburu::Features.new(bytes, type_context: context).configuration(File.expand_path('../runtime', __dir__), error_details: true)
    after = Chiburu::Features.new(result[:projection], type_context: typed_context).configuration(File.expand_path('../runtime', __dir__), error_details: true)
    assert_includes before, 'op_type_is_a'
    refute_includes after, 'op_type_is_a'

    out, error, status = Open3.capture3(ENV.fetch('MRUBY', 'mruby'), '-b', '-', stdin_data: result[:bytes])
    assert status.success?, error
    assert_equal '', out
  end


  def test_closed_world_eliminates_exact_array_respond_to_guards
    bytes = compile(<<~RUBY)
      body = ["ok"]
      raise TypeError unless body.respond_to?(:each)
      body.close if body.respond_to?(:close)
      body.size
    RUBY
    context = {closed_world: true, builtin_method_table_stable: true}
    result = Chiburu::FocusTypeDCE.run(bytes: bytes, projection: bytes, type_context: context)

    assert result[:applied]
    assert_equal 2, result[:edits].size
    assert_operator result[:removed_instructions], :>=, 4

    typed_context = context.merge(used_symbols_only: true, extra_symbols: [])
    before = Chiburu::Features.new(bytes, type_context: context).configuration(File.expand_path('../runtime', __dir__), error_details: true)
    after = Chiburu::Features.new(result[:projection], type_context: typed_context).configuration(File.expand_path('../runtime', __dir__), error_details: true)
    assert_includes before, 'op_reflect'
    refute_includes after, 'op_reflect'

    out, error, status = Open3.capture3(ENV.fetch('MRUBY', 'mruby'), '-b', '-', stdin_data: result[:bytes])
    assert status.success?, error
    assert_equal '', out
  end


  def test_closed_world_removes_dead_else_body_after_exact_array_guard
    bytes = compile(<<~RUBY)
      body = ["ok"]
      if body.is_a?(Array)
        body[0]
      else
        body.each { |chunk| chunk }
      end
    RUBY
    context = {closed_world: true, builtin_method_table_stable: true}
    result = Chiburu::FocusTypeDCE.run(bytes: bytes, projection: bytes, type_context: context)

    assert result[:applied]
    assert result[:edits].any? { |edit| !edit.fetch(:dead).empty? }

    typed_context = context.merge(used_symbols_only: true, extra_symbols: [])
    before = Chiburu::Features.new(bytes, type_context: context).configuration(File.expand_path('../runtime', __dir__), error_details: true)
    after = Chiburu::Features.new(result[:projection], type_context: typed_context).configuration(File.expand_path('../runtime', __dir__), error_details: true)
    assert_includes before, 'op_iteration'
    refute_includes after, 'op_iteration'
    refute_includes after, 'op_type_is_a'

    out, error, status = Open3.capture3(ENV.fetch('MRUBY', 'mruby'), '-b', '-', stdin_data: result[:bytes])
    assert status.success?, error
    assert_equal '', out
  end

  def test_captured_builtin_method_mutation_disables_rewrite
    bytes = compile('value=[1,2,3]; value.is_a?(Array) ? 1 : 0')
    context = {closed_world: true, builtin_method_table_stable: false}
    result = Chiburu::FocusTypeDCE.run(bytes: bytes, projection: bytes, type_context: context)
    refute result[:applied]
    assert_equal 'captured builtin method table is mutable', result[:reason]
    assert_equal bytes, result[:bytes]
  end

  def test_open_world_does_not_rewrite
    bytes = compile('value=[1,2,3]; value.is_a?(Array) ? 1 : 0')
    result = Chiburu::FocusTypeDCE.run(bytes: bytes, projection: bytes, type_context: {})
    refute result[:applied]
    assert_equal bytes, result[:bytes]
  end

  def changed_context(*names)
    {closed_world: true, builtin_method_table_stable: false, builtin_lookup_stable: true,
     changed_method_hashes: names.map { |name| name.bytes.reduce(2166136261) { |h, b| ((h ^ b) * 16777619) & 0xffffffff } }}
  end

  def test_unrelated_method_addition_does_not_block_array_branch
    bytes = compile('body=["ok"]; if body.is_a?(Array); body[0]; else; body.each { |x| x }; end')
    result = Chiburu::FocusTypeDCE.run(bytes: bytes, projection: bytes, type_context: changed_context('match?'))
    assert result[:applied]
    assert result[:edits].any? { |edit| !edit[:dead].empty? }
  end

  def test_changed_guard_keeps_its_branch_but_other_guards_are_removed
    bytes = compile('body=["ok"]; body.is_a?(Array) ? 1 : 0; body.respond_to?(:each) ? 2 : 3')
    result = Chiburu::FocusTypeDCE.run(bytes: bytes, projection: bytes, type_context: changed_context('is_a?'))
    assert result[:applied]
    assert_equal 1, result[:edits].size
    calls = Chiburu::Rite.new(result[:projection]).calls.map { |call| call[:method] }
    assert_includes calls, 'is_a?'
    refute_includes calls, 'respond_to?'
  end

  def test_respond_to_respects_changed_target_and_hook
    %w[close respond_to? respond_to_missing?].each do |name|
      bytes = compile('body=[]; body.respond_to?(:close) ? 1 : 0')
      result = Chiburu::FocusTypeDCE.run(bytes: bytes, projection: bytes, type_context: changed_context(name))
      refute result[:applied], name
    end
  end

  def test_changed_size_does_not_supply_constant_equality
    bytes = compile('body=[1]; body.size == 1 ? 2 : 3')
    result = Chiburu::FocusTypeDCE.run(bytes: bytes, projection: bytes, type_context: changed_context('size'))
    refute result[:applied]
  end

  def test_unknown_receiver_keeps_its_guard_without_stopping_other_guard
    bytes = compile('value=unknown_value; value.is_a?(Array) ? 1 : 0; body=[1]; body.is_a?(Array) ? 2 : 3')
    result = Chiburu::FocusTypeDCE.run(bytes: bytes, projection: bytes, type_context: changed_context('match?'))
    assert result[:applied]
    assert_equal 1, result[:edits].size
    assert_equal 1, Chiburu::Rite.new(result[:projection]).calls.count { |call| call[:method] == 'is_a?' }
  end
end
