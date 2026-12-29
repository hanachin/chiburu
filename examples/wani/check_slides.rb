# frozen_string_literal: true

require 'tmpdir'
require_relative '../../validation/rack_release'

# Run the stages before Markdown rendering against the installed WANI sources.
benchmark = ARGV.delete('--bench')
abort 'usage: ruby examples/wani/check_slides.rb [--bench] WANI_LIB [DEPENDENCY_LIB ...]' if ARGV.empty?
paths = ARGV.map { |path| File.realpath(path) }
$LOAD_PATH.unshift(*paths)
require 'wani/core/parser'

lines = ["\n", "a\n", "---\n", " ---   \n", "##\n", "🍣\n", "<!--\n", "-->\n",
         "```rb\n", "```\n", "````\n", "~~~\n", "  ~~~~\n", "~~\n", "   ~~~~~\n"]
random = Random.new(917)
inputs = ["", *lines]
300.times { inputs << Array.new(random.rand(1..14)) { lines.sample(random: random) }.join }
# Exercise both the success and error paths of WANI's JSON front matter.
['{}', '{"time_limit":0}', '{"time_limit":12}', '{"time_limit":-1}', '{"time_limit":"1"}',
 '{"time_limit":null}', '{"time_limit":true}', '{"title":"猫","tags":["🍙"]}', '[]',
 'null', '42', '{invalid}', "{\n\n}"].each do |json|
  text = "---\n#{json}\n---\nfirst\n---\n~~~\n---\n"
  inputs.push(text, "\uFEFF" + text.gsub("\n", "\r\n"))
end
inputs.concat(["---\n{}", "---\n{}\n---", "---\n{}\n---\n---\n", " ---\n{}\n---\n# Test",
               "---\n---\n", "\uFEFF\r\nこんにちは\r\n", "a\r\nb\r\n---\r\n🍣\r\n"])

def split_slides(text)
  parser = Wani::Core::Parser.new
  lines = text.delete_prefix("\uFEFF").gsub("\r\n", "\n").lines
  config, lines = parser.send(:front_matter, lines)
  diagnostics = []
  slides = parser.send(:split_slides, lines, diagnostics)
  JSON.generate([config, slides, diagnostics.length])
end

oracle = inputs.map do |text|
  [text, JSON.parse(split_slides(text))]
rescue Wani::Core::Parser::Error
  [text, nil]
end

build = File.expand_path('slides', ENV.fetch('BUILD_DIR', File.join(__dir__, 'build')))
options = JSON.generate(capture: {load_path: paths})
release = Dir.mktmpdir('wani-slides') do |dir|
  file = File.join(dir, 'slides.rb')
  File.write(file, <<~'RUBY')
    require 'wani/core/parser'
    Chiburu.export(:groups) do |input|
      parser = Wani::Core::Parser.new
      lines = input.delete_prefix("\uFEFF").gsub("\r\n", "\n").lines
      config, lines = parser.send(:front_matter, lines)
      diagnostics = []
      chunks = parser.send(:split_slides, lines, diagnostics)
      JSON.generate([config, chunks, diagnostics.length])
    end
  RUBY
  RackRelease.build(file, build, environment: {'CHIBURU_BUILD_OPTIONS' => options})
end

info = JSON.parse(File.read(File.join(release, 'release.json')))
files = info.fetch('runtime_files') | info.fetch('deferred_files')
sizes = files.to_h { |file| [file, File.size(File.join(release, file))] }
puts "#{sizes.map { |file, size| "#{file} #{size} B" }.join('  ')}  total #{sizes.values.sum} B"

# Include normalization, both parser stages and JSON generation in each sample.
# Keep compilation, module loading and validation outside the timed loops.
samples = benchmark ? [1, 10, 50] : []
measurements = samples.map do |count|
  input = count.times.map { |i| "# Title #{i}\n\n本文 #{i}🍣\n~~~ruby\na = 1\n---\n~~~\n" }.join("---\n")
  20.times { split_slides(input) }
  times = 11.times.map do
    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    20.times { split_slides(input) }
    (Process.clock_gettime(Process::CLOCK_MONOTONIC) - start) * 1000 / 20
  end
  [count, input, JSON.parse(split_slides(input)), times.sort[5]]
end

data = JSON.generate([oracle, measurements])
output, status = Open3.capture2e(ENV.fetch('NODE', 'node'), '--input-type=module', '-e', <<~'JS', stdin_data: data, chdir: release)
  import assert from "node:assert/strict";
  import {readFileSync} from "node:fs";
  import {instantiate} from "./app.mjs";
  const {groups} = await instantiate(readFileSync("app.wasm"));
  const [cases, measurements] = JSON.parse(readFileSync(0, "utf8"));
  for (const [text, expected] of cases) {
    if (expected === null) assert.throws(() => groups(text), /Ruby exception/, text);
    else assert.deepEqual(JSON.parse(groups(text)), expected, text);
  }
  console.log(`Matched CRuby on ${cases.length} inputs.`);
  for (const [count, text, expected, ruby] of measurements) {
    assert.deepEqual(JSON.parse(groups(text)), expected);
    for (let i = 0; i < 20; i++) groups(text);
    const times = Array.from({length: 11}, () => {
      const start = performance.now();
      for (let i = 0; i < 20; i++) groups(text);
      return (performance.now() - start) / 20;
    });
    const wasm = times.sort((a, b) => a - b)[5];
    console.log(`${count} slides  ${Buffer.byteLength(text)} B  CRuby ${ruby.toFixed(3)} ms  Node + Wasm ${wasm.toFixed(3)} ms`);
  }
JS
abort output unless status.success?
puts output
