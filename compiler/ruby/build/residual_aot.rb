# frozen_string_literal: true
# Explicit compile-time backend selection. Every request runs the emitted AOT
# functions; this entry does not execute requests or consult comparison data.
require 'json'
require 'fileutils'
require 'digest'
require_relative '../host/compiler_entry'
require_relative '../capture/core_build_artifact'
source, core, output = ARGV
abort 'usage: residual_aot.rb INITIALIZED.json CORE.json OUTPUT_DIR' unless source && core && output && ARGV.size==3
root=File.expand_path('..',__dir__)
source=File.expand_path(source);core=File.expand_path(core);output=File.expand_path(output)
FileUtils.mkdir_p(output)
payload=JSON.parse(File.read(source))
program=ChiburuPrototype::RubyIR::Program.new(payload.fetch('snapshot'))
store=ChiburuPrototype::RubyIR::CoreBuildArtifact::Store.new(JSON.parse(File.read(core)),mrbc:ENV.fetch('MRBC'))
ENV['CHIBURU_RBS_FILES']=JSON.generate(%w[host.rbs application.rbs facades-analysis.rbs].map{|n|File.join(root,'host/generated',n)})
wat,manifest=ChiburuPrototype::RubyIR::CoreBuildArtifact.within(store) do
  ChiburuWIT.compile_prepared(program,release:true)
end
manifest['compilation_input']={
  'file'=>source,'sha256'=>Digest::SHA256.file(source).hexdigest,
  'core_sha256'=>Digest::SHA256.file(core).hexdigest,
  'backend'=>'residual-full-direct-aot','request_execution_used'=>false,
  'request_profiles_used'=>false,'reference_outputs_used'=>false,
  'runtime_value_model'=>'general Ruby values, compiled loops and dispatch',
  'static_scalar_backend'=>false
}
# Publish only once lowering and its final native/root checks complete.
File.binwrite(File.join(output,'app.wat.tmp'),wat.to_s)
File.write(File.join(output,'manifest.json.tmp'),JSON.pretty_generate(manifest)+"\n")
File.rename(File.join(output,'app.wat.tmp'),File.join(output,'app.wat'))
File.rename(File.join(output,'manifest.json.tmp'),File.join(output,'manifest.json'))
puts JSON.generate(passed:true,wat_bytes:File.size(File.join(output,'app.wat')),
  backend:'residual-full-direct-aot',removed_bodies:manifest.dig('body_release','removed_irep_body_count'))
