# frozen_string_literal: true
require 'minitest/autorun'
require 'tmpdir'
require_relative '../lib/chiburu/tasks'
require_relative '../lib/chiburu/mruby_probe'

class MrubyProbeTest < Minitest::Test
  def inventory(source)
    Dir.mktmpdir do |root|
      FileUtils.mkdir_p(File.join(root, 'test/t'))
      File.write(File.join(root, 'test/t/syntax.rb'), source)
      previous = ENV['MRUBY_SOURCE']
      begin
        ENV['MRUBY_SOURCE'] = root
        yield Chiburu::MrubyProbe.new(root).inventory
      ensure
        ENV['MRUBY_SOURCE'] = previous
      end
    end
  end

  def test_mruby_only_final_syntax_keeps_original_assertions
    first = "assert('__LINE__') do\n  assert_equal 2, __LINE__\nend\n"
    last = "assert('&nil') do\n  def m(&nil); end\n  assert_raise(ArgumentError) { m {} }\nend\n"
    inventory(first + "\n" + last) do |rows|
      assert_equal 2, rows.size
      assert_equal [1, 5], rows.map { |r| r[:line] }
      assert_equal ['not_run', 'not_run'], rows.map { |r| r[:status] }
      assert_equal first.chomp, rows[0][:wrapper]
      assert_equal last, rows[1][:wrapper]
      assert_equal [], rows[1][:unsupported_helpers]
      refute_empty rows[1][:parse_errors]
    end
  end

  def test_syntax_recovery_does_not_ignore_a_damaged_prefix
    inventory("assert('bad') do\n  a = )\nend\nassert('last') do\n  assert_equal 1, 1\nend\n") do |rows|
      assert rows.all? { |r| r[:status] == 'parse_error' }
    end
  end

  def test_assertions_reject_false_results_and_evaluate_blocks_once
    probe = Object.new
    probe.singleton_class.class_eval(Chiburu::MrubyProbe::HARNESS + Chiburu::MrubyProbe::OBJECT_HARNESS)
    calls = 0
    probe.assert_equal(42, 'diagnostic') { calls += 1; 42 }
    assert_equal 1, calls
    assert_raises(RuntimeError) { probe.assert_equal(42) { 41 } }
    probe.assert_true(true, 'diagnostic')
    assert_raises(RuntimeError) { probe.assert_true(false, 'diagnostic') }
    assert_raises(ArgumentError) { probe.assert_nothing_raised { raise ArgumentError } }
  end
  def test_glob_character_classes_match_reference_contract
    harness=Object.new
    harness.instance_eval(Chiburu::MrubyProbe::HARNESS+Chiburu::MrubyProbe::OBJECT_HARNESS)
    cases=[['[+-][0-9][0-9]', '+09'], ['[+-][0-9][0-9]', '+xx'], ['[!a-c]', 'z'], ['[^a-c]', 'b'], ['a*[0-9]?', 'abc7x'], ['*[a-z]', 'xyz'], ['[abc]', '['], ['*x', '*xx']]
    cases.each do |pattern,value|
      assert_equal File.fnmatch?(pattern,value,File::FNM_EXTGLOB|File::FNM_DOTMATCH), harness.probe_glob(pattern,value), [pattern,value].inspect
    end
  end

end
