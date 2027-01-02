# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require_relative '../validation/rack_release'

class StringExportTest < Minitest::Test
  def test_send_with_a_finite_choice_of_interpolated_names
    check(<<~'APP', 'render', <<~'JS')
      class Renderer
        def render_a = "first"
        def render_b = "second"
      end
      Chiburu.export(:render) do |tag|
        kind = tag.empty? ? "a" : "b"
        Renderer.new.send("render_#{kind}")
      end
    APP
      assert.equal(app.render(""), "first");
      assert.equal(app.render("a"), "second");
    JS
  end

  def test_computed_method_defined_dispatches_visible_names_and_respects_undef
    check(<<~'APP', 'render', <<~'JS')
      class Parent
        def render_a(t) = "A" + t
        def render_hidden(t) = "hidden"
        def render_removed(t) = "removed"
        def render_p(t) = "protected"
        protected :render_p
      end
      class Renderer < Parent
        def render_b(t) = "B" + t
        alias render_c render_b
        private :render_hidden
        undef_method :render_removed
        def run(tag)
          name = "render_#{tag}"
          if self.class.method_defined?(name)
            send(name, tag)
          else
            "missing"
          end
        end
      end
      Chiburu.export(:render) { |tag| Renderer.new.run(tag) }
    APP
      for (const [tag, expected] of [["a","Aa"], ["b","Bb"], ["c","Bc"], ["p","protected"],
          ["hidden","missing"], ["removed","missing"], ["other","missing"], ["","missing"]]) {
        assert.equal(app.render(tag), expected);
      }
    JS
  end

  def test_computed_method_defined_symbol_keeps_the_actual_receiver
    check(<<~'APP', 'render', <<~'JS')
      class Parent
        def show_a = "old"
        def show_b = "B"
      end
      class Child < Parent
        def show_a = "new"
      end
      Chiburu.export(:render) do |source|
        name = ("show_" + source).to_sym
        Parent.method_defined?(name) ? Child.new.public_send(name) : "none"
      end
    APP
      assert.equal(app.render("a"), "new");
      assert.equal(app.render("b"), "B");
      assert.equal(app.render("x"), "none");
    JS
  end

  def test_computed_method_defined_filters_suffixes_and_forwards_the_block
    check(<<~'APP', 'render', <<~'JS')
      module Plain
        def text_html
          yield "ok"
        end
      end
      class Render
        include Plain
        def bold_html
          yield "bold"
        end
        def unrelated
          raise "unreachable"
        end
        def call(text)
          name = "#{text}_html"
          return "none" unless self.class.method_defined?(name)
          __send__(name) { |body| body + "!" }
        end
      end
      Chiburu.export(:render) { |tag| Render.new.call(tag) }
    APP
      assert.equal(app.render("text"), "ok!");
      assert.equal(app.render("bold"), "bold!");
      assert.equal(app.render("other"), "none");
    JS
  end

  def test_computed_method_defined_tests_the_effective_table
    check(<<~'APP', 'check', <<~'JS')
      module Methods
        def inherited; end
      end
      class Check
        include Methods
        def hidden; end
        private :hidden
      end
      Chiburu.export(:check) do |tag|
        Check.method_defined?(tag) ? "yes" : "no"
      end
    APP
      for (const tag of ["inherited", "to_s", "__send__"]) assert.equal(app.check(tag), "yes", tag);
      for (const tag of ["", "absent", "initialize", "hidden"]) assert.equal(app.check(tag), "no", tag);
    JS
  end

  def test_computed_method_defined_does_not_make_a_protected_method_public
    check(<<~'APP', 'render', <<~'JS')
      class Render
        def show_a = "A"
        def show_b = "B"
        protected :show_b
      end
      Chiburu.export(:render) do |tag|
        name = "show_" + tag
        begin
          Render.method_defined?(name) ? Render.new.public_send(name) : "missing"
        rescue NoMethodError
          "inaccessible"
        end
      end
    APP
      assert.equal(app.render("a"), "A");
      assert.equal(app.render("b"), "inaccessible");
      assert.equal(app.render("other"), "missing");
    JS
  end

  def test_computed_method_defined_does_not_narrow_a_negative_answer
    error = assert_raises(RackRelease::BuildFailed) do
      build(<<~'APP') { flunk 'dispatched a name without a positive guard' }
        class Render
          def show_a = "A"
          def show_b = "B"
        end
        Chiburu.export(:render) do |tag|
          name = "show_" + tag
          Render.method_defined?(name) ? "known" : Render.new.send(name)
        end
      APP
    end
    assert_includes error.message, "send selector"
  end

  def test_computed_method_defined_does_not_narrow_another_input
    error = assert_raises(RackRelease::BuildFailed) do
      build(<<~'APP') { flunk 'dispatched an unchecked name' }
        class Render
          def show_a = "A"
        end
        Chiburu.export(:render) do |tag|
          name = "show_" + tag
          Render.method_defined?(name) ? Render.new.send(tag) : "missing"
        end
      APP
    end
    assert_includes error.message, "send selector"
  end

  def test_computed_method_defined_does_not_survive_an_aliased_edit
    error = assert_raises(RackRelease::BuildFailed) do
      build(<<~'APP') { flunk 'dispatched the old name after a write' }
        class Render
          def show_a = "A"
        end
        Chiburu.export(:render) do |tag|
          name = "show_" + tag
          other = name
          if Render.method_defined?(name)
            other << tag
            Render.new.send(name)
          else
            "missing"
          end
        end
      APP
    end
    assert_includes error.message, "send selector"
  end

  def test_a_matched_character_proves_only_its_own_source_range_is_present
    check(<<~'APP', 'normalize', <<~'JS')
      Chiburu.export(:normalize) do |source|
        token = source.dup
        if token[1] == ":"
          tail = token[2..-1]
          tail.empty? ? "empty" : tail
        else
          token[2..-1].nil? ? "absent" : "other"
        end
      end
    APP
      assert.equal(app.normalize(''), 'absent');
      assert.equal(app.normalize(':'), 'absent');
      assert.equal(app.normalize('a:'), 'empty');
      assert.equal(app.normalize('猫:雪'), '雪');
      assert.equal(app.normalize('xy'), 'other');
    JS
  end

  def test_split_element_proof_expires_when_an_alias_writes_invalid_bytes
    check(<<~'APP', 'check', <<~'JS')
      Chiburu.export(:check) do |text|
        fields = text.split(",")
        head = fields[0]
        head.replace(text.byteslice(0, 1) || "") if head
        fields.map! { |field| field.valid_encoding? ? "valid" : "broken" }
        fields[0].to_s
      end
    APP
      assert.equal(app.check(""), "");
      assert.equal(app.check("one,two"), "valid");
      assert.equal(app.check("雪,cat"), "broken");
      assert.equal(app.check("🍣"), "broken");
    JS
  end

  def test_nullable_string_and_boolean_compare_with_an_array
    check(<<~'APP', 'compare', <<~'JS')
      Chiburu.export(:compare) do |source|
        fields = source.split(",")
        text = fields[0]
        blank = source.empty?
        if text == fields || blank == fields
          "equal"
        else
          text.to_s
        end
      end
    APP
      assert.equal(app.compare(""), "");
      assert.equal(app.compare(","), "");
      assert.equal(app.compare("猫,b"), "猫");
    JS
  end

  def test_hash_filter_can_replace_its_lexical_match_on_each_yield
    check(<<~'APP', 'filtered', <<~'JS')
      Chiburu.export(:filtered) do |text|
        pairs = {}
        text.scan(/([a-z]+):([^;]+);?/).each { |key, value| pairs[key] = value }
        matches = pairs.select do |key, word|
          next false unless String === word
          if /\A([A-Z])/ =~ word
            $1 == "A"
          else
            false
          end
        end
        matches["x"].to_s
      end
    APP
      assert.equal(app.filtered(""), "");
      assert.equal(app.filtered("a:Apple;x:Abc;b:猫"), "Abc");
      assert.equal(app.filtered("a:Apple;x:Bee"), "");
      assert.equal(app.filtered("a:Apple;x:雪"), "");
    JS
  end

  def test_hash_filter_cannot_reuse_a_capture_across_yields
    error = assert_raises(RackRelease::BuildFailed) do
      build(<<~'APP') { flunk 'read a stale capture from the preceding yield' }
        Chiburu.export(:filtered) do |text|
          pairs = {}
          text.scan(/([a-z]+):([^;]+);?/).each { |key, value| pairs[key] = value }
          /(A)/ =~ "A"
          matches = pairs.select do |key, word|
            next false unless String === word
            if key == "x"
              $1 == "A"
            else
              /\A([A-Z])/ =~ word
              false
            end
          end
          matches["x"].to_s
        end
      APP
    end
    assert_includes error.message, 'reading loop-carried $~ needs MatchData storage'
  end

  def test_hash_filter_does_not_restore_a_pre_loop_match_to_the_caller
    error = assert_raises(RackRelease::BuildFailed) do
      build(<<~'APP') { flunk 'used the pre-loop capture after a possible match' }
        Chiburu.export(:filtered) do |text|
          pairs = {}
          text.scan(/([a-z]+):([^;]+);?/).each { |key, value| pairs[key] = value }
          /(A)/ =~ "A"
          pairs.select do |key, word|
            next false unless String === word
            /\A([A-Z])/ =~ word
            true
          end
          $1 || ""
        end
      APP
    end
    assert_includes error.message, 'reading loop-carried $~ needs MatchData storage'
  end

  def test_an_iterator_can_rescue_with_a_private_cause_per_yield
    check(<<~'APP', 'classify', <<~'JS')
      require 'chiburu/yaml'
      class Convert
        def self.parse(word)
          YAML.safe_load(word)
        rescue Psych::SyntaxError
          raise RuntimeError.new("invalid word")
        end
      end
      Chiburu.export(:classify) do |text|
        pairs = {}
        text.scan(/([a-z]+):([^;]+);?/).each { |key, value| pairs[key] = value }
        valid = pairs.select do |key, word|
          begin
            next false unless String === word
            Convert.parse(word)
            true
          rescue RuntimeError => error
            !(Psych::SyntaxError === error.cause)
          end
        end
        valid["x"].to_s
      end
    APP
      assert.equal(app.classify(""), "");
      assert.equal(app.classify("a:[;x:32;b:雪"), "32");
      assert.equal(app.classify("x:[;a:12"), "");
    JS
  end

  def test_regexp_split_uses_ruby_whitespace_on_optional_hash_values
    check(<<~'APP', 'fields', <<~'JS')
      require 'json'
      Chiburu.export(:fields) do |text|
        attrs = {}
        text.scan(/([a-z]+):([^;]+);?/).each { |key, value| attrs[key] = value }
        JSON.generate(attrs["type"].to_s.split(/\s+/))
      end
    APP
      assert.deepEqual(JSON.parse(app.fields('other:foo')), []);
      assert.deepEqual(JSON.parse(app.fields('type: \t雪\r\n\v\f犬 ')), ["", "雪", "犬"]);
      assert.deepEqual(JSON.parse(app.fields('type:a\u00a0b\u3000c d')), ['a\u00a0b\u3000c', 'd']);
      assert.deepEqual(JSON.parse(app.fields('type:\t   ')), []);
    JS
  end

  def test_host_regexp_split_resolves_the_selected_text_encoding
    check(<<~'APP', 'fields', <<~'JS')
      Chiburu.export(:fields) do |text|
        attrs = {}
        text.scan(/([a-z]+):([^;]+);?/).each { |key, value| attrs[key] = value }
        attrs["type"].to_s.split(/2|:/, 2).join("|")
      end
    APP
      assert.equal(app.fields(""), "");
      assert.equal(app.fields("type:1234"), "1|34");
      assert.equal(app.fields("type:雪:犬:猫"), "雪|犬:猫");
    JS
  end

  def test_split_with_early_conditional
    check(<<~'APP', 'fields', <<~'JS')
      Chiburu.export(:fields) do |text|
        value = text.empty? ? 1234.to_s : text
        value.split(/2|:/, 2).join("|")
      end
    APP
      assert.equal(app.fields(""), "1|34");
      assert.equal(app.fields("雪:猫"), "雪|猫");
    JS
  end

  def test_map_bang_rescues_each_checked_integer_conversion
    check(<<~'APP', 'convert', <<~'JS')
      Chiburu.export(:convert) do |source|
        fields = source.split(",")
        saved = fields
        fields.map! { |v| Integer(v) rescue v }
        saved[0].to_s + "/" + fields[1].to_s
      end
    APP
      assert.equal(app.convert("0x10,lsquo"), "16/lsquo");
      assert.equal(app.convert("犬,+012"), "犬/10");
      assert.equal(app.convert("1152921504606846976,-0"), "1152921504606846976/0");
      assert.equal(app.convert("1_2,3.5"), "12/3.5");
    JS
  end

  def test_inner_map_bang_updates_each_private_split_and_its_alias
    check(<<~'APP', 'normalize', <<~'JS')
      require 'json'
      Chiburu.export(:normalize) do |source|
        input = JSON.parse(source)
        out = +""
        if Hash === input
          input.each do |key, text|
            if String === text
              list = text.split(",")
              other = list
              list.map! { |v| v.strip.to_sym }
              out << other[0].to_s << "/"
            end
          end
        end
        out
      end
    APP
      assert.equal(app.normalize('{}'), '');
      assert.equal(app.normalize('{"a":" x , y","b":"猫,犬","c":"","d":1}'), 'x/猫//');
    JS
  end

  def test_positional_string_format_with_a_local_argument_array
    check(<<~'APP', 'describe', <<~'JS')
      Chiburu.export(:describe) do |source|
        items = ["input", source, 12, 4]
        result = "(%s): %s at line %d column %d" % items
        source.replace("changed")
        result
      end
    APP
      for (const text of ["", "100%", "猫", "a\nb"]) {
        assert.equal(app.describe(text), "(input): " + text + " at line 12 column 4");
      }
    JS
  end

  def test_strict_integer_conversion_reads_once_and_preserves_ruby_failures
    check(<<~'APP', 'convert', <<~'JS')
      Chiburu.export(:convert) do |source|
        number = Integer(source)
        source.replace("0")
        number.to_s
      rescue ArgumentError
        "invalid"
      rescue RangeError
        "overflow"
      end
    APP
      for (const [input, expected] of [
        ["42", "42"], [" +0D1_2\t", "12"], ["\n-0xFf ", "-255"],
        ["0b10_01", "9"], ["0O77", "63"], ["012", "10"], ["-0", "0"],
        ["1152921504606846975", "1152921504606846975"],
        ["-1152921504606846976", "-1152921504606846976"],
        ["1152921504606846976", "overflow"], ["-1152921504606846977", "overflow"],
        ["9".repeat(1000), "overflow"], ["9".repeat(1000) + "x", "invalid"]
      ]) assert.equal(app.convert(input), expected, input);
      for (const input of ["", " ", "+", "08", "12x", "0o", "0x_F", "_1", "1_", "1__2", "a", "12\0", "２"]) {
        assert.equal(app.convert(input), "invalid", input);
      }
    JS
  end

  def test_radix_prefix_stops_at_first_invalid_digit_and_reads_once
    check(<<~'APP', 'convert', <<~'JS')
      Chiburu.export(:convert) do |source|
        decimal = source.to_i(0)
        hex = source.hex
        source.replace("0")
        decimal.to_s + "/" + hex.to_s
      rescue RangeError
        "overflow"
      end
    APP
      for (const [text, expected] of [
        ["", "0/0"], [" ", "0/0"], ["-", "0/0"], ["_f", "0/0"], ["0x", "0/0"],
        ["0x_ff", "0/0"], ["  -0XF_fz", "-255/-255"], ["f__f", "0/15"], ["1_", "1/1"],
        ["010", "8/16"], ["12z", "12/18"], ["12x3", "12/18"], ["&", "0/0"],
        ["0x1000000000000000z", "overflow"]
      ]) assert.equal(app.convert(text), expected, text);
    JS
  end

  def test_explicit_integer_radix_requires_the_entire_input
    check(<<~'APP', 'convert', <<~'JS')
      Chiburu.export(:convert) do |source|
        Integer(source, 16).to_s
      rescue ArgumentError
        "invalid"
      end
    APP
      assert.equal(app.convert('  -f_F '), '-255');
      assert.equal(app.convert('0Xff'), '255');
      assert.equal(app.convert('010'), '16');
      assert.equal(app.convert('fg'), 'invalid');
    JS
  end

  def test_negative_integer_radix_is_a_default_for_unprefixed_digits
    check(<<~'APP', 'convert', <<~'JS')
      Chiburu.export(:convert) do |source|
        Integer(source, -16).to_s
      rescue ArgumentError
        "invalid"
      end
    APP
      assert.equal(app.convert('12'), '18');
      assert.equal(app.convert('077'), '63');
      assert.equal(app.convert('0b10'), '2');
      assert.equal(app.convert('0d9'), '9');
      assert.equal(app.convert('08'), 'invalid');
    JS
  end

  def test_store_singleton_texts_while_rewriting_a_runtime_dictionary
    check(<<~'APP', 'normalize', <<~'JS')
      require 'json'
      Chiburu.export(:normalize) do |text|
        table = JSON.parse(text)
        if Hash === table
          table.keys.each do |key|
            item = table.delete(key)
            table[key.to_sym] = item.to_s if String === key
          end
          value = table[:x]
          String === value ? value + (value.frozen? ? " frozen" : " mutable") : "-"
        else
          "-"
        end
      end
    APP
      assert.equal(app.normalize('{"x":true}'), 'true frozen');
      assert.equal(app.normalize('{"x":false}'), 'false frozen');
      assert.equal(app.normalize('{"x":null}'), ' frozen');
      assert.equal(app.normalize('{"x":123}'), '123 mutable');
      assert.equal(app.normalize('{"x":"雪"}'), '雪 mutable');
      assert.equal(app.normalize('{}'), '-');
    JS
  end

  def test_outer_loop_owns_the_symbol_index_written_in_a_nested_callback
    check(<<~'APP', 'lookup', <<~'JS')
      require 'json'
      require 'strscan'
      Chiburu.export(:lookup) do |text|
        input = JSON.parse(text)
        index = {}
        if Hash === input
          sequence = input["order"]
          if String === sequence
            scan = StringScanner.new(sequence)
            until scan.eos?
              mode = scan.getch
              input.each do |key, value|
                if String === key && Hash === value
                  if mode == "x"
                    index[key.to_sym] = value
                  else
                    index[key.to_sym] = false
                  end
                end
              end
            end
          end
        end
        item = index[:key]
        Hash === item ? "hash" : item.nil? ? "absent" : "false"
      end
    APP
      assert.equal(app.lookup('{"order":"","key":{}}'), 'absent');
      assert.equal(app.lookup('{"order":"xy","key":{}}'), 'false');
      assert.equal(app.lookup('{"order":"yx","key":{}}'), 'hash');
      assert.equal(app.lookup('{"order":"xx","other":{}}'), 'absent');
    JS
  end

  def test_filtered_hash_forwards_a_correlated_pair_without_copying_its_value
    check(<<~'APP', 'collect', <<~'JS')
      Chiburu.export(:collect) do |text|
        pairs = {}
        text.scan(/([a-z]+):([^;]+);?/).each do |key, value|
          if key == "ref"
            (pairs[:ids] ||= []) << value
          else
            pairs[key] = value
          end
        end
        keep = pairs.select { |key, _| !(key.to_sym == :hidden) }
        ids = keep[:ids]
        ids << "last" if ids
        original = pairs[:ids]
        keep["ids"].to_s + "|" + keep["hidden"].to_s + "|" + (original ? original.last.to_s : "-")
      end
    APP
      assert.equal(app.collect(""), "||-");
      assert.equal(app.collect("hidden:cat;ids:雪"), "雪||-");
      assert.equal(app.collect("ref:foo;hidden:x;ids:猫;ref:bar"), "猫||last");
      assert.equal(app.collect("ref:雪"), "||last");
    JS
  end

  def test_pair_refinement_keeps_string_and_symbol_values_separate
    check(<<~'APP', 'convert', <<~'JS')
      Chiburu.export(:convert) do |text|
        pairs = {}
        text.scan(/([a-z]+):([^;]+);?/).each do |key, value|
          if key == "ref"
            (pairs[:ids] ||= []) << value
          else
            pairs[key] = value
          end
        end
        result = +""
        pairs.each do |key, value|
          next unless key && key.to_sym == :tags
          values = Array === value ? value : value.to_s.split(",")
          values.map! { |item| item.to_s.to_sym }
          result << values[0].to_s
        end
        result
      end
    APP
      assert.equal(app.convert(""), "");
      assert.equal(app.convert("ref:foo;tags:猫,犬;ref:bar"), "猫");
      assert.equal(app.convert("tags:first;ref:abc;tags:final"), "final");
      assert.equal(app.convert("ref:tags;ids:tags"), "");
    JS
  end

  def test_pair_refinement_does_not_assume_all_symbols_have_one_spelling
    check(<<~'APP', 'describe', <<~'JS')
      Chiburu.export(:describe) do |text|
        pairs = {}
        text.scan(/([a-z]+):([^;]+);?/).each do |key, value|
          if key == "ref"
            (pairs[:ids] ||= []) << value
          elsif key == "list"
            (pairs[:tags] ||= []) << value
          else
            pairs[key] = value
          end
        end
        result = +""
        pairs.each do |key, value|
          next unless key && key.to_sym == :tags
          result << (Array === value ? "list" : "text")
        end
        result
      end
    APP
      assert.equal(app.describe("ref:x;list:y;tags:z"), "listtext");
      assert.equal(app.describe("tags:z;ref:x;list:y"), "textlist");
      assert.equal(app.describe("ref:tags"), "");
    JS
  end

  def test_independent_hash_outputs_across_sibling_arms
    check(<<~'APP', 'convert', <<~'JS')
      require 'json'
      Chiburu.export(:convert) do |input|
        opts = JSON.parse(input)
        left, right = {}, {}
        copy = left
        if Hash === opts
          opts.each do |k, v|
            next unless String === k && String === v
            if k == "skip"
              right[:skip] = v
            else
              copy[k.to_sym] = v
              right[k.to_sym] = v.length
            end
          end
        end
        left[:x].to_s + "|" + right[:x].to_s + "|" + right[:skip].to_s
      end
    APP
      assert.equal(app.convert("{}"), "||");
      assert.equal(app.convert("{\"skip\":\"a\"}"), "||a");
      assert.equal(app.convert("{\"x\":\"雪猫\",\"skip\":\"foo\"}"), "雪猫|2|foo");
      assert.equal(app.convert("{\"skip\":\"bar\",\"x\":\"abc\"}"), "abc|3|bar");
      assert.equal(app.convert("{\"x\":null}"), "||");
    JS
  end

  def test_independent_hash_outputs_before_an_exception
    check(<<~'APP', 'convert', <<~'JS')
      require "json"
      Chiburu.export(:convert) do |text|
        before, after = {}, {}
        pairs = JSON.parse(text)
        begin
          if Hash === pairs
            pairs.each do |key, item|
              next unless String === key && String === item
              before[key.to_sym] = item
              raise "stop" if item == "stop"
              after[key.to_sym] = item.length
            end
          end
        rescue RuntimeError
        end
        before[:x].to_s + "|" + after[:x].to_s
      end
    APP
      assert.equal(app.convert("{}"), "|");
      assert.equal(app.convert("{\"x\":\"stop\"}"), "stop|");
      assert.equal(app.convert("{\"x\":\"abc\"}"), "abc|3");
      assert.equal(app.convert("{\"other\":\"stop\",\"x\":\"abc\"}"), "|");
    JS
  end

  def test_filtered_hash_refines_the_key_from_the_value_in_independent_outputs
    check(<<~'APP', 'convert', <<~'JS')
      Chiburu.export(:convert) do |input|
        pairs = {}
        input.scan(/([a-z]+):([^;]+);?/).each do |key, value|
          if key == "ref"
            (pairs[:ids] ||= []) << value
          else
            pairs[key] = value
          end
        end
        settings, changes = {}, {}
        result = pairs.select do |k,v|
          if String === v
            settings[k.to_sym] = v
            changes[k.to_sym] = v.length
            false
          else
            true
          end
        end
        settings[:x].to_s + "|" + changes[:x].to_s + "|" + result.length.to_s
      end
    APP
      assert.equal(app.convert(""), "||0");
      assert.equal(app.convert("x:cat;ref:dog"), "cat|3|1");
      assert.equal(app.convert("ref:a;x:猫;ref:b"), "猫|1|1");
      assert.equal(app.convert("x:foo;x:bar"), "bar|3|0");
      assert.equal(app.convert("ref:r"), "||1");
    JS
  end

  def test_loop_collects_symbol_keys_on_separate_backedges
    check(<<~'APP', 'convert', <<~'JS')
      require "strscan"
      Chiburu.export(:convert) do |text|
        before, after = {}, {}
        scanner = StringScanner.new(text)
        until scanner.eos?
          item = scanner.scan(/[^,]+/) || ""
          scanner.scan(/,/)
          if item == "skip"
            before[:x] = item
          else
            after[:x] = item.length
          end
        end
        before[:x].to_s + "|" + after[:x].to_s
      end
    APP
      assert.equal(app.convert(""), "|");
      assert.equal(app.convert("skip"), "skip|");
      assert.equal(app.convert("skip,abc"), "skip|3");
      assert.equal(app.convert("雪,skip"), "skip|1");
      assert.equal(app.convert("one,abcd"), "|4");
    JS
  end

  def test_iteration_carries_known_hash_fields_and_preserves_the_other_values
    check(<<~'APP', 'convert', <<~'JS')
      require "json"
      Chiburu.export(:convert) do |text|
        input = JSON.parse(text)
        list = ["keep"]
        options = { last: nil, other: list, count: 0 }
        copy = options
        if Hash === input
          input.each do |key, item|
            if String === item
              copy[:last] = item
              options[:count] += 1
            end
          end
        end
        options[:last].to_s + "|" + copy[:count].to_s + "|" + options[:other][0]
      end
    APP
      assert.equal(app.convert("{}"), "|0|keep");
      assert.equal(app.convert("{\"x\":\"cat\",\"y\":\"犬\"}"), "犬|2|keep");
      assert.equal(app.convert("{\"x\":null,\"y\":\"雪\"}"), "雪|1|keep");
      assert.equal(app.convert("{\"x\":null}"), "|0|keep");
    JS
  end

  def test_loop_carries_known_hash_fields_through_an_alias
    check(<<~'APP', 'convert', <<~'JS')
      require "strscan"
      Chiburu.export(:convert) do |text|
        list = ["keep"]
        options = { last: nil, other: list, count: 0 }
        copy = options
        s = StringScanner.new(text)
        until s.eos?
          item = s.getch
          copy[:last] = item
          options[:count] = 1
        end
        options[:last].to_s + "|" + copy[:count].to_s + "|" + options[:other][0]
      end
    APP
      assert.equal(app.convert(""), "|0|keep");
      assert.equal(app.convert("one"), "e|1|keep");
      assert.equal(app.convert("abc雪"), "雪|1|keep");
    JS
  end

  def test_iterator_carries_a_symbol_entry_without_promoting_the_entire_record
    check(<<~'APP', 'convert', <<~'JS')
      Chiburu.export(:convert) do |source|
        options = { tag: :initial, values: ["keep"] }
        copy = options
        source.split(",").each { |word| copy[:tag] = word.to_sym }
        options[:tag].to_s + "|" + options[:values][0]
      end
    APP
      assert.equal(app.convert(""), "initial|keep");
      assert.equal(app.convert("x,猫"), "猫|keep");
      assert.equal(app.convert(""), "initial|keep");
    JS
  end

  def test_iterator_carries_the_same_array_as_the_second_dictionary
    check(<<~'APP', 'convert', <<~'JS')
      DEFAULTS = ["initial"].freeze
      Chiburu.export(:convert) do |source|
        options = { names: DEFAULTS, flag: true, tag: :z }
        changes = {}
        inputs = {}
        source.scan(/(\w+):([^;]+);?/).each { |k, v| inputs[k] = v }
        inputs.select do |key, value|
          if key == "names"
            names = value.split(",")
            options[:names] = names
            changes[:names] = names
          elsif key == "tag"
            tag = value.to_sym
            options[:tag] = tag
            changes[:tag] = tag
          else
            options[:flag] = value == "1"
            changes[:flag] = options[:flag]
          end
          true
        end
        updated = changes[:names]
        updated << "!" if Array === updated
        options[:names].join("-") + "|" + options[:tag].to_s + "|" + options[:flag].to_s
      end
    APP
      assert.equal(app.convert(""), "initial|z|true");
      assert.equal(app.convert("tag:x;flag:0"), "initial|x|false");
      assert.equal(app.convert("names:a,猫;flag:0;tag:x"), "a-猫-!|x|false");
      assert.equal(app.convert("tag:y;names:b,c"), "b-c-!|y|true");
      assert.equal(app.convert(""), "initial|z|true");
    JS
  end

  def test_nested_loops_preserve_the_mutable_initial_array_and_the_replacement
    check(<<~'APP', 'convert', <<~'JS')
      DEFAULTS = ["initial"]
      Chiburu.export(:convert) do |source|
        options = { names: DEFAULTS, tag: :start }
        changes = {}
        inputs = {}
        source.scan(/(\w+):([^;]+);?/).each { |k, v| inputs[k] = v }
        i = 0
        while i < source.length
          inputs.select do |key, value|
            if key == "names"
              names = value.split(",")
              options[:names] = names
              changes[:names] = names
            else
              options[:tag] = value.to_sym
            end
            true
          end
          i += 1
        end
        DEFAULTS << "tail"
        options[:names].join("-") + "|" + options[:tag].to_s
      end
    APP
      assert.equal(app.convert(""), "initial-tail|start");
      assert.equal(app.convert("tag:猫"), "initial-tail|猫");
      assert.equal(app.convert("names:a,猫;tag:z"), "a-猫|z");
      assert.equal(app.convert(""), "initial-tail|start");
    JS
  end

  def test_nested_iterator_keeps_the_child_header_of_a_fresh_hash
    check(<<~'APP', 'convert', <<~'JS')
      DEFAULTS = ["initial"]
      Chiburu.export(:convert) do |source|
        options = { names: DEFAULTS, tag: :start }
        i = 0
        while i < source.length
          changes = {}
          source.split(";").each do |value|
            names = value.split(",")
            options[:names] = names
            changes[:names] = names
            options[:tag] = value.to_sym
          end
          updated = changes[:names]
          updated << "!" if Array === updated
          i += 1
        end
        DEFAULTS << "tail"
        options[:names].join("-") + "|" + options[:tag].to_s
      end
    APP
      assert.equal(app.convert(""), "initial-tail|start");
      assert.equal(app.convert("a,猫"), "a-猫-!|a,猫");
      assert.equal(app.convert("a;b,猫"), "b-猫-!|b,猫");
      assert.equal(app.convert(""), "initial-tail|start");
    JS
  end

  def test_the_caller_stores_the_converted_value_under_its_original_symbol_key
    check(<<~'APP', 'convert', <<~'JS')
      class Settings
        Field = Struct.new(:type, :validator)
        FIELDS = {format: Field.new(Symbol), title: Field.new(String), style: Field.new(Symbol)}
        def self.convert(name, value)
          unless FIELDS[name].type === value
            value = value.to_s
            if FIELDS[name].type == Symbol
              value = value.empty? ? nil : value.to_sym
            end
          end
          rule = FIELDS[name].validator
          rule ? rule[value] : value
        end
      end

      Chiburu.export(:convert) do |source|
        values = {format: :html, title: "new", style: nil}
        fields = {}
        source.scan(/(\w+):([^;]+)?;?/).each { |key, item| fields[key] = item }
        fields.each do |name, item|
          k = name.to_sym
          if Settings::FIELDS.key?(k)
            values[k] = Settings.convert(k, item)
          end
        end
        format = values[:format]
        (format.nil? ? "nil" : (format == :text ? "text" : "html")) + "|" + values[:title]
      end
    APP
      assert.equal(app.convert(""), "html|new");
      assert.equal(app.convert("format:;title:t"), "nil|t");
      assert.equal(app.convert("title:t;format:"), "nil|t");
      assert.equal(app.convert("title:;format:text"), "text|");
      assert.equal(app.convert("format:text;style:blue;title:猫"), "text|猫");
      assert.equal(app.convert("other:tag"), "html|new");
    JS
  end

  def test_distinct_carried_arrays_keep_their_own_domains
    check(<<~'APP', 'convert', <<~'JS')
      DEFAULTS = [:first, :second]
      LABELS = %w[one two]
      Chiburu.export(:convert) do |source|
        names = DEFAULTS
        names.map! { |v| v.to_s == source ? nil : v.to_s.to_sym }
        options = { names: names, labels: LABELS, tag: :initial }
        changes = {}
        inputs = {}
        source.scan(/(\w+):([^;]+);?/).each { |k, v| inputs[k] = v }
        inputs.select do |key, value|
          if key == "reset"
            options[:labels] = ["reset"]
          elsif key == "labels"
            options[:labels] = value.split(",")
            changes[:labels] = options[:labels]
          else
            options[:names] = value.split(",").map { |s| s.to_sym }
            changes[:names] = options[:names]
          end
          true
        end
        (options[:names].include?(:first) ? "first" : "-") + "|" + options[:labels].join(",")
      end
    APP
      assert.equal(app.convert(""), "first|one,two");
      assert.equal(app.convert("first"), "-|one,two");
      assert.equal(app.convert("names:a,b"), "-|one,two");
      assert.equal(app.convert("labels:a,b"), "first|a,b");
      assert.equal(app.convert("names:a;labels:猫"), "-|猫");
      assert.equal(app.convert("reset:x"), "first|reset");
      assert.equal(app.convert("reset:x;names:y"), "-|reset");
      assert.equal(app.convert("labels:a,b;reset:x"), "first|reset");
      assert.equal(app.convert("reset:x;labels:a,b"), "first|a,b");
    JS
  end

  def test_a_saved_array_changes_element_type_before_a_loop_replaces_one_reference
    check(<<~'APP', 'convert', <<~'JS')
      DEFAULTS = [:first, :second]
      Chiburu.export(:convert) do |source|
        names = DEFAULTS
        names.map! { |v| v.to_s == source ? nil : v.to_s.to_sym }
        options = { names: names, tag: :initial }
        changes = {}
        inputs = {}
        source.scan(/(\w+):([^;]+);?/).each { |k, v| inputs[k] = v }
        inputs.select do |key, value|
          names = value.split(",").map { |s| s.to_sym }
          options[:names] = names
          changes[:names] = names
          true
        end
        (options[:names].include?(:first) ? "first" : "-") +
          (DEFAULTS.include?(nil) ? "|nil" : "|ok") +
          (options[:names].include?(source.split(":")[0].to_s.to_sym) ? "|hit" : "|miss")
      end
    APP
      assert.equal(app.convert(""), "first|ok|miss");
      assert.equal(app.convert("first"), "-|nil|miss");
      assert.equal(app.convert("names:a,猫"), "-|ok|miss");
      assert.equal(app.convert("names:names,猫"), "-|ok|hit");
      assert.equal(app.convert("names:first"), "first|ok|miss");
      assert.equal(app.convert("second"), "first|nil|miss");
      assert.equal(app.convert(""), "first|ok|miss");
    JS
  end

  def test_recursive_calls_keep_the_saved_array_alias_and_independent_return_sites
    check(<<~'APP', 'convert', <<~'JS')
      class TagReader
        INITIAL = [:first]
        def self.read(text, names)
          if text.empty?
            return (names.include?(:first) ? "first" : "-") + (INITIAL.include?(nil) ? "?" : "!")
          end
          if text[0] == ">"
            "(" + read(text[1..-1], names) + ")"
          else
            "[" + read(text[1..-1], names) + "]"
          end
        end
      end
      Chiburu.export(:convert) do |input|
        tags = TagReader::INITIAL
        tags.map! { |v| v.to_s == input ? nil : v.to_s.to_sym }
        tags << nil if input == "?"
        settings = {tags: tags, mode: :on}
        edits = {}
        inputs = {}
        input.scan(/(\w+):([^;]+);?/).each { |k, v| inputs[k] = v }
        inputs.select do |key, value|
          names = value.split(",").map { |s| s.to_sym }
          settings[:tags] = names
          edits[:tags] = names
          true
        end
        TagReader.read(input, tags) + (settings[:tags].include?(:first) ? "+" : "-")
      end
    APP
      assert.equal(app.convert(""), "first!+");
      assert.equal(app.convert("first"), "[[[[[-?]]]]]-");
      assert.equal(app.convert("?"), "[first?]+");
      assert.equal(app.convert(">>a"), "(([first!]))+");
      assert.equal(app.convert("a:雪"), "[[[first!]]]-");
      assert.equal(app.convert(">".repeat(80)), "(".repeat(80) + "first!" + ")".repeat(80) + "+");
      assert.equal(app.convert(""), "first!+");
    JS
  end

  def test_a_saved_array_cannot_alias_a_dictionary_child_requiring_other_writes
    check(<<~'APP', 'convert', <<~'JS')
      require 'strscan'
      class Registry
        def run(text)
          scan = StringScanner.new(text)
          table = {}
          until scan.eos?
            key = scan.getch
            row = table[key] ||= {}
            (row[:items] ||= []) << key
            row["items"] = key
          end
          entry = table["a"]
          return "-" unless entry
          list = entry[:items]
          list ? list.join + ":" + entry["items"].to_s : "?"
        end
      end
      INITIAL = [:first]
      Chiburu.export(:convert) do |input|
        tags = INITIAL
        tags.map! { |v| v.to_s == input ? nil : v.to_s.to_sym }
        settings = {tags: tags, mode: :on}
        edits = {}
        inputs = {}
        input.scan(/(\w+):([^;]+);?/).each { |k, v| inputs[k] = v }
        inputs.select do |key, value|
          names = value.split(",").map { |s| s.to_sym }
          settings[:tags] = names
          edits[:tags] = names
          true
        end
        seen = ""
        edits.select do |_key, value|
          seen = value.class == Array && value.size == 1 && !value.empty? ? "A" : "?"
          false
        end
        seen + Registry.new.run(input) + (settings[:tags].include?(:first) ? "+" : "-")
      end
    APP
      assert.equal(app.convert(""), "-+");
      assert.equal(app.convert("a"), "a:a+");
      assert.equal(app.convert("aa雪a"), "aaa:a+");
      assert.equal(app.convert("a:x"), "Aa:a-");
      assert.equal(app.convert("a:x,y"), "?a:a-");
      assert.equal(app.convert("b"), "-+");
    JS
  end

  def test_saved_empty_hash_keys_and_values_observe_only_preceding_writes
    check(<<~'APP', 'convert', <<~'JS')
      require "json"
      DEFAULT = {}
      Chiburu.export(:convert) do |source|
        options = { data: DEFAULT, tag: :original, other: ["keep"] }
        original = options[:data]
        keys = original.keys
        values = original.values
        original.keys.each { |key| original[key.to_sym] = original.delete(key) }
        input = JSON.parse(source)
        if Hash === input
          input.each do |key, value|
            if String === key && String === value
              data = JSON.parse(value)
              options[:data] = data if Hash === data
            end
          end
        end
        DEFAULT["title"] = "kept"
        value = options[:data]["title"]
        keys.length.to_s + values.length.to_s + original.keys.length.to_s + original.values.length.to_s + (String === value ? value : "none")
      end
    APP
      assert.equal(app.convert('{}'), '0011kept');
      assert.equal(app.convert(JSON.stringify({first: '{"title":"first"}'})), "0011first");
      assert.equal(app.convert('{}'), '0011kept');
    JS
  end

  def test_saved_hash_observation_and_insertion_in_each
    check(<<~'APP', 'convert', <<~'JS')
      TABLE = {}
      Chiburu.export(:convert) do |source|
        ref = TABLE
        n = 0
        source.scan(/a/).each do
          n += ref.keys.length
          TABLE["first"] = nil
        end
        n.to_s + ref.values.length.to_s
      end
    APP
      assert.equal(app.convert(""), "00");
      assert.equal(app.convert("aaa"), "21");
      assert.equal(app.convert("a"), "01");
    JS
  end

  def test_saved_hash_observation_and_insertion_in_while
    check(<<~'APP', 'convert', <<~'JS')
      TABLE = {}
      Chiburu.export(:convert) do |source|
        ref = TABLE
        n = i = 0
        while i < source.length
          n += ref.keys.length
          TABLE["first"] = nil
          i += 1
        end
        n.to_s + ref.values.length.to_s
      end
    APP
      assert.equal(app.convert(""), "00");
      assert.equal(app.convert("aaa"), "21");
      assert.equal(app.convert("a"), "01");
    JS
  end

  def test_iterator_keeps_the_request_owned_empty_hash_and_its_replacement
    check(<<~'APP', 'convert', <<~'JS')
      require "json"
      DEFAULT = {}
      Chiburu.export(:convert) do |source|
        options = { data: DEFAULT, tag: :original, other: ["keep"] }
        history = {}
        input = JSON.parse(source)
        if Hash === input
          input.each do |key, value|
            if String === key && String === value
              data = JSON.parse(value)
              if Hash === data
                options[:data] = data
                history[key.to_sym] = data
              end
            end
          end
        end
        copy = history[:last]
        copy["title"] = "updated" if Hash === copy
        value = options[:data]["title"]
        String === value ? value : "none"
      end
    APP
      assert.equal(app.convert('{}'), 'none');
      assert.equal(app.convert(JSON.stringify({first: '{"title":"first"}'})), "first");
      assert.equal(app.convert(JSON.stringify({last: '{"title":"last"}'})), "updated");
      assert.equal(app.convert(JSON.stringify({last: '{}', next: '{"title":"next"}'})), "next");
      assert.equal(app.convert('{}'), 'none');
    JS
  end

  def test_iterator_keeps_an_alias_to_the_initial_local_dictionary
    check(<<~'APP', 'convert', <<~'JS')
      require "chiburu/yaml"
      Chiburu.export(:convert) do |source|
        initial = {}
        options = { data: initial, tag: :original, other: ["keep"] }
        history = {}
        input = {}
        source.scan(/(\w+)=([^;]+);?/).each { |k, v| input[k] = v }
        input.select do |key, value|
          begin
            data = YAML.safe_load(value)
          rescue StandardError
            next false
          end
          if Hash === data
            options[:data] = data
            history[key.to_sym] = data
          end
          true
        end
        initial["title"] = "default"
        value = options[:data]["title"]
        String === value ? value : "none"
      end
    APP
      assert.equal(app.convert(""), "default");
      assert.equal(app.convert("key=invalid"), "default");
      assert.equal(app.convert("a=title: first;b=title: 雪"), "雪");
      assert.equal(app.convert("a=title: first;b=invalid"), "first");
      assert.equal(app.convert("key=other: data"), "none");
    JS
  end

  def test_symbol_accumulator_accepts_distinct_scalar_array_shapes
    check(<<~'APP', 'count', <<~'JS')
      require 'json'
      Chiburu.export(:count) do |text|
        input = JSON.parse(text)
        index = {}
        if Hash === input
          input.each do |key, value|
            if String === key && String === value
              if value == "numbers"
                index[key.to_sym] = value.split(",").map(&:to_i).uniq
              else
                list = value.split(",")
                list.map! { |word| word.to_sym }
                index[key.to_sym] = list
                list << key.to_sym
              end
            end
          end
        end
        item = index[:x]
        Array === item ? item.length.to_s : "-"
      end
    APP
      assert.equal(app.count('{}'), '-');
      assert.equal(app.count('{"x":"numbers","y":"a,b"}'), '1');
      assert.equal(app.count('{"y":"numbers","x":"猫,犬"}'), '3');
      assert.equal(app.count('{"x":"","y":"numbers"}'), '1');
    JS
  end

  def test_symbol_accumulator_combines_decoded_hashes_and_mapped_arrays
    check(<<~'APP', 'lookup', <<~'JS')
      require 'json'
      Chiburu.export(:lookup) do |text|
        input = JSON.parse(text)
        index = {}
        if Hash === input
          input.each do |key, value|
            if String === key
              if Hash === value
                index[key.to_sym] = value
              elsif String === value
                list = value.split(",")
                list.map! { |v| v.to_sym }
                index[key.to_sym] = list
                list << key.to_sym
              end
            end
          end
        end
        item = index[:x]
        if Array === item
          item[0].to_s
        elsif Hash === item
          "hash"
        else
          "-"
        end
      end
    APP
      assert.equal(app.lookup('{}'), '-');
      assert.equal(app.lookup('{"x":{},"y":"a"}'), 'hash');
      assert.equal(app.lookup('{"x":"猫,b","y":{"q":[1,2]}}'), '猫');
      assert.equal(app.lookup('{"y":{},"x":""}'), 'x');
    JS
  end

  def test_symbol_accumulator_rechecks_all_arms_when_store_types_differ
    check(<<~'APP', 'lookup', <<~'JS')
      require 'json'
      Chiburu.export(:lookup) do |text|
        input = JSON.parse(text)
        index = {}
        if Hash === input
          input.each do |key, value|
            if String === key
              if Hash === value
                index[key.to_sym] = value
              else
                index[key.to_sym] = false
              end
            end
          end
        end
        item = index[:x]
        Hash === item ? "hash" : item.nil? ? "absent" : "false"
      end
    APP
      assert.equal(app.lookup('{}'), 'absent');
      assert.equal(app.lookup('{"x":{},"a":1}'), 'hash');
      assert.equal(app.lookup('{"x":null,"a":{}}'), 'false');
      assert.equal(app.lookup('{"a":false,"x":{}}'), 'hash');
    JS
  end

  def test_hash_iterator_learns_a_symbol_index_and_keeps_the_stored_hash
    check(<<~'APP', 'index', <<~'JS')
      require 'json'
      Chiburu.export(:index) do |text|
        source = JSON.parse(text)
        result = {}
        if Hash === source
          source.each do |key, item|
            if String === key && Hash === item
              result[key.to_sym] = item
            end
          end
          original = source["x"]
          original["name"] = "x" if Hash === original
        end
        item = result[:x]
        name = item && item["name"]
        String === name ? name : "-"
      end
    APP
      assert.equal(app.index('{}'), '-');
      assert.equal(app.index('{"a":{}}'), '-');
      assert.equal(app.index('{"x":{},"y":{}}'), 'x');
      assert.equal(app.index('{"x":null}'), '-');
    JS
  end

  def test_decoded_arrays_keep_aliases_across_empty_and_nonempty_pushes
    check(<<~'APP', 'append', <<~'JS')
      require 'json'
      Chiburu.export(:append) do |text|
        root = JSON.parse(text)
        if Hash === root
          items = root["items"]
          if Array === items
            items << nil
            items << 3
          end
        end
        JSON.generate(root)
      end
    APP
      for (const items of [[], ["猫"], [false, null, {}, [1, "雪"]], [1, 2, 3, 4, 5]]) {
        const text = JSON.stringify({items, other: [77]});
        assert.deepEqual(JSON.parse(app.append(text)), {items: [...items, null, 3], other: [77]});
      }
      assert.equal(app.append('{}'), '{}');
    JS
  end

  def test_move_mixed_decoded_values_while_changing_hash_keys
    check(<<~'APP', 'rename', <<~'JS')
      require 'json'
      Chiburu.export(:rename) do |text|
        root = JSON.parse(text)
        if Hash === root
          copy = root
          root.keys.each { |key| root[key.to_sym] = root.delete(key) }
          JSON.generate(copy[:item])
        else
          "-"
        end
      end
    APP
      for (const value of [false, true, null, 0, -42, "猫", [], [1, {"a": "b"}], {}, {"a": [2]}]) {
        assert.deepEqual(JSON.parse(app.rename(JSON.stringify({other: 1, item: value}))), value);
      }
      assert.equal(app.rename('{}'), 'null');
      assert.equal(app.rename('[]'), '-');
    JS
  end

  def test_decoded_hash_key_changes_preserve_aliases_and_prior_key_snapshots
    check(<<~'APP', 'rename', <<~'JS')
      require 'json'
      Chiburu.export(:rename) do |text|
        root = JSON.parse(text)
        if Hash === root
          other = root
          original = root.keys
          other[:key] = "symbol"
          other[nil] = "none"
          original.length.to_s + "/" + root.keys.length.to_s + "/" +
            root["key"].to_s + "/" + root[:key].to_s + "/" + root[nil].to_s
        else
          "-"
        end
      end
    APP
      assert.equal(app.rename('{"key":"text"}'), '1/3/text/symbol/none');
      assert.equal(app.rename('{}'), '0/2//symbol/none');
      assert.equal(app.rename('null'), '-');
    JS
  end

  def test_boolean_reflection_uses_the_concrete_class
    check(<<~'APP', 'identify', <<~'JS')
      require 'json'
      Chiburu.export(:identify) do |text|
        item = JSON.parse(text)
        "#{item.class}:#{item.instance_of?(TrueClass)}"
      end
    APP
      assert.equal(app.identify("false"), "FalseClass:false");
      assert.equal(app.identify("true"), "TrueClass:true");
      assert.equal(app.identify("null"), "NilClass:false");
      assert.equal(app.identify("1"), "Integer:false");
      assert.equal(app.identify("[]"), "Array:false");
    JS
  end

  def test_custom_exception_initializer_preserves_identity_fields_and_message
    check(<<~'APP', 'explain', <<~'JS')
      class Problem < StandardError
        attr_reader :reason
        def initialize(reason, prefix)
          @reason = reason
          super(prefix + reason)
          @suffix = "!"
        end
        def details
          message + @suffix
        end
      end
      Chiburu.export(:explain) do |reason|
        error = Problem.new(reason, "bad ")
        begin
          raise error
        rescue Problem => raised
          raised.equal?(error) ? raised.reason + ":" + raised.details : "lost"
        end
      end
    APP
      assert.equal(app.explain("x"), "x:bad x!");
      assert.equal(app.explain("猫"), "猫:bad 猫!");
    JS
  end

  def test_yaml_safe_load_returns_bounded_ruby_values
    check(<<~'APP', 'loadYaml', <<~'JS')
      require 'chiburu/yaml'
      require 'json'
      Chiburu.export(:loadYaml) do |text|
        JSON.generate(YAML.safe_load(text))
      rescue Psych::AliasesNotEnabled
        "alias"
      rescue Psych::DisallowedClass
        "disallowed"
      rescue Psych::SyntaxError
        "invalid"
      end
    APP
      assert.equal(app.loadYaml(""), "null");
      assert.equal(app.loadYaml("hellip: ..."), '{"hellip":"..."}');
      assert.equal(app.loadYaml('{"9": 1, "2": 2, __proto__: 3}'), '{"9":1,"2":2,"__proto__":3}');
      assert.equal(app.loadYaml("猫: [ON, off, 'yes', 010, -2, null, 雪]"), '{"猫":[true,false,"yes",8,-2,null,"雪"]}');
      assert.equal(app.loadYaml("a: 1\na: 2"), '{"a":2}');
      assert.equal(app.loadYaml("title: |\n  A\n  B\n"), JSON.stringify({title: "A\nB\n"}));
      assert.equal(app.loadYaml("a: &x [1]\nb: *x"), "alias");
      assert.equal(app.loadYaml("[12:30, !!str true]"), '[45000,"true"]');
      for (const text of ["!ruby/object:X {}", "x: :name", "2026-12-30", "2026-12-30T00:00:00Z"]) {
        assert.equal(app.loadYaml(text), "disallowed", text);
      }
      for (const text of ["a: [", "1: 2", "1.25", "1152921504606846976", "[".repeat(34) + "]".repeat(34)]) {
        assert.equal(app.loadYaml(text), "invalid", text);
      }
      assert.equal(app.loadYaml("after: yes"), '{"after":true}');
    JS
  end

  def test_tree_collector_replaces_a_known_empty_list_with_a_distinct_header
    check(<<~'APP', 'render', <<~'JS')
      class Row
        attr_accessor :children
        def initialize
          @children = []
        end
      end
      Chiburu.export(:render) do |source|
        rows = []
        source.split(",").each do |word|
          row = Row.new
          rows << row
          old = row.children
          raise unless old.all? { |c| c.unreachable }
          raise if old.any? { |c| c.unreachable }
          raise unless old.count { |c| c.unreachable } == 0
          old.map! { |c| c.unreachable }.flatten!
          old.delete_if { |c| c.unreachable }
          old.clear
          row.children = old.reject { |c| c.unreachable }
          old << Row.new
        end
        rows.map { |row| row.children.empty? ? "empty" : "shared" }.join(":")
      end
    APP
      assert.equal(app.render("a,b"), "empty:empty");
    JS
  end

  def test_tree_collector_forgets_empty_children_after_an_aliased_append
    check(<<~'APP', 'render', <<~'JS')
      class Row
        attr_reader :children
        attr_accessor :kind
        def initialize
          @children = []
          @kind = :original
        end
      end
      Chiburu.export(:render) do |source|
        rows = []
        source.split(",").each do |word|
          row = Row.new
          rows << row
          row.children.each { |child| child.unreachable }
          saved = row.children
          saved << Row.new if word == "a"
          row.children.each { |child| row.kind = :converted }
        end
        rows.map { |row| row.kind == :converted ? "yes" : "no" }.join(":")
      end
    APP
      assert.equal(app.render("a,b,a"), "yes:no:yes");
      assert.equal(app.render("b"), "no");
    JS
  end

  def test_tree_collector_checks_converted_entries_before_replacing_shared_contents
    check(<<~'APP', 'render', <<~'JS')
      class Row
        attr_reader :options
        def initialize
          @options = {level: 7}
        end
      end
      Chiburu.export(:render) do |source|
        rows = []
        source.split(",").each do |word|
          row = Row.new
          rows << row
          begin
            row.options.replace({level: word.to_i})
          rescue RangeError
          end
        end
        rows.map { |row| row.options[:level].to_s }.join(":")
      end
    APP
      assert.equal(app.render("3,1152921504606846976,-2"), "3:7:-2");
    JS
  end

  def test_tree_collector_replaces_the_contents_of_a_shared_hash
    check(<<~'APP', 'render', <<~'JS')
      class Row
        attr_reader :options
        def initialize(text)
          @options = {old: text}
        end
      end
      Chiburu.export(:render) do |source|
        rows = []
        source.split(",").each do |word|
          row = Row.new(word)
          rows << row
          saved = row.options
          row.options.replace({text: word})
          saved[:seen] = saved[:old] ? "stale" : "ok"
        end
        rows.map { |row| row.options[:text].to_s + row.options[:seen].to_s }.join(":")
      end
    APP
      assert.equal(app.render(""), "");
      assert.equal(app.render("a,雪"), "aok:雪ok");
    JS
  end

  def test_ordered_indexed_reads_retain_tags_across_repeated_field_loads
    check(<<~'APP', 'convert', <<~'JS')
      class Node
        attr_reader :children, :kind, :value
        def initialize(kind, value)
          @children, @kind, @value = [], kind, value
        end
      end
      Chiburu.export(:convert) do |source|
        roots = []
        source.split(";").each do |part|
          parent = Node.new(:root, part)
          roots << parent
          part.split(",").each do |word|
            if word == "!"
              parent.children << Node.new(:mark, :bang)
            else
              parent.children << Node.new(:text, word)
            end
          end
          unless parent.children.empty?
            parent.children.first.value.lstrip! if parent.children.first.kind == :text
            parent.children.last.value.rstrip! if parent.children.last.kind == :text
          end
        end
        roots.map do |parent|
          parent.children.map { |child| child.kind == :text ? child.value : "!" }.join(",")
        end.join(";")
      end
    APP
      assert.equal(app.convert(""), "");
      assert.equal(app.convert("  a , b  ;!, 雪  ;  🍣 ,!"), "a , b;!, 雪;🍣 ,!");
      assert.equal(app.convert("!;  a  ;  b,!;!,c  ;  d  , e ,!;  f  "), "!;a;b,!;!,c;d  , e ,!;f");
    JS
  end

  def test_checked_symbol_is_a_key_in_a_local_hash_with_non_symbol_keys
    check(<<~'APP', 'convert', <<~'JS')
      KEYS = { one: "first", two: "second" }.freeze
      Chiburu.export(:convert) do |source|
        h = { 1.0 => "default" }
        key = source.to_sym
        if KEYS.key?(key)
          h[key] = source
          h[key]
        else
          h[1.0]
        end
      end
    APP
      assert.equal(app.convert("one"), "one");
      assert.equal(app.convert("two"), "two");
      assert.equal(app.convert("three"), "default");
    JS
  end

  def test_tree_collector_preserves_the_discriminant_after_a_guarded_intern
    check(<<~'APP', 'convert', <<~'JS')
      class Item
        TAGS = %w[strong em header code].freeze
        attr_accessor :kind, :value
        def initialize(kind,value)
          @kind,@value = kind,value
        end
        def convert
          tag = @value
          self.kind = tag.intern if TAGS.include?(tag)
        end
      end
      Chiburu.export(:convert) do |source|
        rows = []
        source.split(",").each do |word|
          last = rows.last
          if word == "!"
            rows << Item.new(:marker, :special)
          elsif word.start_with?("+")
            item = Item.new(:element,word.delete_prefix("+"))
            rows << item
            item.convert
          elsif last && last.kind == :text
            last.value << word
          else
            rows << Item.new(:text, word)
          end
        end
        rows.map { |r| r.kind == :text ? r.value : r.kind.to_s }.join(":")
      end
    APP
      assert.equal(app.convert(""), "");
      assert.equal(app.convert("a,b,!,+strong,c,d"), "ab:marker:strong:cd");
      assert.equal(app.convert("+em,+text,雪,🍣"), "em:element:雪🍣");
      assert.equal(app.convert("+strong,+em,+zzz"), "strong:em:element");
    JS
  end

  def test_tree_collector_publishes_a_split_into_a_nested_dictionary
    check(<<~'APP', 'convert', <<~'JS')
      require "strscan"
      class Record
        attr_reader :properties
        def initialize
          @properties = { kind: "line" }
        end
      end
      Chiburu.export(:convert) do |source|
        entries = []
        scanner = StringScanner.new(source)
        until scanner.eos?
          entry = Record.new
          entries << entry
          meta = entry.properties[:info] ||= {}
          line = scanner.scan(/[^;]+/) || ""
          scanner.scan(/;/)
          words = line.split(",")
          meta[:words] = words
          words << "!"
        end
        entries.map { |entry| entry.properties[:info][:words].join("/") }.join("|")
      end
    APP
      assert.equal(app.convert(""), "");
      assert.equal(app.convert("a,b;雪;🍣,x"), "a/b/!|雪/!|🍣/x/!");
      assert.equal(app.convert(";x"), "!|x/!");
    JS
  end

  def test_ordered_filter_keeps_the_original_rows_and_an_independent_header
    check(<<~'APP', 'convert', <<~'JS')
      class Node
        attr_accessor :children, :name
        def initialize(name)
          @children, @name = [], name
        end
      end
      Chiburu.export(:convert) do |source|
        roots = []
        source.split(";").each do |part|
          parent = Node.new(part)
          roots << parent
          part.split(",").each { |word| parent.children << Node.new(word) }
          list = parent.children
          i = -1
          parent.children = list.reject do |node|
            i += 1
            node.name.empty? && (i == 0 || i == list.length - 1)
          end
          raise "same" if list.equal?(parent.children)
        end
        roots.map { |parent| parent.children.map { |node| node.name }.join(",") }.join(";")
      end
    APP
      assert.equal(app.convert(""), "");
      assert.equal(app.convert(",a,b;c,,d"), "a,b;c,,d");
      assert.equal(app.convert("a;,,b,c;雪,🍣"), "a;,b,c;雪,🍣");
    JS
  end

  def test_tree_collector_groups_existing_rows_under_fresh_siblings
    check(<<~'APP', 'convert', <<~'JS')
      class Item
        attr_accessor :name, :children
        def initialize(name)
          @name, @children = name, []
        end
      end
      Chiburu.export(:convert) do |text|
        rows = []
        text.split(";").each do |line|
          row = Item.new(line)
          rows << row
          line.split(",").each { |word| row.children << Item.new(word) }
          out = []
          grouped = false
          row.children.each do |child|
            if child.name == "!"
              out << child
              grouped = false
            else
              unless grouped
                out << Item.new("G")
                grouped = true
              end
              out.last.children << child
            end
          end
          row.children = out
        end
        rows.map { |row| row.children.map { |node| node.name + node.children.length.to_s }.join }.join(";")
      end
    APP
      assert.equal(app.convert(""), "");
      assert.equal(app.convert("a,b,!,c"), "G2!0G1");
      assert.equal(app.convert("a,b;!,c,!,!"), "G2;!0G1!0!0");
      assert.equal(app.convert("!;雪,🍣;"), "!0;G2");
    JS
  end

  def test_nested_dictionary_retains_distinct_array_contracts
    check(<<~'APP', 'convert', <<~'JS')
      require "strscan"
      class Record
        attr_reader :properties
        def initialize
          @properties = { kind: "line" }
        end
      end
      Chiburu.export(:convert) do |source|
        entries = []
        scanner = StringScanner.new(source)
        until scanner.eos?
          entry = Record.new
          entries << entry
          meta = entry.properties[:info] ||= {}
          line = scanner.scan(/[^;]+/) || ""
          scanner.scan(/;/)
          if line == "one"
            meta[:words] = [1, 2]
          else
            words = line.split(",")
            meta[:words] = words
            words << "!"
          end
        end
        entries.map { |entry| entry.properties[:info][:words].length.to_s }.join("|")
      end
    APP
      assert.equal(app.convert(""), "");
      assert.equal(app.convert("one;a,b;one"), "2|3|2");
      assert.equal(app.convert(";one;雪,猫,🍣"), "1|2|4");
    JS
  end

  def test_nested_dictionary_retains_the_type_after_a_destructive_walk
    check(<<~'APP', 'convert', <<~'JS')
      require "strscan"
      class Record
        attr_reader :properties
        def initialize
          @properties = { kind: "line" }
        end
      end
      Chiburu.export(:convert) do |source|
        entries = []
        scanner = StringScanner.new(source)
        until scanner.eos?
          entry = Record.new
          entries << entry
          meta = entry.properties[:info] ||= {}
          line = scanner.scan(/[^;]+/) || ""
          scanner.scan(/;/)
          words = line.split(",")
          words.map! { |w| Integer(w) rescue w }
          meta[:words] = words
        end
        entries.map { |entry| entry.properties[:info][:words].length.to_s }.join("|")
      end
    APP
      assert.equal(app.convert(""), "");
      assert.equal(app.convert("1,b,3;4;5,6"), "3|1|2");
      assert.equal(app.convert(";雪,猫,🍣"), "0|3");
    JS
  end

  def test_tree_collector_queries_a_saved_list_with_mixed_payloads
    check(<<~'APP', 'convert', <<~'JS')
      class Row
        attr_reader :value
        def initialize(value)
          @value = value
        end
      end
      ALLOWED = %w[one two].freeze
      Chiburu.export(:convert) do |source|
        items = []
        source.split(",").each do |word|
          items << Row.new(word == "-" ? :blank : word)
        end
        items.map { |item| ALLOWED.include?(item.value) ? "+" : "-" }.join
      end
    APP
      assert.equal(app.convert(""), "");
      assert.equal(app.convert("one,-,two,x"), "+-+-");
      assert.equal(app.convert("雪,one,two"), "-++");
    JS
  end

  def test_a_saved_array_keeps_one_frozen_header_and_separate_mutable_elements
    check(<<~'APP', 'convert', <<~'JS')
      require "strscan"
      LABELS = %w[a a].freeze
      class Record
        attr_reader :properties
        def initialize
          @properties = { kind: "line" }
        end
      end
      Chiburu.export(:convert) do |source|
        entries = []
        scanner = StringScanner.new(source)
        until scanner.eos?
          entry = Record.new
          entries << entry
          meta = entry.properties[:info] ||= {}
          scanner.scan(/[^;]+/)
          scanner.scan(/;/)
          meta[:words] = LABELS
        end
        raise "unfrozen" unless LABELS.frozen?
        raise "identity" unless LABELS == LABELS && LABELS.eql?(LABELS)
        raise "coercion" if LABELS == source
        begin
          LABELS.map! { |word| word << "?" }
          raise "expected FrozenError"
        rescue FrozenError
        end
        first = LABELS.first
        first << "!" if first
        entries.map do |entry|
          words = entry.properties[:info][:words]
          words.equal?(LABELS) ? words.join("/") : "lost"
        end.join("|")
      end
    APP
      assert.equal(app.convert(""), "");
      assert.equal(app.convert("a;b"), "a!/a|a!/a");
      assert.equal(app.convert("a"), "a!/a");
      assert.equal(app.convert(";a;"), "a!/a|a!/a");
    JS
  end

  def test_tree_collector_retains_the_payload_type_of_an_unassigned_tag
    check(<<~'APP', 'convert', <<~'JS')
      TAGS = { "?" => :done, "+" => :more }.freeze
      class Item
        attr_accessor :kind, :value
        def initialize(kind, value)
          @kind, @value = kind, value
        end
      end
      Chiburu.export(:convert) do |source|
        rows = []
        source.split(",").each do |word|
          last = rows.last
          if word == "!"
            rows << Item.new(:marker, :special)
          elsif word == "?" || word == "~"
            last.kind = TAGS[word] if last && last.kind == :marker
          elsif last && last.kind == :text
            last.value << word
          else
            rows << Item.new(:text, word)
          end
        end
        rows.map { |r| r.kind == :text ? r.value : "!" }.join
      end
    APP
      assert.equal(app.convert(""), "");
      assert.equal(app.convert("a,b,!,?,c,d"), "ab!cd");
      assert.equal(app.convert("!,?,雪,?,🍣"), "!雪🍣");
      assert.equal(app.convert("!,~,a,b"), "!ab");
    JS
  end

  def test_tree_collector_rechecks_tag_comparisons_after_an_aliased_write
    check(<<~'APP', 'render', <<~'JS')
      class Row
        attr_accessor :kind
        def initialize
          @kind = :original
        end
        def convert
          self.kind = :converted
        end
      end
      Chiburu.export(:render) do |source|
        rows = []
        source.split(",").each do |word|
          row = Row.new
          rows << row
          row.convert if word == "a"
        end
        rows.map { |row| row.kind == :converted ? "yes" : "no" }.join(":")
      end
    APP
      assert.equal(app.render(""), "");
      assert.equal(app.render("a,b,a"), "yes:no:yes");
      assert.equal(app.render("b"), "no");
    JS
  end

  def test_tree_collector_includes_the_state_at_append_before_a_lazy_hash_read
    check(<<~'APP', 'render', <<~'JS')
      class Row
        def initialize
          @options = nil
        end
        def options
          @options ||= {}
        end
      end
      Chiburu.export(:render) do |source|
        rows = []
        source.split(",").each do |word|
          row = Row.new
          rows << row
          row.options[:text] = word
        end
        rows.map { |row| row.options[:text] }.join(":")
      end
    APP
      assert.equal(app.render(""), "");
      assert.equal(app.render("a,b,雪"), "a:b:雪");
    JS
  end

  def test_scanner_decimal_does_not_need_a_numeric_value_to_exclude_strings
    check(<<~'APP', 'read', <<~'JS')
      require 'strscan'
      Chiburu.export(:read) do |source|
        src = StringScanner.new(source)
        if src.scan(/([a-z]+)|([0-9]+)|#([a-f0-9]+)/)
          val = src[1] || src[2]&.to_i || src[3].hex
          %w[one two three].include?(val) ? "named" : "other"
        else
          "miss"
        end
      end
    APP
      assert.equal(app.read("two"), "named");
      assert.equal(app.read("1"), "other");
      assert.equal(app.read("#a"), "other");
      assert.equal(app.read(""), "miss");
    JS
  end

  def test_scanner_decimal_or_hex_capture_does_not_change_the_callers_aliases
    check(<<~'APP', 'read', <<~'JS')
      require 'strscan'
      Chiburu.export(:read) do |text|
        scanner = StringScanner.new(text)
        result = +""
        until scanner.eos?
          if scanner.scan(/(?:([0-9]+)|x([0-9a-f]+));/)
            number = scanner[1]&.to_i || scanner[2].hex
            result << (number == 10 ? "Y" : "N")
          else
            break
          end
        end
        result
      end
    APP
      assert.equal(app.read(""), "");
      assert.equal(app.read("10;xa;xf;2;"), "YYNN");
    JS
  end

  def test_scanner_eof_does_not_assume_entry_bytes_after_a_loop_backedge
    check(<<~'APP', 'read', <<~'JS')
      require 'strscan'
      Chiburu.export(:read) do |text|
        source = +""
        scan = StringScanner.new(source)
        result = +""
        i = 0
        while i < 2
          result << (scan.eos? ? "-" : "+")
          source << text
          i += 1
        end
        result
      end
    APP
      assert.equal(app.read(""), "--");
      assert.equal(app.read("x"), "-+");
    JS
  end

  def test_scanner_eof_rechecks_an_empty_string_after_append
    check(<<~'APP', 'read', <<~'JS')
      require 'strscan'
      Chiburu.export(:read) do |text|
        source = +""
        scan = StringScanner.new(source)
        first = scan.eos?
        source << text
        first && !scan.eos? ? scan.rest : "-"
      end
    APP
      assert.equal(app.read(""), "-");
      assert.equal(app.read("雪"), "雪");
    JS
  end

  def test_loop_header_after_scanner_initialization_owns_the_first_store
    check(<<~'APP', 'pick', <<~'JS')
      require 'strscan'
      Chiburu.export(:pick) do |text|
        table = {}
        scan = StringScanner.new(text)
        until scan.eos?
          key = scan.getch
          table[key] = key
        end
        table["a"] ? "yes" : "no"
      end
    APP
      assert.equal(app.pick(""), "no");
      assert.equal(app.pick("雪"), "no");
      assert.equal(app.pick("ab"), "yes");
    JS
  end

  def test_loop_replaces_a_dictionary_without_rebinding_existing_references
    check(<<~'APP', 'pick', <<~'JS')
      require 'strscan'
      class Collector
        def run(text)
          @src = StringScanner.new(text)
          @table = {}
          until @src.eos?
            key = @src.getch
            old = @table[key]
            (@table[key] = {})[:content] = key
            if old
              old[:content] = "changed"
              @table[key][:previous] = "again"
            end
          end
          value = @table["a"]
          value ? value[:content].to_s + value[:previous].to_s : "-"
        end
      end
      Chiburu.export(:pick) { |text| Collector.new.run(text) }
    APP
      assert.equal(app.pick(""), "-");
      assert.equal(app.pick("雪"), "-");
      assert.equal(app.pick("aba"), "aagain");
      assert.equal(app.pick("a雪"), "a");
    JS
  end

  def test_nested_dictionary_distinguishes_symbol_lists_from_string_entries
    check(<<~'APP', 'pick', <<~'JS')
      require 'strscan'
      class Registry
        def run(text)
          scan = StringScanner.new(text)
          table = {}
          until scan.eos?
            key = scan.getch
            row = table[key] ||= {}
            (row[:items] ||= []) << key
            row["items"] = key
          end
          entry = table["a"]
          return "-" unless entry
          list = entry[:items]
          list ? list.join + ":" + entry["items"].to_s : "?"
        end
      end
      Chiburu.export(:pick) { |text| Registry.new.run(text) }
    APP
      assert.equal(app.pick(""), "-");
      assert.equal(app.pick("猫"), "-");
      assert.equal(app.pick("aba"), "aa:a");
      assert.equal(app.pick("aaa雪a"), "aaaa:a");
    JS
  end

  def test_loop_dictionary_and_array_share_one_ruby_object
    check(<<~'APP', 'pick', <<~'JS')
      require 'strscan'
      class Node
        attr_accessor :text
        def initialize(text)
          @text = text
        end
      end
      class Collection
        def run(text)
          @src = StringScanner.new(text)
          @table = {}
          items = []
          until @src.eos?
            key = @src.getch
            node = Node.new(key || "")
            items << node
            (@table[key] = {})[:content] = node
            @table[key][:other] = items.last
          end
          value = @table["a"]
          return "-" unless value
          first = value[:content]
          last = value[:other]
          return "?" unless first && last
          first.text = "ok"
          last.text
        end
      end
      Chiburu.export(:pick) { |text| Collection.new.run(text) }
    APP
      assert.equal(app.pick(""), "-");
      assert.equal(app.pick("雪"), "-");
      assert.equal(app.pick("a"), "ok");
      assert.equal(app.pick("a雪a"), "ok");
    JS
  end

  def test_tree_collector_symbol_guard_distinguishes_symbol_and_string_payloads
    check(<<~'APP', 'pick', <<~'JS')
      require 'strscan'
      class Entry
        attr_reader :kind, :payload
        def initialize(kind, payload)
          @kind = kind
          @payload = payload
        end
      end
      Chiburu.export(:pick) do |text|
        items = []
        scan = StringScanner.new(text)
        until scan.eos?
          item = items.last
          if item && item.kind == :word
            item.payload << "猫"
          end
          ch = scan.getch || ""
          if ch == "-"
            items << Entry.new(:separator, :dash)
          elsif ch == "+"
            items << Entry.new(:binary, ch.b)
          else
            items << Entry.new(:word, ch)
          end
        end
        first = items.first
        first && first.kind == :word ? first.payload.to_s : "-"
      end
    APP
      assert.equal(app.pick(""), "-");
      assert.equal(app.pick("-a"), "-");
      assert.equal(app.pick("a-"), "a猫");
      assert.equal(app.pick("雪猫"), "雪猫");
      assert.equal(app.pick("+a"), "-");
      assert.equal(app.pick("雪+"), "雪猫");
    JS
  end

  def test_tree_payload_converts_symbols_and_strings_through_the_same_reader
    check(<<~'APP', 'pick', <<~'JS')
      require 'strscan'
      class Token
        attr_reader :value
        def initialize(value)
          @value = value
        end
      end
      Chiburu.export(:pick) do |text|
        tokens = []
        scan = StringScanner.new(text)
        until scan.eos?
          ch = scan.getch || ""
          if ch == "-"
            tokens << Token.new(:separator)
          else
            tokens << Token.new(ch)
          end
        end
        tokens.map { |item| item.value.to_s }.join
      end
    APP
      assert.equal(app.pick(""), "");
      assert.equal(app.pick("雪-猫-"), "雪separator猫separator");
      assert.equal(app.pick("--"), "separatorseparator");
    JS
  end

  def test_recursive_deferred_publication_shares_one_dictionary_with_its_caller
    check(<<~'APP', 'pick', <<~'JS')
      require 'strscan'
      class Branch
        attr_reader :children
        def initialize
          @children = []
        end
      end
      class Reader
        def initialize
          @index = {}
          @stack = []
          @tree = @src = nil
        end
        def parse(parent, text)
          @stack.push([@tree, @src])
          @tree, @src = parent, StringScanner.new(text)
          until @src.eos?
            key = @src.getch
            item = Branch.new
            if key == ">"
              parse(item, @src.rest)
              @src.terminate
            end
            @tree.children << item
            (@index[key] = {})[:item] = item
            @index[key][:last] = @tree.children.last
          end
          @tree, @src = *@stack.pop
          nil
        end
        def describe(text)
          parse(Branch.new, text)
          a = @index["a"]
          saved = @index[">"]
          return "-" unless a && saved
          item = saved[:item]
          last = saved[:last]
          return "?" unless item && last
          item.children << Branch.new
          last.children.length.to_s
        end
      end
      Chiburu.export(:pick) { |text| Reader.new.describe(text) }
    APP
      assert.equal(app.pick(""), "-");
      assert.equal(app.pick(">x"), "-");
      assert.equal(app.pick(">a"), "2");
      assert.equal(app.pick(">a雪"), "3");
      assert.equal(app.pick(">>>a雪"), "2");
      assert.equal(app.pick("a>"), "1");
    JS
  end

  def test_symbol_conversion_observes_the_spelling_before_mutation
    check(<<~'APP', 'pick', <<~'JS')
      Chiburu.export(:pick) do |input|
        text = input.dup
        name = text.to_sym
        text << "!"
        (name == :word ? "+" : "-") + name.to_s + ":" + text
      end
    APP
      assert.equal(app.pick("word"), "+word:word!");
      assert.equal(app.pick(""), "-:!");
      assert.equal(app.pick("雪"), "-雪:雪!");
    JS
  end

  def test_tree_options_contain_lists_of_strings
    check(<<~'APP', 'pick', <<~'JS')
      require 'strscan'
      class Row
        attr_reader :options
        def initialize(key)
          @options = {parts: [key], name: key}
        end
      end
      Chiburu.export(:pick) do |text|
        scan = StringScanner.new(text)
        items = []
        until scan.eos?
          items << Row.new(scan.getch || "")
        end
        row = items.last
        row ? row.options[:parts].join + row.options[:name].to_s : "-"
      end
    APP
      assert.equal(app.pick(""), "-");
      assert.equal(app.pick("a雪"), "雪雪");
    JS
  end

  def test_normalizing_hash_default_rechecks_the_normalized_key
    check(<<~'APP', 'pick', <<~'JS')
      Chiburu.export(:pick) do |input|
        table = Hash.new do |hash, key|
          normalized = key.gsub(/[\s\p{Z}]+/, " ")
          key != normalized ? ">" + hash[normalized] : key
        end
        table[input]
      end
    APP
      assert.equal(app.pick(""), "");
      assert.equal(app.pick("ab"), "ab");
      assert.equal(app.pick("b   ab"), ">b ab");
      assert.equal(app.pick("雪　猫"), ">雪 猫");
    JS
  end

  def test_gsub_comparison_keeps_effects_and_distinct_replacements
    check(<<~'APP', 'pick', <<~'JS')
      Chiburu.export(:pick) do |text|
        same = text.gsub(/[a]+/, "a")
        again = same.gsub(/[a]+/, "a")
        different = same.gsub(/[a]+/, "b")
        (same != again ? "!" : $&.to_s) + (same == different ? "=" : "-")
      end
    APP
      assert.equal(app.pick("雪"), "=");
      assert.equal(app.pick("aa"), "a-");
    JS
  end

  def test_recursive_format_reads_a_registry_after_an_unrelated_cache_write
    check(<<~'APP', 'pick', <<~'JS')
      require 'strscan'
      class Part
        attr_reader :word, :children
        def initialize(word)
          @word, @children = word, []
        end
      end
      class Registry
        TEMPLATE = "<%s>"
        @entries = {a: false, b: nil, c: :yes}
        def self.warm
          @cache = {}
        end
        def self.describe(part)
          # A literal probe and a runtime probe see the same initialized
          # table, even when the stored value itself is nil or false.
          return "unexpected" if @entries.key?(:absent) || !@entries.key?(:b) || @entries[:a]
          key = part.word.to_sym
          text = @entries.key?(key) ? @entries[key].to_s : "-"
          head = TEMPLATE % text
          child = part.children.last
          child ? head + describe(child) : head
        end
      end
      Chiburu.export(:pick) do |text|
        Registry.warm
        rows = []
        scan = StringScanner.new(text)
        until scan.eos?
          word = scan.getch || ""
          part = Part.new(word)
          rows << part
          part.children << Part.new(word)
        end
        last = rows.last
        last ? Registry.describe(last) : ""
      end
    APP
      assert.equal(app.pick("xy"), "<-><->");
      assert.equal(app.pick("a"), "<false><false>");
      assert.equal(app.pick("ab"), "<><>");
      assert.equal(app.pick("xxc"), "<yes><yes>");
    JS
  end

  def test_rows_in_a_table_retain_the_array_element_identity
    check(<<~'APP', 'pick', <<~'JS')
      require 'strscan'
      class Entry
        attr_accessor :name
        def initialize(name)
          @name = name
        end
      end
      def lookup(text)
        table = {}
        entries = []
        scan = StringScanner.new(text)
        until scan.eos?
          name = scan.getch || ""
          entry = Entry.new(name)
          entries << entry
          table[name] = [name, nil, entries.last]
        end
        row = table["a"]
        return "-" unless row
        node = row[2]
        return "?" unless node
        node.name = "changed"
        last = entries.last
        last ? row[0].to_s + ":" + last.name : "-"
      end
      Chiburu.export(:pick) { |text| lookup(text) }
    APP
      assert.equal(app.pick(""), "-");
      assert.equal(app.pick("a雪"), "a:雪");
      assert.equal(app.pick("aa"), "a:changed");
    JS
  end

  def test_loop_hash_invokes_the_default_only_for_missing_keys
    check(<<~'APP', 'pick', <<~'JS')
      require 'strscan'
      Chiburu.export(:pick) do |text|
        table = Hash.new { |_, key| key == "a" ? "missing" : "absent" }
        scan = StringScanner.new(text)
        until scan.eos?
          key = scan.getch || ""
          table[key] = key == "b" ? nil : key
        end
        table["a"].to_s + ":" + table["b"].to_s
      end
    APP
      assert.equal(app.pick(""), "missing:absent");
      assert.equal(app.pick("abb"), "a:");
      assert.equal(app.pick("b"), "missing:");
    JS
  end

  def test_index_preserves_the_original_node_and_its_lexical_default
    check(<<~'APP', 'pick', <<~'JS')
      require 'strscan'
      class Part
        attr_accessor :value
        def initialize(value)
          @value = value
        end
      end
      Chiburu.export(:pick) do |text|
        rows = []
        table = Hash.new { |_, _| nil }
        scan = StringScanner.new(text)
        until scan.eos?
          key = scan.getch || ""
          rows << Part.new(key)
          table[key] = rows.last
        end
        entry = table["a"]
        entry.value = "changed" if entry
        last = rows.last
        last ? last.value : "-"
      end
    APP
      assert.equal(app.pick(""), "-");
      assert.equal(app.pick("a"), "changed");
      assert.equal(app.pick("a雪"), "雪");
    JS
  end

  def test_lazy_dictionary_on_a_loop_object_starts_as_nil
    check(<<~'APP', 'pick', <<~'JS')
      require 'strscan'
      class Part
        def initialize
          @options = nil
        end
        def options
          @options ||= {}
        end
      end
      Chiburu.export(:pick) do |text|
        rows = []
        scan = StringScanner.new(text)
        until scan.eos?
          previous = rows.last
          previous.options[:tail] = "!" if previous
          rows << Part.new
          scan.getch
        end
        first = rows.first
        first ? first.options[:tail].to_s : "-"
      end
    APP
      assert.equal(app.pick(""), "-");
      assert.equal(app.pick("a"), "");
      assert.equal(app.pick("a雪"), "!");
    JS
  end

  def test_missing_method_on_a_runtime_symbol_raises_on_its_own_arm
    check(<<~'APP', 'pick', <<~'JS')
      Chiburu.export(:pick) do |text|
        begin
          text.to_sym.split(",").first
        rescue NoMethodError => error
          error.name.to_s
        end
      end
    APP
      assert.equal(app.pick("x,y"), "split");
      assert.equal(app.pick("雪"), "split");
    JS
  end

  def test_loop_reads_a_recursive_hash_default_before_any_store
    check(<<~'APP', 'pick', <<~'JS')
      require 'strscan'
      class Word
        attr_reader :name, :children
        def initialize(name)
          @name, @children = name, []
        end
      end
      class Book
        def initialize
          @entries = {}
          @entries.default_proc = ->(table, key) { key == "x" ? "unknown" : nil }
        end
        def describe(word)
          note = @entries[word.name].to_s
          child = word.children.last
          child ? note + describe(child) : note
        end
        def run(text)
          scan = StringScanner.new(text)
          words = []
          until scan.eos?
            word = Word.new(scan.getch || "")
            words << word
            word.children << Word.new("x")
          end
          last = words.last
          return "-" unless last
          scan.reset
          output = ""
          until scan.eos?
            scan.getch
            output << describe(last)
          end
          output
        end
      end
      Chiburu.export(:pick) { |text| Book.new.run(text) }
    APP
      assert.equal(app.pick(""), "-");
      assert.equal(app.pick("ab"), "unknownunknown");
      assert.equal(app.pick("x"), "unknownunknown");
      assert.equal(app.pick("雪"), "unknown");
    JS
  end

  def test_recursive_hash_default_shares_an_object_index_across_calls
    check(<<~'APP', 'pick', <<~'JS')
      require 'strscan'
      class Word
        attr_reader :name, :children
        def initialize(name)
          @name, @children = name, []
        end
      end
      class Book
        def initialize
          @entries = {}
          @entries.default_proc = ->(table, key) { nil }
        end
        def describe(word)
          entry = @entries[word.name]
          @entries[word.name] = word
          note = entry ? entry.name : "-"
          child = word.children.last
          child ? note + describe(child) : note
        end
        def run(text)
          scan = StringScanner.new(text)
          words = []
          until scan.eos?
            word = Word.new(scan.getch || "")
            words << word
            word.children << Word.new("x")
          end
          last = words.last
          return "-" unless last
          scan.reset
          output = ""
          until scan.eos?
            scan.getch
            output << describe(last)
          end
          output
        end
      end
      Chiburu.export(:pick) { |text| Book.new.run(text) }
    APP
      assert.equal(app.pick(""), "-");
      assert.equal(app.pick("ab"), "--bx");
      assert.equal(app.pick("xx"), "-xxx");
      assert.equal(app.pick("雪"), "--");
    JS
  end

  def test_recursive_default_uses_the_original_lexical_receiver
    check(<<~'APP', 'pick', <<~'JS')
      require 'strscan'
      class Word
        attr_reader :name, :children
        def initialize(name)
          @name, @children = name, []
        end
      end
      class Book
        def initialize
          @entries = {}
          @entries.default_proc = ->(table, key) { key == "x" ? "unknown" : nil }
        end
        def describe(word)
          note = @entries[word.name].to_s
          child = word.children.last
          child ? note + describe(child) : note
        end
        def run(text)
          scan = StringScanner.new(text)
          words = []
          until scan.eos?
            key = scan.getch || ""
            @entries[key] = key
            word = Word.new(key)
            words << word
            word.children << Word.new("x")
          end
          last = words.last
          last ? describe(last) : "-"
        end
      end
      Chiburu.export(:pick) { |text| Book.new.run(text) }
    APP
      assert.equal(app.pick(""), "-");
      assert.equal(app.pick("ab"), "bunknown");
      assert.equal(app.pick("x雪"), "雪x");
    JS
  end

  def test_tree_collector_recurses_into_the_just_appended_node
    check(<<~'APP', 'parse', <<~'JS')
      require 'strscan'
      class Node
        attr_reader :children
        def initialize
          @children = []
        end
      end

      class Reader
        FIELD = +"kind"

        def initialize
          @stack = []
          @parent = nil
          @scanner = nil
        end

        def parse(parent, text)
          @stack.push([@parent, @scanner])
          @parent, @scanner = parent, StringScanner.new(text)
          until @scanner.eos?
            attrs = {}
            attrs[FIELD] = @scanner.getch
            part = attrs[FIELD]
            node = Node.new
            @parent.children << node
            parse(node, @scanner.rest) if part == ">"
          end
          @parent, @scanner = *@stack.pop
          nil
        end

        def self.show(n)
          "(" + n.children.map { |c| show(c) }.join + ")"
        end
      end
      Chiburu.export(:parse) do |text|
        root = Node.new
        Reader.new.parse(root, text)
        Reader.show(root)
      end
    APP
      function expected(input) {
        return "(" + input.map((ch, i) =>
          ch === ">" ? expected(input.slice(i + 1)) : "()"
        ).join("") + ")";
      }
      for (const input of ["", "a", ">a", ">>雪🐈", "x>y", "x", ">>>>z"]) {
        assert.equal(app.parse(input), expected(Array.from(input)));
      }
    JS
  end

  def test_recursive_membership_reads_an_unchanged_string_table
    check(<<~'APP', 'mark', <<~'JS')
      require 'strscan'
      class Part
        attr_reader :word, :children
        def initialize(word)
          @word, @children = word, []
        end
      end

      class Matcher
        WORDS = %w[a b c d e f g h a]
        ENABLED = Hash.new(true)
        ENABLED["a"] = false
        ENABLED["b"] = true
        KINDS = {"b" => :plus, "c" => :minus}
        def mark(part)
          flag = WORDS.include?(part.word) ? "+" : "-"
          result = ENABLED[part.word] ? flag : "*"
          kind = KINDS[part.word]
          result = kind == :plus ? "B" : "C" if kind
          child = part.children.last
          child ? result + mark(child) : result
        end
      end

      Chiburu.export(:mark) do |text|
        roots = []
        scanner = StringScanner.new(text)
        until scanner.eos?
          word = scanner.getch || ""
          part = Part.new(word)
          roots << part
          part.children << Part.new(word)
        end
        last = roots.last
        last ? Matcher.new.mark(last) : ""
      end
    APP
      assert.equal(app.mark(""), "");
      assert.equal(app.mark("aZhb"), "BB");
      assert.equal(app.mark("c"), "CC");
      assert.equal(app.mark("g"), "++");
      assert.equal(app.mark("a雪"), "--");
      assert.equal(app.mark("a"), "**");
    JS
  end

  def test_recursive_iterator_populates_a_temporary_node_and_shares_its_scanner
    check(<<~'APP', 'parse', <<~'JS')
      require 'strscan'
      class Branch
        attr_accessor :children
        attr_reader :pieces, :options
        def initialize(text, start = 0)
          @options = {start: start}
          @pieces = [text, text]
          @children = []
        end
      end

      class Cursor < StringScanner
        attr_accessor :count
        def initialize(text)
          super(text)
          @count = 0
        end
      end

      class Reader
        def initialize
          @config = {nest: true, ignored: []}
          @stack = []
          @tree = @src = nil
        end

        def parse(node, text = nil)
          @stack.push([@tree, @src])
          @tree, @src = node, (text ? Cursor.new(text) : @src)
          raise "lost offset" if !text && node.options[:start] < 1
          until @src.eos?
            @src.count += 1
            ch = @src.getch
            item = Branch.new(@src.rest)
            @tree.children << item
            if ch == ">" && @config[:nest] && !@config[:disabled]
              parse(item, @src.rest)
            elsif ch == "@"
              raise "unexpected arity" unless method(:visit).arity == 1
              raise "missing parent" unless visit(item)
            elsif ch == "+"
              children(item)
            end
          end
          @tree, @src = *@stack.pop
          nil
        end

        def visit(item)
          @stack.push(@tree)
          @tree = item
          @tree.children << Branch.new("")
          @tree = @stack.pop
        end

        def children(item)
          nested = Branch.new("", @src.pos)
          outer = @src
          item.pieces.each do |word|
            if word
              @src = Cursor.new(word)
              parse(nested)
              raise "cursor" unless @src.eos? && @src.count == word.length
            end
          end
          @src = outer
          item.children = nested.children
          nil
        end

        def self.show(node)
          "(" + node.children.map { |child| show(child) }.join + ")"
        end
      end

      Chiburu.export(:parse) do |input|
        root = Branch.new("")
        Reader.new.parse(root, input)
        Reader.show(root)
      end
    APP
      function expected(chars) {
        return "(" + chars.map((ch, i) => {
          if (ch === ">") return expected(chars.slice(i + 1));
          if (ch === "@") return "(())";
          if (ch === "+") return "(" + expected(chars.slice(i + 1)).slice(1, -1).repeat(2) + ")";
          return "()";
        }).join("") + ")";
      }
      for (const input of ["", "a", ">a", ">>🐈", "+a", ">+猫", "+>a", "++🐈", "+++a", ">++雪", "@a", ">@猫", "+@a", "+a"]) {
        assert.equal(app.parse(input), expected(Array.from(input)), input);
      }
    JS
  end

  def test_iterator_scratch_cursor_is_restored_even_on_zero_trips
    check(<<~'APP', 'read', <<~'JS')
      require 'strscan'
      class Reader
        def read(text)
          @cursor = StringScanner.new("old")
          prior = @cursor
          output = +""
          text.lines.each do |part|
            @cursor = StringScanner.new(part)
            output << @cursor.getch if !@cursor.eos?
          end
          @cursor = prior
          output + @cursor.rest
        end
      end
      Chiburu.export(:read) { |text| Reader.new.read(text) }
    APP
      assert.equal(app.read(""), "old");
      assert.equal(app.read("one"), "oold");
      assert.equal(app.read("雪山\n🐈\n"), "雪🐈old");
    JS
  end

  def test_iterator_cannot_forget_an_observable_cursor
    error = assert_raises(RackRelease::BuildFailed) do
      build(<<~'APP') { flunk }
        require 'strscan'
        class Reader
          def read(text)
            @cursor = StringScanner.new("old")
            seen = +""
            text.lines.each do |part|
              seen << @cursor.rest
              @cursor = StringScanner.new(part)
            end
            seen
          end
        end
        Chiburu.export(:read) { |text| Reader.new.read(text) }
      APP
    end
    assert_includes error.message, 'iterator field @cursor is read before it is overwritten'
  end

  def test_loop_updates_the_pattern_and_its_flags_between_scans
    check(<<~'APP', 'run', <<~'JS')
      require 'strscan'
      Chiburu.export(:run) do |input|
        scanner = StringScanner.new(input)
        pattern = /a/
        count = 0
        until scanner.eos?
          break unless scanner.scan(pattern)
          count += 1
          pattern = /b/i
        end
        count.to_s + ":" + scanner.rest
      end
    APP
      for (const [input, expected] of [
        ["", "0:"], ["aa", "1:a"], ["abbB", "4:"], ["é", "0:é"],
        ["b", "0:b"], ["aB猫", "2:猫"], ["a" + "b".repeat(100), "101:"]
      ]) assert.equal(app.run(input), expected, input);
    JS
  end

  def test_capture_iterator_keeps_arrays_and_strings_under_disjoint_keys
    check(<<~'APP', 'attrs', <<~'JS')
      class Attributes
        FIELD = +"name"
        TOKEN = /#([A-Za-z]+)|\.([^\s.#]+)/

        def self.parse(input, opts)
          input.scan(TOKEN).each do |key, value|
            if key
              (opts[:name] ||= []) << key
            else
              opts[FIELD] = value
            end
          end
        end
      end
      Chiburu.export(:attrs) do |input|
        data = {}
        Attributes.parse(input, data)
        a = data[:name]
        "#{data['name']}|#{a ? a.join(',') : ''}"
      end
    APP
      for (const [input, expected] of [
        ["", "|"], [".red", "red|"], ["#a", "|a"], [".a.b", "b|"],
        ["#a.b.c#d", "c|a,d"], [".雪.猫#tag", "猫|tag"],
        ["#b".repeat(100), "|" + Array(100).fill("b").join(",")], ["", "|"]
      ]) assert.equal(app.attrs(input), expected, input);
    JS
  end

  def test_nested_scan_exports_the_inner_exception_and_backtrace
    check(<<~'APP', 'try_parse', <<~'JS')
      Chiburu.export(:try_parse) do |input|
        begin
          input.scan(/([a-z]+)/).each do |word, _|
            next unless word
            word.scan(/([a-z])/).each do |letter, _|
              raise "bad-" + letter if letter == "x"
            end
          end
          "ok"
        rescue RuntimeError => e
          e.message + ":" + e.backtrace.length.to_s
        end
      end
    APP
      for (const input of ["", "a", "x", "ab cd efx", "zz", "🐈x"]) {
        const result = app.try_parse(input);
        if (input.includes("x")) {
          const [message, depth] = result.split(":");
          assert.equal(message, "bad-x");
          assert.ok(Number(depth) >= 3);
        } else assert.equal(result, "ok");
      }
    JS
  end

  def test_nested_scan_preserves_the_outer_hash_across_zero_trips
    check(<<~'APP', 'attrs', <<~'JS')
      class Attributes
        FIELD = 'class'
        TOKEN = /#([A-Za-z][\w:-]*)|\.([^\s.#]+)/
        def self.parse(input, opts)
          input.scan(/([^;]+)(;?)/).each do |part, sep|
            next unless part
            part.scan(TOKEN).each do |id_attr, class_attr|
              if class_attr
                opts[FIELD] = "#{opts[FIELD]} #{class_attr}".lstrip
              else
                opts['id'] = id_attr
              end
            end
          end
        end
      end
      Chiburu.export(:attrs) do |input|
        data = {}
        Attributes.parse(input, data)
        "#{data['class']}|#{data['id']}"
      end
    APP
      for (const [input, expected] of [
        ["", "|"], ["no attributes", "|"], [".red;#a;#b.blue", "red blue|b"],
        ["#a.b.c#d", "b c|d"], [".雪;.猫#tag", "雪 猫|tag"], [";;", "|"],
        [".b;".repeat(100), Array(100).fill("b").join(" ") + "|"]
      ]) assert.equal(app.attrs(input), expected, input);
    JS
  end

  def test_global_replacement_uses_a_runtime_pattern_and_capture
    check(<<~'APP', 'unquote', <<~'JS')
      Chiburu.export(:unquote) do |input|
        separator = Regexp.escape(input[0] || "x")
        body = input.dup
        alias_body = body
        changed = body.gsub!(/\\(\}|#{separator})/, '\1')
        (changed ? "y" : "n") + alias_body
      end
    APP
      for (const [input, expected] of [
        ["", "n"], ["x", "nx"], ["#\\#\\}", "y##}"], ["a\\b", "na\\b"], ["雪\\雪", "y雪雪"],
        [".\\.\\}\\x", "y..}\\x"], [".\\abc", "n.\\abc"]
      ]) assert.equal(app.unquote(input), expected, input);
    JS
  end

  def test_scan_discovers_an_array_write_only_after_a_repeated_key
    check(<<~'APP', 'edit', <<~'JS')
      Chiburu.export(:edit) do |text|
        seen = {}
        duplicates = []
        text.scan(/(.)(.)/).each do |key, value|
          duplicates << value if seen.key?(key)
          seen[key] = value
        end
        duplicates.join
      end
    APP
      for (const [input, output] of [["", ""], ["a1", ""], ["a1a2", "2"], ["a1b2a雪b猫a!", "雪猫!"]]) {
        assert.equal(app.edit(input), output, input);
      }
    JS
  end

  def test_scan_membership_reads_the_collector_before_its_first_store
    check(<<~'APP', 'duplicates', <<~'JS')
      Chiburu.export(:duplicates) do |input|
        seen = {}
        repeats = +""
        input.scan(/([a-z]+)=([0-9]+)/).each do |key, value|
          repeats << key if seen.key?(key)
          seen[key] = value
        end
        repeats
      end
    APP
      assert.equal(app.duplicates(""), "");
      assert.equal(app.duplicates("a=1 b=2 c=3"), "");
      assert.equal(app.duplicates("a=1 b=2 a=3 b=4 b=5"), "abb");
      assert.equal(app.duplicates("a=2"), "");
    JS
  end

  def test_published_iterator_hash_keeps_the_original_alias
    check(<<~'APP', 'last', <<~'JS')
      require 'strscan'
      class Item
        attr_reader :table
        def initialize(table)
          @table = table
        end
      end

      Chiburu.export(:last) do |text|
        items = []
        scanner = StringScanner.new(text)
        until scanner.eos?
          table = {}
          line = scanner.scan(/[^;]+;?/) || scanner.getch
          line.scan(/([a-z]+)=([0-9]+)/).each do |key, value|
            table[key] = value
          end
          items << Item.new(table)
          table["z"] = "yes"
        end
        item = items.last
        item ? (item.table["x"] || "-") + item.table["z"] : ""
      end
    APP
      assert.equal(app.last(""), "");
      assert.equal(app.last("x=1"), "1yes");
      assert.equal(app.last("x=2;y=3"), "-yes");
      assert.equal(app.last("x=7;x=4 x=5 z=1"), "5yes");
    JS
  end

  def test_scan_returns_a_row_per_match_with_optional_captures
    check(<<~'APP', 'scan', <<~'JS')
      Chiburu.export(:scan) do |input|
        output = +""
        input.scan(/([a-z]+)([0-9]+)?/).each do |key, number|
          output << key if key
          output << (number || "-")
          output << ";"
        end
        output
      end
    APP
      assert.equal(app.scan(""), "");
      assert.equal(app.scan("123"), "");
      assert.equal(app.scan("a x2"), "a-;x2;");
      assert.equal(app.scan("abc12,猫qq3"), "abc12;qq3;");
      assert.equal(app.scan("a ".repeat(100)), "a-;".repeat(100));
    JS
  end

  def test_recursive_tree_map_binds_keyword_values_at_each_call
    check(<<~'APP', 'parse', <<~'JS')
      require 'strscan'
      class Node
        attr_reader :children
        def initialize
          @children = []
        end
      end

      class Reader
        def initialize
          @stack = []
          @parent = nil
          @scanner = nil
        end

        def parse(parent, text)
          @stack.push([@parent, @scanner])
          @parent, @scanner = parent, StringScanner.new(text)
          until @scanner.eos?
            part = @scanner.getch
            node = Node.new
            @parent.children << node
            parse(node, @scanner.rest) if part == ">"
          end
          @parent, @scanner = *@stack.pop
          nil
        end

        def show(n, alternate: false)
          "(" + n.children.map { |c| show(c, alternate: !alternate) }.join + (alternate ? "!" : ")")
        end
      end
      Chiburu.export(:parse) do |text|
        root = Node.new
        Reader.new.parse(root, text)
        Reader.new.show(root)
      end
    APP
      function expected(input, alternate = false) {
        return "(" + input.map((c, i) => c === ">" ? expected(input.slice(i + 1), !alternate) : (alternate ? "()" : "(!")).join("")
          + (alternate ? "!" : ")");
      }
      for (const text of ["", ">", "a>🙂", ">>>x", "<><", "雪", ">>abcdef"]) {
        assert.equal(app.parse(text), expected(Array.from(text)));
      }
    JS
  end

  def test_initialized_hash_reads_its_entries_before_running_the_default_block
    check(<<~'APP', 'check', <<~'JS')
      class Memo
        TABLE = Hash.new do |cache, key|
          cache[key] = :saved
          :returned
        end
        TABLE["one"] = :first
        TABLE["two"] = :second

        def run(key)
          status = TABLE.key?(key) ? "hit" : "miss"
          before = TABLE[key].to_s
          after = TABLE[key].to_s
          TABLE[key] = :changed
          status + ":" + before + ":" + after + ":" + TABLE[key].to_s
        end
      end
      Chiburu.export(:check) { |key| Memo.new.run(key) }
    APP
      for (const key of ["one", "two", "猫", "one", "猫", ""]) {
        const kind = {one: "first", two: "second"}[key];
        assert.equal(app.check(key), kind ? "hit:" + kind + ":" + kind + ":changed" :
          "miss:returned:saved:changed");
      }
    JS
  end

  def test_saved_hash_preserves_string_and_integer_keys_with_the_same_spelling
    check(<<~'APP', 'read', <<~'JS')
      class Table
        CACHE = Hash.new do |table, key|
          table[key] = key.kind_of?(Integer) ? :number : :text
        end
        CACHE["1"] = :one
        CACHE[1] = :first
        CACHE[-2] = :negative
        def run(s)
          n = s.to_i
          before = CACHE[s].to_s + ":" + CACHE[n].to_s
          CACHE[n] = :changed
          before + ":" + CACHE[s].to_s + ":" + CACHE[n].to_s
        end
      end
      Chiburu.export(:read) { |s| Table.new.run(s) }
    APP
      for (const [text, a, b] of [["1","one","first"], ["01","text","first"],
        ["-2","text","negative"], ["0","text","number"], ["1","one","first"]]) {
        assert.equal(app.read(text), [a,b,a,"changed"].join(":"));
      }
    JS
  end

  def test_saved_hash_separates_mixed_default_writes_to_an_empty_table
    check(<<~'APP', 'read', <<~'JS')
      class Table
        CACHE = Hash.new do |table, key|
          table[key] = key.kind_of?(Integer) ? :number : :text
        end
        def run(s)
          n = s.length
          a = CACHE[n]
          before = CACHE.key?(s) ? "hit" : "miss"
          b = CACHE[s]
          a.to_s + ":" + before + ":" + b.to_s + ":" + CACHE[n].to_s
        end
      end
      Chiburu.export(:read) { |s| Table.new.run(s) }
    APP
      for (const text of ["1", "", "猫", "1"]) assert.equal(app.read(text), "number:miss:text:number");
    JS
  end

  def test_tree_collector_reuses_an_index_guard_only_until_an_alias_writes
    check(<<~'APP', 'read', <<~'JS')
      class Entry
        attr_reader :kind, :value
        def initialize(kind, value)
          @kind = kind
          @value = value
        end
      end
      Chiburu.export(:read) do |source|
        entries = []
        source.split(",").each do |word|
          if word == "-"
            entries << Entry.new(:separator, :dash)
          else
            entries << Entry.new(:text, word)
          end
        end
        other = entries
        text = if entries.first && entries.first.kind == :text
                 entries[0].value.upcase
               else
                 "?"
               end
        other.clear
        other << Entry.new(:separator, :dash)
        text + ":" + entries.first.value.to_s
      end
    APP
      assert.equal(app.read("one,-"), "ONE:dash");
      assert.equal(app.read("-,two"), "?:dash");
      assert.equal(app.read(""), "?:dash");
    JS
  end

  def test_destructive_walk_checks_recursive_calls_after_their_bodies_converge
    check(<<~'APP', 'visit', <<~'JS')
      class Row
        attr_reader :name
        def initialize(name)
          @name = name
        end
      end

      def visit(text)
        rows = []
        text.split(",").each { |name| rows << Row.new(name) }
        rows.map! do |row|
          if row.name.start_with?("+")
            visit(row.name[1..])
          else
            row.name
          end
        end
        "(" + rows.join + ")"
      end

      Chiburu.export(:visit) { |source| visit(source) }
    APP
      assert.equal(app.visit(""), "()");
      assert.equal(app.visit("a,b"), "(ab)");
      assert.equal(app.visit("a,+b"), "(a(b))");
      assert.equal(app.visit("++雪,+c"), "(((雪))(c))");
    JS
  end

  def test_destructive_walk_rejects_recursive_writes_through_a_parent
    error = assert_raises(RackRelease::BuildFailed) do
      build(<<~'APP') { flunk }
        class Row
          attr_reader :children
          def initialize
            @children = []
          end

          def self.visit(node, text)
            if text.start_with?("!")
              node.children.clear
            else
              node.children.map! do |child|
                visit(node, "!") if text == "X"
                child
              end
            end
            text
          end
        end

        Chiburu.export(:visit) do |source|
          rows = []
          source.split(",").each do |_|
            row = Row.new
            rows << row
            row.children << Row.new
          end
          first = rows.last
          first ? Row.visit(first, source) : ""
        end
      APP
    end
    assert_includes error.message, 'callback may modify its source Array'
  end

  def test_destructive_walk_changes_the_contents_of_an_aliased_field
    check(<<~'APP', 'convert', <<~'JS')
      class Row
        attr_reader :name, :children
        def initialize(name)
          @name, @children = name, []
        end
      end
      Chiburu.export(:convert) do |source|
        rows = []
        source.split(";").each do |line|
          row = Row.new(line)
          rows << row
          line.split(",").each { |word| row.children << Row.new(word) }
          same = row.children
          begin
            row.children.map! do |child|
              break if child.name == "!"
              raise "stop" if child.name == "?"
              [child, child]
            end
          rescue RuntimeError
          end
          same.flatten!
          same.map! { |child| [child, child] }
          row.children.flatten!
          raise "changed identity" unless same.equal?(row.children)
        end
        rows.map { |row| row.children.map { |child| child.name }.join }.join(";")
      end
    APP
      assert.equal(app.convert(""), "");
      assert.equal(app.convert("a,b;c"), "aaaabbbb;cccc");
      assert.equal(app.convert("a,!,b;c,?,d"), "aaaa!!bb;cccc??dd");
      assert.equal(app.convert(";雪,🍣"), ";雪雪雪雪🍣🍣🍣🍣");
    JS
  end

  def test_destructive_walk_tracks_the_field_of_each_loaded_row
    check(<<~'APP', 'convert', <<~'JS')
      class Item
        attr_reader :name, :children
        def initialize(name)
          @name, @children = name, []
        end
      end
      Chiburu.export(:convert) do |source|
        rows = []
        source.split(";").each do |line|
          row = Item.new(line)
          rows << row
          line.split(",").each { |item| row.children << Item.new(item) }
        end
        rows.each do |row|
          list = row.children
          row.children.map! { |child| [child, child] }
          list.flatten!
          raise "identity" unless list.equal?(row.children)
        end
        rows.map { |row| row.children.map { |child| child.name }.join }.join(";")
      end
    APP
      assert.equal(app.convert(""), "");
      assert.equal(app.convert("a,b;c"), "aabb;cc");
      assert.equal(app.convert(";雪,🍣"), ";雪雪🍣🍣");
    JS
  end

  def test_destructive_walk_rejects_an_aliased_read_of_the_changed_prefix
    error = assert_raises(RackRelease::BuildFailed) do
      build(<<~'APP') { flunk }
        class Item
          attr_reader :name, :children
          def initialize(name)
            @name, @children = name, []
          end
        end
        Chiburu.export(:convert) do |source|
          rows = []
          source.split(";").each do |line|
            row = Item.new(line)
            rows << row
            line.split(",").each { |item| row.children << Item.new(item) }
            list = row.children
            row.children.map! do |child|
              list.first.name
              [child, child]
            end
            list.flatten!
          end
          rows.length.to_s
        end
      APP
    end
    assert_includes error.message, 'reads a partially transformed Array'
  end

  def test_destructive_walk_keeps_the_captured_header_after_field_replacement
    check(<<~'APP', 'convert', <<~'JS')
      class Row
        attr_reader :name
        attr_accessor :children
        def initialize(name)
          @name, @children = name, []
        end
      end
      Chiburu.export(:convert) do |source|
        rows = []
        source.split(";").each do |line|
          row = Row.new(line)
          rows << row
          line.split(",").each { |word| row.children << Row.new(word) }
          old = row.children
          old.map! { |child| [child, child] }
          row.children = []
          old.flatten!
          row.children << Row.new("ok")
        end
        rows.map { |row| row.children.map { |child| child.name }.join }.join(";")
      end
    APP
      assert.equal(app.convert(""), "");
      assert.equal(app.convert("a,b;c"), "ok;ok");
      assert.equal(app.convert(";雪,🍣"), "ok;ok");
    JS
  end

  def test_destructive_walk_filter_updates_the_prefix_but_keeps_the_unvisited_suffix
    check(<<~'APP', 'render', <<~'JS')
      class Row
        attr_reader :name
        def initialize(name)
          @name = name
        end
      end
      Chiburu.export(:render) do |source|
        rows = []
        source.split(",").each { |word| rows << Row.new(word) }
        same = rows
        before = rows.dup
        begin
          rows.delete_if do |row|
            break if row.name == "!"
            raise "stop" if row.name == "?"
            row.name == "-"
          end
        rescue RuntimeError
        end
        same.keep_if { |row| row.name != "x" }
        same.map { |row| row.name }.join + ":" + before.map { |row| row.name }.join
      end
    APP
      for (const [input, expected] of [["", ":"], ["-,-", ":--"], ["a,-,b,x", "ab:a-bx"],
          ["-,b,-,!,-", "b!-:-b-!-"], ["-,雪,-,?,-", "雪?-:-雪-?-"], ["!,x,-", "!-:!x-"]]) {
        assert.equal(app.render(input), expected);
      }
    JS
  end

  def test_destructive_walk_keeps_child_tags_separate_from_the_parent_layout
    check(<<~'APP', 'convert', <<~'JS')
      class TreeRow
        attr_accessor :kind
        attr_reader :children, :name
        def initialize(kind, name)
          @kind, @name, @children = kind, name, []
        end
      end
      Chiburu.export(:convert) do |source|
        roots = []
        source.split(";").each do |part|
          node = TreeRow.new(:parent, part)
          roots << node
          part.split(",").each { |word| node.children << TreeRow.new(:text, word) }
          node.kind = :finished
          node.children.map! do |child|
            child.kind == :text ? child : child.unreachable
          end.flatten!
        end
        roots.length.to_s
      end
    APP
      assert.equal(app.convert(""), "0");
      assert.equal(app.convert("a,b;c"), "2");
      assert.equal(app.convert("雪;あ,い;👋"), "3");
    JS
  end

  def test_destructive_walk_drops_the_tag_after_an_aliased_append
    error = assert_raises(RackRelease::BuildFailed) do
      build(<<~'APP') { flunk }
        class TreeRow
          attr_reader :kind, :children
          def initialize(kind)
            @kind, @children = kind, []
          end
        end
        Chiburu.export(:render) do |source|
          roots = []
          source.split(";").each do |part|
            node = TreeRow.new(:parent)
            roots << node
            part.split(",").each { |_| node.children << TreeRow.new(:text) }
            other = node.children
            other << TreeRow.new(:parent)
            node.children.map! { |child| child.kind == :text ? child : child.visible }
          end
          roots.length.to_s
        end
      APP
    end
    assert_includes error.message, 'TreeRow#visible'
  end

  def test_destructive_walk_empty_children_still_change_the_array
    check(<<~'APP', 'render', <<~'JS')
      class Row
        def initialize(text)
          @text = text
        end
      end
      Chiburu.export(:render) do |source|
        rows = []
        source.split(",").each { |word| rows << Row.new(word) }
        changed = rows.map! { |_| [] }.flatten!
        (changed ? "changed" : "original") + ":" + rows.length.to_s
      end
    APP
      assert.equal(app.render(""), "original:0");
      assert.equal(app.render("a,b"), "changed:0");
    JS
  end

  def test_destructive_walk_break_preserves_the_current_and_following_rows
    check(<<~'APP', 'render', <<~'JS')
      class Row
        attr_reader :text
        def initialize(text)
          @text = text
        end
      end
      Chiburu.export(:render) do |source|
        rows = []
        source.split(",").each { |word| rows << Row.new(word) }
        rows.map! do |row|
          break if row.text == "!"
          [row, row]
        end
        rows.flatten!
        rows.map { |row| row.text }.join
      end
    APP
      assert.equal(app.render(""), "");
      assert.equal(app.render("a,b"), "aabb");
      assert.equal(app.render("!,a"), "!a");
      assert.equal(app.render("a,!,b"), "aa!b");
    JS
  end

  def test_destructive_walk_can_change_the_element_class
    check(<<~'APP', 'render', <<~'JS')
      class Row
        attr_reader :text
        def initialize(text)
          @text = text
        end
      end
      Chiburu.export(:render) do |source|
        rows = []
        source.split(",").each { |word| rows << Row.new(word) }
        alias_of_rows = rows
        rows.collect! { |row| row.text }
        alias_of_rows.join(":")
      end
    APP
      assert.equal(app.render(""), "");
      assert.equal(app.render("a,B,雪"), "a:B:雪");
    JS
  end

  def test_destructive_walk_carries_the_original_cause_out_of_the_block
    check(<<~'APP', 'render', <<~'JS')
      class Row
        attr_reader :text
        def initialize(text)
          @text = text
        end
      end
      Chiburu.export(:render) do |source|
        rows = []
        source.split(",").each { |word| rows << Row.new(word) }
        begin
          rows.map! do |row|
            begin
              raise ArgumentError, row.text if row.text.start_with?("!")
              row
            rescue ArgumentError
              raise "invalid"
            end
          end
          "done"
        rescue RuntimeError => e
          e.cause.message
        end
      end
    APP
      assert.equal(app.render("ok"), "done");
      assert.equal(app.render("ok,!bad,two"), "!bad");
    JS
  end

  def test_destructive_walk_rejects_mutation_through_an_alias_of_the_source
    error = assert_raises(RackRelease::BuildFailed) do
      build(<<~'APP') { flunk }
        class Row
          def initialize(text)
            @text = text
          end
        end
        Chiburu.export(:render) do |source|
          rows = []
          source.split(",").each { |word| rows << Row.new(word) }
          same = rows
          rows.map! { |row| same.clear; row }
          rows.length.to_s
        end
      APP
    end
    assert_includes error.message, 'callback may modify its source Array'
  end

  def test_destructive_walk_commits_each_return_to_its_original_header
    check(<<~'APP', 'render', <<~'JS')
      class Row
        attr_accessor :text
        def initialize(text)
          @text = text
        end
      end
      Chiburu.export(:render) do |source|
        rows = []
        source.split(",").each { |word| rows << Row.new(word) }
        same = rows
        before = rows.dup
        changed = rows.map! do |row|
          if row.text == "-"
            [row, row]
          else
            row.text = row.text.upcase
            row
          end
        end.flatten!
        flag = changed ? "expanded" : "flat"
        flag + ":" + same.map { |row| row.text }.join + ":" + before.map { |row| row.text }.join
      end
    APP
      // A shallow copy sees the row edits but keeps the original slots.
      for (const [input, expected] of [["", "flat::"], ["a,b", "flat:AB:AB"],
          ["a,-,b", "expanded:A--B:A-B"], ["-,-", "expanded:----:--"]]) {
        assert.equal(app.render(input), expected);
      }
    JS
  end

  def test_destructive_walk_commits_only_normal_returns_before_rescue
    check(<<~'APP', 'render', <<~'JS')
      class Row
        attr_reader :text
        def initialize(text)
          @text = text
        end
      end
      Chiburu.export(:render) do |source|
        rows = []
        source.split(",").each { |word| rows << Row.new(word) }
        same = rows
        begin
          rows.map! do |row|
            raise "stop" if row.text == "!"
            [row, row]
          end
          "done"
        rescue RuntimeError
          same.flatten!
          same.map { |row| row.text }.join
        end
      end
    APP
      for (const [input, expected] of [["a,b", "done"], ["", "done"], ["!,b", "!b"],
          ["a,!,b", "aa!b"], ["a,b,!", "aabb!"]]) {
        assert.equal(app.render(input), expected);
      }
    JS
  end

  def test_tree_collector_flatten_replaces_the_outer_header_only
    check(<<~'APP', 'read', <<~'JS')
      class Item
        attr_reader :text
        def initialize(text)
          @text = text
        end
      end
      Chiburu.export(:read) do |source|
        rows = []
        source.split(",").each { |word| rows << Item.new(word) }
        outer = [rows]
        same = outer
        outer.flatten!
        rows.clear
        same.map { |row| row.text }.join + ":" + rows.length.to_s
      end
    APP
      assert.equal(app.read("a,b"), "ab:0");
      assert.equal(app.read(""), ":0");
      assert.equal(app.read("雪"), "雪:0");
    JS
  end

  def test_tree_collector_clear_updates_aliases_and_leaves_the_copy_alone
    check(<<~'APP', 'read', <<~'JS')
      class Item
        attr_reader :text
        def initialize(text)
          @text = text
        end
      end
      Chiburu.export(:read) do |source|
        rows = []
        source.split(",").each { |word| rows << Item.new(word) }
        copy = rows.dup
        same = rows
        same.clear << Item.new("end")
        rows.map { |row| row.text }.join + ":" + copy.map { |row| row.text }.join
      end
    APP
      assert.equal(app.read("a,b"), "end:ab");
      assert.equal(app.read(""), "end:");
      assert.equal(app.read("雪"), "end:雪");
    JS
  end

  def test_tree_collector_case_uses_the_remaining_tags_after_a_join
    check(<<~'APP', 'read', <<~'JS')
      class Token
        attr_reader :kind, :value
        def initialize(kind, value)
          @kind = kind
          @value = value
        end
      end
      Chiburu.export(:read) do |source|
        words = []
        source.split(",").each do |word|
          case word
          when "a" then words << Token.new(:a, :left)
          when "b" then words << Token.new(:b, :right)
          else words << Token.new(:text, word)
          end
        end
        words.inject(+"") do |out, token|
          case token.kind
          when :text then out << token.value
          else out << token.value.to_s
          end
        end
      end
    APP
      assert.equal(app.read("a,X,b"), "leftXright");
      assert.equal(app.read(""), "");
      assert.equal(app.read("雪,a"), "雪left");
    JS
  end

  def test_dynamic_integer_chr_checks_the_selected_range
    check(<<~'APP', 'read', <<~'JS')
      Chiburu.export(:read) do |source|
        begin
          value = source.to_i
          if source.start_with?("+")
            value.chr("UTF-8")
          else
            value.chr.getbyte(0).to_s
          end
        rescue RangeError
          "range"
        end
      end
    APP
      assert.equal(app.read("38"), "38");
      assert.equal(app.read("255"), "255");
      assert.equal(app.read("256"), "range");
      assert.equal(app.read("-1"), "range");
      assert.equal(app.read("+128512"), "😀");
      assert.equal(app.read("+1114112"), "range");
    JS
  end

  def test_dynamic_unicode_pack_observes_encoding_and_range
    check(<<~'APP', 'read', <<~'JS')
      Chiburu.export(:read) do |source|
        begin
          text = [65, source.to_i, 90].pack("U*")
          text.valid_encoding? ? text : "invalid"
        rescue RangeError
          "range"
        end
      end
    APP
      for (const cp of [0, 0x7f, 0x80, 0x7ff, 0x800, 0xd7ff, 0xe000, 0xffff, 0x10000, 0x1f600, 0x10ffff]) {
        assert.equal(app.read(String(cp)), "A" + String.fromCodePoint(cp) + "Z");
      }
      assert.equal(app.read("55296"), "invalid");
      assert.equal(app.read("57343"), "invalid");
      assert.equal(app.read("-1"), "range");
      assert.equal(app.read("1114112"), "range");
      assert.equal(app.read("4294967296"), "range");
    JS
  end

  def test_tree_collector_inject_keeps_the_original_string_alias
    check(<<~'APP', 'read', <<~'JS')
      class Item
        attr_reader :text
        def initialize(text)
          @text = text
        end
      end
      Chiburu.export(:read) do |source|
        rows = []
        source.split(",").each { |word| rows << Item.new(word) }
        buffer = +""
        result = rows.inject(buffer) { |memo, row| memo << row.text }
        buffer + ":" + result
      end
    APP
      assert.equal(app.read("a,雪"), "a雪:a雪");
      assert.equal(app.read(""), ":");
      assert.equal(app.read("x"), "x:x");
    JS
  end

  def test_collected_string_or_record_dispatches_on_the_stored_value
    check(<<~'APP', 'read', <<~'JS')
      class Item
        Row = Struct.new(:value)
        CACHE = Hash.new { |h, key| h[key] = Row.new(5) }
        CACHE["x"] = Row.new(7)
        attr_reader :record
        def initialize(value)
          @record = value
        end
      end
      Chiburu.export(:read) do |text|
        items = []
        text.split(",").each do |word|
          if word == "x"
            items << Item.new(Item::CACHE[word])
          else
            items << Item.new(word)
          end
        end
        first = items.first
        next "empty" unless first
        value = first.record
        kind = String === value ? "text" : "row"
        begin
          kind + ":" + value.upcase
        rescue NoMethodError => error
          kind + ":" + error.name.to_s
        end
      end
    APP
      assert.equal(app.read(""), "empty");
      assert.equal(app.read("a,x"), "text:A");
      assert.equal(app.read("x,a"), "row:upcase");
    JS
  end

  def test_saved_hash_struct_identity_survives_storage_in_a_collected_object
    check(<<~'APP', 'read', <<~'JS')
      class Item
        Row = Struct.new(:value)
        CACHE = Hash.new { |h, key| h[key] = Row.new(5) }
        CACHE["x"] = CACHE[1] = Row.new(7)
        attr_reader :record
        def initialize(text)
          @record = CACHE[text]
        end
      end
      Chiburu.export(:read) do |text|
        items = []
        text.split(",").each { |word| items << Item.new(word) }
        Item::CACHE[1].value = 8
        items.map { |item| item.record.value.to_s }.join(":")
      end
    APP
      assert.equal(app.read("x,x"), "8:8");
      assert.equal(app.read("a,x,a"), "5:8:5");
      assert.equal(app.read(""), "");
    JS
  end

  def test_saved_hash_materializes_one_struct_per_identity_across_key_types
    check(<<~'APP', 'read', <<~'JS')
      class Table
        Row = Struct.new(:value, :note)
        CACHE = Hash.new { |h, key| h[key] = Row.new(6, nil) }
        CACHE["a"] = CACHE[1] = Row.new(7, "shared")
        CACHE["b"] = Row.new(7, "other")
        def run(s)
          left = CACHE[s]
          right = CACHE[1]
          first = left.value.to_s
          left.value = 8
          tag = left.equal?(right) ? "same" : "different"
          CACHE[s] = Row.new(9, nil)
          tag + ":" + first + ":" + right.value.to_s + ":" + CACHE[s].value.to_s
        end
      end
      Chiburu.export(:read) { |s| Table.new.run(s) }
    APP
      assert.equal(app.read("a"), "same:7:8:9");
      assert.equal(app.read("b"), "different:7:7:9");
      assert.equal(app.read("a"), "same:7:8:9");
    JS
  end

  def test_saved_hash_struct_value_equality_observes_the_members_at_each_call
    check(<<~'APP', 'read', <<~'JS')
      class Table
        Row = Struct.new(:value)
        CACHE = Hash.new { |h, key| h[key] = Row.new(7) }
        CACHE["a"] = Row.new(7)
        CACHE["b"] = Row.new(7)
        def read(s)
          x = CACHE[s]
          y = CACHE["b"]
          raise "wrong class" if x == s || x.eql?(:value) || x == nil
          before = x == y
          x.value = 8
          (before ? "same" : "different") + (x.eql?(y) ? ":same" : ":different")
        end
      end
      Chiburu.export(:read) { |s| Table.new.read(s) }
    APP
      assert.equal(app.read("a"), "same:different");
      assert.equal(app.read("b"), "same:same");
      assert.equal(app.read("c"), "same:different");
    JS
  end

  def test_saved_hash_struct_default_can_insert_integer_keys
    check(<<~'APP', 'read', <<~'JS')
      class Table
        Row = Struct.new(:value)
        CACHE = Hash.new { |h, key| h[key] = Row.new(key) }
        CACHE[1] = Row.new(10)
        def run(n)
          first = CACHE[n]
          result = first.value.to_s
          first.value = 99
          result + ":" + CACHE[n].value.to_s
        end
      end
      Chiburu.export(:read) { |s| Table.new.run(s.length) }
    APP
      assert.equal(app.read("a"), "10:99");
      assert.equal(app.read("zz"), "2:99");
      assert.equal(app.read(""), "0:99");
      assert.equal(app.read("a"), "10:99");
    JS
  end

  def test_saved_hash_does_not_copy_a_struct_shared_with_another_constant
    error = assert_raises(RackRelease::BuildFailed) do
      build(<<~'APP') { flunk 'gave the same Struct two identities' }
        class Table
          Row = Struct.new(:value)
          ORIGINAL = Row.new(4)
          CACHE = Hash.new { |h, key| h[key] = Row.new(5) }
          CACHE["a"] = ORIGINAL
        end
        Chiburu.export(:read) { |s| Table::CACHE[s].value = 9; Table::ORIGINAL.value.to_s }
      APP
    end
    assert_includes error.message, "saved Hash"
  end

  def test_saved_hash_does_not_drop_a_read_of_a_reference_member
    error = assert_raises(RackRelease::BuildFailed) do
      build(<<~'APP') { flunk 'read an unrepresented Struct slot as nil' }
        class Table
          Row = Struct.new(:value, :note)
          CACHE = Hash.new { |h, key| h[key] = Row.new(5, nil) }
          CACHE["a"] = Row.new(4, ["text"])
        end
        Chiburu.export(:read) { |s| Table::CACHE[s].note.nil? ? "nil" : "present" }
      APP
    end
    assert_includes error.message, "Struct member"
  end

  def test_initialized_symbol_table_revises_a_different_default_write_type
    check(<<~'APP', 'check', <<~'JS')
      class Memo
        TABLE = Hash.new { |cache, key| cache[key] = 42 }
        TABLE["known"] = :initial
        def self.read(key)
          TABLE[key].to_s + ":" + TABLE[key].to_s
        end
      end
      Chiburu.export(:check) { |key| Memo.read(key) }
    APP
      assert.equal(app.check("known"), "initial:initial");
      assert.equal(app.check("雪"), "42:42");
      assert.equal(app.check("known"), "initial:initial");
    JS
  end

  def test_saved_hash_default_keeps_writes_within_one_request
    check(<<~'APP', 'check', <<~'JS')
      class Memo
        TABLE = Hash.new { |cache, key| cache[key] = key * 10 }
        def run(n)
          found = TABLE.key?(n) ? "hit" : "miss"
          x = TABLE[n]
          TABLE[n] = n * 10 + 1
          found + x.to_s + ":" + TABLE[n].to_s
        end
      end
      Chiburu.export(:check) { |s| Memo.new.run(s.length) }
    APP
      for (const text of ["", "a", "東京", "a", "👋", ""]) {
        const value = Array.from(text).length * 10;
        assert.equal(app.check(text), "miss" + value + ":" + (value + 1));
      }
    JS
  end

  def test_default_proc_result_can_differ_from_the_value_stored_under_the_same_key
    check(<<~'APP', 'check', <<~'JS')
      class Memo
        TABLE = Hash.new do |cache, key|
          cache[key] = key * 10
          9
        end
        def run(n)
          a = TABLE[n]
          TABLE[n + 1] = n
          a.to_s + ":" + TABLE[(n + 2) - 2].to_s
        end
      end
      Chiburu.export(:check) { |s| Memo.new.run(s.length) }
    APP
      for (const text of ["", "a", "東京", "a", "👋", ""]) {
        assert.equal(app.check(text), "9:" + (Array.from(text).length * 10));
      }
    JS
  end

  def test_first_regexp_substitution_yields_only_on_hit_with_captured_text
    check(<<~'APP', 'check', <<~'JS')
      Chiburu.export(:check) do |s|
        x = s.dup
        x.sub!(/(a+)/) { |matched| "[" + $1 + ":" + matched + "]" }
        x
      end
    APP
      for (const text of ["a", "", "aaaa", "東京", "🐈aaあa", "foo", "a"]) {
        assert.equal(app.check(text), text.replace(/(a+)/, "[$1:$1]"));
      }
    JS
  end

  def test_cached_instances_keep_identity_after_a_destructured_return_in_a_loop
    check(<<~'APP', 'check', <<~'JS')
      require 'strscan'
      class Counter
        attr_accessor :n
        def initialize(n)
          @n = n
        end
      end
      class Memo
        TABLE = Hash.new { |cache, n| cache[n] = [Counter.new(n), Counter.new(0)] }
        def pair(n)
          [n, *TABLE[n]]
        end
        def run(input)
          scanner = StringScanner.new(input)
          out = []
          until scanner.eos?
            word = scanner.scan(/a+|./)
            break unless word
            width, item, other = pair(word.length)
            item.n = item.n + 1
            other.n = other.n + 2
            out << width.to_s + ":" + item.n.to_s + ":" + other.n.to_s
          end
          out.join("|")
        end
      end
      Chiburu.export(:check) { |s| Memo.new.run(s) }
    APP
      for (const text of ["a", "", "aaxaa", "東京", "a👋aaa", "a", "bbcc"]) {
        const counts = new Map();
        const expected = (text.match(/a+|./gu) || []).map(word => {
          const n = Array.from(word).length;
          const count = (counts.get(n) || 0) + 1;
          counts.set(n, count);
          return [n, n + count, 2 * count].join(":");
        });
        assert.equal(app.check(text), expected.join("|"));
      }
    JS
  end

  def test_default_proc_caches_a_fixed_length_array_of_dynamic_regexps
    check(<<~'APP', 'check', <<~'JS')
      class Memo
        TABLE = Hash.new { |cache, n| cache[n] = [/^ {#{n}}/, /a{#{n}}/] }
        def get(n)
          a, b = *TABLE[n]
          a.source + "|" + b.source
        end
        def run(n)
          get(n) + ":" + get(n + 1) + ":" + get((n + 2) - 2)
        end
      end
      Chiburu.export(:check) { |s| Memo.new.run(s.length) }
    APP
      const pair = n => `^ {${n}}|a{${n}}`;
      for (const text of ["a", "", "aaaa", "東京", "👋", "a"]) {
        const n = Array.from(text).length;
        assert.equal(app.check(text), [pair(n), pair(n + 1), pair(n)].join(":"));
      }
    JS
  end

  def test_scanner_consumes_an_interpolated_regexp_from_a_cached_array
    check(<<~'APP', 'check', <<~'JS')
      require 'strscan'
      class Memo
        TABLE = Hash.new { |cache, n| cache[n] = [/^ {#{n}}/, /a{#{n}}/] }
        def get(s)
          _, pattern = *TABLE[s.length]
          StringScanner.new(s).scan(pattern).to_s
        end
      end
      Chiburu.export(:check) { |s| Memo.new.get(s) }
    APP
      for (const text of ["a", "", "aaaa", "東京", "a", "aaa!", "🐈"]) {
        assert.equal(app.check(text), /^a*$/.test(text) ? text : "");
      }
    JS
  end

  def test_repeat_checks_the_request_limit_before_narrowing_a_dynamic_count
    check(<<~'APP', 'check', <<~'JS')
      Chiburu.export(:check) do |s|
        begin
          "x" * (s.length * 67108864)
        rescue RangeError
          "too big"
        end
      end
    APP
      assert.equal(app.check(""), "");
      assert.equal(app.check("x"), "too big");
      assert.equal(app.check("x".repeat(64)), "too big");
    JS
  end

  def test_scanner_clears_the_match_before_rejecting_a_nil_pattern
    check(<<~'APP', 'check', <<~'JS')
      require 'strscan'
      Chiburu.export(:check) do |text|
        scanner = StringScanner.new("abc")
        scanner.scan(/(a)/)
        begin
          scanner.scan(text[/b/])
          scanner.matched.to_s
        rescue TypeError => e
          e.message + ":" + scanner.pos.to_s + ":" + scanner.matched.to_s
        end
      end
    APP
      assert.equal(app.check(""), "no implicit conversion of nil into String:1:");
      assert.equal(app.check("b"), "b");
      assert.equal(app.check("猫"), "no implicit conversion of nil into String:1:");
    JS
  end

  def test_scanner_slices_keep_their_own_edits_through_a_nested_loop
    check(<<~'APP', 'check', <<~'JS')
      require 'strscan'
      class Reader
        def trim(text)
          while text.match?(/^ *\t/)
            text.sub!(/^( *)(\t)/) { $1 << "  " }
          end
        end
      end
      Chiburu.export(:check) do |input|
        scanner = StringScanner.new(input)
        reader = Reader.new
        parts = []
        until scanner.eos?
          break unless scanner.scan(/([^;]*);/)
          part = scanner[1]
          reader.trim(part)
          parts << part << scanner[1]
        end
        parts.join("|")
      end
    APP
      for (const input of ["", "zero;", "\tone;", "\t \t猫;;x;", "  \t\tone;two;\t;"]) {
        const expected = input.split(";").slice(0, -1).flatMap(text =>
          [text.replace(/^[ \t]*/, s => s.replaceAll("\t", "  ")), text]);
        assert.equal(app.check(input), expected.join("|"));
      }
    JS
  end

  def test_regexp_substitution_in_a_loop_carries_the_modified_string
    check(<<~'APP', 'check', <<~'JS')
      Chiburu.export(:check) do |source|
        text = source.dup
        while text.match?(/^ *\t/)
          n = text.scan(/^ */).first.length
          text.sub!(/^( *)(\t+)/) { $1 << " " * (4 - (n % 4) + ($2.length - 1) * 4) }
        end
        text
      end
    APP
      for (const input of ["a", "", "\t", "\t\tfoo", " \t🐈", "   \t東京", "  \t\t  \tfoo", " \t \tx", "    a"]) {
        let expected = input;
        while (/^ *\t/.test(expected)) {
          expected = expected.replace(/^( *)(\t+)/, (_, spaces, tabs) =>
            spaces + " ".repeat(4 - spaces.length % 4 + 4 * (tabs.length - 1)));
        }
        assert.equal(app.check(input), expected);
      }
    JS
  end

  def test_tree_collector_literal_tag_refines_scalar_and_array_payloads
    check(<<~'APP', 'check', <<~'JS')
      require 'strscan'
      class Part
        attr_reader :type, :children, :value
        def initialize(type, value)
          @type = type
          @value = value
          @children = []
        end
      end
      Chiburu.export(:check) do |source|
        root = Part.new(:root, nil)
        scanner = StringScanner.new(source)
        until scanner.eos?
          ch = scanner.getch || ""
          if ch == "a"
            part = Part.new(:text, ch)
          else
            part = Part.new(:list, [ch])
          end
          root.children << part
        end
        root.children.map do |child|
          if child.type == :text
            child.value.upcase
          elsif child.type == :list
            "[" + child.value.first.to_s + "]"
          else
            "?"
          end
        end.join
      end
    APP
      for (const text of ["a", "", "aaaa", "東京", "🐈aaa雪", "a"]) {
        assert.equal(app.check(text), Array.from(text, c => c === "a" ? "A" : "[" + c + "]").join(""));
      }
    JS
  end

  def test_integer_uniqueness_preserves_order_and_keeps_the_source
    check(<<~'APP', 'convert', <<~'JS')
      Chiburu.export(:convert) do |source|
        input = source.split(",").map(&:to_i)
        output = input.uniq
        output.map(&:to_s).join("/") + "|" + input.length.to_s
      end
    APP
      assert.equal(app.convert(""), "|0");
      assert.equal(app.convert("3,2,3,1,3,2"), "3/2/1|6");
      assert.equal(app.convert("-1,0,-1,63,64,0,63,64"), "-1/0/63/64|8");
      assert.equal(app.convert("4294967296,0,4294967296,4294967297,1"), "4294967296/0/4294967297/1|5");
      assert.equal(app.convert("64,75,86,64,86"), "64/75/86|5");
    JS
  end

  def test_tree_collector_publishes_the_split_array_in_a_hash_field
    check(<<~'APP', 'collect', <<~'JS')
      require "strscan"
      class Part
        attr_reader :children, :options
        def initialize(words)
          @children = []
          @options = { words: words }
        end
      end
      Chiburu.export(:collect) do |text|
        root = Part.new([])
        scanner = StringScanner.new(text)
        until scanner.eos?
          line = scanner.scan(/[^;]+/) || ""
          scanner.scan(/;/)
          words = line.split(/ +/)
          root.children << Part.new(words)
          words << "!"
        end
        root.children.map { |part| part.options[:words].join("/") }.join("|")
      end
    APP
      assert.equal(app.collect(""), "");
      assert.equal(app.collect("one two;猫;three  four"), "one/two/!|猫/!|three/four/!");
      assert.equal(app.collect(";a"), "!|a/!");
    JS
  end

  def test_packed_array_elements_and_an_independent_split_keep_their_encodings
    check(<<~'APP', 'render', <<~'JS')
      require "strscan"
      class Entry
        attr_reader :words, :options
        def initialize(char, fields)
          @words = [char]
          @options = { fields: fields }
        end
      end
      Chiburu.export(:render) do |text|
        rows = []
        scanner = StringScanner.new(text)
        until scanner.eos?
          fields = scanner.pos.to_s.split(/,/)
          entry = Entry.new(scanner.getch, fields)
          rows << entry
          entry.words.last << "猫"
        end
        last = rows.last
        if last
          fields = last.options[:fields]
          fields.first.encoding == Encoding::US_ASCII ? last.words.last.to_s : "wrong encoding"
        else
          ""
        end
      end
    APP
      for (const text of ["a", "ab", "東京", "", "雪🐈", "x"]) {
        assert.equal(app.render(text), text ? Array.from(text).at(-1) + "猫" : "");
      }
    JS
  end

  def test_tree_collector_nested_hash_and_string_array_preserve_their_values
    check(<<~'APP', 'check', <<~'JS')
      require "strscan"
      class Part
        attr_reader :children, :options, :value
        def initialize(text)
          @children = []
          @options = { info: { "label" => text } }
          @value = [text]
        end
      end
      Chiburu.export(:check) do |source|
        root = Part.new("")
        scanner = StringScanner.new(source)
        until scanner.eos?
          part = Part.new(scanner.getch || "")
          root.children << part
        end
        root.children.map { |child| child.options[:info]["label"].to_s + child.value.first.to_s }.join
      end
    APP
      for (const text of ["a", "", "aaaa", "東京", "🐈aaa雪", "a"]) {
        assert.equal(app.check(text), Array.from(text, c => c + c).join(""));
      }
    JS
  end

  def test_published_field_changes_type_across_a_loop
    check(<<~'APP', 'collect', <<~'JS')
      require 'strscan'
      class Row
        attr_accessor :value
        def initialize(text)
          @value = text
        end
      end
      Chiburu.export(:collect) do |source|
        scan = StringScanner.new(source)
        rows = []
        until scan.eos?
          row = Row.new(scan.getch)
          rows << row
          row.value = [row.value]
        end
        last = rows.last
        last ? last.value.join : ""
      end
    APP
      for (const input of ["", "a", "ab", "a猫", "雪🐈", ""]) {
        assert.equal(app.collect(input), Array.from(input).at(-1) || "");
      }
    JS
  end

  def test_each_replaces_a_string_in_the_original_array
    check(<<~'APP', 'render', <<~'JS')
      Chiburu.export(:render) do |source|
        fields = source.split(",")
        fields.each do |word|
          word.sub!(/^[+]/) { "*" }
        end
        fields.join("/")
      end
    APP
      for (const input of ["", "x", "+a,x,+雪", "a,+,b", "+🐈,+aa", ""]) {
        assert.equal(app.render(input), input.replace(/(^|,)[+]/g, "$1*").replaceAll(",", "/"));
      }
    JS
  end

  def test_inner_loop_publishes_fresh_objects_into_each_parents_collection
    check(<<~'APP', 'render', <<~'JS')
      class Group
        attr_reader :items
        def initialize
          @items = []
        end
      end
      class Item
        attr_reader :text
        def initialize(text)
          @text = text
        end
      end
      Chiburu.export(:render) do |source|
        output = +""
        source.split(";").each do |line|
          group = Group.new
          line.split(",").each do |word|
            group.items << Item.new(word)
          end
          last = group.items.last
          output << last.text if last
        end
        output
      end
    APP
      for (const [text, result] of [["", ""], ["aa,bb;c", "bbc"], ["a;;b", "ab"], ["雪,猫;犬", "猫犬"]]) {
        assert.equal(app.render(text), result);
      }
    JS
  end

  def test_an_unread_field_still_consumes_its_scanner_input
    check(<<~'APP', 'render', <<~'JS')
      require "strscan"
      class Item
        attr_reader :value
        def initialize(scanner)
          @value = scanner.getch || ""
          @hidden = scanner.getch || ""
        end
      end
      Chiburu.export(:render) do |text|
        scan = StringScanner.new(text)
        items = []
        until scan.eos?
          items << Item.new(scan)
        end
        items.map { |item| item.value }.join
      end
    APP
      for (const input of ["", "a", "ab", "abcd", "一二三四五", "🐈a猫b!"]) {
        assert.equal(app.render(input), Array.from(input).filter((_, i) => i % 2 === 0).join(""));
      }
    JS
  end

  def test_concat_joins_different_constructor_fields_even_with_an_empty_receiver
    check(<<~'APP', 'render', <<~'JS')
      require "strscan"
      class Item
        attr_accessor :left, :right
      end
      Chiburu.export(:render) do |text|
        left = []
        right = []
        a = StringScanner.new(text)
        a.getch
        until a.eos?
          obj = Item.new
          obj.left = a.getch || ""
          left << obj
        end
        b = StringScanner.new(text)
        until b.eos?
          obj = Item.new
          obj.right = b.getch || ""
          right << obj
        end
        left.concat(right)
        first = right.first
        first.left = "!" if first
        right.pop
        left.map { |x| (x.left || "") + (x.right || "") }.join
      end
    APP
      for (const input of ["", "a", "ab", "日本語", "🐈a猫b!"]) {
        assert.equal(app.render(input), Array.from(input).slice(1).join("") + (input ? "!" : "") + input);
      }
    JS
  end

  def test_shared_concat_snapshots_the_sequence_and_preserves_element_identity
    check(<<~'APP', 'render', <<~'JS')
      require "strscan"
      class Entry
        attr_accessor :text
        def initialize(text)
          @text = text
        end
      end
      Chiburu.export(:render) do |source|
        left = []
        right = []
        scan = StringScanner.new(source)
        until scan.eos?
          letter = scan.getch || ""
          left << Entry.new(".")
          right << Entry.new(letter)
        end
        combined = left.concat(right)
        combined.concat(combined)
        last = right.last
        last.text = "!" if last
        combined.map { |row| row.text }.join
      end
    APP
      for (const input of ["", "a", "abc", "猫a", "🐈a猫"]) {
        const items = Array.from(input);
        if (items.length) items[items.length - 1] = "!";
        assert.equal(app.render(input), (".".repeat(items.length) + items.join("")).repeat(2));
      }
    JS
  end

  def test_a_field_first_written_after_the_loop_has_a_slot_in_every_constructor
    check(<<~'APP', 'render', <<~'JS')
      require "strscan"
      class Entry
        attr_accessor :text, :note
      end
      Chiburu.export(:render) do |source|
        scan = StringScanner.new(source)
        entries = []
        until scan.eos?
          entry = Entry.new
          entry.text = scan.getch || ""
          entries << entry
        end
        first = entries.first
        first.note = "!" if first
        entries.map { |entry| entry.text + (entry.note || "") }.join
      end
    APP
      for (const input of ["", "a", "猫", "猫a", "🐈a猫"]) {
        assert.equal(app.render(input), Array.from(input, (c, i) => i ? c : c + "!").join(""));
      }
    JS
  end

  def test_record_key_first_added_after_the_constructor_preserves_other_rows
    check(<<~'APP', 'mark', <<~'JS')
      require "strscan"
      class Entry
        attr_reader :options
        def initialize(text)
          @options = {text: text}
        end
      end
      Chiburu.export(:mark) do |source|
        scan = StringScanner.new(source)
        entries = []
        until scan.eos?
          entries << Entry.new(scan.getch || "")
        end
        first = entries.first
        if first
          options = first.options
          options[:kind] = :first
        end
        entries.map { |entry| entry.options[:kind] == :first ? "!" : "." }.join
      end
    APP
      assert.equal(app.mark(""), "");
      assert.equal(app.mark("a"), "!");
      assert.equal(app.mark("🍣a猫"), "!..");
    JS
  end

  def test_two_sibling_loops_contribute_to_one_field_contract
    check(<<~'APP', 'render', <<~'JS')
      require 'strscan'
      class Collection
        attr_reader :entries
        def initialize
          @entries = []
        end
      end
      class Entry
        attr_reader :kind, :text
        def initialize(kind, text)
          @kind, @text = kind, text
        end
      end
      Chiburu.export(:render) do |source|
        scan = StringScanner.new(source)
        result = +""
        until scan.eos?
          ch = scan.getch || ""
          page = Collection.new
          ch.split(",").each do |part|
            page.entries << Entry.new(:part, part)
          end
          inner = StringScanner.new(ch)
          until inner.eos?
            page.entries << Entry.new(:letter, inner.getch || "")
          end
          first = page.entries.first
          last = page.entries.last
          result << first.text if first && first.kind == :part
          result << last.text if last && last.kind == :letter
        end
        result
      end
    APP
      for (const input of ["", "A", "猫,犬", "aa", ",", "🐈"]) {
        assert.equal(app.render(input), Array.from(input, c => c === "," ? c : c + c).join(""));
      }
    JS
  end

  def test_each_can_consume_distinct_rows_and_clear_the_visited_field
    check(<<~'APP', 'collect', <<~'JS')
      require 'strscan'
      class Row
        attr_accessor :value
        def initialize(text)
          @value = text
        end
      end
      Chiburu.export(:collect) do |source|
        scan = StringScanner.new(source)
        rows = []
        until scan.eos?
          row = Row.new(scan.getch || "")
          rows << row
          row.value = [row.value]
        end
        text = +""
        rows.each do |row|
          text << row.value.join
          row.value = nil
        end
        text
      end
    APP
      for (const input of ["", "a", "ab", "a猫", "雪🐈", "aaa", ""]) {
        assert.equal(app.collect(input), input);
      }
    JS
  end

  def test_published_field_is_updated_through_an_alias_on_both_arms
    check(<<~'APP', 'collect', <<~'JS')
      require 'strscan'
      class Entry
        attr_accessor :text
        def initialize(text)
          @text = text
        end
      end
      Chiburu.export(:collect) do |source|
        scan = StringScanner.new(source)
        rows = []
        until scan.eos?
          part = Entry.new(scan.getch)
          rows << part
          other = rows.last
          if other.text == "x"
            other.text = ["X", part.text]
          else
            part.text = [other.text]
          end
          part.text << "!"
        end
        row = rows.last
        row ? row.text.join : ""
      end
    APP
      for (const input of ["", "a", "axb", "ax", "x", "a猫", "雪🐈", ""]) {
        const tail = Array.from(input).at(-1);
        assert.equal(app.collect(input), tail ? (tail === "x" ? "Xx" : tail) + "!" : "");
      }
    JS
  end

  def test_published_fields_retain_both_types_after_early_exit
    check(<<~'APP', 'collect', <<~'JS')
      require 'strscan'
      class Entry
        attr_accessor :value
        def initialize(text)
          @value = text
        end
      end
      Chiburu.export(:collect) do |source|
        scan = StringScanner.new(source)
        entries = []
        until scan.eos?
          row = Entry.new(scan.getch)
          entries << row
          break if row.value == "!"
          row.value = [row.value, "."]
        end
        last = entries.last
        if last
          value = last.value
          value.is_a?(Array) ? value.join : value.to_s
        else
          ""
        end
      end
    APP
      for (const input of ["", "b", "!b", "ab!", "x!yz", "雪🐈"]) {
        assert.equal(app.collect(input), input.includes("!") ? "!" : input ? Array.from(input).at(-1) + "." : "");
      }
    JS
  end


  def test_a_resumed_path_can_widen_the_next_iteration_again
    check(<<~'APP', 'distance', <<~'JS')
      require 'strscan'
      Chiburu.export(:distance) do |source|
        scan = StringScanner.new(source)
        count = nil
        until scan.eos?
          text = scan.getch
          break if text == "!"
          if text == "+"
            count = 1
          elsif count
            count += 1
          end
        end
        count ? count.to_s : "-"
      end
    APP
      for (const [input, expected] of [
        ["", "-"], ["!+", "-"], ["abc", "-"], ["+!abc", "1"],
        ["+ab+雪🐈", "3"], ["+" + "x".repeat(128), "129"], ["", "-"]
      ]) assert.equal(app.distance(input), expected);
    JS
  end

  def test_independent_loops_can_publish_the_parent_on_either_side_of_the_child_loop
    %w[before after].each do |placement|
      source = <<~'APP'
        require "strscan"
        class Node
          attr_reader :children, :text
          def initialize(text)
            @unused = text
            @text = text
            @children = []
          end
        end
        Chiburu.export(:build) do |source|
          outer = StringScanner.new(source)
          root = Node.new("")
          until outer.eos?
            ch = outer.getch || ""
            parent = Node.new(ch)
            # before
            inner = StringScanner.new(ch)
            until inner.eos?
              parent.children << Node.new(inner.getch || "")
            end
            # after
          end
          row = root.children.last
          child = row && row.children.last
          child ? row.text + child.text : ""
        end
      APP
      check(source.sub("# " + placement, "root.children << parent"), "build", <<~'JS')
        for (const text of ["", "a", "abc", "猫🐈", "zyx", ""]) {
          assert.equal(app.build(text), (Array.from(text).pop() || "").repeat(2));
        }
      JS
    end
  end

  def test_detached_children_keep_their_identity_through_writes_and_publication
    check(<<~'APP', 'build', <<~'JS')
      require "strscan"
      class Entry
        attr_reader :children
        attr_accessor :text
        def initialize(text)
          @children = []
          @text = text
        end
      end
      Chiburu.export(:build) do |source|
        outer = StringScanner.new(source)
        parents = []
        until outer.eos?
          text = outer.getch || ""
          parent = Entry.new(text)
          children = parent.children
          inner = StringScanner.new(text)
          until inner.eos?
            children << Entry.new(inner.getch || "")
          end
          parents << parent
          item = children.last
          if item
            item.text = "!"
            again = parent.children.last
            raise "identity" unless item.equal?(again)
          end
        end
        last = parents.last
        child = last && last.children.last
        child ? last.text + child.text : ""
      end
    APP
      for (const text of ["", "x", "猫犬", "", "abc"]) {
        assert.equal(app.build(text), text ? Array.from(text).pop() + "!" : "");
      }
    JS
  end

  def test_published_record_keeps_keys_written_before_and_after_the_inner_loop
    check(<<~'APP', 'build', <<~'JS')
      require "strscan"
      class Section
        attr_reader :children, :options
        def initialize(text)
          @options = { title: text }
          @children = []
        end
      end
      Chiburu.export(:build) do |source|
        outer = StringScanner.new(source)
        sections = []
        until outer.eos?
          text = outer.getch || ""
          section = Section.new(text)
          saved = section.options
          inner = StringScanner.new(text)
          until inner.eos?
            ch = inner.getch || ""
            saved[:marker] ||= ch
            section.children << Section.new(ch)
          end
          sections << section
          saved[:title] = "!"
        end
        last = sections.last
        last ? last.options[:title].to_s + last.options[:marker].to_s : ""
      end
    APP
      for (const text of ["", "a", "abc", "日本", "", "🐈"]) {
        assert.equal(app.build(text), text ? "!" + Array.from(text).pop() : "");
      }
    JS
  end

  def test_publication_joins_named_fields_missing_on_other_constructor_paths
    check(<<~'APP', 'render', <<~'JS')
      require "strscan"
      class Record
        attr_accessor :left, :right, :extra
      end
      Chiburu.export(:render) do |source|
        rows = []
        scanner = StringScanner.new(source)
        until scanner.eos?
          text = scanner.getch || ""
          row = Record.new
          if text == "a"
            row.left = text
          else
            row.right = text
          end
          rows << row
          row.extra = "!" if text == "a"
        end
        rows.map { |r| (r.left || "-") + (r.right || "-") + (r.extra || "") }.join
      end
    APP
      for (const input of ["", "a", "b", "aa", "a猫", "🐈aaa雪", "ba"]) {
        assert.equal(app.render(input), Array.from(input, c => c === "a" ? "a-!" : "-" + c).join(""));
      }
    JS
  end

  def test_mapped_aliases_can_be_assigned_independently
    check(<<~'APP', 'render', <<~'JS')
      class Pair
        attr_reader :second
        attr_accessor :first
        def initialize(value)
          @first = value
          @second = value
        end
      end
      Chiburu.export(:render) do |source|
        rows = source.split(",").map { |word| Pair.new(word) }
        rows.each { |row| row.first = "!" }
        rows.map { |row| row.first + row.second }.join
      end
    APP
      for (const input of ["", "a", "b,c", "a,猫", "🐈,雪,a"]) {
        assert.equal(app.render(input), input ? input.split(",").map(v => "!" + v).join("") : "");
      }
    JS
  end

  def test_a_late_array_store_only_changes_the_known_variant
    check(<<~'APP', 'render', <<~'JS')
      require "strscan"
      class Record
        attr_reader :type, :children
        attr_accessor :value
        def initialize(type, value)
          @type, @value, @children = type, value, []
        end
      end
      Chiburu.export(:render) do |source|
        rows = []
        input = StringScanner.new(source)
        until input.eos?
          text = input.getch || ""
          if text == "a"
            rows << Record.new(:text, text)
          else
            row = Record.new(:group, text)
            rows << row
            row.value = [text]
          end
        end
        rows.map do |row|
          if row.type == :text
            row.value.upcase
          else
            "!"
          end
        end.join
      end
    APP
      for (const text of ["", "a", "aあa", "abaa", "🐈", ""]) {
        assert.equal(app.render(text), Array.from(text, c => c === "a" ? "A" : "!").join(""));
      }
    JS
  end

  def test_negative_index_shares_a_tag_guard_until_the_array_changes
    check(<<~'APP', 'render', <<~'JS')
      require "strscan"
      class Token
        attr_reader :kind, :value
        def initialize(kind, value)
          @kind = kind
          @value = value
        end
      end
      Chiburu.export(:render) do |source|
        scanner = StringScanner.new(source)
        rows = []
        until scanner.eos?
          ch = scanner.getch || ""
          if ch == "a"
            rows << Token.new(:letter, ch)
          else
            rows << Token.new(:row, [ch])
          end
        end
        if !rows.last || rows[-1].kind != :letter || rows[-1].value != "a"
          ""
        else
          rows.pop
          last = rows[-1]
          last && last.kind == :letter ? last.value.upcase : "!"
        end
      end
    APP
      for (const [text, result] of [["a", "!"], ["", ""], ["aa", "A"], ["ba", "!"], ["ab", ""], ["猫a", "!"]]) {
        assert.equal(app.render(text), result);
      }
    JS
  end

  def test_first_reader_waits_for_both_publishing_edges
    check(<<~'APP', 'collect', <<~'JS')
      require 'strscan'
      class Entry
        attr_accessor :value
        def initialize(text)
          @value = text
        end
      end
      Chiburu.export(:collect) do |source|
        scan = StringScanner.new(source)
        rows = []
        previous = nil
        until scan.eos?
          text = scan.getch
          break if text == "!"
          if text == "+"
            previous = Entry.new("a")
            rows << previous
            previous.value = [previous.value]
          elsif text == "-"
            previous = Entry.new("b")
            rows << previous
            previous.value = [previous.value]
          elsif previous
            previous.value.push(text)
          end
        end
        previous ? previous.value.join : ""
      end
    APP
      for (const [input, expected] of [
        ["", ""], ["x!", ""], ["+!x", "a"], ["-雪🐈", "b雪🐈"], ["+ab-xy!+", "bxy"],
        ["-+-+xyz", "axyz"], ["!", ""]
      ]) assert.equal(app.collect(input), expected);
    JS
  end

  def test_a_string_appended_to_a_row_field_stays_writable_after_a_join
    check(<<~'APP', 'collect', <<~'JS')
      require 'strscan'
      class Entry
        attr_accessor :parts
        def initialize(text)
          @parts = text
        end
      end
      Chiburu.export(:collect) do |source|
        scan = StringScanner.new(source)
        rows = []
        item = nil
        until scan.eos?
          text = scan.getch || ""
          if text == "+"
            item = Entry.new(text)
            rows << item
            item.parts = [item.parts]
          elsif item
            item.parts << +"" if text == "-"
            item.parts.last << text
          end
        end
        rows.map { |row| row.parts.join("/") }.join("|")
      end
    APP
      for (const [input, expected] of [
        ["", ""], ["+ab-c", "+ab/-c"], ["x+-雪--+🐈", "+/-雪/-/-|+🐈"], ["++", "+|+"], ["+--", "+/-/-"]
      ]) assert.equal(app.collect(input), expected);
    JS
  end

  def test_published_field_of_the_previous_row_is_read_from_the_latch
    check(<<~'APP', 'collect', <<~'JS')
      require 'strscan'
      class Entry
        attr_accessor :value
        def initialize(text)
          @value = text
        end
      end
      Chiburu.export(:collect) do |source|
        scan = StringScanner.new(source)
        rows = []
        previous = nil
        until scan.eos?
          text = scan.getch
          previous.value.push(text) if previous
          row = Entry.new(text)
          rows << row
          row.value = [row.value]
          previous = row
        end
        first = rows.first
        first ? first.value.join : ""
      end
    APP
      for (const input of ["", "a", "ab", "abc", "大🐈c", ""]) {
        assert.equal(app.collect(input), Array.from(input).slice(0, 2).join(""));
      }
    JS
  end

  def test_loop_keeps_the_initial_hash_entries_and_aliases
    check(<<~'APP', 'collect', <<~'JS')
      require 'strscan'
      Chiburu.export(:collect) do |source|
        scan = StringScanner.new(source)
        record = { last: "-" }
        other = record
        until scan.eos?
          letter = scan.getch
          record[:first] ||= letter
          other[:last] = letter
        end
        (other[:first] || "") + record[:last]
      end
    APP
      for (const input of ["", "a", "abc", "雪🐈", ""]) {
        const chars = Array.from(input);
        assert.equal(app.collect(input), chars.length ? chars[0] + chars.at(-1) : "-");
      }
    JS
  end

  def test_loop_exports_the_arguments_of_an_exception_from_a_nested_iterator
    check(<<~'APP', 'describe', <<~'JS')
      require 'strscan'
      Chiburu.export(:describe) do |input|
        scan = StringScanner.new(input)
        begin
          until scan.eos?
            scan.getch.to_s.scan(/([a-z])/).each do |letter, _|
              nil.unknown(letter, letter) if letter
            end
          end
          "ok"
        rescue NoMethodError => error
          first, second = error.args
          error.name.to_s + ":" + first + (first.equal?(second) ? "!" : "?")
        end
      end
    APP
      for (const [input, expected] of [
        ["", "ok"], ["🐈", "ok"], ["abc", "unknown:a!"], ["-🦊x", "unknown:x!"]
      ]) assert.equal(app.describe(input), expected, input);
    JS
  end

  def test_first_substitution_with_a_nullable_pattern_from_a_cached_array
    check(<<~'APP', 'strip', <<~'JS')
      class Patterns
        CACHE = Hash.new { |cache, n| cache[n] = [/^a{#{n}}/, /b{#{n}}/] }
        def strip(text)
          first, _ = *CACHE[2]
          pattern = text == "nil" ? nil : first
          result = text.dup
          changed = result.sub!(pattern, "")
          changed ? result : "miss"
        rescue TypeError
          "invalid"
        end
      end
      Chiburu.export(:strip) { |input| Patterns.new.strip(input) }
    APP
      for (const [input, expected] of [
        ["", "miss"], ["aaa", "a"], ["aab猫", "b猫"], ["baaa", "miss"], ["nil", "invalid"]
      ]) assert.equal(app.strip(input), expected, input);
    JS
  end

  def test_repetition_creates_a_private_string_on_each_trip
    check(<<~'APP', 'indent', <<~'JS')
      require 'strscan'
      Chiburu.export(:indent) do |source|
        scanner = StringScanner.new(source)
        rows = []
        until scanner.eos?
          char = scanner.getch
          prefix = " " * scanner.rest.length
          line = prefix << char.to_s
          rows << line
        end
        rows.join("|")
      end
    APP
      for (const input of ["", "a", "ab", "abc", "xy猫", "🐈雪a"]) {
        const chars = Array.from(input);
        const expected = chars.map((ch, i) => " ".repeat(chars.length - i - 1) + ch);
        assert.equal(app.indent(input), expected.join("|"));
      }
    JS
  end

  def test_loop_preserves_the_integer_bound_on_an_unchanged_optional_parameter
    check(<<~'APP', 'flags', <<~'JS')
      require 'strscan'
      Chiburu.export(:flags) do |input|
        scanner = StringScanner.new(input)
        found = false
        values = []
        until scanner.eos?
          ch = scanner.getch.to_s
          values << (found ? "y" : "n")
          found = ch =~ /a/ unless ch == "-"
        end
        values.join
      end
    APP
      for (const [input, expected] of [["", ""], ["abc", "nyn"], ["a--b", "nyyy"], ["-b-a-", "nnnny"]]) {
        assert.equal(app.flags(input), expected);
      }
    JS
  end

  def test_a_new_object_can_retain_a_dictionary_read_from_an_earlier_row
    check(<<~'APP', 'render', <<~'JS')
      require "strscan"
      class Entry
        attr_reader :data
        def initialize(info)
          @data = {info: info}
        end
      end
      Chiburu.export(:render) do |source|
        rows = []
        scan = StringScanner.new(source)
        until scan.eos?
          ch = scan.getch || ""
          if ch == "-"
            rows << Entry.new(nil)
          else
            rows << Entry.new({"text" => ch})
          end
          original = rows.last
          if original
            rows << Entry.new(original.data[:info])
            copy = rows.last
            info = copy && copy.data[:info]
            info["text"] = ch + "!" if info
          end
        end
        rows.map do |e|
          meta = e.data[:info]
          meta ? meta["text"].to_s : ""
        end.join
      end
    APP
      for (const input of ["", "-", "a", "ab", "-a-", "猫🐈"]) {
        assert.equal(app.render(input), Array.from(input, c => c === "-" ? "" : (c + "!").repeat(2)).join(""));
      }
    JS
  end

  def test_nested_collector_replays_the_previous_row_across_a_callback
    check(<<~'APP', 'entries', <<~'JS')
      require "strscan"
      class Entry
        attr_reader :properties
        def initialize
          @properties = { kind: "word" }
        end

        def self.record(info, ch)
          ch.scan(/(-)|(.)/).each do |dash, item|
            if dash
              info["text"] = dash
            else
              (info[:items] ||= []) << item
            end
          end
        end
      end
      Chiburu.export(:entries) do |source|
        entries = []
        scanner = StringScanner.new(source)
        until scanner.eos?
          ch = scanner.getch
          if ch == "+"
            entries << Entry.new
          elsif (last = entries.last)
            Entry.record(last.properties[:info] ||= {}, ch)
          end
        end
        entries.map do |entry|
          props = entry.properties[:info]
          if props
            items = props[:items]
            props["text"].to_s + (items ? items.join : "")
          else
            "*"
          end
        end.join
      end
    APP
      for (const [text, result] of [["", ""], ["a", ""], ["+", "*"], ["+a+猫", "a猫"], ["+ab++雪", "ab*雪"], ["+a-猫+雪", "-a猫雪"], ["+--+雪", "-雪"]]) {
        assert.equal(app.entries(text), result);
      }
    JS
  end

  def test_loop_updates_the_previous_rows_nested_dictionary
    check(<<~'APP', 'entries', <<~'JS')
      require "strscan"
      class Entry
        attr_reader :properties
        def initialize
          @properties = { kind: "word" }
        end
      end
      Chiburu.export(:entries) do |source|
        entries = []
        scanner = StringScanner.new(source)
        until scanner.eos?
          ch = scanner.getch
          if ch == "+"
            entries << Entry.new
          elsif (last = entries.last)
            info = last.properties[:info] ||= {}
            info["text"] = ch
          end
        end
        entries.map do |entry|
          info = entry.properties[:info]
          info ? info["text"].to_s : "-"
        end.join
      end
    APP
      for (const [text, result] of [["", ""], ["a", ""], ["+", "-"], ["+a+猫", "a猫"], ["+ab++雪", "b-雪"]]) {
        assert.equal(app.entries(text), result);
      }
    JS
  end

  def test_backedge_uses_the_published_dictionary_when_a_local_survives
    check(<<~'APP', 'entries', <<~'JS')
      require "strscan"
      class Entry
        attr_reader :properties
        def initialize
          @properties = { kind: "word" }
        end
      end
      Chiburu.export(:entries) do |source|
        entries = []
        scanner = StringScanner.new(source)
        info = nil
        until scanner.eos?
          ch = scanner.getch
          if ch == "+"
            entries << Entry.new
          elsif (last = entries.last)
            info = last.properties[:info] ||= {}
            info["text"] = ch
            info[:text] = "sym"
          end
        end
        info ? info["text"].to_s + ":" + info[:text].to_s : "-"
      end
    APP
      for (const [text, result] of [["", "-"], ["a", "-"], ["+", "-"], ["+a+猫", "猫:sym"], ["+ab++雪", "雪:sym"], ["+a+", "a:sym"]]) {
        assert.equal(app.entries(text), result);
      }
    JS
  end

  def test_tree_collector_adds_a_nested_dictionary_after_append
    check(<<~'APP', 'collect', <<~'JS')
      require "strscan"
      class Record
        attr_reader :properties
        def initialize
          @properties = { kind: "line" }
        end
      end
      Chiburu.export(:collect) do |source|
        entries = []
        scanner = StringScanner.new(source)
        until scanner.eos?
          entry = Record.new
          entries << entry
          meta = entry.properties[:info] ||= {}
          meta["text"] = scanner.getch
        end
        entries.map { |entry| entry.properties[:info]["text"].to_s }.join
      end
    APP
      for (const text of ["a", "", "aaaa", "東京", "🐈aaa雪", "a"]) {
        assert.equal(app.collect(text), text);
      }
    JS
  end

  def test_nested_collector_preserves_the_key_domains_of_an_inner_iterator
    check(<<~'APP', 'collect', <<~'JS')
      require "strscan"
      class Entry
        attr_reader :properties
        def initialize
          @properties = { kind: "line" }
        end

        def self.record(info, text)
          text.scan(/(x)|(.)/).each do |ref, label|
            if ref
              (info[:labels] ||= []) << ref
            else
              info["labels"] = label
            end
          end
        end
      end
      Chiburu.export(:collect) do |source|
        entries = []
        scanner = StringScanner.new(source)
        until scanner.eos?
          entry = Entry.new
          entries << entry
          info = entry.properties[:info] ||= {}
          text = scanner.getch || ""
          Entry.record(info, text)
        end
        last = entries.last
        if last
          info = last.properties[:info]
          refs = info[:labels]
          refs ? "[" + refs.join + "]" : info["labels"].to_s
        else
          ""
        end
      end
    APP
      for (const text of ["", "x", "ax", "東京", "🐈xx雪", "x", "a"]) {
        assert.equal(app.collect(text), (Array.from(text).at(-1) || "").replace("x", "[x]"));
      }
    JS
  end

  def test_scanner_substitution_preserves_the_element_encoding_in_a_loop
    check(<<~'APP', 'check', <<~'JS')
      require 'strscan'
      Chiburu.export(:check) do |text|
        input = StringScanner.new(text)
        chunks = []
        until input.eos?
          chunks << input.getch
        end
        chunk = chunks.last
        if chunk
          token = StringScanner.new(chunk).scan(/(.|\n)/)
          token.gsub!(/(.)/, '<\1>')
          token
        else
          ""
        end
      end
    APP
      assert.equal(app.check(""), "");
      assert.equal(app.check("雪🐈"), "<🐈>");
      assert.equal(app.check("a"), "<a>");
    JS
  end

  def test_scanner_super_refines_a_nullable_string_before_allocating_a_cursor
    check(<<~'APP', 'check', <<~'JS')
      require 'strscan'
      class Cursor < StringScanner
        def initialize(source)
          super(source)
        end
      end
      Chiburu.export(:check) do |text|
        first = StringScanner.new(text).getch
        begin
          Cursor.new(first).rest
        rescue TypeError => error
          error.message
        end
      end
    APP
      assert.equal(app.check(""), "no implicit conversion of nil into String");
      assert.equal(app.check("猫a"), "猫");
      assert.equal(app.check("👋x"), "👋");
    JS
  end

  def test_inline_recursive_call_restores_the_enclosing_projected_fields
    check(<<~'APP', 'render', <<~'JS')
      require 'strscan'
      class Node
        attr_reader :children
        def initialize
          @children = []
        end
      end
      class Reader
        def initialize
          @stack = []
          @node = @src = nil
        end
        def read(node, text)
          @stack.push([@node, @src])
          @node, @src = node, text
          if text
            @src = StringScanner.new(text)
            until @src.eos?
              ch = @src.getch
              child = Node.new
              @node.children << child
              read(child, @src.rest) if ch == ">"
              # A fresh local argument stays inline, even in a projected call.
              read(Node.new, nil) if ch == "!"
            end
          end
          @node, @src = *@stack.pop
          nil
        end
        def self.render(node)
          "(" + node.children.map { |child| render(child) }.join + ")"
        end
      end
      Chiburu.export(:render) do |text|
        root = Node.new
        Reader.new.read(root, text)
        Reader.render(root)
      end
    APP
      assert.equal(app.render(""), "()");
      assert.equal(app.render(">!猫"), "((()())()())");
      assert.equal(app.render(">>a"), "(((())())(())())");
    JS
  end

  def test_recursive_call_borrows_the_saved_scanner_and_restores_after_a_loop
    check(<<~'APP', 'shape', <<~'JS')
      require 'strscan'
      class Node
        attr_reader :children
        def initialize
          @children = []
        end
        def self.shape(node)
          "(" + node.children.map { |child| shape(child) }.join + ")"
        end
      end
      class Marker
        attr_reader :kind
        def initialize(kind)
          @kind = kind
        end
      end
      class Reader
        def initialize
          @stack = []
          @group = Marker.new(:group)
          @node = @src = nil
        end
        def starts?(marker, ch)
          ch == (marker.kind == :group ? "[" : ">")
        end
        def read(node, marker, text = nil)
          @stack.push([@node, @src])
          @node = node
          @src = text ? StringScanner.new(text) : @src
          until @src.eos?
            ch = @src.getch
            child = Node.new
            @node.children << child
            read(child, marker) if starts?(marker, ch)
            group(child) if starts?(@group, ch)
          end
          @node, @src = @stack.pop
          nil
        end
        def group(node)
          @stack.push(@node)
          @node = node
          done = false
          while !@src.eos? && !done
            done = @src.getch == "]"
            @node.children << Node.new unless done
          end
          @node = @stack.pop
        end
      end
      Chiburu.export(:shape) do |text|
        root = Node.new
        Reader.new.read(root, Marker.new(:child), text)
        Node.shape(root)
      end
    APP
      assert.equal(app.shape(""), "()");
      assert.equal(app.shape(">a"), "((()))");
      assert.equal(app.shape("[猫🐈]雪"), "((()())())");
      assert.equal(app.shape(">[a]b"), "(((())()))");
    JS
  end

  def test_scanner_loop_returns_symbols_and_strings_without_outer_writes
    check(<<~'APP', 'last', <<~'JS')
      require 'strscan'
      class Reader
        def last(text)
          src = StringScanner.new(text)
          final = ""
          until src.eos?
            final = src.getch
            return :done if final == "!"
          end
          final
        end
      end
      Chiburu.export(:last) { |text| Reader.new.last(text).to_s }
    APP
      assert.equal(app.last(""), "");
      assert.equal(app.last("abc"), "c");
      assert.equal(app.last("a雪"), "雪");
      assert.equal(app.last("a!b"), "done");
    JS
  end

  def test_loop_preserves_a_symbol_lookup_across_key_mutation
    check(<<~'APP', 'render', <<~'JS')
      require 'strscan'
      class Reader
        TAGS = { "a" => :first, "b" => :second }.freeze
        def render(text)
          src = StringScanner.new(text)
          out = +""
          until src.eos?
            key = src.getch.to_s
            tag = TAGS[key] || :unknown
            key.replace("b")
            out << (tag == :first ? "A" : tag == :second ? "B" : "_")
          end
          out
        end
      end
      Chiburu.export(:render) { |text| Reader.new.render(text) }
    APP
      assert.equal(app.render(""), "");
      assert.equal(app.render("ab"), "AB");
      assert.equal(app.render("ba猫"), "BA_");
      assert.equal(app.render("bbbba"), "BBBBA");
    JS
  end

  def test_recursive_projection_keeps_the_key_after_equal_typed_conversions
    check(<<~'APP', 'read', <<~'JS')
      require 'strscan'
      require 'json'
      class Part
        attr_reader :children
        def initialize
          @children = []
        end
      end
      class Reader
        NAMES = {left: :one, right: :two}.freeze
        def initialize
          @settings = {left: false, right: false, extra: []}
          @stack = []
        end
        def enabled(key, value)
          name = NAMES[key]
          name && value == "yes"
        end
        def visit(node, text)
          @stack.push([@tree, @src])
          @tree, @src = node, StringScanner.new(text)
          until @src.eos?
            ch = @src.getch
            child = Part.new
            if ch == ">"
              visit(child, @src.rest)
            else
              fields = JSON.parse(@src.rest)
              if Hash === fields
                fields.each do |name, value|
                  key = name.to_sym
                  if NAMES.key?(key) && String === value
                    flag = enabled(key, value)
                    @settings[key] = flag
                  end
                end
              end
            end
            @src.terminate
            @tree.children << child
          end
          @tree, @src = *@stack.pop
          nil
        end
        def read(text)
          visit(Part.new, text)
          (@settings[:left] ? "L" : "-") + (@settings[:right] ? "R" : "-")
        end
      end
      Chiburu.export(:read) { |text| Reader.new.read(text) }
    APP
      assert.equal(app.read(""), "--");
      assert.equal(app.read('!{"left":"yes","right":"no"}'), "L-");
      assert.equal(app.read('>>!{"left":"no","right":"yes","other":"yes"}'), "-R");
      assert.equal(app.read('>!{"right":"yes","left":"yes"}'), "LR");
    JS
  end

  def test_recursive_projection_shares_a_nested_hash_with_its_caller
    check(<<~'APP', 'read', <<~'JS')
      require 'strscan'
      require 'json'
      class Part
        attr_reader :children
        def initialize
          @children = []
        end
      end
      class Settings
        attr_reader :data
        def initialize
          @data = {values: {}, extra: []}
        end
      end
      class Parser
        def initialize
          @settings = Settings.new
          @stack = []
        end
        def visit(node, text)
          @stack.push([@tree, @src])
          @tree, @src = node, StringScanner.new(text)
          until @src.eos?
            ch = @src.getch
            child = Part.new
            if ch == ">"
              visit(child, @src.rest)
            else
              fields = JSON.parse(@src.rest)
              if Hash === fields
                fields.each do |key, value|
                  @settings.data[:values][key.to_sym] = value if String === value
                end
              end
            end
            @src.terminate
            @tree.children << child
          end
          @tree, @src = *@stack.pop
          nil
        end
        def read(text)
          saved = @settings.data[:values]
          visit(Part.new, text)
          saved[:name].to_s
        end
      end
      Chiburu.export(:read) { |text| Parser.new.read(text) }
    APP
      assert.equal(app.read(""), "");
      assert.equal(app.read('!{"name":"abc"}'), "abc");
      assert.equal(app.read('>>!{"name":"猫","n":1}'), "猫");
      assert.equal(app.read('>!{}'), "");
    JS
  end

  def test_recursive_projection_materializes_the_saved_elements_of_a_shared_setting
    check(<<~'APP', 'read', <<~'JS')
      require 'strscan'
      class Part
        attr_reader :children
        def initialize
          @children = []
        end
      end
      class Parser
        DEFAULTS = ["first", "次"].freeze
        def initialize
          @settings = {tags: DEFAULTS, extra: []}
          @stack = []
        end
        def visit(node, text)
          @stack.push([@tree, @src])
          @tree, @src = node, StringScanner.new(text)
          until @src.eos?
            ch = @src.getch
            child = Part.new
            if ch == ">"
              visit(child, @src.rest)
              @src.terminate
            elsif ch == "!"
              @settings[:tags] = DEFAULTS
            elsif ch == "-"
              @settings[:tags] = @src.rest.split(",")
              @src.terminate
            else
              @settings[:tags] = ch.to_s.split(",").map! { |v| Integer(v) rescue v }
            end
            @tree.children << child
          end
          @tree, @src = *@stack.pop
          nil
        end
        def read(text)
          visit(Part.new, text)
          value = @settings[:tags][0]
          Integer === value ? "int:" + value.to_s : value.to_s
        end
      end
      Chiburu.export(:read) { |text| Parser.new.read(text) }
    APP
      assert.equal(app.read(""), "first");
      assert.equal(app.read("a>猫"), "猫");
      assert.equal(app.read(","), "");
      assert.equal(app.read("猫>7"), "int:7");
      assert.equal(app.read("猫>-9,8"), "9");
      assert.equal(app.read("猫>!"), "first");
      assert.equal(app.read(">"), "first");
    JS
  end

  def test_recursive_projection_keeps_symbol_arrays_in_a_shared_setting
    check(<<~'APP', 'convert', <<~'JS')
      require 'strscan'
      class Branch
        attr_reader :children
        def initialize
          @children = []
        end
      end

      class Reader
        INITIAL = [:first].freeze
        def initialize
          @settings = {tags: INITIAL, metadata: []}
          @stack = []
          @tree = @src = nil
        end
        def parse(parent, text)
          @stack.push([@tree, @src])
          @tree, @src = parent, StringScanner.new(text)
          until @src.eos?
            key = @src.getch
            item = Branch.new
            if key == ">"
              parse(item, @src.rest)
              @src.terminate
            else
              values = key.to_s.split(",")
              values.map! { |v| v.to_sym }
              @settings[:tags] = values
              values << key.to_sym
            end
            @tree.children << item
          end
          @tree, @src = *@stack.pop
          nil
        end
        def call(text)
          settings = @settings
          parse(Branch.new, text)
          settings[:tags][0].to_s
        end
      end
      Chiburu.export(:convert) { |text| Reader.new.call(text) }
    APP
      assert.equal(app.convert(""), "first");
      assert.equal(app.convert(">"), "first");
      assert.equal(app.convert("a>b>猫"), "猫");
      assert.equal(app.convert("x>,"), ",");
    JS
  end

  def test_recursive_projection_shares_the_updated_initial_array_with_the_outer_loop
    check(<<~'APP', 'convert', <<~'JS')
      require 'strscan'
      class Branch
        attr_reader :children
        def initialize
          @children = []
        end
      end

      class Reader
        INITIAL = [:first]
        def initialize(source)
          INITIAL.map! { |v| v.to_s == source ? nil : v.to_s.to_sym }
          @settings = {tags: INITIAL, metadata: []}
          changes = {}
          inputs = {}
          source.scan(/(\w+):([^;]+);?/).each { |k, v| inputs[k] = v }
          inputs.select do |key, value|
            names = value.split(",").map { |s| s.to_sym }
            @settings[:tags] = names
            changes[:tags] = names
            true
          end
          @stack = []
          @tree = @src = nil
        end
        def parse(parent, text)
          @stack.push([@tree, @src])
          @tree, @src = parent, StringScanner.new(text)
          until @src.eos?
            key = @src.getch
            item = Branch.new
            if key == ">"
              parse(item, @src.rest)
              @src.terminate
            else
              values = key.to_s.split(",")
              values.map! { |v| v.to_sym }
              @settings[:tags] = values
              values << key.to_sym
            end
            @tree.children << item
          end
          @tree, @src = *@stack.pop
          nil
        end
        def call(text)
          settings = @settings
          parse(Branch.new, text)
          settings[:tags][0].to_s
        end
      end
      Chiburu.export(:convert) { |text| Reader.new(text).call(text) }
    APP
      assert.equal(app.convert(""), "first");
      assert.equal(app.convert(">"), "first");
      assert.equal(app.convert("a>b>猫"), "猫");
      assert.equal(app.convert("x>,"), ",");
      assert.equal(app.convert(">".repeat(80) + "雪"), "雪");
      assert.equal(app.convert(""), "first");
    JS
  end

  def test_recursive_symbol_writes_preserve_the_owner_and_sibling_keys
    check(<<~'APP', 'convert', <<~'JS')
      require 'strscan'
      class Branch
        attr_reader :children
        def initialize
          @children = []
        end
      end
      class Reader
        INITIAL = "start".freeze
        def initialize
          @settings = {last: INITIAL, all: [], active: true, mode: :initial}
          @stack = []
          @tree = @src = nil
        end
        def parse(parent, text)
          @stack.push([@tree, @src])
          @tree, @src = parent, StringScanner.new(text)
          until @src.eos?
            key = @src.getch
            item = Branch.new
            if key == ">"
              parse(item, @src.rest)
              @src.terminate
            elsif key == "!"
              @settings[:mode] = :changed
            elsif key == "."
              @settings[:last] = nil
            else
              @settings[:last] = key
            end
            @tree.children << item
          end
          @tree, @src = *@stack.pop
          nil
        end
        def describe(text)
          settings = @settings
          parse(Branch.new, text)
          settings[:active] ? settings[:mode].to_s + "/" + settings[:last].to_s : "disabled"
        end
      end
      Chiburu.export(:convert) { |text| Reader.new.describe(text) }
    APP
      assert.equal(app.convert(""), "initial/start");
      assert.equal(app.convert("a>b>c"), "initial/c");
      assert.equal(app.convert("ab>猫"), "initial/猫");
      assert.equal(app.convert("a>"), "initial/a");
      assert.equal(app.convert("a>."), "initial/");
      assert.equal(app.convert("a>!"), "changed/a");
      assert.equal(app.convert("!>b"), "changed/b");
    JS
  end

  def test_recursive_scanner_call_with_a_block_gets_a_separate_loop
    check(<<~'APP', 'convert', <<~'JS')
      require 'strscan'
      class Walk
        def initialize(text)
          @src = StringScanner.new(text)
        end
        def scan
          out = +""
          until @src.eos?
            c = @src.getch
            if block_given?
              break if yield(c)
              out << c
            elsif c == "["
              out << scan { |x| x == "]" }
            else
              out << c
            end
          end
          out
        end
      end
      Chiburu.export(:convert) { |text| Walk.new(text).scan }
    APP
      assert.equal(app.convert(""), "");
      assert.equal(app.convert("plain"), "plain");
      assert.equal(app.convert("前[雪]後[😀]"), "前雪後😀");
      assert.equal(app.convert("[[x]]"), "[x]");
      assert.equal(app.convert("[unfinished"), "unfinished");
      const long = "ab雪".repeat(500);
      assert.equal(app.convert("[" + long + "]!"), long + "!");
    JS
  end

  def test_loop_short_circuit_sends_execute_once_before_the_common_tail
    check(<<~'APP', 'emit', <<~'JS')
      require 'strscan'
      class Reader
        def copy(out, ch)
          out << "[" << ch << "]"
        end
        def emit(text)
          scan = StringScanner.new(text)
          out = +""
          until scan.eos?
            ch = scan.getch.to_s
            copy(out, ch) if ch == "a" || ch == "雪"
            out << "."
          end
          out
        end
      end
      Chiburu.export(:emit) { |text| Reader.new.emit(text) }
    APP
      assert.equal(app.emit(""), "");
      assert.equal(app.emit("ab"), "[a]..");
      assert.equal(app.emit("雪🐈a"), "[雪]..[a].");
    JS
  end

  def test_recursive_projection_returns_a_symbol_or_nil
    check(<<~'APP', 'visit', <<~'JS')
      require 'strscan'
      class Tree
        attr_reader :children
        def initialize
          @children = []
        end
      end
      class Walker
        def initialize
          @stack = []
          @current = nil
          @prefix = ""
        end
        def visit(node, prefix)
          @stack.push([@current, @prefix])
          @current, @prefix = node, prefix
          child = @current.children.last
          choose = lambda { |value| value == "x" ? nil : :found }
          text = child ? visit(child, prefix + ".") : choose.call(@prefix)
          @current, @prefix = *@stack.pop
          text
        end
      end
      Chiburu.export(:visit) do |text|
        roots = []
        scan = StringScanner.new(text)
        until scan.eos?
          n = Tree.new
          roots << n
          if scan.getch == "+"
            c = Tree.new
            n.children << c
            c.children << Tree.new
          end
        end
        node = roots.last
        result = node && Walker.new.visit(node, "x")
        result == :found ? "ok" : "none"
      end
    APP
      assert.equal(app.visit(""), "none");
      assert.equal(app.visit("-"), "none");
      assert.equal(app.visit("+"), "ok");
      assert.equal(app.visit("+-"), "none");
      assert.equal(app.visit("++"), "ok");
    JS
  end

  def test_destructured_capture_write_in_a_recursive_method_preserves_the_input
    check(<<~'APP', 'visit', <<~'JS')
      require 'strscan'
      class Tree
        attr_reader :children
        def initialize
          @children = []
        end
      end
      class Walker
        def initialize(input)
          @stack = []
          @current = nil
          @prefix = ""
          @input = input
        end
        def visit(node, prefix)
          @stack.push([@current, @prefix])
          @current, @prefix = node, prefix
          child = @current.children.last
          text = child ? visit(child, prefix) : +""
          @input.scan(/([A-Z]+):([a-z]+)/).each do |key, value|
            key.downcase!
            text = text + key + value
          end
          @current, @prefix = *@stack.pop
          text
        end
      end
      Chiburu.export(:visit) do |text|
        roots = []
        scan = StringScanner.new(text)
        until scan.eos?
          n = Tree.new
          roots << n
          if scan.getch == "+"
            c = Tree.new
            n.children << c
            c.children << Tree.new
          end
        end
        node = roots.last
        node ? Walker.new(text).visit(node, ".") + "/" + text : ""
      end
    APP
      assert.equal(app.visit(""), "");
      assert.equal(app.visit("A:foo B:bar"), "afoobbar/A:foo B:bar");
      assert.equal(app.visit("X:snow+"), "xsnowxsnowxsnow/X:snow+");
      assert.equal(app.visit("雪"), "/雪");
    JS
  end

  def test_recursive_activation_can_temporarily_swap_its_stack
    source = <<~'APP'
      require 'strscan'
      class Tree
        attr_reader :children
        def initialize
          @children = []
        end
      end
      class Walker
        def initialize
          @stack = []
          @current = nil
          @prefix = ""
          @mode = :outer
        end
        def visit(node, prefix)
          @stack.push([@current, @prefix])
          @current, @prefix = node, prefix
          child = @current.children.last
          before = child ? visit(child, prefix + ".") : ""
          env = save
          @stack = []
          @mode = :inner
          token = token_for(@prefix)
          inside = @mode == :inner ? "I" : "!"
          restore(env)
          text = before + token + inside + (@mode == :outer ? "O" : "!")
          @current, @prefix = *@stack.pop
          text
        end
        def token_for(value)
          @stack.push(value)
          @stack.pop
        end
        def save
          [@stack, @mode]
        end
        def restore(env)
          @stack, @mode = *env
        end
      end
      Chiburu.export(:visit) do |text|
        roots = []
        scan = StringScanner.new(text)
        until scan.eos?
          n = Tree.new
          roots << n
          if scan.getch == "+"
            c = Tree.new
            n.children << c
            c.children << Tree.new
          end
        end
        node = roots.last
        node ? Walker.new.visit(node, "x") : ""
      end
    APP
    check(source, 'visit', <<~'JS')
      assert.equal(app.visit(""), "");
      assert.equal(app.visit("a"), "xIO");
      assert.equal(app.visit("+"), "x..IOx.IOxIO");
      assert.equal(app.visit("+a"), "xIO");
    JS
    error = assert_raises(RackRelease::BuildFailed) do
      build(source.sub("    restore(env)", "    @mode = :outer")) { flunk "unrestored stack" }
    end
    assert_includes error.message, "did not restore its saved stack"
    error = assert_raises(RackRelease::BuildFailed) do
      build(source.sub("    restore(env)", "    restore(env)\n    @mode = :inner")) { flunk "unrestored field" }
    end
    assert_includes error.message, "changes a projected receiver input"
  end

  def test_recursive_helper_borrows_a_private_stack_across_a_block
    check(<<~'APP', 'visit', <<~'JS')
      require 'strscan'
      class Tree
        attr_reader :children
        def initialize
          @children = []
        end
      end
      class Walker
        def initialize
          @stack = []
          @current = nil
          @options = {label: "y"}
          @prefix = ""
        end
        def visit(node, prefix)
          @stack.push([@current, @prefix])
          @current, @prefix = node, prefix
          child = @current.children.last
          left = child ? visit(child, prefix + ".") : ""
          right = child ? descend(child) : ""
          text = left + @prefix + right
          @current, @prefix = *@stack.pop
          text
        end
        def descend(node)
          child = node.children.last
          inner = in_node(node) { child ? descend(child) : "" }
          more = child ? visit(child, "p") : ""
          @current.children.empty? ? "!" : inner + @options[:label] + more
        end
        def in_node(node)
          @stack.push(@current)
          @current = node
          result = yield
          @current = @stack.pop
          result
        end
      end
      Chiburu.export(:visit) do |text|
        roots = []
        scan = StringScanner.new(text)
        until scan.eos?
          n = Tree.new
          roots << n
          if scan.getch == "+"
            c = Tree.new
            n.children << c
            d = Tree.new
            c.children << d
            d.children << Tree.new
          end
        end
        node = roots.last
        node ? Walker.new.visit(node, "x") : ""
      end
    APP
      assert.equal(app.visit(""), "");
      assert.equal(app.visit("+"), "x...x..yx.yypxyypyp.py");
      assert.equal(app.visit("++"), "x...x..yx.yypxyypyp.py");
      assert.equal(app.visit("a++a"), "x");
    JS
  end

  def test_union_accepts_a_saved_pattern_and_a_projected_pattern
    check(<<~'APP', 'visit', <<~'JS')
      require 'strscan'
      class Tree
        attr_reader :children
        def initialize
          @children = []
        end
      end
      class Walker
        STOP = /x/
        def initialize
          @stack = []
          @current = nil
          @prefix = ""
          @start = /ab/i
        end
        def visit(node, prefix)
          @stack.push([@current, @prefix])
          @current, @prefix = node, prefix
          child = @current.children.last
          text = child ? visit(child, prefix) : Regexp.union(STOP, @start).source
          @current, @prefix = *@stack.pop
          text
        end
      end
      Chiburu.export(:visit) do |text|
        roots = []
        scan = StringScanner.new(text)
        until scan.eos?
          n = Tree.new
          roots << n
          if scan.getch == "+"
            c = Tree.new
            n.children << c
            c.children << Tree.new
          end
        end
        node = roots.last
        node ? Walker.new.visit(node, "x") : ""
      end
    APP
      assert.equal(app.visit(""), "");
      assert.equal(app.visit("+"), "(?-mix:x)|(?i-mx:ab)");
      assert.equal(app.visit("a"), "(?-mix:x)|(?i-mx:ab)");
    JS
  end

  def test_projected_argument_passes_through_a_source_constructor
    app = projected_formatter("Labels.new(text)", "@labels.a + @labels.b + @labels.c")
    check(app, 'visit', <<~'JS')
      assert.equal(app.visit(""), "");
      assert.equal(app.visit("+"), "++:+!");
      assert.equal(app.visit("ab"), "abab:ab!");
      assert.equal(app.visit("雪"), "雪雪:雪!");
    JS
  end

  def test_projection_cannot_lend_an_incomplete_hash_to_a_constructor
    app = projected_formatter('{a: text, b: "b"}', '@labels.keys.map(&:to_s).join(",")')
    error = assert_raises(RackRelease::BuildFailed) do
      build(app) { flunk 'enumerated an incomplete projected Hash' }
    end
    assert_includes error.message, 'native binding receiver escapes its projection'
  end

  def projected_formatter(labels, render)
    <<~APP
      require 'strscan'
      class Tree
        attr_reader :children
        def initialize
          @children = []
        end
      end
      class Labels
        attr_reader :a, :b, :c
        def initialize(text)
          @a = text
          @b = text + ":"
          @c = text + "!"
        end
      end
      class Formatter
        def self.render(labels)
          new(labels).render
        end

        def initialize(labels)
          @labels = labels
        end

        def render
          #{render}
        end
      end
      class Walker
        def initialize(text)
          @stack = []
          @trace = false
          @diagnostic = ->(s) { raise s }
          @current = nil
          @prefix = ""
          @labels = #{labels}
        end
        def visit(node, prefix)
          @diagnostic.call(prefix) if @trace
          @stack.push([@current, @prefix])
          @current, @prefix = node, prefix
          child = @current.children.last
          text = child ? visit(child, prefix + ".") : Formatter.render(@labels)
          @current, @prefix = *@stack.pop
          text
        end
      end
      Chiburu.export(:visit) do |text|
        roots = []
        scan = StringScanner.new(text)
        until scan.eos?
          n = Tree.new
          roots << n
          if scan.getch == "+"
            c = Tree.new
            n.children << c
            c.children << Tree.new
          end
        end
        node = roots.last
        node ? Walker.new(text).visit(node, "x") : ""
      end
    APP
  end
  private :projected_formatter

  def test_recursive_helper_reads_consecutive_receiver_fields
    check(<<~'APP', 'visit', <<~'JS')
      require 'strscan'
      class Tree
        attr_reader :children
        def initialize
          @children = []
        end
      end
      class Walker
        def initialize(text)
          @stack = []
          @trace = false
          @diagnostic = ->(s) { raise s }
          @current = nil
          @prefix = ""
          @a = text
          @b = text + ":"
          @c = text + "!"
        end
        def visit(node, prefix)
          @diagnostic.call(prefix) if @trace
          @stack.push([@current, @prefix])
          @current, @prefix = node, prefix
          child = @current.children.last
          text = child ? visit(child, prefix + ".") : read_fields
          @current, @prefix = *@stack.pop
          text
        end
        def read_fields(suffix = nil)
          a, b = @a, @b
          suffix = @diagnostic.call(suffix) if suffix
          c = suffix || @c
          a + b + c
        end
      end
      Chiburu.export(:visit) do |text|
        roots = []
        scan = StringScanner.new(text)
        until scan.eos?
          n = Tree.new
          roots << n
          if scan.getch == "+"
            c = Tree.new
            n.children << c
            c.children << Tree.new
          end
        end
        node = roots.last
        node ? Walker.new(text).visit(node, "x") : ""
      end
    APP
      assert.equal(app.visit(""), "");
      assert.equal(app.visit("+"), "++:+!");
      assert.equal(app.visit("ab"), "abab:ab!");
      assert.equal(app.visit("雪"), "雪雪:雪!");
    JS
  end

  def test_count_observes_shared_rows_at_the_send
    check(<<~'APP', 'count_items', <<~'JS')
      require 'strscan'
      class Item
        attr_reader :label
        def initialize(label)
          @label = label
        end
      end
      Chiburu.export(:count_items) do |text|
        items = []
        src = StringScanner.new(text)
        until src.eos?
          items << Item.new(src.getch)
        end
        n = items.count { |item| item.label == "雪" }
        items << Item.new("雪")
        m = items.count { |item| item.label == "雪" }
        n.to_s + ":" + m.to_s
      end
    APP
      assert.equal(app.count_items(""), "0:1");
      assert.equal(app.count_items("雪a雪"), "2:3");
      assert.equal(app.count_items("abc"), "0:1");
      assert.equal(app.count_items("雪雪雪"), "3:4");
    JS
  end

  def test_lazy_empty_hash_crosses_only_initialized_loop_edges
    check(<<~'APP', 'read', <<~'JS')
      require 'strscan'
      class Entry
        def initialize
          @options = nil
        end
        def options
          @options ||= {}
        end
        def loaded?
          !@options.nil?
        end
      end
      Chiburu.export(:read) do |text|
        entry = Entry.new
        scan = StringScanner.new(text)
        out = +""
        until scan.eos?
          c = scan.getch
          if c == "?"
            out << (entry.options[:marker] || "x")
          else
            out << (entry.loaded? ? "1" : "0")
          end
        end
        out + (entry.loaded? ? "!" : ".")
      end
    APP
      assert.equal(app.read(""), ".");
      assert.equal(app.read("a"), "0.");
      assert.equal(app.read("a?b"), "0x1!");
      assert.equal(app.read("?"), "x!");
      assert.equal(app.read("x??y"), "0xx1!");
      assert.equal(app.read("雪?あ?😀"), "0x1x1!");
    JS
  end

  def test_lazy_hash_transfer_keeps_two_field_aliases
    check(<<~'APP', 'pair', <<~'JS')
      require 'strscan'
      class Pair
        def initialize
          @first = nil
          @second = nil
        end
        def ensure_pair
          unless @first
            pair = {}
            @first = pair
            @second = pair
          end
        end
        def check
          @first["tag"] = "shared" if @first
          @second ? (@second["tag"] || "lost") : "absent"
        end
      end
      Chiburu.export(:pair) do |text|
        obj = Pair.new
        src = StringScanner.new(text)
        until src.eos?
          obj.ensure_pair if src.getch == "+"
        end
        obj.check
      end
    APP
      assert.equal(app.pair(""), "absent");
      assert.equal(app.pair("猫"), "absent");
      assert.equal(app.pair("+"), "shared");
      assert.equal(app.pair("a+b+"), "shared");
      assert.equal(app.pair("++"), "shared");
    JS
  end

  def test_scanner_loop_exports_inclusive_and_exclusive_ranges
    check(<<~'APP', 'bounds', <<~'JS')
      require 'strscan'
      class Finder
        def range(text)
          src = StringScanner.new(text)
          until src.eos?
            start = src.pos
            c = src.getch
            return start...src.pos if c == "雪"
            return start..src.pos if c == "!"
          end
          nil
        end
      end
      Chiburu.export(:bounds) do |text|
        r = Finder.new.range(text)
        r ? r.begin.to_s + (r.exclude_end? ? "..." : "..") + r.end.to_s : "-"
      end
    APP
      assert.equal(app.bounds(""), "-");
      assert.equal(app.bounds("abc"), "-");
      assert.equal(app.bounds("a雪"), "1...4");
      assert.equal(app.bounds("雪!"), "0...3");
      assert.equal(app.bounds("🐈!"), "4..5");
      assert.equal(app.bounds("!!"), "0..1");
    JS
  end

  def test_recursive_reader_receives_only_the_payload_type_of_the_passed_node
    check(<<~'APP', 'render', <<~'JS')
      require 'strscan'
      class Node
        attr_reader :type, :value, :children
        def initialize(type, value)
          @type = type
          @value = value
          @children = []
        end
      end
      class Reader
        NAMES = {"a" => "A".freeze, "b" => "B".freeze}.freeze
        def initialize
          @src = @node = nil
          @stack = []
        end
        def read(node, text = nil)
          @stack.push([@node, @src])
          @src = text ? StringScanner.new(text) : @src
          @node = node
          out = (NAMES[node.value] || "?").dup
          until @src.eos?
            ch = @src.getch
            if ch == "."
              @node.children << Node.new(:mark, :dot)
            else
              child = Node.new(:word, ch)
              @node.children << child
              out << read(child)
            end
          end
          @node, @src = @stack.pop
          out
        end
      end
      Chiburu.export(:render) do |text|
        Reader.new.read(Node.new(:word, "a"), text)
      end
    APP
      assert.equal(app.render(""), "A");
      assert.equal(app.render("a..b"), "AAB");
      assert.equal(app.render(".."), "A");
      assert.equal(app.render("b猫a"), "AB?A");
    JS
  end

  def test_recursive_row_append_keeps_string_aliases
    check(<<~'APP', 'grow', <<~'JS')
      require 'strscan'
      class Node
        attr_reader :value, :children
        def initialize(value)
          @value = value
          @children = []
        end
      end
      class Reader
        def initialize(seed)
          @prefix = seed
          @src = @node = nil
          @stack = []
        end
        def read(node, text = nil)
          @stack.push([@node, @src])
          @src = text ? StringScanner.new(text) : @src
          @node = node
          until @src.eos?
            ch = @src.getch
            if ch == ">"
              child = Node.new(@prefix)
              @node.children << child
              read(child)
            elsif (last = @node.children.last)
              last.value << ch
            else
              @node.children << Node.new(@prefix)
            end
          end
          @node, @src = @stack.pop
          nil
        end
      end
      Chiburu.export(:grow) do |text|
        seed = text.dup
        root = Node.new(seed)
        Reader.new(seed).read(root, text)
        seed
      end
    APP
      assert.equal(app.grow(""), "");
      assert.equal(app.grow("abc"), "abcbc");
      assert.equal(app.grow(">ab"), ">abb");
      assert.equal(app.grow("雪🐈>春秋"), "雪🐈>春秋🐈秋");
      assert.equal(app.grow(">>猫"), ">>猫");
    JS
  end

  def test_recursive_helper_borrows_complete_symbol_tuples
    check(<<~'APP', 'shape', <<~'JS')
      require 'strscan'
      class Node
        attr_reader :children
        def initialize
          @children = []
        end
        def self.shape(node)
          "(" + node.children.map { |child| shape(child) }.join + ")"
        end
      end
      class Reader
        DEFAULTS = {star: "*"}
        def initialize
          @src = nil
          @stack = []
          @node = nil
          @marks = {open: ">", other: "+"}
        end
        def marker(names)
          names.map { |name| name == :star ? DEFAULTS[name] : @marks[name] }.join
        end
        def read(node, names = nil, text = nil)
          @stack.push([@node, @src])
          @src = text ? StringScanner.new(text) : @src
          @node = node
          mark = names ? marker(names) : ">"
          until @src.eos?
            ch = @src.getch
            child = Node.new
            @node.children << child
            read(child, [:other]) if ch == mark
            read(child, [:star]) if ch == "!"
          end
          @node, @src = @stack.pop
          nil
        end
      end
      Chiburu.export(:shape) do |text|
        root = Node.new
        Reader.new.read(root, nil, text)
        Node.shape(root)
      end
    APP
      assert.equal(app.shape(""), "()");
      assert.equal(app.shape("++"), "(()())");
      assert.equal(app.shape(">>猫"), "((()()))");
      assert.equal(app.shape(">+猫"), "(((())))");
      assert.equal(app.shape("!*猫"), "(((())))");
      assert.equal(app.shape("!+猫"), "((()()))");
    JS
  end

  def test_tree_collector_shares_appends_across_recursive_frames
    check(<<~'APP', 'events', <<~'JS')
      require 'strscan'
      class Part
        attr_reader :children
        def initialize
          @children = []
        end
      end

      class Reader
        attr_reader :events
        def initialize
          @events = ["start"]
          @stack = []
          @src = @node = nil
        end
        def save
          [@src, @node, @stack]
        end
        def restore(saved)
          @src, @node, @stack = *saved
        end
        def read(node, text)
          @stack.push([@node, @src])
          @node, @src = node, StringScanner.new(text)
          until @src.eos?
            child = Part.new
            @node.children << child
            if @src.getch == ">"
              state = save
              read(child, @src.rest)
              restore(state)
            end
            @events << "done"
          end
          @node, @src = *@stack.pop
          nil
        end
      end

      Chiburu.export(:events) do |input|
        reader = Reader.new
        reader.read(Part.new, input)
        reader.events.length.to_s
      end
    APP
      for (const [input, count] of [["", 0], ["a", 1], [">a", 3], [">>雪", 7], ["a>🐈", 4]]) {
        assert.equal(app.events(input), String(count + 1));
      }
    JS
  end

  def test_iterator_exception_preserves_a_fresh_mutable_record_and_its_alias
    check(<<~'APP', 'describe', <<~'JS')
      class Item
        attr_accessor :token
        def initialize(token)
          @token = token
        end
      end

      Chiburu.export(:describe) do |input|
        begin
          input.scan(/([a-z]+)/).each do |word, _|
            if word
              item = Item.new(word)
              nil.unknown(item, item)
            end
          end
          "ok"
        rescue NoMethodError => error
          first, second = error.args
          first.token = first.token + "!"
          second.token + (first.equal?(second) ? "yes" : "no")
        end
      end
    APP
      for (const [input, expected] of [
        ["", "ok"], ["abc", "abc!yes"], ["--", "ok"], ["🐈x y", "x!yes"]
      ]) assert.equal(app.describe(input), expected, input);
    JS
  end

  def test_iterator_class_name_is_a_fact_even_on_the_exceptional_path
    check(<<~'APP', 'convert', <<~'JS')
      class Validator
        def self.check(text)
          fields = {}
          text.split(",").each { |field| fields[field] = field.dup }
          fields.each do |key, value|
            raise ArgumentError, "invalid #{name}" if key == "!"
          end
          "ok"
        rescue ArgumentError => e
          e.message
        end
      end
      Chiburu.export(:convert) { |text| Validator.check(text) }
    APP
      assert.equal(app.convert(""), "ok");
      assert.equal(app.convert("x,雪"), "ok");
      assert.equal(app.convert("x,!"), "invalid Validator");
      assert.equal(app.convert("!"), "invalid Validator");
      assert.equal(app.convert(""), "ok");
    JS
  end

  def test_iterator_preserves_freeze_of_a_caller_string_on_only_one_arm
    check(<<~'APP', 'convert', <<~'JS')
      Chiburu.export(:convert) do |text|
        target = text.dup
        other = target
        text.split(",").each do |part|
          target.freeze if part == "!"
        end
        other.frozen? ? "frozen" : "mutable"
      end
    APP
      assert.equal(app.convert(""), "mutable");
      assert.equal(app.convert("x"), "mutable");
      assert.equal(app.convert("x,!,y"), "frozen");
      assert.equal(app.convert("!"), "frozen");
      assert.equal(app.convert(""), "mutable");
    JS
  end

  def test_freeze_is_visible_to_writes_and_not_to_distinct_strings
    check(<<~'APP', 'convert', <<~'JS')
      Chiburu.export(:convert) do |text|
        target = text.dup
        other = target
        separate = target.dup
        text.split(",").each do |part|
          target.freeze if part == "!"
        end
        separate << "?"
        begin
          other << "+"
          target
        rescue FrozenError
          separate
        end
      end
    APP
      assert.equal(app.convert(""), "+");
      assert.equal(app.convert("a,b"), "a,b+");
      assert.equal(app.convert("x,!,z"), "x,!,z?");
      assert.equal(app.convert("!"), "!?");
      assert.equal(app.convert(""), "+");
    JS
  end

  def test_while_preserves_freeze_of_a_caller_string
    check(<<~'APP', 'convert', <<~'JS')
      require 'strscan'
      Chiburu.export(:convert) do |text|
        target = text.dup
        other = target
        scanner = StringScanner.new(text)
        until scanner.eos?
          part = scanner.getch
          target.freeze if part == "!"
        end
        other.frozen? ? "frozen" : "mutable"
      end
    APP
      assert.equal(app.convert(""), "mutable");
      assert.equal(app.convert("xy"), "mutable");
      assert.equal(app.convert("x!y"), "frozen");
      assert.equal(app.convert("!"), "frozen");
      assert.equal(app.convert(""), "mutable");
    JS
  end

  def test_nested_loops_freeze_a_caller_string
    check(<<~'APP', 'convert', <<~'JS')
      Chiburu.export(:convert) do |text|
        s = text.dup
        copy = s
        text.split(",").each do |line|
          line.split(":").each do |part|
            s.freeze if part == "!"
          end
        end
        copy.frozen? ? "frozen" : "mutable"
      end
    APP
      assert.equal(app.convert(""), "mutable");
      assert.equal(app.convert("xx"), "mutable");
      assert.equal(app.convert("x,t:!:y"), "frozen");
      assert.equal(app.convert("!"), "frozen");
      assert.equal(app.convert("xx"), "mutable");
    JS
  end
  def test_caller_observes_freeze_before_an_exception
    check(<<~'APP', 'convert', <<~'JS')
      class Check
        def self.call(text)
          s = text.dup
          begin
            text.split(",").each do |part|
              s.freeze if part == "!"
              raise ArgumentError if part == "x"
            end
          rescue ArgumentError
            return s.frozen? ? "frozen" : "mutable"
          end
          "ok"
        end
      end
      Chiburu.export(:convert) { |text| Check.call(text) }
    APP
      assert.equal(app.convert(""), "ok");
      assert.equal(app.convert("x,!"), "mutable");
      assert.equal(app.convert("!,x"), "frozen");
      assert.equal(app.convert("!"), "ok");
    JS
  end

  def test_iterator_exception_keeps_frozen_record_arguments
    check(<<~'APP', 'describe', <<~'JS')
      require 'strscan'
      Chiburu.export(:describe) do |input|
        scan = StringScanner.new(input)
        tokens = []
        until scan.eos?
          tokens << scan.getch
        end
        begin
          tokens.each do |token|
            if token == "!"
              pattern = /abc/
              nil.unknown(pattern, pattern)
            end
          end
          "ok"
        rescue NoMethodError => error
          first, second = error.args
          [error.name.to_s, first.source, first.equal?(second).to_s].join("|")
        end
      end
    APP
      assert.equal(app.describe("hello"), "ok");
      assert.equal(app.describe("猫!"), "unknown|abc|true");
    JS
  end

  def test_tree_collector_edits_a_shared_string_and_matches_the_original_bytes
    check(<<~'APP', 'rewrite', <<~'JS')
      require 'strscan'
      class TextNode
        attr_reader :text
        def initialize(text)
          @text = text
        end
      end
      Chiburu.export(:rewrite) do |input|
        nodes = []
        scan = StringScanner.new(input)
        until scan.eos?
          nodes << TextNode.new(scan.getch)
        end
        node = nodes.last
        if node
          text = node.text
          changed = text.gsub!(/(猫|a)/, '<\1>')
          if changed
            [node.text, changed.equal?(text).to_s, $1, $&].join('|')
          else
            node.text + '|miss'
          end
        else
          ''
        end
      end
    APP
      for (const [input, expected] of [
        ["", ""], ["ab", "b|miss"], ["ba", "<a>|true|a|a"], ["🍙猫", "<猫>|true|猫|猫"]
      ]) {
        assert.equal(app.rewrite(input), expected);
      }
    JS
  end

  def test_shared_string_substitution_commits_on_normal_return_only
    check(<<~'APP', 'rewrite', <<~'JS')
      require 'strscan'
      class TextNode
        attr_reader :text
        def initialize(text)
          @text = text
        end
      end
      Chiburu.export(:rewrite) do |input|
        nodes = []
        scan = StringScanner.new(input)
        nodes << TextNode.new(scan.getch) until scan.eos?
        node = nodes.last
        if node
          text = node.text
          changed = text.sub!(/(猫|a|x)/) do |match|
            break "stopped" if match == "x"
            node.text + ":" + match + ":" + $1
          end
          if changed
            [node.text, changed.equal?(text).to_s, $1, $&].join('|')
          else
            node.text + '|miss'
          end
        else
          ''
        end
      end
    APP
      for (const [input, expected] of [
        ["", ""], ["ab", "b|miss"], ["ba", "a:a:a|true|a|a"],
        ["🍙猫", "猫:猫:猫|true|猫|猫"], ["x", "x|false|x|x"]
      ]) {
        assert.equal(app.rewrite(input), expected);
      }
    JS
  end

  def test_shared_substitution_allows_edits_to_captures_created_by_the_callback
    check(<<~'APP', 'rewrite', <<~'JS')
      require "strscan"
      class Entry
        attr_reader :value
        def initialize(text)
          @value = text
        end

        def self.convert(text, fields)
          text.scan(/(?:(x)|(.))/).each do |key, value|
            if value
              value.gsub!(/(.)/, '<\1>')
              fields["label"] = value
            end
          end
        end
      end
      Chiburu.export(:rewrite) do |source|
        records = []
        scan = StringScanner.new(source)
        records << Entry.new(scan.getch) until scan.eos?
        rec = records.last
        if rec
          fields = {}
          rec.value.sub!(/(.)/) do
            Entry.convert($1, fields)
            ":" + rec.value
          end
          fields["label"].to_s + rec.value.to_s
        else
          ""
        end
      end
    APP
      for (const [input, expected] of [
        ["", ""], ["a", "<a>:a"], ["ax", ":x"], ["ab猫", "<猫>:猫"], ["🐈", "<🐈>:🐈"]
      ]) assert.equal(app.rewrite(input), expected, input);
    JS
  end

  def test_shared_substitution_rechecks_freeze_at_the_block_return
    check(<<~'APP', 'rewrite', <<~'JS')
      require "strscan"
      class Entry
        attr_reader :value
        def initialize(text)
          @value = text
        end
      end
      Chiburu.export(:rewrite) do |source|
        entries = []
        scan = StringScanner.new(source)
        entries << Entry.new(scan.getch) until scan.eos?
        last = entries.last
        if last
          text = last.value
          begin
            text.sub!(/(.)/) do |match|
              text.freeze if match == "x"
              "[" + match + "]"
            end
            last.value.to_s
          rescue FrozenError
            "frozen:" + last.value.to_s
          end
        else
          ""
        end
      end
    APP
      for (const [input, expected] of [
        ["", ""], ["a", "[a]"], ["ax", "frozen:x"], ["x猫", "[猫]"], ["x", "frozen:x"]
      ]) assert.equal(app.rewrite(input), expected, input);
    JS
  end

  def test_reusing_a_capture_can_alias_the_receiver
    error = assert_raises(RackRelease::BuildFailed) do
      build(<<~'APP') { flunk 'reused capture was treated as fresh' }
        class Worker
          def self.edit(rows)
            rows.each do |key, text|
              text.gsub!(/(.)/, '<\1>') if text
            end
          end
        end
        Chiburu.export(:rewrite) do |source|
          rows = source.scan(/(?:(x)|(.))/)
          rows.each do |key, subject|
            if subject
              subject.sub!(/./) do
                Worker.edit(rows)
                "overwritten"
              end
            end
          end
          source
        end
      APP
    end
    assert_includes error.message, "substitution block may modify its shared subject"
  end

  def test_shared_substitution_refuses_a_callback_that_can_edit_the_same_bytes
    error = assert_raises(RackRelease::BuildFailed) do
      build(<<~'APP') { flunk "unchecked shared mutation" }
        require "strscan"
        class Entry
          attr_reader :value
          def initialize(text)
            @value = text
          end
        end
        Chiburu.export(:rewrite) do |source|
          records = []
          scan = StringScanner.new(source)
          records << Entry.new(scan.getch) until scan.eos?
          rec = records.last
          if rec
            rec.value.sub!(/a/) { rec.value.replace("changed"); "replacement" }
            rec.value
          else
            ""
          end
        end
      APP
    end
    assert_includes error.message, "substitution block may modify its shared subject"
  end

  def test_tree_collector_keeps_the_row_layout_in_inject
    check(<<~'APP', 'render', <<~'JS')
      class Item
        attr_reader :text
        def initialize(text)
          @text = text
        end
      end
      Chiburu.export(:render) do |source|
        rows = []
        source.split(",").each { |word| rows << Item.new(word) }
        rows.inject("") { |memo, row| memo + row.text }
      end
    APP
      assert.equal(app.render(""), "");
      assert.equal(app.render("a,雪,c"), "a雪c");
    JS
  end

  def test_tree_collector_filters_by_symbol_and_retains_the_child_layout
    check(<<~'APP', 'filter', <<~'JS')
      require "strscan"
      FILTER_KEYS = [:yes, :also].freeze
      class Node
        attr_reader :kind, :children
        def initialize(kind)
          @kind = kind
          @children = []
        end
      end
      Chiburu.export(:filter) do |input|
        scan = StringScanner.new(input)
        list = []
        until scan.eos?
          item = Node.new(scan.getch == "+" ? :yes : :no)
          list << item
          item.children << Node.new(:child)
        end
        match = list.select { |v| FILTER_KEYS.include?(v.kind) }.last
        match ? match.children.length.to_s : ""
      end
    APP
      for (const [input, expected] of [["", ""], ["🐈", ""], ["+a", "1"], ["++", "1"], ["-", ""]]) {
        assert.equal(app.filter(input), expected);
      }
    JS
  end

  def test_tree_collector_keeps_symbol_and_string_keys_distinct
    check(<<~'APP', 'entry', <<~'JS')
      require 'strscan'
      class Entry
        attr_reader :options
        def initialize(token)
          @options = {line: 2, "line" => token, kind: :word}
        end
      end

      Chiburu.export(:entry) do |text|
        entries = []
        scan = StringScanner.new(text)
        until scan.eos?
          entries << Entry.new(scan.getch)
        end
        item = entries.last
        if item
          options = item.options
          options[:line] = (options[:line] || 0) + 1
          (item.options[:line] || 0).to_s + (item.options["line"] || "")
        else
          ""
        end
      end
    APP
      for (const [input, expected] of [["", ""], ["ab", "3b"], ["犬", "3犬"]]) {
        assert.equal(app.entry(input), expected);
      }
    JS
  end

  def test_tree_collector_materializes_optional_hash_once
    check(<<~'APP', 'properties', <<~'JS')
      require 'strscan'
      class Part
        attr_reader :children
        def initialize(data)
          @props = data
          @children = []
        end

        def props
          @props ||= {}
        end
      end

      Chiburu.export(:properties) do |input|
        s = StringScanner.new(input)
        items = []
        until s.eos?
          token = s.getch
          if token == "+"
            items << Part.new({name: "plus"})
          else
            items << Part.new(nil)
          end
          if items.last.props[:name].nil?
            items.last.props[:name] = "other"
          end
        end
        last = items.last
        last ? last.props[:name].to_s : ""
      end
    APP
      for (const [input, expected] of [["", ""], ["+", "plus"], ["+-", "other"], ["😃+", "plus"]]) {
        assert.equal(app.properties(input), expected);
      }
    JS
  end

  def test_tree_collector_preserves_references_after_append
    check(<<~'APP', 'tree', <<~'JS')
      require "strscan"
      class Node
        attr_reader :value, :children
        def initialize(value)
          @value = value
          @children = []
        end
      end

      class Builder
        def run(text)
          s = StringScanner.new(text)
          list = []
          until s.eos?
            n = Node.new(s.getch)
            list << n
            n.children << Node.new("x")
          end
          list
        end
      end

      Chiburu.export(:tree) do |input|
        a = Builder.new.run(input)
        a.empty? ? "" : a.last.value + a.last.children[0].value
      end
    APP
      for (const input of ["", "hi", "雪", "a🐈", "a"]) {
        assert.equal(app.tree(input), input ? Array.from(input).at(-1) + "x" : "");
      }
    JS
  end

  def test_tree_collector_recursive_argument
    check(<<~'APP', 'depth', <<~'JS')
      require "strscan"
      class Branch
        attr_reader :children
        def initialize
          @children = []
        end

        def depth(branch)
          child = branch.children.last
          child ? ">" + depth(child) : "."
        end
      end

      Chiburu.export(:depth) do |input|
        scanner = StringScanner.new(input)
        roots = []
        until scanner.eos?
          branch = Branch.new
          roots << branch
          if scanner.getch == "+"
            child = Branch.new
            branch.children << child
            child.children << Branch.new
          end
        end
        root = roots.last
        root ? Branch.new.depth(root) : ""
      end
    APP
      for (const [input, depth] of [["", ""], ["+", ">>."], ["+-", "."], ["-+", ">>."]]) {
        assert.equal(app.depth(input), depth);
      }
    JS
  end

  def test_recursive_proc_returns_to_its_lexical_method_through_an_iterator
    check(<<~'APP', 'pick', <<~'JS')
      require 'strscan'
      class Word
        attr_reader :name, :children
        def initialize(name)
          @name, @children = name, []
        end
        def acceptable?
          ok = lambda do |node|
            node.children.all? { |child| child.name != "x" && ok.call(child) }
          end
          good = proc do |node|
            if node.name == "a"
              return false unless ok.call(node)
            end
            node.children.each do |child|
              good.call(child)
            end
          end
          good.call(self)
          true
        end
      end
      Chiburu.export(:pick) do |text|
        root = Word.new("")
        scanner = StringScanner.new(text)
        until scanner.eos?
          entry = Word.new("a")
          root.children << entry
          entry.children << Word.new(scanner.getch)
        end
        root.acceptable? ? "yes" : "no"
      end
    APP
      for (const text of ["a", "ab", "東京", "", "雪🐈", "x", "axb"]) {
        assert.equal(app.pick(text), text.includes("x") ? "no" : "yes");
      }
    JS
  end

  def test_recursive_lambda_uses_the_current_binding_after_reassignment
    check(<<~'APP', 'pick', <<~'JS')
      require 'strscan'
      class Word
        attr_reader :name, :children
        def initialize(name)
          @name, @children = name, []
        end
      end
      Chiburu.export(:pick) do |text|
        root = Word.new("")
        scanner = StringScanner.new(text)
        until scanner.eos?
          entry = Word.new("a")
          root.children << entry
          entry.children << Word.new(scanner.getch)
        end
        good = lambda do |node|
          node.children.all? do |child|
            child.name != "x" && good.call(child)
          end
        end
        old = good
        good = lambda { |node| node.children.empty? }
        old.call(root) ? "yes" : "no"
      end
    APP
      for (const text of ["a", "ab", "東京", "", "雪🐈", "x", "axb"]) {
        assert.equal(app.pick(text), text.length !== 0 ? "no" : "yes");
      }
    JS
  end

  def test_recursive_lambda_updates_a_shared_integer_across_siblings
    check(<<~'APP', 'pick', <<~'JS')
      require 'strscan'
      class Word
        attr_reader :name, :children
        def initialize(name)
          @name, @children = name, []
        end
      end
      Chiburu.export(:pick) do |text|
        root = Word.new("")
        scanner = StringScanner.new(text)
        until scanner.eos?
          entry = Word.new("a")
          root.children << entry
          entry.children << Word.new(scanner.getch)
        end
        n = 0
        good = lambda do |node|
          if node.name == "x"
            n += 1
          else
            node.children.each { |c| good.call(c) }
          end
        end
        good.call(root)
        n.to_s
      end
    APP
      for (const text of ["a", "ab", "東京", "", "雪🐈", "x", "axb", "xxx", "xzx🐈x"]) {
        assert.equal(app.pick(text), String(text.split("x").length - 1));
      }
    JS
  end

  def test_recursive_lambda_can_stop_after_a_captured_count_changes
    check(<<~'APP', 'pick', <<~'JS')
      require 'strscan'
      class Word
        attr_reader :name, :children
        def initialize(name)
          @name, @children = name, []
        end
      end
      Chiburu.export(:pick) do |text|
        root = Word.new("")
        scanner = StringScanner.new(text)
        until scanner.eos?
          entry = Word.new("a")
          root.children << entry
          entry.children << Word.new(scanner.getch)
        end
        n = 0
        good = lambda do |node|
          if node.name == "a"
            count = node.children.count { |c| c.name == "x" }
            if n != count
              if n == 0
                n = count
              else
                n = -1
                break
              end
            end
          else
            node.children.each { |c| good.call(c) }
          end
        end
        good.call(root)
        n.to_s
      end
    APP
      for (const text of ["a", "ab", "東京", "", "雪🐈", "x", "axb", "xxx", "xzx🐈x"]) {
        assert.equal(app.pick(text), !text.includes("x") ? "0" : /x[^x]/u.test(text) ? "-1" : "1");
      }
    JS
  end

  def test_recursive_row_mappings_compare_symbols_and_strings_by_ruby_type
    check(<<~'APP', 'pick', <<~'JS')
      require 'strscan'
      class Word
        attr_reader :name, :children
        def initialize(name)
          @name, @children = name, []
        end
      end
      Chiburu.export(:pick) do |text|
        root = Word.new("")
        scanner = StringScanner.new(text)
        until scanner.eos?
          root.children << Word.new(scanner.getch)
        end
        left = root.children.map { |child| child.name == "x" ? :x : child.name }
        right = root.children.map { |child| child.name == "y" ? :x : child.name }
        left != right ? "no" : "yes"
      end
    APP
      for (const text of ["a", "ab", "東京", "", "雪🐈", "x", "axb", "xy", "y", "x1"]) {
        assert.equal(app.pick(text), /[xy]/.test(text) ? "no" : "yes");
      }
    JS
  end

  def test_regexp_slice_bang_returns_the_original_match_and_updates_aliases
    check(<<~'APP', 'pick', <<~'JS')
      Chiburu.export(:pick) do |text|
        s = text.dup
        old = s
        removed = s.slice!(/a(.?)/)
        (removed || "miss") + "|" + old + "|" + ($1 || "-")
      end
    APP
      for (const text of ["", "猫a", "abc", "東京", "猫a雪", "aaab", "a🐈"]) {
        const m = /a(.?)/u.exec(text);
        assert.equal(app.pick(text), [m?.[0] ?? "miss", text.replace(/a(.?)/u, ""), m?.[1] ?? "-"].join("|"));
      }
    JS
  end

  def test_recursive_alignment_survives_across_nested_rows
    check(<<~'APP', 'pick', <<~'JS')
      require 'strscan'
      class Word
        attr_reader :name, :children
        def initialize(name)
          @name, @children = name, []
        end
        def acceptable?
          first = nil
          good = proc do |node|
            if node.name == "row"
              current = node.children.map do |child|
                return false if child.name == "!"
                child.name == "z" ? :empty : child.name
              end
              first = current if first.nil?
              return false if first != current
            else
              node.children.each { |child| good.call(child) }
            end
          end
          good.call(self)
          true
        end
      end
      Chiburu.export(:pick) do |text|
        root = Word.new("")
        scanner = StringScanner.new(text)
        until scanner.eos?
          entry = Word.new("row")
          root.children << entry
          entry.children << Word.new(scanner.getch)
        end
        root.acceptable? ? "yes" : "no"
      end
    APP
      for (const text of ["a", "ab", "東京", "", "雪🐈", "x", "axb", "aaa", "中中", "z", "zz", "zX", "!", "!!"]) {
        assert.equal(app.pick(text), text.includes("!") || new Set(Array.from(text)).size > 1 ? "no" : "yes");
      }
    JS
  end

  def test_nested_predicates_distinguish_their_incoming_blocks
    check(<<~'APP', 'pick', <<~'JS')
      require 'strscan'
      class Word
        attr_reader :name, :children
        def initialize(name)
          @name, @children = name, []
        end
      end
      Chiburu.export(:pick) do |text|
        root = Word.new("")
        scanner = StringScanner.new(text)
        until scanner.eos?
          entry = Word.new(scanner.getch)
          root.children << entry
          entry.children << Word.new(entry.name)
        end
        good = lambda do |node, banned|
          node.children.all? do |child|
            child.name != "x" && child.children.all? { |it| it.name != banned }
          end
        end
        good.call(root, "y") ? "yes" : "no"
      end
    APP
      for (const text of ["a", "ab", "東京", "", "雪🐈", "x", "axb", "y", "ay", "ya"]) {
        assert.equal(app.pick(text), [...text].some(c => c === "x" || c === "y") ? "no" : "yes");
      }
    JS
  end

  def test_recursive_block_preserves_the_identity_of_an_outer_row
    check(<<~'APP', 'pick', <<~'JS')
      require 'strscan'
      class Word
        attr_reader :children
        attr_accessor :name
        def initialize(name)
          @name, @children = name, []
        end
      end
      Chiburu.export(:pick) do |text|
        root = Word.new("")
        scanner = StringScanner.new(text)
        until scanner.eos?
          entry = Word.new("a")
          root.children << entry
          entry.children << Word.new(scanner.getch)
        end
        result = +""
        root.children.each do |row|
          visit = lambda do |node|
            if node.children.empty?
              row.name = node.name
            else
              node.children.each { |child| visit.call(child) }
            end
          end
          visit.call(row)
          result << row.name
        end
        result
      end
    APP
      for (const text of ["a", "ab", "東京", "", "雪🐈", "x", "axb"]) {
        assert.equal(app.pick(text), text);
      }
    JS
  end

  def test_regexp_slice_bang_in_binary_subject_uses_byte_offsets
    check(<<~'APP', 'pick', <<~'JS')
      Chiburu.export(:pick) do |text|
        bytes = text.b
        removed = bytes.slice!(/a(.?)/)
        group = $1
        (removed ? removed.encoding.name + removed.bytesize.to_s : "miss") +
          "|" + bytes.encoding.name + bytes.bytesize.to_s +
          "|" + (group ? group.encoding.name + group.bytesize.to_s : "none")
      end
    APP
      for (const text of ["", "猫a", "abc", "東京", "猫a雪", "aaab", "a🐈"]) {
        const bytes = Buffer.from(text);
        const match = /a(.?)/.exec(bytes.toString("latin1"));
        assert.equal(app.pick(text), [match ? "ASCII-8BIT" + match[0].length : "miss",
          "ASCII-8BIT" + (bytes.length - (match?.[0].length ?? 0)),
          match ? "ASCII-8BIT" + match[1].length : "none"].join("|"));
      }
    JS
  end

  def test_regexp_slice_bang_on_a_shared_hash_value_preserves_the_match
    check(<<~'APP', 'pick', <<~'JS')
      Chiburu.export(:pick) do |text|
        values = {}
        text.split(",").each { |part| values["name"] = part.dup }
        if values["name"]
          values["name"].slice!(/(?:;\s*)?text-align:\s+(center|left|right)/)
          ($1 || "-") + "/" + values["name"]
        else
          "none"
        end
      end
    APP
      assert.equal(app.pick(""), "none");
      assert.equal(app.pick("雪;text-align: center!"), "center/雪!");
      assert.equal(app.pick("x,text-align: left"), "left/");
      assert.equal(app.pick("abc"), "-/abc");
    JS
  end

  def test_mapping_captures_to_symbols_does_not_export_a_frozen_subject
    check(<<~'APP', 'pick', <<~'JS')
      class Item
        attr_reader :values
        def initialize(text)
          @values = {"name" => text}
        end
      end
      Chiburu.export(:pick) do |source|
        items = []
        source.split(",").each { |text| items << Item.new(text.dup) }
        names = items.map do |it|
          it.values["name"].slice!(/a(b|c)/)
          $1 ? $1.to_sym : :missing
        end
        names.map { |s| s.to_s }.join(",")
      end
    APP
      assert.equal(app.pick(""), "");
      assert.equal(app.pick("猫ab,ac,a"), "b,c,missing");
      assert.equal(app.pick("xx,acab"), "missing,c");
    JS
  end

  def test_nested_maps_publish_a_symbol_array_through_a_lazy_record
    check(<<~'APP', 'pick', <<~'JS')
      class Item
        attr_reader :values, :children
        def initialize(text)
          @values = {"name" => text}
          @children = []
          @options = nil
        end
        def options
          @options ||= {}
        end
      end
      Chiburu.export(:pick) do |source|
        items = []
        source.split(",").each { |text| items << Item.new(text.dup) }
        items.each do |it|
          it.children << Item.new((it.values["name"] || "").to_s.dup)
        end
        items.each do |row|
          columns = row.children.map do |it|
            if it.values["name"]
              it.values["name"].slice!(/a(b|c)/)
              it.values.delete("name") if it.values["name"].strip.empty?
              $1 ? $1.to_sym : :missing
            else
              :missing
            end
          end
          row.options[:columns] = columns
          columns << :end
        end
        items.map { |row| row.options[:columns].map { |s| s.to_s }.join("/") }.join(",")
      end
    APP
      assert.equal(app.pick(""), "");
      assert.equal(app.pick("猫ab,ac,a"), "b/end,c/end,missing/end");
      assert.equal(app.pick("xx,acab"), "missing/end,c/end");
    JS
  end

  def test_a_recursive_match_invalidates_the_previous_capture
    error = assert_raises(RackRelease::BuildFailed) do
      build(<<~'APP') { flunk 'used a stale match across a recursive call' }
        require 'strscan'
        class Word
          attr_reader :children
          attr_accessor :name
          def initialize(name)
            @name, @children = name, []
          end
        end
        Chiburu.export(:pick) do |text|
          root = Word.new("")
          scanner = StringScanner.new(text)
          until scanner.eos?
            entry = Word.new("a")
            root.children << entry
            entry.children << Word.new(scanner.getch)
          end
          result = +""
          root.children.each do |row|
            visit = lambda do |node|
              if node.children.empty?
                /(.)/ =~ node.name
                row.name = $1 || ""
              else
                node.children.each { |child| visit.call(child) }
              end
            end
            /(old)/ =~ "old"
            result << ($1 || "")
            visit.call(row)
            result << ($1 || "")
          end
          result
        end
      APP
    end
    assert_match(/backref requires materialized MatchData|reading loop-carried \$~ needs MatchData storage/, error.message)
  end

  def test_recursive_mapper_uses_only_matches_from_this_invocation
    check(<<~'APP', 'pick', <<~'JS')
      class Item
        attr_reader :values, :children, :kind
        def initialize(text, kind)
          @kind = kind
          @values = {"name" => text}
          @children = []
          @options = nil
        end
        def options
          @options ||= {}
        end
      end
      Chiburu.export(:pick) do |source|
        items = []
        source.split(",").each do |text|
          row = Item.new("r".dup, :root)
          items << row
          branch = Item.new("b".dup, :branch)
          row.children << branch
          branch.children << Item.new(text.dup, :cell)
        end
        items.each do |row|
          visit = lambda do |node|
            if node.kind == :branch
              row.options[:columns] = node.children.map do |it|
                if it.values["name"]
                  it.values["name"].slice!(/a(b|c)/)
                  it.values.delete("name") if it.values["name"].strip.empty?
                  $1 ? $1.to_sym : :missing
                else
                  :missing
                end
              end
            else
              node.children.each { |child| visit.call(child) }
            end
          end
          visit.call(row)
        end
        items.map { |row| row.options[:columns][0].to_s }.join(",")
      end
    APP
      assert.equal(app.pick(""), "");
      assert.equal(app.pick("猫ab,ac,a"), "b,c,missing");
      assert.equal(app.pick("xx,acab"), "missing,c");
    JS
  end

  def test_replacing_a_child_list_preserves_both_headers_and_repeated_row_identity
    check(<<~'APP', 'pick', <<~'JS')
      class Section
        attr_accessor :children, :name
        def initialize(name)
          @name = name
          @children = []
        end
      end
      Chiburu.export(:pick) do |text|
        roots = []
        text.split(",").each do |word|
          root = Section.new("root")
          root.children << Section.new(word)
          roots << root
        end
        roots.each do |row|
          original = row.children
          parent = Section.new("group")
          parent.children = original
          replacement = [parent, parent]
          row.children = replacement
          replacement << parent
          original << Section.new("!")
          parent.name = "g"
        end
        roots.map do |row|
          row.children.map do |parent|
            parent.name + parent.children.map { |cell| cell.name }.join("")
          end.join("")
        end.join(",")
      end
    APP
      assert.equal(app.pick(""), "");
      assert.equal(app.pick("x"), "gx!gx!gx!");
      assert.equal(app.pick("猫,ab"), "g猫!g猫!g猫!,gab!gab!gab!");
    JS
  end

  def test_recursive_block_shares_row_writes_across_projected_loop_calls
    check(<<~'APP', 'visit', <<~'JS')
      require 'strscan'
      class Row
        attr_reader :children
        attr_accessor :label
        def initialize(label)
          @label = label
          @children = []
        end
      end
      class Visitor
        def mark(node)
          node.label = "!" + node.label
          node.children.each { |child| mark(child) }
          nil
        end
      end
      class Walk
        def initialize(cursor)
          @cursor = cursor
        end
        def visit(node)
          child = node.children.last
          head = child ? visit(child) : ""
          until @cursor.eos?
            break if @cursor.getch == ":"
            Visitor.new.mark(node)
          end
          head + node.label
        end
      end
      Chiburu.export(:visit) do |input|
        roots = []
        input.split(",").each do |_part|
          root = Row.new("R")
          root.children << Row.new("L")
          roots << root
        end
        cursor = StringScanner.new(input)
        root = roots.last
        root ? Walk.new(cursor).visit(root) + root.children.last.label : ""
      end
    APP
      assert.equal(app.visit(""), "");
      assert.equal(app.visit("ab"), "!!LR!!L");
      assert.equal(app.visit("a:b"), "!L!R!!L");
      assert.equal(app.visit("猫:雪🌸"), "!L!!R!!!L");
      assert.equal(app.visit(":x"), "L!R!L");
    JS
  end

  def test_native_loop_rejoins_a_guarded_send_after_both_false_results
    check(<<~'APP', 'visit', <<~'JS')
      require 'strscan'
      class Row
        attr_reader :children
        def initialize
          @children = []
        end
      end
      class Reader
        def initialize(text)
          @cursor = StringScanner.new(text)
        end
        def take_pair
          @cursor.scan(/aa/)
        end
        def take_one
          @cursor.scan(/a/)
        end
        def visit(row)
          child = row.children.last
          out = child ? visit(child).dup : +""
          until @cursor.eos?
            break if @cursor.scan(/:/)
            if [:take_pair, :take_one].any? { |name| @cursor.check(/a/) && send(name) }
              out << "+"
            else
              out << @cursor.getch.to_s
            end
          end
          out + "|"
        end
      end
      Chiburu.export(:visit) do |text|
        roots = []
        text.split(",").each do |_|
          node = Row.new
          node.children << Row.new
          roots << node
        end
        root = roots.last
        root ? Reader.new(text).visit(root) : ""
      end
    APP
      assert.equal(app.visit(""), "");
      assert.equal(app.visit("a:aa"), "+|+|");
      assert.equal(app.visit("aa:b"), "+|b|");
      assert.equal(app.visit("猫:aaa"), "猫|++|");
    JS
  end

  def test_loop_shifts_through_an_invariant_receiver
    source = <<~'APP'
      class Buffer
        attr_reader :items
        def initialize
          @items = []
        end
      end
      Chiburu.export(:drain) do |text|
        buffer = Buffer.new
        text.split(",").each { |part| buffer.items << part }
        rows = ["pending"]
        reset = lambda { rows = [] }
        seen = false
        while (word = buffer.items.shift)
          next if word == "skip"
          break if word == "stop"
          seen = true
        end
        reset.call
        return "bad" unless rows.empty?
        (seen ? "+" : "-") + (buffer.items.first || "")
      end
    APP
    check(source, 'drain', <<~'JS')
      assert.equal(app.drain(""), "-");
      assert.equal(app.drain("skip,stop,雪"), "-雪");
      assert.equal(app.drain("skip,ok,stop,猫"), "+猫");
      assert.equal(app.drain("ok"), "+");
      assert.equal(app.drain("skip,".repeat(530)), "-");
    JS
    error = assert_raises(RackRelease::BuildFailed) do
      build(source.sub('next if word == "skip"', 'if word == "skip"; reset.call; next; end')) do
        flunk "accepted a changed capture as invariant"
      end
    end
    assert_includes error.message, "loop rebinds a captured object"
  end

  def test_loop_pops_through_a_field_and_reads_an_alias_after_break
    check(<<~'APP', 'drain', <<~'JS')
      class Buffer
        attr_reader :items
        def initialize
          @items = []
        end
      end
      Chiburu.export(:drain) do |text|
        buffer = Buffer.new
        text.split(",").each { |part| buffer.items << part }
        alias_items = buffer.items
        seen = false
        while (word = buffer.items.pop)
          next if word == "skip"
          break if word == "stop"
          seen = true
        end
        (seen ? "+" : "-") + (alias_items.first || "")
      end
    APP
      assert.equal(app.drain(""), "-");
      assert.equal(app.drain("雪,stop,skip"), "-雪");
      assert.equal(app.drain("猫,stop,ok,skip"), "+猫");
      assert.equal(app.drain("ok"), "+");
      assert.equal(app.drain("skip,".repeat(530)), "-");
    JS
  end

  def test_indexed_split_yields_captures_and_text_with_consecutive_indices
    check(<<~'APP', 'render', <<~'JS')
      Chiburu.export(:render) do |text|
        parts = []
        text.split(/(<code>.*?<\/code>)/).each_with_index do |str, i|
          if i.odd?
            parts << "[#{str}]"
          else
            parts << "#{i}:#{str}"
          end
        end
        parts.join("|")
      end
    APP
      assert.equal(app.render("a<code>b</code>猫"), "0:a|[<code>b</code>]|2:猫");
      assert.equal(app.render(""), "");
    JS
  end

  def test_runtime_integer_parity_and_low_bits_include_negative_inputs
    check(<<~'APP', 'bits', <<~'JS')
      Chiburu.export(:bits) do |text|
        n = text.bytesize - 3
        (n.even? ? "E" : "O") + (n.odd? ? "O" : "E") + (n & 3).to_s
      end
    APP
      assert.equal(app.bits(""), "OO1");
      assert.equal(app.bits("a"), "EE2");
      assert.equal(app.bits("雪"), "EE0");
      assert.equal(app.bits("abcdef"), "OO3");
    JS
  end

  def test_nested_map_raises_into_the_current_outer_iteration
    check(<<~'APP', 'parse', <<~'JS')
      Chiburu.export(:parse) do |input|
        result = 0
        input.split(";").each_with_index do |items, i|
          begin
            words = items.split(",").map do |item|
              raise ArgumentError, "bad item" if item == "!"
              item
            end
            result += words.length
          rescue ArgumentError
            result += 10
          end
        end
        result.to_s
      end
    APP
      assert.equal(app.parse("one,two;!,lost;雪"), "13");
      assert.equal(app.parse("!;ok;no,!"), "21");
      assert.equal(app.parse(""), "0");
    JS
  end

  def test_multiple_assignment_pads_a_short_runtime_suffix
    check(<<~'APP', 'parts', <<~'JS')
      Chiburu.export(:parts) do |input|
        head, *body, a, b = input.split(",")
        "#{head}[#{body.join("|")}]#{a}:#{b}"
      end
    APP
      assert.equal(app.parts(""), "[]:");
      assert.equal(app.parts("x"), "x[]:");
      assert.equal(app.parts("x,y"), "x[]y:");
      assert.equal(app.parts("x,a,b"), "x[]a:b");
      assert.equal(app.parts("x,α,猫,a,b"), "x[α|猫]a:b");
    JS
  end

  def test_multiple_assignment_after_nested_substitutions
    check(<<~'APP', 'parse', <<~'JS')
      Chiburu.export(:parse) do |input|
        result = []
        input.split(";").each_with_index do |items, i|
          head, *tail = items.split(",").map do |word|
            raise ArgumentError, "bad" if word == "!"
            word.gsub(/a/, "b")
          end
          result << "#{head}/#{tail.join("+")}"
        end
        result.join(";")
      end
    APP
      assert.equal(app.parse("ab,c,d;雪"), "bb/c+d;雪/");
      assert.equal(app.parse(""), "");
    JS
  end

  def test_rest_destructuring_of_a_loop_collector
    check(<<~'APP', 'parts', <<~'JS')
      Chiburu.export(:parts) do |input|
        items = []
        input.split(",").each { |part| items << part }
        first, *rest = items
        "#{first}/#{rest.join("|")}"
      end
    APP
      assert.equal(app.parts(""), "/");
      assert.equal(app.parts("one"), "one/");
      assert.equal(app.parts("one,二,🌸"), "one/二|🌸");
    JS
  end

  def test_concat_keeps_an_initial_prefix_across_nested_iterators
    check(<<~'APP', 'parse', <<~'JS')
      Chiburu.export(:parse) do |input|
        result = ["a"]
        input.split(";").each_with_index do |items, i|
          items.split(":").each do |row|
            head, *tail = row.split(",").map { |word| word.gsub(/a/, "b") }
            result << head
            result.concat(tail)
          end
        end
        result.join("+")
      end
    APP
      assert.equal(app.parse("ab,c,d;雪:xy,猫"), "a+bb+c+d+雪+xy+猫");
      assert.equal(app.parse(""), "a");
    JS
  end

  def test_concat_populates_a_collector_before_the_next_iteration_edits_its_last_element
    check(<<~'APP', 'parse', <<~'JS')
      Chiburu.export(:parse) do |input|
        result = []
        input.split(";").each_with_index do |items, i|
          items.split(":").each do |row|
            head, *tail = row.split(/(?<!\\)\|/, -1).map { |word| word.gsub(/\\\|/, "|") }
            (result.empty? ? result : result.last) << head
            result.concat(tail)
          end
        end
        result.join("+")
      end
    APP
      assert.equal(app.parse("ab|c|d;雪:xy|猫"), "ab+c+d雪xy+猫");
      assert.equal(app.parse(""), "");
    JS
  end

  def test_extrema_on_a_dynamic_collection_keep_the_empty_case
    check(<<~'APP', 'parse', <<~'JS')
      Chiburu.export(:parse) do |input|
        parts = input.scan(/[a-z]+/)
        longest = parts.max
        least = parts.min
        "#{least}/#{longest}"
      end
    APP
      assert.equal(app.parse("az apple x bcd"), "apple/x");
      assert.equal(app.parse("xxx,xxx"), "xxx/xxx");
      assert.equal(app.parse(""), "/");
    JS
  end

  def test_extrema_keep_the_first_element_identity_on_ties
    check(<<~'APP', 'parse', <<~'JS')
      Chiburu.export(:parse) do |input|
        parts = input.scan(/[a-z]+/)
        best = parts.max
        best << "!" if best
        parts.join(":")
      end
    APP
      assert.equal(app.parse("x abc x"), "x!:abc:x");
      assert.equal(app.parse("abc x"), "abc:x!");
      assert.equal(app.parse(""), "");
    JS
  end

  def test_extrema_on_integer_collections_handle_an_empty_input
    check(<<~'APP', 'parse', <<~'JS')
      Chiburu.export(:parse) do |input|
        parts = []
        input.split(",").each { |part| parts << part.length }
        "#{parts.min}/#{parts.max}"
      end
    APP
      assert.equal(app.parse("AZ,apple,x,bcd"), "1/5");
      assert.equal(app.parse(""), "/");
    JS
  end

  def test_scan_selection_preserves_the_encoding_of_a_loop_carried_append
    check(<<~'APP', 'parse', <<~'JS')
      Chiburu.export(:parse) do |input|
        result = []
        input.split(";").each do |line|
          mark = (line.scan(/#+/).max || "") + "#"
          fragment = mark + line + mark
          (result.empty? ? result : result.last) << fragment
        end
        result.join
      end
    APP
      assert.equal(app.parse("x;雪"), "#x##雪#");
      assert.equal(app.parse("abc##;#"), "###abc##########");
      assert.equal(app.parse(""), "");
    JS
  end

  def test_changing_the_selected_string_tag_reaches_its_original_array_slot
    check(<<~'APP', 'parse', <<~'JS')
      Chiburu.export(:parse) do |input|
        parts = input.scan(/[^,]+/)
        best = parts.max
        best.force_encoding("ASCII-8BIT") if best
        entry = parts.first
        entry ? entry.length.to_s : ""
      end
    APP
      assert.equal(app.parse("猫,abc"), "3");
      assert.equal(app.parse("a猫,猫"), "2");
      assert.equal(app.parse(""), "");
    JS
  end

  def test_nested_row_predicates_read_the_current_child_array
    check(<<~'APP', 'pick', <<~'JS')
      require 'strscan'
      class Word
        attr_reader :name, :children
        def initialize(name)
          @name, @children = name, []
        end
      end
      Chiburu.export(:pick) do |text|
        root = Word.new("")
        scanner = StringScanner.new(text)
        until scanner.eos?
          char = scanner.getch
          entry = Word.new(char)
          root.children << entry
          entry.children << Word.new(char) unless char == "z"
        end
        good = lambda do |node|
          node.children.all? do |child|
            child.name != "x" && !child.children.any? { |it| it.name == "y" }
          end
        end
        good.call(root) ? "yes" : "no"
      end
    APP
      for (const text of ["a", "ab", "東京", "", "雪🐈", "x", "axb", "ayb", "zz"]) {
        assert.equal(app.pick(text), /[xy]/.test(text) ? "no" : "yes");
      }
    JS
  end

  def test_tree_collector_maps_recursive_children
    check(<<~'APP', 'visit', <<~'JS')
      require "strscan"
      class Branch
        attr_reader :children
        def initialize
          @children = []
        end

        def self.visit(node)
          "(" + node.children.map { |child| visit(child) }.join + ")"
        end
      end

      Chiburu.export(:visit) do |text|
        roots = []
        scan = StringScanner.new(text)
        until scan.eos?
          parent = Branch.new
          roots << parent
          if scan.getch == "+"
            child = Branch.new
            parent.children << child
            child.children << Branch.new
            parent.children << child
          end
        end
        root = roots.last
        root ? Branch.visit(root) : ""
      end
    APP
      for (const [input, expected] of [["", ""], ["+", "((())(()))"], ["+-", "()"], ["-+", "((())(()))"]]) {
        assert.equal(app.visit(input), expected);
      }
    JS
  end

  def test_a_terminal_iterator_exception_escapes_the_recursive_export
    check(<<~'APP', 'visit', <<~'JS')
      require 'strscan'
      class Tree
        attr_reader :children
        def initialize
          @children = []
        end
      end
      class Walker
        def initialize
          @stack = []
          @current = nil
          @prefix = ""
        end
        def visit(node, prefix)
          @stack.push([@current, @prefix])
          @current, @prefix = node, prefix
          prefix.scan(/(\.)/).each do |part, _|
            nil.unrecognized(part) if part
          end
          child = @current.children.last
          text = child ? visit(child, prefix + ".") + @prefix : @prefix
          @current, @prefix = *@stack.pop
          text
        end
      end
      Chiburu.export(:visit) do |text|
        roots = []
        scan = StringScanner.new(text)
        until scan.eos?
          n = Tree.new
          roots << n
          if scan.getch == "+"
            c = Tree.new
            n.children << c
            c.children << Tree.new
          end
        end
        node = roots.last
        node ? Walker.new.visit(node, "x") : ""
      end
    APP
      assert.equal(app.visit(""), "");
      assert.equal(app.visit("-"), "x");
      assert.throws(() => app.visit("+"), /Ruby exception/);
      assert.equal(app.visit("+-"), "x");
    JS
  end

  def test_recursive_projection_keeps_a_stored_node_and_a_shared_cursor
    check(<<~'APP', 'visit', <<~'JS')
      require 'strscan'
      class Node
        attr_reader :label, :children
        def initialize(label)
          @label = label
          @children = []
        end
      end
      class Visitor
        def initialize(root, cursor)
          @root, @cursor = root, cursor
        end
        def visit(node)
          mark = @cursor.getch.to_s
          child = node.children.last
          rest = child ? visit(child) : ""
          @root.label + mark + node.label + rest
        end
      end
      Chiburu.export(:visit) do |input|
        scan = StringScanner.new(input)
        roots = []
        until scan.eos?
          ch = scan.getch
          node = Node.new(ch)
          roots << node
          node.children << Node.new("x") if ch == "+"
        end
        cursor = StringScanner.new("猫ab")
        root = roots.last
        root ? Visitor.new(root, cursor).visit(root) + cursor.rest : ""
      end
    APP
      assert.equal(app.visit(""), "");
      assert.equal(app.visit("ab"), "b猫bab");
      assert.equal(app.visit("+"), "+猫++axb");
      assert.equal(app.visit("+雪"), "雪猫雪ab");
    JS
  end

  def test_scanner_subclass_counter_crosses_the_loop_and_recursive_calls
    check(<<~'APP', 'count', <<~'JS')
      require 'strscan'
      class Cursor < StringScanner
        attr_reader :visits
        def initialize(input)
          super(input)
          @visits = 0
        end
        def advance
          @visits += 1
          getch
        end
      end
      class Node
        attr_reader :children
        def initialize
          @children = []
        end
      end
      class Visitor
        def initialize(cursor)
          @cursor = cursor
        end
        def count(node)
          until @cursor.eos?
            visit(node)
          end
          @cursor.visits.to_s
        end
        def visit(node)
          @cursor.advance
          child = node.children.last
          visit(child) if child
          nil
        end
      end
      Chiburu.export(:count) do |input|
        scan = StringScanner.new(input)
        nodes = []
        until scan.eos?
          node = Node.new
          nodes << node
          node.children << Node.new if scan.getch == "+"
        end
        root = nodes.last
        root ? Visitor.new(Cursor.new(input)).count(root) : ""
      end
    APP
      assert.equal(app.count(""), "");
      assert.equal(app.count("ab"), "2");
      assert.equal(app.count("a猫+"), "4");
      assert.equal(app.count("🌀+猫"), "3");
      assert.equal(app.count("+"), "2");
    JS
  end

  def test_tree_collector_restores_the_recursive_callers_fields
    check(<<~'APP', 'visit', <<~'JS')
      require 'strscan'
      class Tree
        attr_reader :children
        def initialize
          @children = []
        end
      end
      class Walker
        def initialize
          @stack = []
          @current = nil
          @prefix = ""
        end
        def visit(node, prefix)
          @stack.push([@current, @prefix])
          @current, @prefix = node, prefix
          child = @current.children.last
          text = child ? visit(child, prefix + ".") + @prefix : @prefix
          @current, @prefix = *@stack.pop
          text
        end
      end
      Chiburu.export(:visit) do |text|
        roots = []
        scan = StringScanner.new(text)
        until scan.eos?
          n = Tree.new
          roots << n
          if scan.getch == "+"
            c = Tree.new
            n.children << c
            c.children << Tree.new
          end
        end
        node = roots.last
        node ? Walker.new.visit(node, "x") : ""
      end
    APP
      for (const [input, expected] of [["", ""], ["-", "x"], ["+", "x..x.x"], ["+-", "x"], ["++", "x..x.x"]]) {
        assert.equal(app.visit(input), expected);
      }
    JS
  end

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

  def test_regexp_block_maps_saved_strings_and_preserves_unmapped_matches
    check(<<~'APP', 'edit', <<~'JS')
      class Lookup
        MAP = {'&' => '&amp;', 'x' => '雪'}.freeze
        def self.subst(text)
          text.gsub(/&amp;|&|x/) { |key| MAP[key] || key }
        end
      end
      Chiburu.export(:edit) { |text| Lookup.subst(text) }
    APP
      for (const [input, output] of [
        ["日&x&amp;", "日&amp;雪&amp;"], ["", ""], ["猫", "猫"], ["xx&&", "雪雪&amp;&amp;"]
      ]) assert.equal(app.edit(input), output, input);
    JS
  end

  def test_a_loop_carried_match_does_not_expose_stale_captures_after_gsub
    error = assert_raises(RackRelease::BuildFailed) do
      build(<<~'APP') { flunk 'read a stale match after repeated substitution' }
        Chiburu.export(:edit) do |text|
          text.gsub(/(.)/) { |part| part }
          $1 || ""
        end
      APP
    end
    assert_includes error.message, 'reading loop-carried $~ needs MatchData storage'
  end

  def test_gsub_block_cannot_silently_overwrite_its_subject
    error = assert_raises(RackRelease::BuildFailed) do
      build(<<~'APP') { flunk 'ignored mutation of the matched input' }
        Chiburu.export(:edit) do |text|
          text.gsub(/./) do |part|
            text.replace("!")
            part
          end
        end
      APP
    end
    assert_includes error.message, 'loop may retain an alias of a mutable string'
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

  def test_shared_append_updates_the_tag_only_on_success
    check(<<~'APP', 'append', <<~'JS')
      require 'strscan'
      Chiburu.export(:append) do |input|
        text = input.b
        scanner = StringScanner.new(text)
        begin
          text << "猫"
          scanner.string.encoding == Encoding::UTF_8 ? scanner.string : "wrong tag"
        rescue Encoding::CompatibilityError
          scanner.string.encoding == Encoding::BINARY ? scanner.string.bytesize.to_s : "changed"
        end
      end
    APP
      assert.equal(app.append("a"), "a猫");
      assert.equal(app.append(""), "猫");
      assert.equal(app.append("雪"), "3");
      assert.equal(app.append("🎵"), "4");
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

  def test_iterator_predicate_can_read_a_saved_range_on_demand
    check(<<~'APP', 'check', <<~'JS')
      VALID = (1...4).freeze
      Chiburu.export(:check) do |text|
        values = text.split(",").map(&:to_i).uniq
        invalid = values.any? { |n| !VALID.cover?(n) }
        (invalid ? "bad:" : "ok:") + values.map(&:to_s).join("/")
      end
    APP
      assert.equal(app.check(""), "ok:");
      assert.equal(app.check("3,1,3,2"), "ok:3/1/2");
      assert.equal(app.check("3,4,1"), "bad:3/4/1");
      assert.equal(app.check("0,1"), "bad:0/1");
    JS
  end

  def test_range_endpoints_materialize_deferred_decimals_before_iteration
    check(<<~'APP', 'bounds', <<~'JS')
      Chiburu.export(:bounds) do |source|
        if source =~ /\A(\d):(\d)\z/
          a = Range.new($1.to_i, $2.to_i)
          b = ($1.to_i...$2.to_i)
          a.to_a.map(&:to_s).join("/") + "|" + b.to_a.map(&:to_s).join("/")
        else
          "invalid"
        end
      end
    APP
      assert.equal(app.bounds("1:3"), "1/2/3|1/2");
      assert.equal(app.bounds("4:4"), "4|");
      assert.equal(app.bounds("4:3"), "|");
      assert.equal(app.bounds("1:12"), "invalid");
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

  def test_first_regexp_substitution_preserves_groups_and_aliases
    check(<<~'APP', 'first', <<~'JS')
      require "json"
      Chiburu.export(:first) do |text|
        copy = text.dup
        other = copy
        result = copy.sub!(/(?<!\\)(#+)/, "")
        JSON.generate([result, other, $1, text])
      end
    APP
      assert.deepEqual(JSON.parse(app.first("猫##x#")), ["猫x#", "猫x#", "##", "猫##x#"]);
      assert.deepEqual(JSON.parse(app.first("\\#")), [null, "\\#", null, "\\#"]);
      assert.deepEqual(JSON.parse(app.first("abc")), [null, "abc", null, "abc"]);
    JS
  end

  def test_scanner_named_groups_follow_the_last_pattern
    check(<<~'APP', 'groups', <<~'JS')
      require "strscan"
      require "json"
      Chiburu.export(:groups) do |text|
        s = StringScanner.new(text)
        s.check(/(?<word>[^:]+):(?<tail>.*)/)
        first = s["word"]
        s.scan(/(?<head>[^:]+):(?<word>.*)/)
        JSON.generate([first, s[:word], s["head"]])
      end
    APP
      assert.deepEqual(JSON.parse(app.groups("雪:🍧")), ["雪", "🍧", "雪"]);
      assert.deepEqual(JSON.parse(app.groups("a:")), ["a", "", "a"]);
      assert.deepEqual(JSON.parse(app.groups("none")), [null, null, null]);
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

  def test_block_loop_discovers_writes_to_a_referenced_object
    check(<<~'APP', 'count', <<~'JS')
      require "strscan"
      class Counts
        attr_reader :words, :gaps
        def initialize
          @words = 0
          @gaps = 0
        end
        def record(kind)
          if kind == :word
            @words += 1
          else
            @gaps += 1
          end
          true
        end
      end
      class Parser
        def initialize(text, counts)
          @src = StringScanner.new(text)
          @counts = counts
          @rules = [:word, :gap]
        end
        def parse
          catch(:done) do
            until @src.eos?
              @rules.any? do |rule|
                if @src.skip(rule == :word ? /[a-z]+/ : / +/)
                  @counts.record(rule)
                else
                  false
                end
              end || @src.getch
            end
          end
        end
      end
      Chiburu.export(:count) do |text|
        counts = Counts.new
        Parser.new(text, counts).parse
        "#{counts.words},#{counts.gaps}"
      end
    APP
      assert.equal(app.count(""), "0,0");
      assert.equal(app.count(" a ab!?  z"), "3,3");
      assert.equal(app.count("abc !".repeat(1024)), "1024,1024");
      assert.equal(app.count("   "), "0,1");
    JS
  end

  def test_block_loop_carries_captured_counter_and_collector_across_calls
    check(<<~'APP', 'tokens', <<~'JS')
      require "strscan"
      class Lexer
        def initialize(text, result)
          @src = StringScanner.new(text)
          @result = result
        end
        def collect
          count = 0
          until @src.eos?
            [:word, :number].any? do |type|
              token = @src.scan(type == :word ? /[a-z]+/ : /\d+/)
              if token
                count += 1
                @result << token
              end
            end || @src.getch
          end
          count
        end
      end
      Chiburu.export(:tokens) do |text|
        parts = ["prefix"]
        count = Lexer.new(text, parts).collect
        count.to_s + ":" + parts.join(",")
      end
    APP
      assert.equal(app.tokens(""), "0:prefix");
      assert.equal(app.tokens("23+abc"), "2:prefix,23,abc");
      assert.equal(app.tokens("a?4".repeat(1024)), "2048:prefix" + ",a,4".repeat(1024));
    JS
  end

  def test_loop_hash_updates_use_runtime_keys
    check(<<~'APP', 'index', <<~'JS')
      require "strscan"
      class Index
        def initialize(text, index)
          @src = StringScanner.new(text)
          @index = index
        end
        def fill
          until @src.eos?
            key = @src.getch
            @index[key] = @src.pos if key
          end
        end
      end
      Chiburu.export(:index) do |text|
        positions = {}
        Index.new(text, positions).fill
        (positions["a"] || 0).to_s
      end
    APP
      assert.equal(app.index(""), "0");
      assert.equal(app.index("abca"), "4");
      assert.equal(app.index("猫a".repeat(200)), "800");
    JS
  end

  def test_method_loop_discovers_the_only_counter_through_a_call
    check(<<~'APP', 'count', <<~'JS')
      class Counter
        attr_reader :n
        def initialize
          @n = 0
        end
        def advance
          @n += 1
        end
      end
      def drive(counter, bound)
        while counter.n < bound
          counter.advance
        end
      end
      Chiburu.export(:count) do |text|
        counter = Counter.new
        drive(counter, text.bytesize)
        counter.n.to_s
      end
    APP
      assert.equal(app.count(""), "0");
      assert.equal(app.count("abcd"), "4");
      assert.equal(app.count("猫".repeat(1024)), "3072");
    JS
  end

  def test_yield_loop_updates_an_outer_local_and_an_aliased_object
    check(<<~'APP', 'count', <<~'JS')
      require "strscan"
      class Counter
        attr_reader :total
        def initialize
          @total = 0
        end
        def add
          @total += 1
        end
      end
      class Input
        def initialize(text)
          @src = StringScanner.new(text)
        end
        def each_char
          until @src.eos?
            yield @src.getch
          end
        end
      end
      Chiburu.export(:count) do |source|
        words = 0
        counter = Counter.new
        other = counter
        Input.new(source).each_char do |ch|
          words += 1 if ch == "a"
          other.add
        end
        "#{words}:#{counter.total}"
      end
    APP
      assert.equal(app.count(""), "0:0");
      assert.equal(app.count("aa猫".repeat(1024)), "2048:3072");
      assert.equal(app.count("ab"), "1:2");
    JS
  end

  def test_loop_buffer_keeps_aliases_when_appending_through_a_method
    check(<<~'APP', 'collect', <<~'JS')
      require "strscan"
      class Collector
        def initialize(source)
          @src = StringScanner.new(source)
        end
        def add(result)
          result << @src.getch
        end
        def collect(result)
          until @src.eos?
            add(result)
          end
        end
      end
      Chiburu.export(:collect) do |source|
        a = "prefix".dup
        other = a
        Collector.new(source).collect(a)
        other << "!"
        a
      end
    APP
      assert.equal(app.collect(""), "prefix!");
      assert.equal(app.collect("猫🐈"), "prefix猫🐈!");
      assert.equal(app.collect("x".repeat(256)), "prefix" + "x".repeat(256) + "!");
    JS
  end

  def test_private_scan_result_is_carried_until_the_end_of_a_paragraph
    check(<<~'APP', 'paragraph', <<~'JS')
      require "strscan"
      class Paragraph
        def initialize(text)
          @src = StringScanner.new(text)
        end
        def read
          result = @src.scan(/[^\n]*\n/)
          until @src.match?(/\n|\z/)
            result << @src.scan(/[^\n]*\n/)
          end
          result.rstrip!
          result
        end
      end
      Chiburu.export(:paragraph) { |input| Paragraph.new(input).read }
    APP
      assert.equal(app.paragraph("abc\n"), "abc");
      assert.equal(app.paragraph("猫\n1\n\n2\n"), "猫\n1");
      assert.equal(app.paragraph("a\n".repeat(256)), "a\n".repeat(255) + "a");
      assert.throws(() => app.paragraph(""), /Ruby exception/);
    JS
  end

  def test_first_substitution_splices_a_capture_from_the_original_match
    check(<<~'APP', 'extract', <<~'JS')
      Chiburu.export(:extract) do |text|
        text.sub(/\A(?:%\s*)?<!\[CDATA\[\n?(.*?)(?:\s%)?\]\]>\z/m, '\1')
      end
    APP
      assert.equal(app.extract("plain"), "plain");
      assert.equal(app.extract("<![CDATA[猫\n🐈]]>"), "猫\n🐈");
      assert.equal(app.extract("% <![CDATA[\n雪 %]]>"), "雪");
      assert.equal(app.extract("<![CDATA[]]>"), "");
    JS
  end

  def test_first_substitution_distinguishes_unmatched_groups_and_misses
    check(<<~'APP', 'token', <<~'JS')
      Chiburu.export(:token) do |text|
        copy = text.dup
        changed = copy.sub!(/a(b)?/, '\1')
        changed ? copy : "miss"
      end
    APP
      assert.equal(app.token("猫"), "miss");
      assert.equal(app.token("猫a"), "猫");
      assert.equal(app.token("aba"), "ba");
      assert.equal(app.token("a"), "");
    JS
  end

  def test_first_substitution_accepts_a_named_capture
    check(<<~'APP', 'unwrap', <<~'JS')
      Chiburu.export(:unwrap) { |text| text.sub(/<(?<name>[^>]+)>/, '\k<name>') }
    APP
      assert.equal(app.unwrap("before<🐈><x>"), "before🐈<x>");
      assert.equal(app.unwrap("no tags"), "no tags");
    JS
  end

  def test_word_boundary_scan_keeps_the_result_shape_of_the_pattern
    check(<<~'APP', 'token', <<~'JS')
      Chiburu.export(:token) do |text|
        whole = text.scan(/\btag-\S+/).first
        groups = text.scan(/\btag-(\S+)/).first
        (whole || "-") + ":" + (groups ? groups.first.to_s : "-")
      end
    APP
      assert.equal(app.token(""), "-:-");
      assert.equal(app.token("notag-skip"), "-:-");
      assert.equal(app.token("tag-猫 tag-dog"), "tag-猫:猫");
    JS
  end

  def test_named_template_capture_and_unicode_word_boundary
    check(<<~'APP', 'edit', <<~'JS')
      Chiburu.export(:edit) do |source|
        text = source.dup
        text.gsub!(/\b(?<word>猫)\b/, '<\k<word>\1>')
        text
      end
    APP
      assert.equal(app.edit("猫 猫a.猫"), "<猫> 猫a.<猫>");
      assert.equal(app.edit("黒猫"), "黒猫");
    JS
  end

  def test_scanner_shares_a_noncapturing_prefix_only_for_a_deterministic_suffix
    check(<<~'APP', 'token', <<~'JS')
      require 'strscan'
      IDENT = /((?:[[:alpha:]_][-[:alnum:]._]*:)?[[:alpha:]_][-[:alnum:]._]*)\s*>/m
      Chiburu.export(:token) do |input|
        scanner = StringScanner.new(input.b)
        if scanner.scan(IDENT)
          scanner[1].bytesize.to_s + "/" + scanner.pos.to_s
        else
          "miss/" + scanner.pos.to_s
        end
      end
    APP
      assert.equal(app.token("part>"), "4/5");
      assert.equal(app.token("x:y1.z\n>tail"), "6/8");
      assert.equal(app.token("_a:b-c >"), "6/8");
      assert.equal(app.token("x:>"), "miss/0");
      assert.equal(app.token("x:y:z>"), "miss/0");
      assert.equal(app.token("猫>"), "miss/0");
    JS
  end

  def test_fixed_utf8_regexp_checks_binary_subjects_before_matching
    check(<<~'APP', 'search', <<~'JS')
      WORD = /\p{Word}+/
      Chiburu.export(:search) do |input|
        bytes = input.b
        begin
          bytes.scan(WORD).join("-")
        rescue Encoding::CompatibilityError
          "incompatible"
        end
      end
    APP
      assert.equal(app.search("a b"), "a-b");
      assert.equal(app.search(""), "");
      assert.equal(app.search("🍣"), "incompatible");
      assert.equal(app.search("a雪b"), "incompatible");
    JS
  end

  def test_finite_line_prefixes_preserve_priority_and_the_last_whole_match
    check(<<~'APP', 'edit', <<~'JS')
      require "strscan"
      Chiburu.export(:edit) do |input|
        text = StringScanner.new(input.b).rest
        changed = text.gsub!(/^(?-mix: {0,2})(?:xx|x) ?/, '-')
        result = changed ? text + "|" + $& : text + "|miss"
        result.force_encoding("UTF-8")
      end
    APP
      assert.equal(app.edit(""), "|miss");
      assert.equal(app.edit("a xx\n   x y"), "a xx\n   x y|miss");
      assert.equal(app.edit("xx x\n x 猫\n  xxx\n"), "-x\n-猫\n-x\n|  xx");
      assert.equal(app.edit("雪\nx\nx abc"), "雪\n-\n-abc|x ");
    JS
  end

  def test_binary_regexp_compares_backreferences_as_byte_sequences
    check(<<~'APP', 'match', <<~'JS')
      Chiburu.export(:match) do |source|
        result = source.b.match(/([^\1]+)\1/)
        result ? result[1].bytesize.to_s : "miss"
      end
    APP
      assert.equal(app.match("雪雪"), "3");
      assert.equal(app.match("aba"), "miss");
      assert.equal(app.match("éé"), "2");
      assert.equal(app.match("\x01\x01"), "miss");
    JS
  end

  def test_binary_regexp_search_counts_high_bytes_and_predicates_leave_captures_alone
    check(<<~'APP', 'match', <<~'JS')
      Chiburu.export(:match) do |source|
        data = source.b
        result = data.match(/(?=...)(..)(.)/m)
        if result
          suffix = data.match?(/(?=....)....\z/m) ? "+" : "-"
          result[0].bytesize.to_s + "/" + $1.bytesize.to_s + suffix
        else
          "miss"
        end
      end
    APP
      assert.equal(app.match(""), "miss");
      assert.equal(app.match("ab"), "miss");
      assert.equal(app.match("abc"), "3/2-");
      assert.equal(app.match("猫"), "3/2-");
      assert.equal(app.match("🌀"), "3/2+");
      assert.equal(app.match("a\n猫"), "3/2+");
    JS
  end

  def test_binary_substitution_block_sees_byte_captures_and_preserves_the_tag
    check(<<~'APP', 'rewrite', <<~'JS')
      Chiburu.export(:rewrite) do |input|
        bytes = input.b
        bytes.sub!(/^( *)(\t+)/) { $1 << " " * ($2.length * 4) }
        bytes.encoding.name + ":" + bytes.force_encoding("UTF-8")
      end
    APP
      assert.equal(app.rewrite(" \t\t猫"), "ASCII-8BIT:         猫");
      assert.equal(app.rewrite("x\t"), "ASCII-8BIT:x\t");
      assert.equal(app.rewrite("\t🌀"), "ASCII-8BIT:    🌀");
    JS
  end

  def test_binary_regexp_substitution_uses_ascii_word_boundaries
    check(<<~'APP', 'rewrite', <<~'JS')
      Chiburu.export(:rewrite) do |input|
        text = input.b
        text.gsub!(/\bword-\w+\b|\Btag\B/, '')
        text.force_encoding("UTF-8")
      end
    APP
      assert.equal(app.rewrite("word-42"), "");
      assert.equal(app.rewrite("aaword-1 word-2 xyz"), "aaword-1  xyz");
      assert.equal(app.rewrite("猫word-X🌀"), "猫🌀");
      assert.equal(app.rewrite("tag atagx 猫tag猫"), "tag ax 猫tag猫");
    JS
  end

  def test_interpolated_byte_pattern_checks_the_runtime_source
    check(<<~'APP', 'edit', <<~'JS')
      Chiburu.export(:edit) do |input|
        separator = input[0] || "-"
        text = input.b
        text.gsub!(/(#{separator})/, '<\1>')
        text.force_encoding("UTF-8")
      end
    APP
      assert.equal(app.edit(""), "");
      assert.equal(app.edit("-a-猫"), "<->a<->猫");
      assert.equal(app.edit("a🌀a"), "<a>🌀<a>");
      assert.throws(() => app.edit("猫"), /binary Regexp|Ruby exception|host/i);
    JS
  end

  def test_binary_scan_preserves_a_captureless_pattern
    check(<<~'APP', 'indent', <<~'JS')
      Chiburu.export(:indent) do |input|
        (input.b.scan(/^ */).first || "x").bytesize.to_s
      end
    APP
      assert.equal(app.indent("   🌀"), "3");
      assert.equal(app.indent("猫"), "0");
      assert.equal(app.indent(" a\n   b"), "1");
    JS
  end

  def test_binary_single_replacement_does_not_change_later_matches
    check(<<~'APP', 'edit', <<~'JS')
      Chiburu.export(:edit) do |input|
        data = input.b
        if data.sub!(/[ \t]#+/, '')
          data.force_encoding("UTF-8")
        else
          "miss"
        end
      end
    APP
      assert.equal(app.edit("a ## b ##"), "a b ##");
      assert.equal(app.edit("🍣\t### 猫"), "🍣 猫");
      assert.equal(app.edit("a#b"), "miss");
    JS
  end

  def test_binary_capture_replacement_keeps_byte_offsets_and_the_tag
    check(<<~'APP', 'swap', <<~'JS')
      Chiburu.export(:swap) do |text|
        data = text.b
        other = data
        if data.gsub!(/(.)(.)/m, '\2\1')
          size = $1.bytesize
          if data.encoding == Encoding::BINARY && other.equal?(data)
            data.bytesize.to_s + "/" + size.to_s + "/" + data.valid_encoding?.to_s
          else
            "lost"
          end
        else
          "miss"
        end
      end
    APP
      assert.equal(app.swap(""), "miss");
      assert.equal(app.swap("x"), "miss");
      assert.equal(app.swap("猫"), "3/1/true");
      assert.equal(app.swap("🌀a"), "5/1/true");
      assert.equal(app.swap("a\nbc"), "4/1/true");
    JS
  end

  def test_scanner_replacement_preserves_source
    check(<<~'APP', 'edit', <<~'JS')
      require "strscan"
      Chiburu.export(:edit) do |source|
        scanner = StringScanner.new(source)
        data = scanner.scan(/.+/m)
        if data
          data.gsub!(/\n( {0,3}\S)/, ' \1')
          data.gsub!(/^ {4}/, '')
          data + "|" + scanner.string
        else
          ""
        end
      end
    APP
      assert.equal(app.edit("    a\n猫"), "a 猫|    a\n猫");
      assert.equal(app.edit(""), "");
      assert.equal(app.edit("a\n    z"), "a\nz|a\n    z");
    JS
  end

  def test_capture_replacement_mutates_aliases_and_keeps_the_last_match
    check(<<~'APP', 'edit', <<~'JS')
      Chiburu.export(:edit) do |input|
        s = input.dup
        other = s
        changed = s.gsub!(/\n( {0,3}\S)/, ' <\1>')
        if changed
          [other, changed.equal?(s).to_s, $1, $&].join('|')
        else
          other + '|miss'
        end
      end
    APP
      assert.equal(app.edit("plain"), "plain|miss");
      assert.equal(app.edit("a\nb\n  猫!"), "a <b> <  猫>!|true|  猫|\n  猫");
      assert.equal(app.edit("x\n🍙"), "x <🍙>|true|🍙|\n🍙");
      assert.equal(app.edit("x\n    y"), "x\n    y|miss");
    JS
  end

  def test_capture_replacement_with_empty_and_optional_matches
    check(<<~'APP', 'edit', <<~'JS')
      Chiburu.export(:edit) { |s| s.gsub(/(a)?/, '<\1>') }
    APP
      assert.equal(app.edit("🍙a"), "<>🍙<a><>");
      assert.equal(app.edit(""), "<>");
      assert.equal(app.edit("aab"), "<a><a><>b<>");
    JS
  end

  def test_scanner_loop_carries_receiver_fields_across_an_unbounded_number_of_matches
    check(<<~'APP', 'count', <<~'JS')
      require 'strscan'
      class Reader < StringScanner
        def initialize(text)
          super(text)
          @start = 0
          @line = 1
        end
        def line
          scan = StringScanner.new(string)
          scan.pos = @start
          bound = pos + 1
          @line += 1 while scan.skip_until(/\n/) && scan.pos <= bound
          @start = eos? ? pos : pos + 1
          @line
        end
      end
      Chiburu.export(:count) do |text|
        reader = Reader.new(text)
        reader.pos = text.bytesize
        reader.line.to_s
      end
    APP
      for (const text of ["", "no newline", "a\n\n猫", "🍣\n".repeat(2048), "a"]) {
        assert.equal(app.count(text), String(text.split("\n").length));
      }
    JS
  end

  def test_loop_at_method_entry_reads_frozen_strings_on_distinct_paths
    check(<<~'APP', 'classify', <<~'JS')
      require 'strscan'
      class Reader
        LEFT = "L".freeze
        RIGHT = "R".freeze
        OTHER = ".".freeze

        def initialize(text)
          @scanner = StringScanner.new(text)
          @labels = []
        end

        def collect
          until @scanner.eos?
            char = @scanner.getch
            if char == "<"
              @labels << LEFT
            elsif char == ">"
              @labels << RIGHT
            else
              @labels << OTHER
            end
          end
          last = @labels.last
          if last
            raise "lost frozen flag" unless last.frozen?
            begin
              last << "!"
              raise "changed a frozen String"
            rescue FrozenError
            end
          end
          @labels.join
        end
      end
      Chiburu.export(:classify) { |text| Reader.new(text).collect }
    APP
      for (const text of ["", "🐈", "<", ">", "><猫", "<a>".repeat(500), ""]) {
        const expected = Array.from(text, c => c === "<" ? "L" : c === ">" ? "R" : ".").join("");
        assert.equal(app.classify(text), expected);
      }
    JS
  end

  def test_scanner_cursor_alone_can_drive_a_loop
    check(<<~'APP', 'trim', <<~'JS')
      require 'strscan'
      class Reader
        def trim(text)
          scan = StringScanner.new(text)
          while scan.skip(/ /)
          end
          scan.rest
        end
      end
      Chiburu.export(:trim) { |text| Reader.new.trim(text) }
    APP
      for (const text of ["", "  ", "no spaces", " ".repeat(4096) + "猫 a", " 🐾"]) {
        assert.equal(app.trim(text), text.replace(/^ +/, ""));
      }
    JS
  end

  def test_a_byte_slice_restores_the_input_even_when_the_slice_raises
    check(<<~'APP', 'extract', <<~'JS')
      require 'strscan'
      class Slice
        def read(range, cursor)
          result = nil
          begin
            original = cursor.string.encoding
            cursor.string.force_encoding("ASCII-8BIT")
            result = cursor.string[range].force_encoding(original)
          ensure
            cursor.string.force_encoding(original)
          end
          result
        end
      end
      Chiburu.export(:extract) do |text|
        cursor = StringScanner.new(text)
        value = Slice.new.read(1...4, cursor)
        [value, text.length.to_s, cursor.string.encoding.name].join("|")
      end
    APP
      assert.equal(app.extract("!猫🐈"), "猫|3|UTF-8");
      assert.equal(app.extract("abcde"), "bcd|5|UTF-8");
      assert.throws(() => app.extract(""), /uncaught Ruby exception/);
      assert.equal(app.extract("!雪"), "雪|2|UTF-8");
    JS
  end

  def test_loop_rechecks_a_saved_header_after_an_alias_changes_its_encoding
    check(<<~'APP', 'sizes', <<~'JS')
      require 'strscan'
      Chiburu.export(:sizes) do |text|
        saved = text.dup
        cursor = StringScanner.new(saved)
        ticks = StringScanner.new(text)
        sizes = ""
        until ticks.eos?
          ticks.getch
          sizes << saved.length.to_s
          cursor.string.force_encoding("ASCII-8BIT")
        end
        sizes
      end
    APP
      assert.equal(app.sizes(""), "");
      assert.equal(app.sizes("猫a"), "24");
      assert.equal(app.sizes("a猫🐈"), "388");
    JS
  end

  def test_an_observable_temporary_retag_reaches_the_other_alias
    check(<<~'APP', 'widths', <<~'JS')
      require 'strscan'
      class Reader
        def widths(text)
          cursor = StringScanner.new(text)
          original = text.encoding
          begin
            cursor.string.force_encoding("ASCII-8BIT")
            width = text.length
          ensure
            cursor.string.force_encoding(original)
          end
          width.to_s + "/" + text.length.to_s
        end
      end
      Chiburu.export(:widths) { |text| Reader.new.widths(text) }
    APP
      assert.equal(app.widths("a猫🐈"), "8/3");
      assert.equal(app.widths(""), "0/0");
      assert.equal(app.widths("é"), "2/1");
    JS
  end

  def test_only_the_final_field_store_reaches_the_next_text_match
    check(<<~'APP', 'pairs', <<~'JS')
      require 'strscan'
      class Piece
        attr_accessor :text
        def initialize(text)
          @text = text
        end
      end
      Chiburu.export(:pairs) do |text|
        scan = StringScanner.new(text)
        rows = []
        while scan.scan(/([^,]+),?/)
          row = Piece.new("".b)
          rows << row
          row.text = scan[1]
        end
        rows.map do |row|
          word = row.text
          match = word && word.match(/(.)\1/)
          match ? match[1].to_s : "-"
        end.join
      end
    APP
      assert.equal(app.pairs(""), "");
      assert.equal(app.pairs("猫猫,ab,🐈🐈,雪"), "猫-🐈-");
      assert.equal(app.pairs("aa,éé,猫🐈"), "aé-");
    JS
  end

  def test_nested_iteration_carries_a_local_across_strings_from_a_field
    check(<<~'APP', 'widths', <<~'JS')
      require 'strscan'
      class Row
        attr_reader :parts
        def initialize(word)
          @parts = [word, word]
        end
      end
      Chiburu.export(:widths) do |text|
        scan = StringScanner.new(text)
        rows = []
        while scan.scan(/([^,]+),?/)
          rows << Row.new(scan[1].to_s)
        end
        rows.map do |row|
          count = 0
          row.parts.each { |word| count += word.length }
          count.to_s
        end.join(",")
      end
    APP
      assert.equal(app.widths(""), "");
      assert.equal(app.widths("a,雪だるま,🐈"), "2,8,2");
      assert.equal(app.widths("é,aaa"), "2,6");
    JS
  end

  def test_optional_text_keeps_the_prefix_tag_across_append_and_rescan
    check(<<~'APP', 'words', <<~'JS')
      require 'strscan'
      Chiburu.export(:words) do |text|
        scanner = StringScanner.new(text)
        out = +""
        until scanner.eos?
          scanner.scan(/([^,]*),?/)
          word = scanner[1]
          out << (word == "-" ? nil : word).to_s
        end
        result = StringScanner.new(out)
        result.string.encoding.name + ":" + result.scan(/.*/).to_s
      end
    APP
      assert.equal(app.words(""), "UTF-8:");
      assert.equal(app.words("-,-"), "UTF-8:");
      assert.equal(app.words("猫,-,🐈"), "UTF-8:猫🐈");
    JS
  end

  def test_optional_string_field_keeps_the_encoding_of_a_loop_capture
    check(<<~'APP', 'last', <<~'JS')
      require 'strscan'
      class Cursor
        def last(text)
          scanner = StringScanner.new(text)
          @word = nil
          while scanner.scan(/([^,]+),?/)
            @word = scanner[1]
          end
          return "empty" unless @word
          match = @word.match(/(.)\1/)
          match ? match[1].to_s : "single"
        end
      end
      Chiburu.export(:last) { |text| Cursor.new.last(text) }
    APP
      assert.equal(app.last(""), "empty");
      assert.equal(app.last("a,猫猫"), "猫");
      assert.equal(app.last("éé,🐈🐈"), "🐈");
      assert.equal(app.last("aa,🐈雪"), "single");
    JS
  end

  def test_conditional_store_reaches_the_next_read_in_program_order
    check(<<~'APP', 'count', <<~'JS')
      require 'strscan'
      Chiburu.export(:count) do |text|
        scan = StringScanner.new(text)
        count = 0
        active = nil
        until scan.eos?
          ch = scan.getch
          active = ch == "+" unless ch == "."
          count += 1 if active
        end
        count.to_s
      end
    APP
      assert.equal(app.count(""), "0");
      assert.equal(app.count("..."), "0");
      assert.equal(app.count("+..-."), "3");
      assert.equal(app.count(".+.-.+.."), "5");
      assert.equal(app.count("+.雪.+"), "3");
    JS
  end

  def test_loop_carries_fields_when_no_local_is_reassigned
    check(<<~'APP', 'measure', <<~'JS')
      class Meter
        attr_reader :count
        def initialize(text)
          @limit = text.bytesize
          @count = 0
        end
        def run
          while @count < @limit
            @count += 1
          end
        end
      end
      Chiburu.export(:measure) do |text|
        meter = Meter.new(text)
        meter.run
        meter.count.to_s
      end
    APP
      for (const text of ["", "a", "🍣".repeat(1024), "b"]) {
        assert.equal(app.measure(text), String(new TextEncoder().encode(text).length));
      }
    JS
  end

  def test_loop_carries_fields_on_normal_early_and_exceptional_exits
    check(<<~'APP', 'count', <<~'JS')
      require 'strscan'
      class Counter
        attr_reader :number, :empty
        def initialize(text)
          @scan = StringScanner.new(text)
          @number = 0
          @empty = true
        end
        def count
          while @scan.skip_until(/\n/)
            @number += 1
            @empty = false
            return 1 if @scan.check(/=/)
            raise 'stop' if @scan.check(/!/)
            break if @scan.check(/-/)
          end
          0
        end
      end
      Chiburu.export(:count) do |text|
        counter = Counter.new(text)
        result = begin
          counter.count
        rescue RuntimeError
          2
        end
        "#{result}:#{counter.number}:#{counter.empty}"
      end
    APP
      assert.equal(app.count(""), "0:0:true");
      assert.equal(app.count("a\n"), "0:1:false");
      for (const [mark, code] of [["=", 1], ["!", 2], ["-", 0]]) {
        assert.equal(app.count("a\n".repeat(1024) + mark + "\n"), code + ":1024:false");
      }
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

  def test_interpolated_regexp_uses_the_literal_modifiers
    check(<<~'APP', 'matches', <<~'JS')
      Chiburu.export(:matches) do |name|
        /\A #{name} . b \z/imx.match?("A\nB") ? "hit" : "miss"
      end
    APP
      assert.equal(app.matches("a"), "hit");
      assert.equal(app.matches("C"), "miss");
      assert.throws(() => app.matches("["), /Ruby exception/);
    JS
  end

  def test_dynamic_regexp_union_preserves_scoped_syntax_flags
    check(<<~'APP', 'probe', <<~'JS')
      Chiburu.export(:probe) do |text|
        union = Regexp.union(/#{Regexp.escape(text)}/i, /a.b/m)
        /\A#{union}\z/.match?("a\nb") && /\A#{union}\z/.match?("A+B") ? "both" : "other"
      end
    APP
      assert.equal(app.probe("a+b"), "both");
      assert.equal(app.probe("a.b"), "other");
    JS
  end

  def test_loop_preserves_fresh_string_keys_created_inside_a_nested_block
    check(<<~'APP', 'fold_keys', <<~'JS')
      require 'strscan'
      Chiburu.export(:fold_keys) do |text|
        s = StringScanner.new(text)
        output = ""
        until s.eos?
          line = s.scan(/[^;]+;?/) || s.getch
          keys = {}
          line.scan(/(.)([0-9])/).each { |key, value| keys[key.downcase] = value }
          output = output + (keys.delete("a") || "-")
        end
        output
      end
    APP
      assert.equal(app.fold_keys(""), "");
      assert.equal(app.fold_keys("A1;b2;A3a4"), "1-4");
      assert.equal(app.fold_keys("雪1A5;A8;"), "58");
    JS
  end

  def test_delete_uses_the_live_hash_across_scanner_iterations
    check(<<~'APP', 'consume', <<~'JS')
      require 'strscan'
      Chiburu.export(:consume) do |text|
        s = StringScanner.new(text)
        seen = {}
        text.scan(/(.)(.)/).each { |key, v| seen[key] = v }
        copy = seen
        output = seen["a"] || "-"
        until s.eos?
          output = output + (copy.delete(s.getch) || "-")
        end
        output + (seen["a"] || "gone")
      end
    APP
      assert.equal(app.consume(""), "-gone");
      assert.equal(app.consume("a1"), "11-gone");
      assert.equal(app.consume("a雪a猫"), "猫猫---gone");
    JS
  end

  def test_string_membership_on_an_exact_empty_hash_skips_the_default
    check(<<~'APP', 'lookup', <<~'JS')
      Chiburu.export(:lookup) do |key|
        empty = Hash.new("fallback")
        found = empty.key?(key) || empty.has_key?(key) || empty.include?(key) || empty.member?(key)
        found ? "present" : "missing"
      end
    APP
      for (const key of ["", "a", "雪"]) assert.equal(app.lookup(key), "missing");
    JS
  end

  def test_two_index_pattern_table_in_a_scanner_loop
    check(<<~'APP', 'read', <<~'JS')
      require 'strscan'
      class Reader
        START = /x/

        def initialize
          @built = 0
          @table = Hash.new { |h, k| h[k] = {} }
        end
        def lookup(stop, start)
          @table[stop][start] ||= begin
            @built += 1
            /(?=#{Regexp.union(stop, start)})/
          end
        end
        def read(text)
          src = StringScanner.new(text)
          out = +""
          until src.eos?
            c = src.getch
            stop = /#{Regexp.escape(c)}/
            lookup(START, /x/)
            lookup(stop, /x/)
            pat = lookup(stop, START)
            out << "!" if src.check(pat)
          end
          out + @built.to_s
        end
      end
      Chiburu.export(:read) { |text| Reader.new.read(text) }
    APP
      assert.equal(app.read(""), "0");
      assert.equal(app.read("aaxaax"), "!!!!2");
      assert.equal(app.read("雪雪.bx"), "!!4");
      assert.equal(app.read("::cc"), "!!3");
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
