# frozen_string_literal: true
require 'minitest/autorun'
require 'open3'
require_relative '../lib/chiburu/focus_build'

class FocusReachabilityTest < Minitest::Test
  def analyze(continuation, class_name: 'Probe', method_owner: 1, override_type_test: false, native_duplicate: false)
    source = <<~RUBY
      class #{class_name}
        def focus; nil; end
        def [](index); 'index'; end
        def ===(value); 'case'; end
        def to_a; ['array']; end
        def unused; [].grep(1); end
        def size; 7; end
        #{'def is_a?(klass); false; end' if override_type_test}
      end
      probe = #{class_name}.new
      probe.focus
      #{continuation}
    RUBY
    bytes, error, status = Open3.capture3(ENV.fetch('MRBC', 'mrbc'), '-o-', '-', stdin_data: source)
    raise error unless status.success?
    bytes = bytes.b
    rite = Chiburu::Rite.new(bytes)
    top = rite.records[0]
    focus_call = rite.send(:calls_for, top).find { |call| call[:method] == 'focus' }
    # Resolve the call PC from the top-level symbol operand, not record order.
    symbols = rite.send(:tables, top)[:symbols]
    call = rite.send(:instructions_for, top).find do |ins|
      ins[:name].start_with?('SEND') && symbols[bytes.getbyte(ins[:pc] + 2)] == 'focus'
    end
    refute_nil focus_call
    refute_nil call
    cut = call[:pc] + Chiburu::LENGTHS[bytes.getbyte(call[:pc])] - top[:code]
    names = %w[focus [] === to_a unused size]
    names << 'is_a?' if override_type_test
    assert_equal names.size + 2, rite.records.size
    fields = [[0,0,0,2], [0,0,1,cut], [0,0,3,0], [0,0,4,bytes.getbyte(call[:pc]+1)]]
    18.times { |f| fields << [2,0,f,f == 3 ? FocusReachability.hash_name(class_name) : 0] }
    names.each_with_index do |name, i|
      hash = FocusReachability.hash_name(name)
      [0,hash,i+2,method_owner,0,hash,method_owner].each_with_index { |value, f| fields << [1,i,f,value] }
    end
    if native_duplicate
      hash = FocusReachability.hash_name('to_a')
      [0, hash, 5, 0x4002, 0, hash, 0x4002].each_with_index { |value, field| fields << [1, names.size, field, value] }
    end
    report = FocusReachability.run(bytes, fields, File.expand_path('../runtime', __dir__))[:report]
    assert_empty report[:blockers]
    return report[:rows].select { |row| row[:retained] && row[:name] == 'to_a' }.map { |row| row[:owner] } if native_duplicate
    report[:rows].select { |row| row[:retained] }.map { |row| row[:name] }
  end

  def test_primitive_calls_do_not_keep_unrelated_methods_or_unused_core
    retained = analyze('[1][0]; Integer === 1')
    %w[[] === to_a unused].each { |name| refute_includes retained, name }
  end

  def test_unknown_index_receiver_keeps_user_override
    assert_includes analyze('probe[0]'), '[]'
  end

  def test_regexp_class_name_has_no_special_exemption
    assert_includes analyze('probe === 1', class_name: 'Regexp'), '==='
    assert_includes analyze('probe.to_a', class_name: 'MatchData'), 'to_a'
  end

  def test_splat_keeps_conversion_callback
    assert_includes analyze('[*probe]'), 'to_a'
  end

  def test_primitive_receiver_keeps_object_fallback
    assert_includes analyze('Integer === 1', method_owner: 0), '==='
  end

  def test_array_guard_limits_size_dispatch
    refute_includes analyze('result = [1]; if result.is_a?(Array); result.size; end'), 'size'
    assert_includes analyze('probe.size'), 'size'
  end

  def test_proven_dead_else_does_not_root_unknown_index
    refute_includes analyze('result = [1]; if result.is_a?(Array); result.size; else; probe[0]; end'), '[]'
    assert_includes analyze('result = probe; if result.is_a?(Array); result.size; else; probe[0]; end'), '[]'
  end

  def test_ensure_access_is_not_treated_as_dead
    assert_includes analyze('begin; [1].size; ensure; probe[0]; end'), '[]'
  end

  def test_type_test_override_disables_dead_else_pruning
    assert_includes analyze('result = [1]; if result.is_a?(Array); result.size; else; probe[0]; end', override_type_test: true), '[]'
  end

  def test_known_user_receiver_excludes_unrelated_native_method
    assert_equal [1], analyze('::Probe.new.to_a', native_duplicate: true)
    assert_equal [1, 0x4002], analyze('probe.to_a', native_duplicate: true)
  end
end
