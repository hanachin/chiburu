# frozen_string_literal: true
require 'minitest/autorun'
require 'open3'
require 'tmpdir'
require_relative '../lib/chiburu/host_backends'
class HostBackendsTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)
  def bytecode(source)
    bytes, error, status = Open3.capture3(ENV.fetch('MRBC', 'mrbc'), '-o-', '-', stdin_data: source)
    raise error unless status.success?
    bytes
  end
  def select(source) = Chiburu::HostBackends.new(ROOT).selection(bytecode(source))
  def test_literal_urls_select_only_used_backends
    result = select('unused = "json://text"; Host.read("json://value", "1")')
    assert_equal ['json://value'], result[:urls]
    assert_equal 'selected', result[:mode]
  end
  def test_mutable_local_url_is_not_treated_as_a_fresh_literal
    result = select('url="json://value"; url.replace("json://text"); Host.read(url, 1)')
    assert_equal 'conservative', result[:mode]
    assert_includes result[:urls], 'json://text'
  end
  def test_nested_calls_keep_both_fresh_urls
    assert_equal ['json://text', 'json://value'], select('Host.read("json://text", Host.read("json://value", "1"))')[:urls]
  end
  def test_delete_literal_selects_backend
    assert_equal ['d1://sql'], select('Host.delete("d1://sql", {sql: "DELETE FROM articles"})')[:urls]
  end
  def test_unknown_url_retains_all_and_reports
    result = select('Host.read(Object.new.to_s, "1")')
    assert_equal 'conservative', result[:mode]
    assert_includes result[:urls], 'json://text'
  end
  def test_missing_literal_is_an_error
    assert_raises(ArgumentError) { select('Host.read("missing://value")') }
  end
  def test_ordinary_read_does_not_select_host
    assert_empty select('"x".read("json://text")')[:urls]
  end
  def test_new_file_is_discovered_and_copied_with_its_helper
    Dir.mktmpdir do |root|
      FileUtils.cp_r(File.join(ROOT, 'sig'), root)
      FileUtils.mkdir_p(File.join(root, 'host', 'example'))
      File.write(File.join(root, 'host/example/value.mjs'), "import {value} from './_helper.mjs'; export const read=()=>value;\n")
      File.write(File.join(root, 'host/example/_helper.mjs'), 'export const value=42;')
      backend = Chiburu::HostBackends.new(root)
      assert_equal ['example://value'], backend.available.keys
      selected = backend.selection(bytecode('Host.read("example://value")'))
      assert_equal ['example://value'], selected[:urls]
      File.write(File.join(root, 'worker.mjs'), "import backends from './host/registry.mjs'; export default backends;")
      dest = File.join(root, 'out')
      files = backend.copy_graph('worker.mjs', dest, {'host/registry.mjs'=>backend.registry(selected[:urls])})
      assert_includes files, 'host/example/_helper.mjs'
    end
  end

  def test_worker_rebuild_preserves_cli_target
    Dir.mktmpdir do |root|
      FileUtils.cp_r(File.join(ROOT, 'sig'), root)
      FileUtils.mkdir_p(File.join(root, 'app'))
      FileUtils.mkdir_p(File.join(root, 'dist/cli'))
      File.binwrite(File.join(root, 'app/app.mrb'), bytecode('1'))
      File.write(File.join(root, 'worker.mjs'), 'export default {};')
      File.write(File.join(root, 'dist/cli/app'), 'native binary sentinel')
      File.write(File.join(root, 'dist/stale.mjs'), 'stale')
      Chiburu::HostBackends.new(root).build
      assert_equal 'native binary sentinel', File.read(File.join(root, 'dist/cli/app'))
      refute File.exist?(File.join(root, 'dist/stale.mjs'))
      assert File.exist?(File.join(root, 'dist/worker.mjs'))
    end
  end
end
