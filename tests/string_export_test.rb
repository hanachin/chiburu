# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require_relative '../validation/rack_release'

class StringExportTest < Minitest::Test
  def build(source, load_path: [])
    Dir.mktmpdir('string-export') do |dir|
      file = File.join(dir, 'app.rb')
      File.write(file, source)
      env = {'CHIBURU_BUILD_OPTIONS' => JSON.generate(capture: {load_path: load_path})} unless load_path.empty?
      release = RackRelease.build(file, File.join(dir, 'build'), environment: env || {})
      yield release
    end
  end

  def check(source, name, script, load_path: [])
    build(source, load_path: load_path) do |release|
      info = JSON.parse(File.read(File.join(release, 'release.json')))
      assert_equal name, info.fetch('string_export')
      output, status = Open3.capture2e(ENV.fetch('NODE', 'node'), '--input-type=module', '-e', <<~JS + script, chdir: release)
        import assert from "node:assert/strict";
        import {readFileSync} from "node:fs";
        import {instantiate} from "./app.mjs";
        const bytes = readFileSync("app.wasm");
        const mod = await WebAssembly.compile(bytes, {
          builtins: ["js-string"], importedStringConstants: "wasm:js/string-constants"
        });
        for (const {name} of WebAssembly.Module.imports(mod))
          assert.ok(!["offer", "fetch-body", "request-header", "materialize-body", "borrow-body"].includes(name), name);
        const app = await instantiate(mod);
        assert.deepEqual(Object.keys(app), [#{name.to_json}]);
      JS
      assert status.success?, output
    end
  end

  def test_unicode_and_per_call_state
    check(<<~'APP', 'render', <<~'JS')
      require 'json'
      prefix = "🍣"
      seen = []
      Chiburu.export(:render) do |input|
        seen << input
        raise "empty" if input.empty?
        text = input.delete_prefix("\uFEFF").gsub("\r\n", "\n")
        JSON.generate({"title" => prefix + text, "count" => seen.length})
      end
    APP
      assert.throws(() => app.render(""), /Ruby exception/);
      for (const input of ["🍙", "\uFEFFこんにちは\r\n", "a\0b", "again"]) {
        assert.deepEqual(JSON.parse(app.render(input)), {
          title: "🍣" + input.replace(/^\uFEFF/, "").replaceAll("\r\n", "\n"), count: 1
        });
      }
      assert.throws(() => app.render(null), TypeError);
      assert.throws(() => app.render("\uD800"), TypeError);
      assert.throws(() => app.render("é".repeat(524289)), RangeError);
      assert.equal(JSON.parse(app.render("ok")).title, "🍣ok");
    JS
  end

  def test_require_resolves_already_loaded_files_and_respects_overrides
    Dir.mktmpdir do |lib|
      File.write(File.join(lib, "already.rb"), <<~'RUBY')
        class Reader
          def require(name)
            "custom"
          end
          def read
            require("already")
          end
        end
      RUBY
      check(<<~APP, 'feature', <<~'JS', load_path: [lib])
        require_relative #{File.join(lib, 'already').dump}
        Chiburu.export(:feature) do |input|
          raise if require("already")
          raise if require("already.rb")
          Reader.new.read + input
        end
      APP
        assert.equal(app.feature("1"), "custom1");
        assert.equal(app.feature("2"), "custom2");
      JS
    end
  end

  def test_total_character_mapping_and_capture
    check(<<~'APP', 'quote', <<~'JS')
      module Formatter
        singleton_class.send(:define_method, :replace) do |text|
          text.gsub(/[!&]/) { |key| { "!" => "bang", "&" => "and" }.fetch(key) }
        end
      end
      Chiburu.export(:quote) { |text| Formatter.replace(text) }
    APP
      for (const input of ["", "&", "そ!&🍣", "a!".repeat(1000)]) {
        assert.equal(app.quote(input), input.replaceAll("!", "bang").replaceAll("&", "and"));
      }
      assert.equal((await instantiate(bytes)).quote("&&"), "andand");
      // A direct result may exceed the limit on input and WIT service frames.
      assert.equal(app.quote("!".repeat(300000)), "bang".repeat(300000));
    JS
  end

  def test_aliases_observe_mutation_without_changing_a_previous_result
    check(<<~'APP', 'edit', <<~'JS')
      def quote(text)
        text.gsub(/[&]/) { |key| { "&" => "and" }.fetch(key) }
      end
      Chiburu.export("edit") do |input|
        original = input
        before = quote(input)
        input << "&"
        before + "|" + quote(original) + "|" + original
      end
    APP
      for (const input of ["", "🍣&", "again"]) {
        const first = input.replaceAll("&", "and");
        assert.equal(app.edit(input), first + "|" + first + "and|" + input + "&");
      }
    JS
  end

  def test_line_separators_and_ordered_collector
    inputs = ["", "\n\n", "a\r\nb\n\n猫\n", "a\r\r\n\n\nend\r", "猫🍣猫::a:::b", "a\0\nb", "row\n" * 65]
    fixtures = inputs.map do |s|
      [s, [s.lines, s.lines(chomp: true), s.lines(""), s.lines("", chomp: true),
           s.lines("::"), s.lines("猫", chomp: true), s.each_line(chomp: true).to_a]]
    end
    check(<<~'APP', 'parts', <<~JS)
      require 'json'
      Chiburu.export(:parts) do |s|
        rows = []
        s.each_line(chomp: true) { |line| rows << line }
        JSON.generate([s.lines, s.lines(chomp: true), s.lines(""), s.lines("", chomp: true),
                       s.lines("::"), s.lines("猫", chomp: true), rows])
      end
    APP
      for (const [text, expected] of #{fixtures.to_json})
        assert.deepEqual(JSON.parse(app.parts(text)), expected);
    JS
  end

  def test_search_stops_at_first_match_and_slices_the_same_array
    check(<<~'APP', 'cut', <<~'JS')
      require 'json'
      Chiburu.export(:cut) do |text|
        lines = text.lines
        i = (1...lines.length).find { |n| lines[n].strip == "END" }
        if i
          JSON.generate([i, lines[1...i].join, lines[(i + 1)..]])
        else
          "absent"
        end
      end
    APP
      for (const input of ["", "END", "END\nno", "a\nb"]) {
        assert.equal(app.cut(input), "absent");
      }
      assert.deepEqual(JSON.parse(app.cut("start\n END ")), [1, "", []]);
      assert.deepEqual(JSON.parse(app.cut("a\n猫\nEND\nEND\nx")), [2, "猫\n", ["END\n", "x"]]);
      const long = "x\n".repeat(10000);
      assert.deepEqual(JSON.parse(app.cut("a\n" + long + "END")), [10001, long, []]);
    JS
  end

  def test_aliased_write_invalidates_input_encoding_proof
    check(<<~'APP', 'check', <<~'JS')
      Chiburu.export(:check) do |text|
        aliases = [text]
        copy = text.delete_prefix("\uFEFF").gsub("\r\n", "\n")
        aliases.first.replace(text.byteslice(0, 1) || "")
        text.valid_encoding? ? copy : "broken"
      end
    APP
      assert.equal(app.check("a\r\n猫"), "a\n猫");
      assert.equal(app.check("🍣"), "broken");
      assert.equal(app.check(""), "");
      assert.equal(app.check("z"), "z");
    JS
  end

  def test_normalizing_a_utf8_copy_preserves_original_and_last_match
    check(<<~'APP', 'normalize', <<~'JS')
      require 'json'
      Chiburu.export(:normalize) do |text|
        copy = text.encode("utf-8")
        copy.gsub!(/\r\n?/, "\n")
        matched = $&
        copy.chomp!
        copy << "\n"
        JSON.generate([copy, text, matched])
      end
    APP
      for (const input of ["", "a", "a\r", "a\r\n", "猫🍙\r\n\r\nb", "猫\r\n\r🍙", "\n\n"]) {
        const matches = input.match(/\r\n?/g);
        const expected = input.replaceAll(/\r\n?/g, "\n").replace(/\n$/, "") + "\n";
        assert.deepEqual(JSON.parse(app.normalize(input)), [expected, input, matches?.at(-1) ?? null]);
      }
    JS
  end

  def test_initialized_ranges_keep_endpoints_and_exclusion
    check(<<~'APP', 'cover', <<~'JS')
      CLOSED = (1..3).freeze
      OPEN = (1...3).freeze
      Chiburu.export(:cover) do |text|
        if OPEN.cover?(text.length)
          "both"
        elsif CLOSED.cover?(text.length)
          "closed"
        else
          "neither"
        end
      end
    APP
      assert.equal(app.cover(""), "neither");
      assert.equal(app.cover("🍙"), "both");
      assert.equal(app.cover("123"), "closed");
      assert.equal(app.cover("1234"), "neither");
    JS
  end

  def test_line_iterator_returns_receiver_or_break_value
    check(<<~'APP', 'stop', <<~'JS')
      Chiburu.export(:stop) do |s|
        s.each_line { |line| break "stopped" if line == "stop\n" }
      end
    APP
      assert.equal(app.stop(""), "");
      assert.equal(app.stop("one\nstop\nthree"), "stopped");
      assert.equal(app.stop("one\nstop"), "one\nstop");
    JS
  end

  def test_line_iterator_carries_a_guard_across_yields
    check(<<~'APP', 'flag', <<~'JS')
      Chiburu.export(:flag) do |text|
        comment = false
        text.each_line do |line|
          if comment
            comment = false if line.include?("-->")
          elsif line.include?("<!--")
            comment = !line.include?("-->")
          end
        end
        comment ? "open" : "closed"
      end
    APP
      assert.equal(app.flag(""), "closed");
      assert.equal(app.flag("a\n<!--\n---\n"), "open");
      assert.equal(app.flag("<!--\n---\n-->\na"), "closed");
      assert.equal(app.flag("<!-- -->\n<!--"), "open");
    JS
  end

  def test_line_iterator_carries_optional_text_and_compiles_an_interpolated_pattern
    check(<<~'APP', 'track', <<~'JS')
      Chiburu.export(:track) do |s|
        fence = nil
        s.each_line do |line|
          if fence
            fence = nil if line.match?(/\A {0,3}#{Regexp.escape(fence[0])}{#{fence.length},}[ \t]*\n?\z/)
          elsif (match = line.match(/\A {0,3}(`{3,}|~{3,})/))
            fence = match[1]
          end
        end
        fence || "done"
      end
    APP
      assert.equal(app.track(""), "done");
      assert.equal(app.track("~~~~\n---\n~~~\n"), "~~~~");
      assert.equal(app.track("~~~~\n---\n  ~~~~~\n"), "done");
      assert.equal(app.track("```ruby\nvalue\n~~~\n"), "```");
      assert.equal(app.track("```\n```\n~~~\n"), "~~~");
    JS
  end

  def test_seeded_array_preserves_mutable_elements_and_order
    check(<<~'APP', 'chunks', <<~'JS')
      require 'json'
      Chiburu.export(:chunks) do |text|
        result = [+""]
        text.delete_prefix("\uFEFF").gsub("\r\n", "\n").lines.each do |line|
          if line == "---\n"
            result << +""
            next
          end
          result.last << line
        end
        JSON.generate(result)
      end
    APP
      for (const [input, expected] of [
        ["", [""]], ["one", ["one"]], ["---\n---\n", ["", "", ""]],
        ["one\n🍣\n---\ntwo", ["one\n🍣\n", "two"]], ["again", ["again"]],
        ["\uFEFF猫\r\n---\r\n🍣", ["猫\n", "🍣"]]
      ]) assert.deepEqual(JSON.parse(app.chunks(input)), expected);
    JS
  end

  def test_ordered_indexed_map_observes_collected_elements
    check(<<~'APP', 'number', <<~'JS')
      Chiburu.export(:number) do |text|
        parts = [+""]
        text.each_line do |line|
          if line == "--\n"
            parts << +""
          else
            parts.last << line
          end
        end
        parts.each_with_index.map { |part, i| "#{i + 1}:#{part}" }.join("|")
      end
    APP
      assert.equal(app.number(""), "1:");
      assert.equal(app.number("猫\n--\n--\nb"), "1:猫\n|2:|3:b");
      assert.equal(app.number("--\n".repeat(20)), Array.from({length:21}, (_,i)=>(i+1)+":").join("|"));
    JS
  end

  def test_scanner_backtracking_preserves_byte_offsets_and_groups
    check(<<~'APP', 'scan', <<~'JS')
      require "strscan"
      require "json"
      Chiburu.export(:scan) do |text|
        s = StringScanner.new(text)
        s.getch
        blank = s.check(/(?>^\s*\n)+/)
        pos = s.pos
        found = s.scan_until(/(?>(x+))(猫)?(?=!)/)
        JSON.generate([blank, pos, found, s.pos, s[1], s[2], s.matched, s.pre_match, s.post_match])
      end
    APP
      assert.deepEqual(JSON.parse(app.scan("🍣 \n\nxx猫!")),
        [" \n\n",4," \n\nxx猫",12,"xx","猫","xx猫","🍣 \n\n","!"]);
      assert.deepEqual(JSON.parse(app.scan("行xx!")), [null,3,"xx",5,"xx",null,"xx","行","!"]);
      assert.deepEqual(JSON.parse(app.scan("a\n")), ["\n",1,null,1,null,null,null,null,null]);
    JS
  end

  def test_scanner_fixed_anchor_and_large_capture_sets
    check(<<~'APP', 'scan', <<~'JS')
      require "strscan"
      require "json"
      Chiburu.export(:scan) do |text|
        s = StringScanner.new(text, fixed_anchor: true)
        s.getch
        found = s.scan(/(?<=猫)(a)(b)(c)(d)(e)(f)(g)(h)(i)(j)/)
        JSON.generate([found, s.pos, s[0], s[1], s[9], s[-1], s.pre_match, s.post_match])
      end
    APP
      assert.deepEqual(JSON.parse(app.scan("猫abcdefghij!")),
        ["abcdefghij", 13, "abcdefghij", "a", "i", "j", "猫", "!"]);
      assert.deepEqual(JSON.parse(app.scan("犬abcdefghij!")), [null, 3, null, null, null, null, null, null]);
    JS
  end

  def test_scanner_subclass_keeps_native_position_and_ruby_fields
    check(<<~'APP', 'scan', <<~'JS')
      require "strscan"
      class Reader < StringScanner
        def initialize(text, prefix)
          super(text)
          @prefix = prefix
        end
        def peek(n)
          @prefix + super(n)
        end
      end
      Chiburu.export(:scan) do |text|
        reader = Reader.new(text, ">")
        reader.skip(/a+/)
        reader.peek(1) + StringScanner.new(text).peek(1)
      end
    APP
      assert.equal(app.scan("aaab"), ">ba");
      assert.equal(app.scan("bb"), ">bb");
      assert.equal(app.scan(""), ">");
    JS
  end

  def test_dynamic_regexp_quoting
    inputs = ["", "a\0b", (1..127).map(&:chr).join, "猫.🍣 \t*+\\^[]$#{}"]
    check(<<~'APP', 'quote', <<~JS)
      Chiburu.export(:quote) { |s| Regexp.escape(s) }
    APP
      for (const [text, expected] of #{inputs.map { |s| [s, Regexp.escape(s)] }.to_json})
        assert.equal(app.quote(text), expected);
    JS
  end

  def test_dynamic_regexp_initialization_and_validation
    check(<<~'APP', 'matches', <<~'JS')
      Chiburu.export(:matches) { |s| Regexp.compile(s).match?("abc") ? "hit" : "miss" }
    APP
      assert.equal(app.matches("(?<letter>a)bc"), "hit");
      assert.equal(app.matches("^b"), "miss");
      assert.throws(() => app.matches("["), /Ruby exception/);
      assert.equal(app.matches("[a-z]+"), "hit");
    JS
  end

  def test_constant_lookup_and_nested_regexp_with_literal_options
    check(<<~'APP', 'lookup', <<~'JS')
      module Grammars
        Title = /top/i
      end
      Chiburu.export(:lookup) do |text|
        name = "title"
        name = name[0..0].upcase + name[1..-1]
        raise unless Grammars.const_defined?(name)
        pattern = Grammars.const_get(name)
        text.match?(/\A#{pattern}x\z/) ? "found" : "absent"
      end
    APP
      assert.equal(app.lookup("TOPx"), "found");
      assert.equal(app.lookup("TOPX"), "absent");
    JS
  end

  def test_literal_normalization_retains_aliases
    check(<<~'APP', 'normalize', <<~'JS')
      Chiburu.export(:normalize) do |s|
        name = " GFM\0".strip
        other = name
        result = name.gsub!(/([a-z])([A-Z])/, '\1_\2')
        name.downcase!
        result ? "bad" : other.to_sym.to_s + s
      end
    APP
      assert.equal(app.normalize("-text"), "gfm-text");
    JS
  end

  def test_invalid_output
    check(<<~'APP', 'first', <<~'JS')
      Chiburu.export(:first) { |text| (text + "x").byteslice(0, 1) || "fallback" }
    APP
      assert.equal(app.first("hello"), "h");
      assert.throws(() => app.first("é"), TypeError);
      assert.equal(app.first(""), "x");
    JS
  end

  def test_wrong_result_type
    error = assert_raises(RackRelease::BuildFailed) do
      build('Chiburu.export(:size) { |s| s.bytesize }') { flunk }
    end
    assert_includes error.message, 'Chiburu.export must return a String'
    refute_includes error.message, 'returning VM boundary'
  end
end
