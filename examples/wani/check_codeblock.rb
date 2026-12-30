# frozen_string_literal: true

require 'tmpdir'
require_relative '../../validation/rack_release'

# Exercise the indented code block production in isolation. The oracle
# runs WANI's complete parser on documents consisting of one such block.
abort 'usage: ruby examples/wani/check_codeblock.rb WANI_LIB [DEPENDENCY_LIB ...]' if ARGV.empty?
paths = ARGV.map { |path| File.realpath(path) }
$LOAD_PATH.unshift(*paths)
require 'wani/core/parser'

samples = ["<a> & \"猫\"", "ab\ncd", "🎉", "alert('something');", "こんにちは\n世界",
           "1\n\n2\n3", "abc\r\ndef", "行\n" * 200]
10.times { |i| samples << "puts #{i} < #{i + 1}\n" * (i + 1) }
oracle = samples.map do |text|
  input = text.lines.map { |line| line.strip.empty? ? line : "    #{line}" }.join
  [input, Wani::Core::Parser.new.parse(input).slides.fetch(0).html]
end

Dir.mktmpdir('wani-codeblock') do |dir|
  file = File.join(dir, 'codeblock.rb')
  File.write(file, <<~'RUBY')
    require 'wani/core/safe_html'
    require 'kramdown'
    require 'kramdown/parser/kramdown'
    require 'kramdown/utils/string_scanner'

    class IndentedCode < Kramdown::Parser::Kramdown
      def parse
        @src = ::Kramdown::Utils::StringScanner.new(adapt_source(source))
        @tree = @root
        parse_codeblock if @src.check(self.class::CODEBLOCK_START)
      end
    end

    Chiburu.export(:render) do |source|
      root, = IndentedCode.parse(source, Kramdown::Options.merge({}))
      Wani::Core::SafeHTML.new.render(root)
    end
  RUBY
  options = JSON.generate(capture: {load_path: paths})
  release = RackRelease.build(file, File.join(dir, 'build'), environment: {'CHIBURU_BUILD_OPTIONS' => options})
  output, status = Open3.capture2e(ENV.fetch('NODE', 'node'), '--input-type=module', '-e', <<~'JS', stdin_data: JSON.generate(oracle), chdir: release)
    import assert from "node:assert/strict";
    import {readFileSync} from "node:fs";
    import {instantiate} from "./app.mjs";
    const {render} = await instantiate(readFileSync("app.wasm"));
    const cases = JSON.parse(readFileSync(0, "utf8"));
    for (const [input, html] of cases) assert.equal(render(input), html);
    console.log(`Matched WANI on ${cases.length} indented code blocks.`);
  JS
  abort output unless status.success?
  puts output
end
