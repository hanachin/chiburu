require 'minitest/autorun'
require 'tmpdir'
require 'open3'
require_relative '../lib/chiburu/static_regexp'
class StaticRegexpTest < Minitest::Test
  def bytecode(source)
    Dir.mktmpdir do |dir|
      File.write("#{dir}/test.rb", source)
      _, error, status = Open3.capture3(ENV.fetch('MRBC'), '-o', "#{dir}/test.mrb", "#{dir}/test.rb")
      assert status.success?, error
      File.binread("#{dir}/test.mrb")
    end
  end
  def test_literals_in_nested_records_and_deduplication
    entries = Chiburu::StaticRegexp.compile(bytecode('def f; /あ(b)?/i; end; /あ(b)?/i; /[[:digit:]]+/'))
    assert_equal ['あ(b)?', '[[:digit:]]+'].sort, entries.map { |entry| entry['source'] }.sort
    assert entries.all? { |entry| entry['jsFlags'].include?('d') }
  end
  def test_unrelated_compile_is_not_a_regexp
    assert_empty Chiburu::StaticRegexp.extract(bytecode('Example.compile("abc", "")'))
  end
  def test_interpolation_rejected
    assert_raises(ArgumentError) { Chiburu::StaticRegexp.compile(bytecode('/a#{1}/')) }
  end
  def test_dynamic_construction_is_an_explicit_build_mode
    bytes = bytecode('Regexp.new("a" + "b"); /a#{1}/; /static/i')
    assert Chiburu::StaticRegexp.dynamic?(bytes)
    assert_equal ['static'], Chiburu::StaticRegexp.compile(bytes, dynamic: true).map { |row| row['source'] }
    source = Chiburu::StaticRegexp.ruby_source([], required: true, dynamic: true)
    assert_includes source, "Host.read('regexp://pattern'"
    assert_includes Chiburu::StaticRegexp.worker_source([], dynamic: true), 'dynamicRegexpHost'
  end
  def test_empty_registry_has_no_runtime_dependency
    assert_equal '', Chiburu::StaticRegexp.ruby_source([])
    assert_equal "export default undefined;\n", Chiburu::StaticRegexp.worker_source([])
    assert_empty Chiburu::StaticRegexp.compile(bytecode('42'))
  end
  def test_runtime_compiler_selection_uses_executable_string_loads
    assert Chiburu::StaticRegexp.runtime_compiler?(bytecode('Host.read("regexp://pattern", ["a", 0])'))
    refute Chiburu::StaticRegexp.runtime_compiler?(bytecode('Host.read("regexp://match", [0, "a", 0])'))
  end

  def test_generated_registry_escapes_ruby_interpolation
    entries = [{'source' => '\#{raise "unsafe"}', 'flags' => '', 'pattern' => 'x', 'jsFlags' => 'dg'}]
    ruby = Chiburu::StaticRegexp.ruby_source(entries)
    assert_includes ruby, entries[0]['source'].dump
    assert_includes ruby, 'Regexp.new(0, source, 0)'
    worker = Chiburu::StaticRegexp.worker_source(entries)
    assert_includes worker, "../regexp-host.mjs"
    refute_includes worker, 'oniguruma'
  end

  def test_generated_options_are_precomputed
    entries = [{'source' => 'abc', 'flags' => 'imx'}]
    assert_includes Chiburu::StaticRegexp.ruby_source(entries), 'Regexp.new(0, source, 7)'
  end

  def test_last_match_reads_do_not_register_dynamic_patterns
    bytes = bytecode('Regexp.last_match; Regexp.last_match(1)')
    assert_empty Chiburu::StaticRegexp.compile(bytes)
    assert Chiburu::StaticRegexp.required?(bytes)
    assert_includes Chiburu::StaticRegexp.ruby_source([], required: true), 'def self.last_match'
  end

end
