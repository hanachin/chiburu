# frozen_string_literal: true

require 'json'
require_relative '../../validation/rack_release'
require 'optparse'

benchmark = false
slides = nil
options = OptionParser.new do |opt|
  opt.banner = 'Usage: ruby examples/wani/check_render.rb [--bench] [--slides FILE] WANI_LIB [DEPENDENCY_LIB ...]'
  opt.on('--bench') { benchmark = true }
  opt.on('--slides FILE') { |path| slides = File.read(path, encoding: 'UTF-8') }
end
options.parse!
abort options.to_s if ARGV.empty?
paths = ARGV.map { |path| File.realpath(path) }
$LOAD_PATH.unshift(*paths)
require 'wani/core/parser'
require 'rouge'

# Use the full gem on CRuby. Only the browser build restricts lexer discovery.
build = File.expand_path('render', ENV.fetch('BUILD_DIR', File.join(__dir__, 'build')))
options = JSON.generate(capture: {load_path: [File.join(__dir__, 'browser'), *paths]})
release = RackRelease.build(File.join(__dir__, 'render.rb'), build, environment: {'CHIBURU_BUILD_OPTIONS' => options})
sizes = %w[app.wasm app.mjs].to_h { |file| [file, File.size(File.join(release, file))] }
puts "#{sizes.map { |file, size| "#{file} #{size} B" }.join('  ')}  total #{sizes.values.sum} B"

def render(markdown)
  JSON.generate(Wani::Core::Parser.new.parse(markdown).to_h)
end

inputs = [
  '', "# Title\n\n**hello** & *world*\n", "\uFEFF# こんにちは\r\n\r\n🐈\r\n---\r\n# 2\r\n",
  "---\n{\"time_limit\": 2.5}\n---\n# Timer", "---\n{\"time_limit\": -1}\n---\n# Timer",
  "---\n{invalid}\n---\n# Header", "---\n{}", "A\n\n---\n\n---\n\nB",
  "# Table\n\n| **Name** | Size |\n| --- | ---: |\n| File | 1 |\n",
  "a[^x]\n\n[^x]: a note", "A &amp; B &#124; &#x1f600;", "a &lt; &#x27; <strong>x</strong>",
  "[foo][x]\n\n[x]: https://example.org \"Title\"", "### heading\n\n**強調**と*斜体*、`コード`。",
  %Q[{::options html_to_native="true" /}\n\nX <code>&amp;&#x1f600;&bogus;</code> <b>text</b> <a href="x">x</a>],
  "- [ ] example\n- [x] finish\n", "> a\n> b\n", "~~deleted~~", '![bg left Dog](x.png)',
  "[link](https://example.org/?a=1&b=2)", "![unsafe](javascript:alert%281%29)",
  "<script>alert(1)</script>\n\n<img src=x onerror=alert(1)>",
  "# One\n\nbody\n\n<!-- notes: **spoken** -->\n\n<!-- page-footnote: foot -->\n",
  "```\n---\n```\n---\nsecond"
]
{
  css: "h1 {color: red;}", diff: "+hello\n-world", html: "<h2>日本語</h2>",
  javascript: "const a = 42; console.log(a);", json: '{"ok":true}', jsx: "const h = <h1>hello</h1>",
  markdown: "# Heading\n\n*a*", plaintext: "123 & <hello>", python: "def hi():\n    print('Hi')",
  ruby: 'puts "Hello, #{name}"', shell: 'echo "$FOO"', sql: "select 1 from a;",
  tsx: "const element = <h1 />;", typescript: "const n: number = 0;", xml: '<x k="v" />',
  yaml: "foo: bar", other: "<b>unknown</b>"
}.each { |lang, code| inputs << "```#{lang}\n#{code}\n```\n" }
inputs << slides if slides
oracle = inputs.map do |markdown|
  [markdown, JSON.parse(render(markdown))]
rescue Wani::Core::Parser::Error
  [markdown, nil]
end

# Include parsing, highlighting and JSON serialization. Exclude validation and startup.
if benchmark
  sample = slides || 10.times.map { |i| "# Title #{i}\n\n**本文** 🍣\n" }.join("---\n")
  3.times { render(sample) }
  median = 9.times.map do
    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    render(sample)
    (Process.clock_gettime(Process::CLOCK_MONOTONIC) - start) * 1_000
  end.sort[4]
end

data = JSON.generate([oracle, sample, median])
output, status = Open3.capture2e(ENV.fetch('NODE', 'node'), '--input-type=module', '-e', <<~'JS', stdin_data: data, chdir: release)
  import assert from 'node:assert/strict';
  import {readFileSync} from 'node:fs';
  import {instantiate} from './app.mjs';
  const {render} = await instantiate(readFileSync('app.wasm'));
  const [cases, sample, ruby] = JSON.parse(readFileSync(0, 'utf8'));
  for (const [markdown, expected] of cases) {
    if (expected === null) {
      assert.throws(() => render(markdown), /uncaught Ruby exception/, markdown);
    } else {
      assert.deepEqual(JSON.parse(render(markdown)), expected, markdown);
    }
  }
  console.log(`Matched CRuby on ${cases.length} inputs.`);
  if (sample !== null) {
    for (let i = 0; i < 3; i++) render(sample);
    const times = Array.from({length: 9}, () => {
      const start = performance.now();
      render(sample);
      return performance.now() - start;
    });
    const wasm = times.sort((a, b) => a - b)[4];
    console.log(`${JSON.parse(render(sample)).slides.length} slides, median: CRuby ${ruby.toFixed(2)} ms, Wasm + JS ${wasm.toFixed(2)} ms`);
  }
JS
abort output unless status.success?
puts output
