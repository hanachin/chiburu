# frozen_string_literal: true
require 'minitest/autorun'
require 'open3'
require_relative '../lib/chiburu/features'

class NumericSelectionTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)
  SPLIT = Chiburu::Features::NUMERIC_NATIVE_FEATURES

  def flags(source)
    bytes, error, status = Open3.capture3(ENV.fetch('MRBC', 'mrbc'), '-o-', '-', stdin_data: source)
    raise error unless status.success?
    Chiburu::Features.new(bytes).configuration(File.join(ROOT, 'runtime'))
  end

  def selected(source) = flags(source) & SPLIT

  def test_numeric_native_methods_are_selected_independently
    cases = {
      'def f(x); x.ceil; end; f(1.2)' => 'op_numeric_ceil',
      'def f(x); x.floor; end; f(1.2)' => 'op_numeric_floor',
      'def f(x); x.round; end; f(1.2)' => 'op_numeric_round',
      'def f(x); x.truncate; end; f(1.2)' => 'op_numeric_truncate',
      'def f(x); x.next; end; f(1)' => 'op_numeric_next',
      'def f(x); x.succ; end; f(1)' => 'op_numeric_succ',
      'def f(x); x.to_s(16); end; f(31)' => 'op_numeric_radix',
      'def f(x,y); x.quo(y); end; f(3,2)' => 'op_numeric_quo',
      'def f(x,y); x.divmod(y); end; f(3,2)' => 'op_numeric_divmod',
      'def f(x,y); x % y; end; f(3,2)' => 'op_numeric_mod',
      '1.__send__(:<, 2)' => 'op_numeric_lt',
      '1.__send__(:<=, 2)' => 'op_numeric_le',
      '2.__send__(:>, 1)' => 'op_numeric_gt',
      '2.__send__(:>=, 1)' => 'op_numeric_ge'
    }
    cases.each do |source, expected|
      actual = selected(source)
      assert_includes actual, expected, source
      siblings = SPLIT - [expected]
      # `next` also activates Enumerator internals; `%` also activates sprintf helpers.
      allowed = source.include?('.next') ? ['op_numeric_mod'] : (source.include?(' % ') ? ['op_numeric_radix'] : [])
      (siblings - allowed).each { |flag| refute_includes actual, flag, source }
    end
  end

  def test_step_and_upto_use_existing_core_irep_features
    step = flags('1.step(3) { |x| x }')
    assert_includes step, 'chiburu_core_64'
    refute_includes step, 'chiburu_core_63'
    upto = flags('1.upto(3) { |x| x }')
    assert_includes upto, 'chiburu_core_63'
    refute_includes upto, 'chiburu_core_64'
  end

  def test_numeric_ext_methods_are_selected_independently
    cases = {
      'def f(x); x.div(2); end; f(4)' => 'op_numeric_div',
      'def f(x); x.pow(2); end; f(4)' => 'op_numeric_pow',
      'def f(x); x.gcd(2); end; f(4)' => 'op_numeric_gcd',
      'def f(x); x.lcm(2); end; f(4)' => 'op_numeric_lcm',
      'def f(x); x.ceildiv(2); end; f(4)' => 'op_numeric_ceildiv',
      'def f(x); x.even?; end; f(4)' => 'op_numeric_even',
      'def f(x); x.odd?; end; f(3)' => 'op_numeric_odd',
      'def f(x); x.digits; end; f(123)' => 'op_numeric_digits',
      'Integer.sqrt(9)' => 'op_numeric_sqrt',
      'def f(x); x.bit_length; end; f(4)' => 'op_numeric_bit_length'
    }
    cases.each do |source, expected|
      actual = flags(source) & Chiburu::Features::NUMERIC_EXT_FEATURES
      assert_equal [expected], actual, source
      refute_includes flags(source), 'op_numeric_ext', source
    end
  end


  def test_zero_and_nonzero_are_selected_by_receiver_owner
    cases = {
      '0.zero?' => ['op_integer_zero'],
      '0.0.zero?' => ['op_float_zero'],
      '1.nonzero?' => ['op_integer_nonzero'],
      '1.0.nonzero?' => ['op_float_nonzero']
    }
    cases.each do |source, expected|
      assert_equal expected, flags(source) & Chiburu::Features::NUMERIC_ZERO_FEATURES, source
    end
  end

  def test_unknown_zero_receiver_keeps_both_owner_paths
    assert_equal %w[op_float_zero op_integer_zero], (flags('def f(x); x.zero?; end') & Chiburu::Features::NUMERIC_ZERO_FEATURES).sort
    assert_equal %w[op_float_nonzero op_integer_nonzero], (flags('def f(x); x.nonzero?; end') & Chiburu::Features::NUMERIC_ZERO_FEATURES).sort
  end

  def test_old_numeric_zero_bundles_are_not_emitted
    selected = flags('0.zero?; 1.nonzero?')
    refute_includes selected, 'op_numeric_zero'
    refute_includes selected, 'op_numeric_nonzero'
  end


  def test_unary_sign_is_selected_by_receiver_owner
    cases = {
      '(-3).abs.-@' => ['op_integer_negate'],
      '(-3).abs.+@' => ['op_integer_positive'],
      '(-3.5).abs.-@' => ['op_float_negate'],
      '(-3.5).abs.+@' => ['op_float_positive']
    }
    cases.each do |source, expected|
      assert_equal expected, flags(source) & Chiburu::Features::NUMERIC_UNARY_FEATURES, source
    end
    assert_includes flags('(-3.5).abs.-@'), 'op_float'
  end

  def test_unknown_unary_receiver_keeps_both_owner_paths
    assert_equal %w[op_float_negate op_integer_negate], (flags('def f(x); -x; end') & Chiburu::Features::NUMERIC_UNARY_FEATURES).sort
    assert_equal %w[op_float_positive op_integer_positive], (flags('def f(x); +x; end') & Chiburu::Features::NUMERIC_UNARY_FEATURES).sort
  end

  def test_old_numeric_unary_bundles_are_not_emitted
    selected = flags('-1; +1')
    refute_includes selected, 'op_numeric_negate'
    refute_includes selected, 'op_numeric_positive'
  end

  def test_numeric_conversions_are_selected_by_receiver_owner
    assert_equal ['op_basic_to_i'], flags('1.to_i') & Chiburu::Features::NUMERIC_CONVERSION_FEATURES
    assert_equal ['op_float_to_i'], flags('1.5.to_i') & Chiburu::Features::NUMERIC_CONVERSION_FEATURES
    assert_equal ['op_integer_to_f'], flags('1.to_f') & Chiburu::Features::NUMERIC_CONVERSION_FEATURES
    assert_equal ['op_float_to_f'], flags('1.5.to_f') & Chiburu::Features::NUMERIC_CONVERSION_FEATURES
    assert_includes flags('1.5.to_i'), 'op_float'
    assert_includes flags('1.to_f'), 'op_float'
  end

  def test_unknown_numeric_conversion_receiver_keeps_both_owner_paths
    assert_equal %w[op_basic_to_i op_float_to_i], flags('def f(x); x.to_i; end') & Chiburu::Features::NUMERIC_CONVERSION_FEATURES
    assert_equal %w[op_float_to_f op_integer_to_f], flags('def f(x); x.to_f; end') & Chiburu::Features::NUMERIC_CONVERSION_FEATURES
  end

  def test_old_numeric_bundles_are_not_emitted
    flags = self.flags('def f(x); x.round; end; f(1.2)')
    refute_includes flags, 'op_numeric_api'
    refute_includes flags, 'op_numeric_math'
    refute_includes flags, 'op_numeric_order'
    refute_includes flags, 'op_num_convert'
  end
end
