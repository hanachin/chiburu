# frozen_string_literal: true

require 'tmpdir'
require_relative '../../validation/rack_release'

# Run Kramdown's recursive block parser without the span pass. Check the
# entire tree, including text that falls through the selected productions,
# or feed that same tree to WANI's real recursive renderer.
html = ARGV.first == '--html'
ARGV.shift if html
abort 'usage: ruby examples/wani/check_blockquotes.rb [--html WANI_LIB] KRAMDOWN_LIB [DEPENDENCY_LIB ...]' if ARGV.empty?
paths = ARGV.map { |path| File.realpath(path) }
$LOAD_PATH.unshift(*paths)

inputs = ["", "x", "a\nb\nc", "\n\n", "    code", "> a", "  > b", "    > raw",
          "> a\n> b\n", "> a\n\n> b", "> a\n>\n> b\n", "> > 猫🐈\n> one\n\ntwo",
          ">>hello\n\n    foo\n", "   > abc\r\n> def\r\n", ">\n", "> x\n\ny",
          "z\n\n> q", ">     puts :ruby\n", "> a\n> > b\n> c\n", "> a\n\n> > b\n\n> c\n"]
[3, 6, 9, 15, 30].each { |depth| inputs << "> " * depth + "雪\n" }
["\n", "hello\n", "> quote\n", "    code\n", "> > nested\n"].repeated_permutation(3) do |lines|
  inputs << lines.join
end
inputs << "> 0\n\n    <2>\n\n" * 30

Dir.mktmpdir('wani-blockquotes') do |dir|
  file = File.join(dir, 'blocks.rb')
  File.write(file, <<~'RUBY')
    require 'kramdown'
    require 'kramdown/parser/kramdown'
    require 'kramdown/utils/string_scanner'

    class QuoteBlocks < Kramdown::Parser::Kramdown
      def self.describe(node)
        "(" + node.type.to_s + ":" + node.value.to_s + node.children.map { |child| describe(child) }.join + ")"
      end

      def parse
        @block_parsers = [:blank_line, :blockquote, :codeblock]
        configure_parser
        parse_blocks(@root, adapt_source(source))
      end
    end
  RUBY
  load file
  require 'wani/core/safe_html' if html
  oracle = inputs.uniq.map do |input|
    root, = QuoteBlocks.parse(input, Kramdown::Options.merge({}))
    [input, html ? Wani::Core::SafeHTML.new.render(root) : QuoteBlocks.describe(root)]
  end

  File.open(file, 'a') do |f|
    f.puts "require 'wani/core/safe_html'" if html
    f.write(<<~RUBY)
      Chiburu.export(:parse) do |source|
        root, = QuoteBlocks.parse(source, Kramdown::Options.merge({}))
        #{html ? 'Wani::Core::SafeHTML.new.render(root)' : 'QuoteBlocks.describe(root)'}
      end
    RUBY
  end
  options = JSON.generate(capture: {load_path: paths})
  release = RackRelease.build(file, File.join(dir, 'build'), environment: {'CHIBURU_BUILD_OPTIONS' => options})
  output, status = Open3.capture2e(ENV.fetch('NODE', 'node'), '--input-type=module', '-e', <<~'JS', stdin_data: JSON.generate(oracle), chdir: release)
    import assert from "node:assert/strict";
    import {readFileSync} from "node:fs";
    import {instantiate} from "./app.mjs";
    const {parse} = await instantiate(readFileSync("app.wasm"));
    const cases = JSON.parse(readFileSync(0, "utf8"));
    for (const [input, expected] of cases) assert.equal(parse(input), expected, JSON.stringify(input));
  JS
  abort output unless status.success?
  puts "Matched CRuby on #{oracle.length} #{html ? 'HTML outputs' : 'block trees'}."
end
