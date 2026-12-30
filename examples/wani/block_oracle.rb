# frozen_string_literal: true

require 'tmpdir'
require_relative '../../validation/rack_release'

# Compare the same parser configuration and inputs on CRuby and Wasm.
module BlockOracle
  def self.check(paths, inputs, parsers:, html: false)
    Dir.mktmpdir('wani-blocks') do |dir|
      file = File.join(dir, 'blocks.rb')
      File.write(file, <<~RUBY)
        require 'kramdown'
        require 'kramdown/parser/kramdown'
        require 'kramdown/utils/string_scanner'

        class MarkdownBlocks < Kramdown::Parser::Kramdown
          def self.describe(node)
            "(" + node.type.to_s + ":" + node.value.to_s + node.children.map { |child| describe(child) }.join + ")"
          end

          def parse
            @block_parsers = #{parsers.inspect}
            configure_parser
            parse_blocks(@root, adapt_source(source))
          end
        end
      RUBY
      load file
      require 'wani/core/safe_html' if html
      oracle = inputs.uniq.map do |input|
        root, = MarkdownBlocks.parse(input, Kramdown::Options.merge({}))
        [input, html ? Wani::Core::SafeHTML.new.render(root) : MarkdownBlocks.describe(root)]
      end

      File.open(file, 'a') do |f|
        f.puts "require 'wani/core/safe_html'" if html
        f.write(<<~RUBY)
          Chiburu.export(:parse) do |source|
            root, = MarkdownBlocks.parse(source, Kramdown::Options.merge({}))
            #{html ? 'Wani::Core::SafeHTML.new.render(root)' : 'MarkdownBlocks.describe(root)'}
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
  end
end
