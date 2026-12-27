# frozen_string_literal: true

require 'json'
require 'open3'
require 'rbconfig'

module RackRelease
  ROOT = File.expand_path('..', __dir__).freeze
  class BuildFailed < StandardError; end

  def self.compare_sinatra(name, fields)
    fixture = File.join(__dir__, name)
    gemfile = File.join(ROOT, 'examples/sinatra-blog/Gemfile')
    required = %w[REQUEST_METHOD SCRIPT_NAME PATH_INFO QUERY_STRING SERVER_NAME SERVER_PORT HTTP_HOST]
    production = {'APP_ENV' => 'production', 'RACK_ENV' => 'production'}
    capture = {gemfile: gemfile, environment: production}
    options = JSON.generate(capture: capture, request_fields_utf8: true,
                            required_request_fields: required, request_field_names: required + fields)
    Dir.mktmpdir('chiburu-sinatra-') do |directory|
      expected, errors, status = Open3.capture3(production.merge('BUNDLE_GEMFILE' => gemfile),
        'bundle', 'exec', RbConfig.ruby, File.join(fixture, 'expected.rb'))
      raise "#{expected}#{errors}" unless status.success?

      oracle = File.join(directory, 'expected.json')
      File.write(oracle, expected)
      release = build(File.join(fixture, 'config.ru'), File.join(directory, 'build'),
                      environment: {'CHIBURU_BUILD_OPTIONS' => options, 'CHIBURU_URI_HOST' => '1'})
      system(ENV.fetch('NODE', 'node'), File.join(fixture, 'check.mjs'), release, oracle, exception: true)
    end
  end

  def self.build(source, directory, environment: {})
    options = {
      'APP' => source,
      'BUILD_DIR' => directory,
      'PREPARED' => nil, 'RUBY_BOX' => '1',
      'APP_ENV' => 'production',
      'RACK_ENV' => 'production',
      'CHIBURU_VM_EXPERIMENTS' => '0'
    }.merge(environment)
    output, status = Open3.capture2e(options, 'rake',
                                    'static:release', chdir: ROOT)
    unless status.success?
      compile_log = File.join(directory, 'static', 'compile.log')
      diagnostic = File.exist?(compile_log) ? "#{output}\n#{File.read(compile_log)}" : output
      raise BuildFailed, "#{source}: #{diagnostic.strip}"
    end

    release = File.join(directory, 'static', 'release')
    info = JSON.parse(File.read(File.join(release, 'release.json')))
    unless info.fetch('execution_backend') == 'static-aot' && info.fetch('runtime_files') == %w[app.wasm app.mjs]
      raise "Expected a static AOT release for #{source}"
    end
    release
  end
end
