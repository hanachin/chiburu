# frozen_string_literal: true
require 'minitest/autorun'
require 'open3'
require_relative '../lib/chiburu/features'

class BasicSelectionTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)
  SPLIT = Chiburu::Features::BASIC_NATIVE_FEATURES

  def flags(source, rbs: nil)
    bytes, error, status = Open3.capture3(ENV.fetch('MRBC', 'mrbc'), '-o-', '-', stdin_data: source)
    raise error unless status.success?
    Chiburu::Features.new(bytes, rbs: rbs).configuration(File.join(ROOT, 'runtime'))
  end

  def selected(source) = flags(source) & SPLIT

  def test_abs_is_scoped_to_receiver_owner
    assert_equal ['op_integer_abs'], selected('(-3).abs')
    assert_equal ['op_float_abs'], selected('(-3.5).abs')
    assert_includes flags('(-3.5).abs'), 'op_float'
  end

  def test_unknown_abs_receiver_keeps_both_native_paths
    assert_equal Chiburu::Features::BASIC_ABS_FEATURES.sort, selected('def f(x); x.abs; end')
  end

  def test_empty_is_scoped_to_receiver_owner
    assert_equal ['op_array_empty'], selected('[].empty?')
    assert_equal ['op_string_empty'], selected('"".empty?')
    assert_equal ['op_hash_empty'], selected('{}.empty?')
  end

  def test_unknown_empty_receiver_keeps_all_native_empty_paths
    assert_equal Chiburu::Features::BASIC_EMPTY_FEATURES.sort, selected('def f(x); x.empty?; end')
  end

  def test_symbol_empty_uses_symbol_gate_only
    chosen = flags(':"".empty?')
    assert_includes chosen, 'op_symbol_empty'
    assert_empty chosen & Chiburu::Features::BASIC_EMPTY_FEATURES
  end

  def test_dup_is_independent
    assert_equal ['op_basic_dup'], selected('Object.new.dup')
  end

  def test_clone_has_its_own_gate
    chosen = selected('Object.new.clone')
    assert_includes chosen, 'op_basic_clone'
  end

  def test_puts_requires_a_call_site_not_only_a_method_definition
    assert_includes flags('puts "hello"'), 'op_puts'
    assert_includes flags('send(:puts, "hello")'), 'op_puts'
    refute_includes flags('class Errors; def puts(message); message; end; end'), 'op_puts'
  end

  def test_minimal_rack_template_does_not_keep_native_puts
    require_relative '../lib/chiburu/rack_entry'
    source = Chiburu::RackEntry.combine(
      File.read(File.join(ROOT, 'runtime/rack.rb')),
      File.read(File.join(ROOT, 'app/template.rb'))
    )
    refute_includes flags(source), 'op_puts'
  end

  def test_rack_baseline_keeps_hash_default_rest_dependency
    require_relative '../lib/chiburu/rack_entry'
    source = Chiburu::RackEntry.combine(
      File.read(File.join(ROOT, 'runtime/rack.rb')),
      File.read(File.join(ROOT, 'tests/rack-app.rb'))
    )
    selected = flags(source, rbs: File.binread(File.join(ROOT, 'sig/chiburu.rbs')))
    %w[chiburu_core_35 chiburu_core_36 op_rest op_array].each do |feature|
      assert_includes selected, feature
    end
  end

  def test_old_basic_api_is_not_emitted
    assert_equal ['op_basic_to_i'], selected('1.to_i')
    refute_includes flags('def f(x); x.abs; end; f(-3)'), 'op_basic_numeric'
    refute_includes flags('def f(x); x.abs; end; f(-3)'), 'op_basic_abs'
    refute_includes flags('Object.new.clone'), 'op_basic_copy'
    refute_includes flags('1.to_i'), 'op_num_to_i'
    refute_includes flags('1.to_f'), 'op_num_to_f'
  end
end
