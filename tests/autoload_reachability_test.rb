# frozen_string_literal: true
require 'json'
require 'fileutils'
require 'minitest/autorun'
require 'open3'
require 'rbconfig'
require 'tmpdir'

class AutoloadReachabilityTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)

  def setup
    @dir = Dir.mktmpdir('autoload-test-')
    @build = File.join(@dir, 'build')
    @entry = File.join(@dir, 'app.rb')
    File.write(File.join(@dir, 'chosen.rb'), <<~RUBY_SOURCE)
      module Features
        raise 'constant reported as defined during its own autoload' if const_defined?(:Chosen, false)
        module Chosen
          TEXT = 'chosen'
        end
      end
    RUBY_SOURCE
    File.write(File.join(@dir, 'unused.rb'), "raise 'unused autoload executed'\n")
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def write_app(response)
    File.write(@entry, <<~RUBY_SOURCE)
      module Features
        autoload :Chosen, 'chosen'
        autoload :Unused, 'unused'
        raise 'symbol lookup lost autoload' unless const_defined?(:Unused)
        raise 'string lookup lost autoload' unless const_defined?('Unused', false)
        raise 'qualified lookup lost autoload' unless Object.const_defined?('Features::Unused')
        raise 'unexpected receiver' unless deprecate_constant(:Unused).equal?(self)
        raise 'absent constant' if const_defined?(:Missing)
        raise 'absent qualified constant' if Object.const_defined?('Features::Missing')
        begin
          deprecate_constant :Missing
          raise 'accepted undefined constant'
        rescue NameError
        end
      end
      class App
        def call(env)
          [200, {}, [#{response}]]
        end
        def never_called
          Features::Unused
        end
      end
      Chiburu.run App.new
    RUBY_SOURCE
  end

  def build(target, **capture)
    env = {'APP' => @entry, 'BUILD_DIR' => @build, 'PREPARED' => nil, 'CHIBURU_VM_EXPERIMENTS' => '0',
           'CHIBURU_BUILD_OPTIONS' => JSON.generate(capture: {load_path: [@dir]}.merge(capture))}
    Open3.capture2e(env, RbConfig.ruby, '-rrake', '-e', 'Rake.application.run', '--', target, chdir: ROOT)
  end

  def assert_loaded(names)
    data = JSON.parse(File.read(File.join(@build, 'application.json'))).dig('snapshot', 'source_loader')
    fired = data.fetch('events').select { |row| row['kind'] == 'autoload_fire' }
    assert_equal names, fired.map { |row| row.fetch('constant') }
    assert_includes data.fetch('autoloads').map { |row| row.fetch('name') }, 'Unused'
  end

  def test_only_a_reachable_pending_read_prevents_static_compilation
    write_app("'none'")
    log, result = build('static:compile')
    assert result.success?, log
    assert_loaded([])

    write_app("env['PATH_INFO'] == '/show' ? Features::Chosen::TEXT : 'none'")
    _, result = build('static:compile')
    refute result.success?
    assert_includes File.read(File.join(@build, 'static/compile.log')),
                    'constant may require autoload: Features::Chosen (chosen)'

    log, result = build('static:release', preload_constants: ['::Features::Chosen::TEXT', 'Features::Chosen'])
    assert result.success?, log
    assert_loaded(['Chosen'])
    release = File.join(@build, 'static/release')
    assert_equal 'static-aot', JSON.parse(File.read(File.join(release, 'release.json'))).fetch('execution_backend')
    script = <<~JS
      import assert from 'node:assert/strict';
      import {readFileSync} from 'node:fs';
      import {pathToFileURL} from 'node:url';
      const base = process.argv[1];
      const {instantiate} = await import(pathToFileURL(base + '/app.mjs'));
      const app = await instantiate(readFileSync(base + '/app.wasm'));
      for (const [path, expected] of [['/', 'none'], ['/show', 'chosen'], ['/', 'none']]) {
        const response = await app.call({PATH_INFO: path});
        assert.equal(response.status, 200);
        assert.equal(new TextDecoder().decode(response.body), expected);
      }
    JS
    log, result = Open3.capture2e(ENV.fetch('NODE', 'node'), '--input-type=module', '-e', script, release)
    assert result.success?, log
  end

  def test_unconstrained_reflective_read_does_not_preload_candidates
    write_app("Features.const_get(env['QUERY_STRING'], false).to_s")
    _, result = build('static:compile')
    refute result.success?
    assert_loaded([])
  end

  def test_presence_check_resolves_intermediate_namespace
    write_app("'none'")
    File.write(@entry, File.read(@entry).sub('Chiburu.run', "raise 'missing constant' unless Features.const_defined?('Chosen::TEXT', false)\nChiburu.run"))
    log, result = build(File.join(@build, 'application.json'))
    assert result.success?, log
    assert_loaded(['Chosen'])
  end

  def test_missing_or_malformed_selection_fails_capture
    write_app("'none'")
    target = File.join(@build, 'application.json')
    {['Features::Missing'] => 'preloaded constant is missing', ['Features::Chosen::TEXT::Bad'] => 'invalid namespace',
     'Features::Chosen' => 'expects an array', ['x + y'] => 'expects an array'}.each do |selection, expected|
      log, result = build(target, preload_constants: selection)
      refute result.success?
      assert_includes log, expected
    end
  end
end
