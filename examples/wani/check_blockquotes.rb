# frozen_string_literal: true

require_relative 'block_oracle'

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

BlockOracle.check(paths, inputs, parsers: [:blank_line, :blockquote, :codeblock], html: html)
