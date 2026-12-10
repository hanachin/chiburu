# frozen_string_literal: true
# Opt-in cross-Ruby initialization adapter. Preserve SourceLoaderPlan's pinned
# source and all its feature-specific policies. This only identifies exact
# target standard-library files; it never loads a target native extension.
require 'json'
require 'digest'
require_relative '../chiburu/lib/source_loader_plan'

module ChiburuTargetStdlib
  manifest_path = ENV.fetch('CHIBURU_TARGET_STDLIB_MANIFEST')
  root = File.expand_path('..', __dir__)
  MANIFEST = JSON.parse(File.read(manifest_path)).fetch('files').to_h do |row|
    path = File.realpath(File.expand_path(row.fetch('file'), root))
    [path, row.freeze]
  end.freeze
  ENV['CHIBURU_TARGET_STDLIB_MANIFEST_SHA256'] = Digest::SHA256.file(manifest_path).hexdigest
  ENV['CHIBURU_TARGET_STDLIB_ADAPTER_SHA256'] = Digest::SHA256.file(__FILE__).hexdigest

  private

  def target_standard_file?(path, kind)
    real = File.realpath(path)
    row = MANIFEST[real]
    return false unless row && row.fetch('kind') == kind
    raise ArgumentError, "target stdlib digest mismatch: #{real}" unless Digest::SHA256.file(real).hexdigest == row.fetch('sha256')
    true
  end

  def standard_library_source_path?(path)
    target_standard_file?(path, 'ruby') || super
  end

  def standard_library_native_path?(path)
    target_standard_file?(path, 'native') || super
  end
end
ChiburuPrototype::SourceLoaderPlan.prepend(ChiburuTargetStdlib)
