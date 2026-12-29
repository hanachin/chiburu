# frozen_string_literal: true

require_relative '../../validation/rack_release'

lib = File.expand_path(ARGV.fetch(0) { abort 'usage: ruby examples/wani/check.rb /path/to/wani/lib' })
require File.join(lib, 'wani/core/safe_html')

# The oracle and both AOT entries load the same unmodified library.
random = Random.new(98)
chars = %q[≒"'😀<ng>& まら].chars + ["\0", "\n", "\r", "\uFEFF"]
inputs = ["", *chars]
100.times { inputs << Array.new(random.rand(160)) { chars.sample(random: random) }.join }
inputs << "日本語を含む <b>test & \"'</b>\n" * 128
oracle = inputs.map { |s| [s, Wani::Core::SafeHTML.escape(s)] }

options = JSON.generate(capture: {load_path: [lib]})
build = ENV.fetch('BUILD_DIR', File.join(__dir__, 'build'))
releases = %w[app rack].map do |name|
  dir = RackRelease.build(File.join(__dir__, "#{name}.rb"), File.expand_path(name, build),
                          environment: {'CHIBURU_BUILD_OPTIONS' => options})
  analysis = JSON.parse(File.read(File.join(dir, '../compiled/manifest.json')))
  sizes = %w[app.wasm app.mjs].map { |file| File.size(File.join(dir, file)) }
  puts "#{name}  Wasm #{sizes.first} B  JS #{sizes.last} B  total #{sizes.sum} B  " \
       "analysis visits #{analysis.fetch('analysis_instruction_visits')}"
  dir
end

output, status = Open3.capture2e(ENV.fetch('NODE', 'node'), File.join(__dir__, 'check.mjs'),
                                *releases, stdin_data: JSON.generate(oracle))
abort output unless status.success?
puts output
