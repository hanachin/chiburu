# frozen_string_literal: true

require 'tmpdir'
require_relative '../../validation/rack_release'

abort 'usage: ruby examples/wani/check_options.rb KRAMDOWN_LIB [DEPENDENCY_LIB ...]' if ARGV.empty?
paths = ARGV.map { |path| File.realpath(path) }
$LOAD_PATH.unshift(*paths)
require 'kramdown'

cases = {
  link_defs: ["home: [url]", "home: [url, title]", "home: [雪]\nref: [u, v]", "home: []",
              "home: [a, b, c]", "home: text", "home: [", "{}"],
  smart_quotes: ["lsquo,rsquo,ldquo,rdquo", "1,2,3,4", "lt,0x2019,quot,34", "雪,012,08,1_2",
                 "a,b,c", "1,2,3,4,5", "a,,c,d", ""],
  typographic_symbols: ["hellip: . . .", "hellip: foo\ndash: abc", "hellip: 雪", "foo: ...",
                        "hellip: 42", "hellip: [", "hellip: yes", "hello"],
  syntax_highlighter_opts: ["item: abc", "item: 雪", "other: first\nitem: true", "item: false",
                            "item: 12", "item: [1, two]", "item: {a: [true]}", "item: [", "nil"],
  toc_levels: ["1", "1,2,1", "3,2,6,3", "1..3", "5..3", "0", "1,7", "3,0,3", "2..8", "1,", ""],
  footnote_nr: ["12", "0x2a", "-0b11", " 1_2 ", "010", "+", "08", "", "12x", "１"]
}

if paths.any? { |path| File.file?(File.join(path, 'kramdown/parser/gfm.rb')) }
  require 'kramdown/parser/gfm'
  cases[:gfm_quirks] = ["", ":", "nil", " paragraph_end ", " :a, b ", "a,,b", "nil,:nil",
                        "no_auto_typographic,paragraph_end", ":雪,🐈"]
end

cases.each do |name, inputs|
  oracle = inputs.map do |source|
    value = Kramdown::Options.parse(name, source)
    value = value[:hellip] if name == :typographic_symbols
    value = JSON.generate(value) if name == :link_defs
    value = JSON.generate(value[:item]) if name == :syntax_highlighter_opts
    value = value[0].to_s + "|" + value[1].to_s if name == :gfm_quirks
    value = value.map(&:to_s).join(",") if [:smart_quotes, :toc_levels].include?(name)
    [source, value.to_s]
  rescue Kramdown::Error
    [source, "invalid"]
  end

  Dir.mktmpdir('wani-options') do |dir|
    file = File.join(dir, 'options.rb')
    result = case name
             when :link_defs then 'JSON.generate(value)'
             when :typographic_symbols then 'value[:hellip].to_s'
             when :syntax_highlighter_opts then 'JSON.generate(value[:item])'
             when :smart_quotes, :toc_levels then 'value.map(&:to_s).join(",")'
             when :gfm_quirks then 'value[0].to_s + "|" + value[1].to_s'
             else 'value.to_s'
             end
    File.write(file, <<~APP)
      require 'chiburu/yaml'
      require 'kramdown'
      #{"require 'kramdown/parser/gfm'" if name == :gfm_quirks}
      require 'json'

      Chiburu.export(:option) do |source|
        value = Kramdown::Options.parse(#{name.inspect}, source)
        #{result}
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
    puts "Matched CRuby on #{oracle.length} Kramdown #{name} values."
  end
end
