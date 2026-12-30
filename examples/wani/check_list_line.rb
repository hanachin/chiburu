# frozen_string_literal: true

require 'tmpdir'
require_relative '../../validation/rack_release'

# Compare the first-line production, including the three regular expressions
# Kramdown generates and caches for the following lines of a list item.
abort 'usage: ruby examples/wani/check_list_line.rb KRAMDOWN_LIB [DEPENDENCY_LIB ...]' if ARGV.empty?
paths = ARGV.map { |path| File.realpath(path) }
$LOAD_PATH.unshift(*paths)
inputs = ["", "text", " ", "    hello", "うさぎ", "a\t", "  \t猫", "\t\tword", "{:abc}\n", "\t", " [:title]\n"]
inputs.concat(["</div>", " <p>", "a/b", " {:x}", "  </pre>", "    /tmp/a", "    <span>"])
(0..8).each do |spaces|
  (1..4).each { |tabs| inputs << " " * spaces + "\t" * tabs + " foo\n" }
end

Dir.mktmpdir('wani-list-line') do |dir|
  file = File.join(dir, 'line.rb')
  File.write(file, <<~'APP')
    require 'kramdown'
    require 'kramdown/parser/kramdown'
    require 'kramdown/utils/string_scanner'

    class ListLine < Kramdown::Parser::Kramdown
      def parse
        text, width, content, lazy, indent = parse_first_list_line(2, source.dup)
        scanner = StringScanner.new(source + "\n")
        continuation = StringScanner.new(" " * width + "猫\n")
        @root.value = [text, width.to_s, scanner.check(content).to_s, scanner.check(lazy).to_s,
                       scanner.check(indent).to_s, continuation.check(content).to_s,
                       continuation.check(lazy).to_s, continuation.check(indent).to_s].join("\0")
      end
    end
  APP
  load file
  oracle = inputs.map do |input|
    root, = ListLine.parse(input, Kramdown::Options.merge({}))
    [input, root.value]
  end
  File.open(file, 'a') do |f|
    f.write(<<~'APP')
      Chiburu.export(:line) do |source|
        root, = ListLine.parse(source, Kramdown::Options.merge({}))
        root.value
      end
    APP
  end
  options = JSON.generate(capture: {load_path: paths})
  release = RackRelease.build(file, File.join(dir, 'build'), environment: {'CHIBURU_BUILD_OPTIONS' => options})
  output, status = Open3.capture2e(ENV.fetch('NODE', 'node'), '--input-type=module', '-e', <<~'JS', stdin_data: JSON.generate(oracle), chdir: release)
    import assert from 'node:assert/strict';
    import {readFileSync} from 'node:fs';
    import {instantiate} from './app.mjs';
    const {line} = await instantiate(readFileSync('app.wasm'));
    for (const [input, expected] of JSON.parse(readFileSync(0, 'utf8'))) {
      assert.deepEqual(line(input).split("\0"), expected.split("\0"), JSON.stringify(input));
    }
  JS
  abort output unless status.success?
  puts "Matched CRuby on #{oracle.length} first lines of list items."
end
