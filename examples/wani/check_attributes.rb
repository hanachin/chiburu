# frozen_string_literal: true

require 'tmpdir'
require_relative '../../validation/rack_release'

# Run the attribute-list production used for list items. Expose selected
# fields independently to distinguish an absent reference list from text.
abort 'usage: ruby examples/wani/check_attributes.rb KRAMDOWN_LIB [DEPENDENCY_LIB ...]' if ARGV.empty?
paths = ARGV.map { |path| File.realpath(path) }
$LOAD_PATH.unshift(*paths)
inputs = ["", " ", ":", "???", ".one.two#id", "#abc", ".あ.猫", "ref another", "id='a' id='b'",
          %q{title="A & B"}, %q{title='a\'b'}, %q{title="a\"b"}, %q!title="a\}b"!, ".x " * 100]
[".red", "#item", "theme", "title='雪'", "class='blue'"].repeated_permutation(2) do |items|
  inputs << items.join(" ")
end

Dir.mktmpdir('wani-attributes') do |dir|
  file = File.join(dir, 'attributes.rb')
  File.write(file, <<~'APP')
    require 'kramdown'
    require 'kramdown/parser/kramdown'
    require 'kramdown/utils/string_scanner'

    class Attributes < Kramdown::Parser::Kramdown
      def parse
        attrs = {}
        parse_attribute_list(source, attrs)
        refs = attrs[:refs]
        @root.value = [attrs["id"].to_s, attrs["class"].to_s, attrs["title"].to_s,
                       refs ? refs.join(",") : ""].join("\0")
      end
    end
  APP
  load file
  oracle = inputs.map do |input|
    root, = Attributes.parse(input, Kramdown::Options.merge({}))
    [input, root.value]
  end
  File.open(file, 'a') do |f|
    f.write(<<~'APP')
      Chiburu.export(:attributes) do |source|
        root, = Attributes.parse(source, Kramdown::Options.merge({}))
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
    const {attributes} = await instantiate(readFileSync('app.wasm'));
    for (const [input, expected] of JSON.parse(readFileSync(0, 'utf8'))) {
      assert.deepEqual(attributes(input).split("\0"), expected.split("\0"), JSON.stringify(input));
    }
  JS
  abort output unless status.success?
  puts "Matched CRuby on #{oracle.length} attribute lists."
end
