# frozen_string_literal: true

require_relative 'block_oracle'

# Recursive footnotes and their parent parser write to shared tables.
# Compare the block tree before references are resolved by the span pass.
abort 'usage: ruby examples/wani/check_definitions.rb KRAMDOWN_LIB [DEPENDENCY_LIB ...]' if ARGV.empty?
paths = ARGV.map { |path| File.realpath(path) }
$LOAD_PATH.unshift(*paths)

inputs = [
  "", "body", "猫\n", "Hello\n",
  "[^a]: hello\n", "[^a]: A\n\n[^a]: note\n",
  "[a]: http://example.com/\n", "[a]: /foo \"T\"\n", "[a]: /a\n[a]: /b\n", "[雪]: /猫\n",
  "*[AB]: First\n", "*[A]: 雪\n*[A]: Second\n", "*[A B]: 終\n*[A    B]: 別\n",
  "*[A]: alpha\n[a]: https://example.test/\n[^x]: note\n",
  "[^n]: first\n    *[A]: inside\n    [a]: /a\n",
  "[a]: /a\n[^n]: first\n    [b]: /b\n\n[a]: /a2\n",
  "[^n]: first\n    [^m]: more\n    [m]: /url\n",
  "Body\n\n[^x]: あ\n    *[X]: ほげ\n\nFooter\n",
  "a\n\n*[B]: Y\n\n[b]: /猫\n\n[^b]: note\n"
]

BlockOracle.check(paths, inputs, parsers: [:blank_line, :footnote_definition, :link_definition,
                                         :abbrev_definition, :paragraph])
