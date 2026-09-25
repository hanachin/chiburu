# frozen_string_literal: true
require 'minitest/autorun'
require 'open3'
require_relative '../lib/chiburu/focus/type_context'

class FocusTypeContextTest < Minitest::Test
  def compile(source)
    bytes, error, status = Open3.capture3(ENV.fetch('MRBC', 'mrbc'), '-o-', '-', stdin_data: source)
    raise error unless status.success?
    bytes
  end

  def hash_name(text)
    text.bytes.reduce(2166136261) { |hash, byte| ((hash ^ byte) * 16777619) & 0xffffffff }
  end

  def native(id)
    ((id + 2) << 3) | 4
  end

  def test_snapshot_seeds_app_and_chiburu_run_target
    bytes = compile(<<~RUBY)
      module Chiburu
        def self.run(app); app.call({}); end
      end
      class App
        def call(env); [200, {}, []]; end
      end
    RUBY
    rite = Chiburu::Rite.new(bytes)
    assert_operator rite.records.size, :>, 1
    state = [
      [2, 0, 3, hash_name('App')], [2, 0, 4, 0],
      [2, 1, 3, hash_name('Chiburu')], [2, 1, 4, 0],
      [3, 0, 0, 0],
      [6, 2, 0, native(2000)],
      [1, 0, 1, hash_name('run')], [1, 0, 2, 2], [1, 0, 3, 0x8000 | 2],
      [1, 1, 1, hash_name('call')], [1, 1, 2, 4], [1, 1, 3, 1],
      [9, 0, 9, 0]
    ]

    context = Chiburu::FocusTypeContext.build(
      original_bytes: bytes, projection_bytes: bytes, state: state
    )

    assert_equal :'user:App', context.fetch(:entry_types).fetch(0).fetch(2)
    assert_equal :'user_class:Chiburu', context.fetch(:constant_types).fetch('Chiburu')
    assert_equal 2, context.fetch(:call_targets).fetch([:'user_class:Chiburu', 'run'])
    assert_equal 4, context.fetch(:call_targets).fetch([:'user:App', 'call'])
    assert context.fetch(:hash_heap_empty)
    assert context.fetch(:builtin_method_table_stable)
    refute context.fetch(:collection_subclasses)
  end

  def test_snapshot_reports_native_collection_subclasses
    bytes = compile('42')
    context = Chiburu::FocusTypeContext.build(
      original_bytes: bytes, projection_bytes: bytes,
      state: [[2, 0, 3, hash_name('Items')], [2, 0, 5, 4]]
    )
    assert context.fetch(:collection_subclasses)
  end

  def test_native_owner_does_not_overwrite_user_call_target
    bytes = compile('class Probe; def match?; true; end; end')
    state = [[2, 0, 3, hash_name('Probe')], [2, 0, 4, 0],
      [1, 0, 1, hash_name('match?')], [1, 0, 2, 2], [1, 0, 3, 1],
      [1, 1, 1, hash_name('match?')], [1, 1, 2, 1], [1, 1, 3, 0x4001]]
    context = Chiburu::FocusTypeContext.build(original_bytes: bytes, projection_bytes: bytes, state: state)
    assert_equal 2, context[:call_targets].fetch([:'user:Probe', 'match?'])
    assert Chiburu::TypeVM.builtin_method_stable?(context, 'is_a?')
    refute Chiburu::TypeVM.builtin_method_stable?(context, 'match?')
  end

  def test_nominal_rbs_receiver_keeps_subclass_candidates
    bytes = compile('class Parent; end; class Child < Parent; end')
    state = [[2, 0, 3, hash_name('Parent')], [2, 0, 4, 0],
      [2, 1, 3, hash_name('Child')], [2, 1, 4, 0], [2, 1, 6, 1]]
    context = Chiburu::FocusTypeContext.build(original_bytes: bytes, projection_bytes: bytes, state: state)
    assert_equal [1, 2], context[:type_owner_keys].fetch(:'rbs:Parent')
    assert_equal [1], context[:type_owner_keys].fetch(:'user:Parent')
  end

  def test_absolute_constant_lookup_uses_snapshot_and_respects_shadowing
    original = compile('class Probe; end; ::Probe.new')
    projection = compile('::Probe.new')
    state = [[2, 0, 3, hash_name('Probe')], [2, 0, 4, 0]]
    context = Chiburu::FocusTypeContext.build(original_bytes: original, projection_bytes: projection, state: state)
    call = Chiburu::Rite.new(projection, type_context: context).typed_calls.find { |c| c[:method] == 'new' }
    assert_equal [:'user_class:Probe'], call[:receiver]
    state += [[4, 0, 0, 0], [4, 0, 1, hash_name('Probe')], [4, 0, 2, 0]]
    context = Chiburu::FocusTypeContext.build(original_bytes: original, projection_bytes: projection, state: state)
    refute_equal :'user_class:Probe', context[:qualified_constant_types][:object_class]['Probe']
  end


  def test_snapshot_marks_native_method_override_as_unstable_for_type_dce
    bytes = compile('value = [1, 2, 3]; value.is_a?(Array)')
    state = [
      [1, 0, 1, hash_name('is_a?')], [1, 0, 2, 0], [1, 0, 3, 0x4000],
      [1, 0, 5, hash_name('is_a?')], [1, 0, 6, 0x4000]
    ]
    context = Chiburu::FocusTypeContext.build(
      original_bytes: bytes, projection_bytes: bytes, state: state
    )
    refute context.fetch(:builtin_method_table_stable)
  end

  def test_snapshot_scopes_nested_constant_receiver
    bytes = compile(<<~RUBY)
      module Chiburu
        class Input
        end
        def self.run
          Input.new
        end
      end
    RUBY
    rite = Chiburu::Rite.new(bytes)
    run_target = rite.records.each_index.find do |index|
      rite.send(:calls_for, rite.records[index]).any? { |call| call[:method] == 'new' }
    end
    refute_nil run_target

    state = [
      [2, 0, 3, hash_name('Chiburu')], [2, 0, 4, 0],
      [2, 1, 3, hash_name('Input')], [2, 1, 4, 1],
      [5, run_target, 0, 1]
    ]
    context = Chiburu::FocusTypeContext.build(
      original_bytes: bytes, projection_bytes: bytes, state: state
    )

    run_position = rite.records.fetch(run_target).fetch(:position)
    assert_equal :'user_class:Input', context.fetch(:scoped_constant_types).fetch(1).fetch('Input')
    assert_equal 1, context.fetch(:record_scopes).fetch(run_position)
    assert_equal 0, context.fetch(:scope_parents).fetch(1)

    usage = Chiburu::Rite.new(bytes, type_context: context).receiver_method_usage
    assert_includes usage[:'user_class:Input'], 'new'
    refute_includes usage[:unknown], 'new'
  end
  def test_symbol_in_captured_array_keeps_its_name
    bytes = compile('[:size]')
    value = ((hash_name('size') + 1) << 3) | 6
    assert_equal ['size'], Chiburu::FocusTypeContext.captured_symbol_names(original_bytes: bytes, state: [[11, 0, 0, value]])
  end

end
