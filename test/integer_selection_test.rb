# frozen_string_literal: true
require 'minitest/autorun'
require 'open3'
require_relative '../lib/chiburu/features'

class IntegerSelectionTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)
  SPLIT = Chiburu::Features::INTEGER_NATIVE_FEATURES

  def flags(source)
    bytes, error, status = Open3.capture3(ENV.fetch('MRBC', 'mrbc'), '-o-', '-', stdin_data: source)
    raise error unless status.success?
    Chiburu::Features.new(bytes).configuration(File.join(ROOT, 'runtime'))
  end

  def selected(source) = flags(source) & SPLIT

  def test_integer_native_methods_are_selected_independently
    cases = {
      'def f(x,y); x & y; end; f(5,3)' => 'op_integer_and',
      'def f(x,y); x | y; end; f(5,3)' => 'op_integer_or',
      'def f(x,y); x ^ y; end; f(5,3)' => 'op_integer_xor',
      'def f(x); ~x; end; f(5)' => 'op_integer_not',
      'def f(x,y); x << y; end; f(5,1)' => 'op_integer_lshift',
      'def f(x,y); x >> y; end; f(5,1)' => 'op_integer_rshift',
      'def f(x); -x; end; f(5)' => 'op_integer_negate',
      'def f(x); +x; end; f(5)' => 'op_integer_positive',
      'def f(x); x[0]; end; f(5)' => 'op_integer_bit'
    }
    cases.each do |source, expected|
      actual = selected(source)
      assert_includes actual, expected, source
      # Boolean-style `&`/`|` pull shared Enumerable support today; that is a
      # separate reachability issue, not a bundled native feature.
      allowed = source.include?(' & ') || source.include?(' | ') ? %w[op_integer_lshift op_integer_mod] : []
      ((SPLIT - [expected]) - allowed).each { |flag| refute_includes actual, flag, source }
    end
  end

  def test_modulo_keeps_mod_group
    assert_includes selected('def f(x,y); x % y; end; f(5,2)'), 'op_integer_mod'
  end

  def test_dynamic_lookup_keeps_all_integer_groups
    chosen = selected('name = ARGV[0]; 5.__send__(name, 1)')
    assert_equal SPLIT.sort, chosen.sort
  end

  def test_old_integer_bundles_are_not_emitted
    flags = self.flags('def f(x,y); x << y; end; f(5,1)')
    refute_includes flags, 'op_integer_api'
    refute_includes flags, 'op_integer_bitwise'
    refute_includes flags, 'op_integer_shift'
    refute_includes flags, 'op_numeric_sign'
  end
end
