# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require_relative '../validation/rack_release'

class StringExportTest < Minitest::Test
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
            item.payload << "!"
          end
          ch = scan.getch || ""
          if ch == "-"
            items << Entry.new(:separator, :dash)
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
      assert.equal(app.pick("a-"), "a!");
      assert.equal(app.pick("雪猫"), "雪!");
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
