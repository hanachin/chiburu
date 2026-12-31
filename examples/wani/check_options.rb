# frozen_string_literal: true

require 'tmpdir'
require_relative '../../validation/rack_release'

abort 'usage: ruby examples/wani/check_options.rb KRAMDOWN_LIB [DEPENDENCY_LIB ...]' if ARGV.empty?
paths = ARGV.map { |path| File.realpath(path) }
$LOAD_PATH.unshift(*paths)
require 'kramdown'

# Exercise the real Kramdown validator, including key conversion, value
# normalization, and translation of a YAML parse error to Kramdown::Error.
inputs = ["hellip: . . .", "hellip: foo\ndash: abc", "hellip: 雪", "foo: ...",
          "hellip: 42", "hellip: [", "hellip: yes", "hello"]
oracle = inputs.map do |source|
  [source, Kramdown::Options.parse(:typographic_symbols, source)[:hellip].to_s]
rescue Kramdown::Error
  [source, "invalid"]
end

Dir.mktmpdir('wani-options') do |dir|
  file = File.join(dir, 'options.rb')
  File.write(file, <<~'APP')
    require 'chiburu/yaml'
    require 'kramdown'

    Chiburu.export(:option) do |source|
      Kramdown::Options.parse(:typographic_symbols, source)[:hellip].to_s
    rescue Kramdown::Error
      "invalid"
    end
  APP
  options = JSON.generate(capture: {load_path: paths})
  release = RackRelease.build(file, File.join(dir, 'build'), environment: {'CHIBURU_BUILD_OPTIONS' => options})
  output, status = Open3.capture2e(ENV.fetch('NODE', 'node'), '--input-type=module', '-e', <<~'JS', stdin_data: JSON.generate(oracle), chdir: release)
    import assert from 'node:assert/strict';
    import {readFileSync} from 'node:fs';
    import {instantiate} from './app.mjs';
    const {option} = await instantiate(readFileSync('app.wasm'));
    for (const [input, expected] of JSON.parse(readFileSync(0, 'utf8'))) {
      assert.equal(option(input), expected, JSON.stringify(input));
    }
  JS
  abort output unless status.success?
  puts "Matched CRuby on #{oracle.length} Kramdown option values."
end
