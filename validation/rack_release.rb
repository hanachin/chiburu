# frozen_string_literal: true

require 'json'
require 'open3'
require 'rbconfig'

module RackRelease
  ROOT = File.expand_path('..', __dir__).freeze
  class BuildFailed < StandardError; end

  def self.build(source, directory, environment: {})
    options = {
      'APP' => source,
      'BUILD_DIR' => directory,
      'PREPARED' => nil,
      'APP_ENV' => 'production',
      'RACK_ENV' => 'production',
      'CHIBURU_VM_EXPERIMENTS' => '0'
    }.merge(environment)
    output, status = Open3.capture2e(options, RbConfig.ruby, '-rrake', '-e', 'Rake.application.run', '--',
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
