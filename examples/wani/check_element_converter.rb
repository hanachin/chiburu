# frozen_string_literal: true

require 'tmpdir'
require_relative '../../validation/rack_release'

# Exercise the real converter's guarded send separately from HTML tokenization.
# Empty elements isolate tag dispatch from parsing their descendants.
paths = ARGV.map { |path| File.realpath(path) }
$LOAD_PATH.unshift(*paths)
require 'kramdown'
require 'kramdown/parser/html'
require 'kramdown/utils/string_scanner'

converter = Kramdown::Parser::Html::ElementConverter
tags = converter.instance_methods.grep(/\Aconvert_/).map { |name| name.to_s.delete_prefix('convert_') }
abort 'missing conversion methods' if tags.empty?
types = (tags.sort + %w[br hr p div span unknown] + ['', '雪']).uniq.to_h do |tag|
  node = Kramdown::Element.new(:html_element, tag)
  converter.convert(Kramdown::Element.new(:root), node)
  [tag, node.type.to_s]
end

# A missing selector between two commas is also a real element.
# An empty input constructs no elements.
groups = types.keys.reject(&:empty?).map { |name| [name] }
groups.concat([types.keys, types.keys.reverse, %w[h1 a code table a], ['br', '', '雪'], []])
oracle = groups.to_h do |group|
  [group.join(','), group.map { |tag| types.fetch(tag) }.join(',')]
end

def compare(paths, oracle, source)
  Dir.mktmpdir('wani-converter') do |dir|
    file = File.join(dir, 'converter.rb')
    File.write(file, source)
    options = JSON.generate(capture: {load_path: paths})
    release = RackRelease.build(file, File.join(dir, 'build'), environment: {'CHIBURU_BUILD_OPTIONS' => options})
    output, status = Open3.capture2e(ENV.fetch('NODE', 'node'), '--input-type=module', '-e', <<~'JS', stdin_data: JSON.generate(oracle), chdir: release)
      import assert from "node:assert/strict";
      import {readFileSync} from "node:fs";
      import {instantiate} from "./app.mjs";
      const {convert} = await instantiate(readFileSync("app.wasm"));
      for (const [input, expected] of Object.entries(JSON.parse(readFileSync(0, "utf8")))) {
        assert.equal(convert(input), expected, JSON.stringify(input));
      }
    JS
    abort output unless status.success?
  end
end

compare(paths, oracle, <<~'APP')
  require 'kramdown'
  require 'kramdown/parser/html'
  require 'kramdown/utils/string_scanner'
  Chiburu.export(:convert) do |source|
    root = Kramdown::Element.new(:root)
    source.split(",").each do |tag|
      node = Kramdown::Element.new(:html_element, tag)
      root.children << node
      Kramdown::Parser::Html::ElementConverter.convert(root, node)
    end
    root.children.map { |node| node.type.to_s }.join(",")
  end
APP

# Check a nonempty element independently. This exercises process_text,
# entity lookup and the paths through Integer#chr and Array#pack.
examples = ["alpha", "a &amp; b", "&gt;&lt;&quot;", "雪", "&bogus;", "&#128512;",
            "&#x96ea;", "a &mdash; b", "&lsquo;X&rsquo;", "", "mix &#65; &amp;"]
code = examples.to_h do |text|
  root = Kramdown::Element.new(:root)
  node = Kramdown::Element.new(:html_element, "code")
  node.children << Kramdown::Element.new(:text, text)
  root.children << node
  converter.convert(root, node)
  [text, node.type.to_s + ":" + node.value.to_s]
end
compare(paths, code, <<~'APP')
  require 'kramdown'
  require 'kramdown/parser/html'
  require 'kramdown/utils/string_scanner'
  Chiburu.export(:convert) do |source|
    root = Kramdown::Element.new(:root)
    node = Kramdown::Element.new(:html_element, "code")
    node.children << Kramdown::Element.new(:text, source)
    root.children << node
    Kramdown::Parser::Html::ElementConverter.convert(root, node)
    node.type.to_s + ":" + node.value.to_s
  end
APP

# A link can expand each text child into zero or more nodes. Check both
# the element order and the recovery path for unknown character references.
samples = ["", "a", ",", "x,y", "a,b,c", ",a,,b", "雪,🍣", "a &amp; b,c", "&bogus;,I", "&#65;,&#x96ea;", "x,&gt;&lt;,z", "&mdash;,&lsquo;,x", ("a," * 70) + "b"]
children = samples.to_h do |source|
  root = Kramdown::Element.new(:root)
  node = Kramdown::Element.new(:html_element, "a", {"href" => "/"})
  source.split(",").each { |word| node.children << Kramdown::Element.new(:text, word) }
  root.children << node
  converter.convert(root, node)
  [source, node.children.map { |child| child.type.to_s }.join(",")]
end
compare(paths, children, <<~'APP')
  require 'kramdown'
  require 'kramdown/parser/html'
  require 'kramdown/utils/string_scanner'
  Chiburu.export(:convert) do |source|
    root = Kramdown::Element.new(:root)
    node = Kramdown::Element.new(:html_element, "a", {"href" => "/"})
    source.split(",").each { |word| node.children << Kramdown::Element.new(:text, word) }
    root.children << node
    Kramdown::Parser::Html::ElementConverter.convert(root, node)
    node.children.map { |child| child.type.to_s }.join(",")
  end
APP

# Publish the parent before constructing its list. The producer and
# the converter now access the same header through separate field loads.
groups = ["", "a", "|", "a,b|c", "|雪,🍣", "a &amp; b,c|&bogus;", "&#65;,&mdash;|&lt;,&gt;", ",|a,,b|"]
published = groups.to_h do |source|
  root = Kramdown::Element.new(:root)
  source.split("|").each do |part|
    node = Kramdown::Element.new(:html_element, "a", {"href" => "/"})
    root.children << node
    part.split(",").each { |word| node.children << Kramdown::Element.new(:text, word) }
    converter.new(root).process_children(node)
  end
  [source, root.children.map { |el| el.children.map { |child| child.type.to_s }.join(",") }.join("|")]
end
compare(paths, published, <<~'APP')
  require 'kramdown'
  require 'kramdown/parser/html'
  require 'kramdown/utils/string_scanner'
  Chiburu.export(:convert) do |source|
    root = Kramdown::Element.new(:root)
    source.split("|").each do |part|
      node = Kramdown::Element.new(:html_element, "a", {"href" => "/"})
      root.children << node
      part.split(",").each { |word| node.children << Kramdown::Element.new(:text, word) }
      Kramdown::Parser::Html::ElementConverter.new(root).process_children(node)
    end
    root.children.map { |el| el.children.map { |child| child.type.to_s }.join(",") }.join("|")
  end
APP

# The original predicate walks a tree through recursive Procs. It
# compares each row with the first and can return from an inner block.
tables = (%w[a a,b div p,em code section a,br hr,code span,code 雪,猫] + ['']).to_h do |source|
  root = Kramdown::Element.new(:root)
  table = Kramdown::Element.new(:html_element, "table")
  root.children << table
  source.split(",").each do |tag|
    row = Kramdown::Element.new(:html_element, "tr")
    table.children << row
    cell = Kramdown::Element.new(:html_element, "td")
    row.children << cell
    cell.children << Kramdown::Element.new(:html_element, tag)
  end
  [source, converter.new(root).is_simple_table?(table) ? "yes" : "no"]
end
compare(paths, tables, <<~'APP')
  require 'kramdown'
  require 'kramdown/parser/html'
  require 'kramdown/utils/string_scanner'
  Chiburu.export(:convert) do |source|
    root = Kramdown::Element.new(:root)
    table = Kramdown::Element.new(:html_element, "table")
    root.children << table
    source.split(",").each do |tag|
      row = Kramdown::Element.new(:html_element, "tr")
      table.children << row
      cell = Kramdown::Element.new(:html_element, "td")
      row.children << cell
      cell.children << Kramdown::Element.new(:html_element, tag)
    end
    Kramdown::Parser::Html::ElementConverter.new(root).is_simple_table?(table) ? "yes" : "no"
  end
APP

puts "Matched CRuby on #{oracle.length} tag inputs (#{types.length} tags including #{tags.length} conversion methods), #{code.length} code samples, #{children.length} child sequences, #{published.length} published trees and #{tables.length} recursive table scans."
