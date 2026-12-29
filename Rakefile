# frozen_string_literal: true

# Ruby decides whether to isolate class definitions at process startup.
if ENV['APP'] && !ENV['PREPARED'] && File.basename($0) == 'rake' &&
   ENV['RUBY_BOX'] != '1' && defined?(Ruby::Box) && !Ruby::Box.enabled?
  exec({'RUBY_BOX'=>'1'}, RbConfig.ruby, $0, *ARGV)
end

require_relative 'build/native_static_pipeline'

root = File.expand_path(ENV.fetch('CHIBURU_SOURCE', 'compiler/ruby'), __dir__)
directory = File.expand_path(ENV.fetch('BUILD_DIR', 'build/output'), __dir__)
editing = Rake.application.top_level_tasks == ['static:edit']
ENV.delete('CHIBURU_EDIT_SESSION')
if editing
  ENV['CHIBURU_EDIT_SESSION'] = '1'
  directory = File.join(directory, 'incremental')
end
if ENV['APP'] && !ENV['APP'].empty? && !ENV['PREPARED']
  require File.join(root, 'build/pipeline')
  upstream = ChiburuBuild::Pipeline.new(root: root, environment: ENV.to_h.merge('BUILD_DIR' => directory))
  upstream.install
end
ChiburuBuild::NativeStaticPipeline.install(
  root: root, directory: directory,
  prepared: ENV['PREPARED'] || upstream&.paths&.fetch('prepared') || File.join(directory, 'prepared.json'),
  core: ENV['CHIBURU_CORE'] || upstream&.paths&.fetch('core'),
  provider_sources: upstream&.source_files || [], upstream: upstream
)
import 'validation/regressions.rake', 'validation/cloudflare.rake', 'validation/tlc.rake'
task default: 'static:build'
