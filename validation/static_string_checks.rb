# frozen_string_literal: true

require_relative 'static_rack_checks'
require 'tmpdir'

module StaticStringChecks
  def self.check_path_join
    prefixes = ['', '/', '///', 'relative', '/blog', '/blog///', '/沖縄/']
    suffixes = ['alpha', '', "a\0b", "\xff".b, 'https://example.com']
    StaticRackChecks.compare('file-join-prefix', prefixes.product(suffixes), oracle: :cruby, body: <<~'APP')
      def call(env)
        mount = env['PATH_INFO'].to_s.dup
        mount.force_encoding(Encoding::UTF_8)
        path = "/posts/#{env['QUERY_STRING'].b}"
        scheme = /\A[a-z][a-z0-9+.\-]*:/i
        return [400, {}, ['unexpected match']] if path =~ scheme || scheme.match?(path)

        parts = [String.new, mount, path]
        [200, {}, [File.join(parts)]]
      rescue Encoding::CompatibilityError
        [422, {}, ['incompatible encodings']]
      rescue ArgumentError
        [422, {}, ['invalid path']]
      end
    APP

    parts = ['', '/', '///', 'a', '/a', 'b///', '//b', '/沖縄/', "a\0b"]
    StaticRackChecks.compare('file-join-dynamic', parts.product(parts), oracle: :cruby, body: <<~'APP')
      def call(env)
        left = env['PATH_INFO'].to_s
        right = env['QUERY_STRING'].to_s
        parts = [left, right]
        path = File.join(parts)
        path << '!'
        [200, {}, [path, '|', File.join(left, right), '|', parts.first, '|', parts.last]]
      rescue ArgumentError => error
        [422, {}, [error.message]]
      end
    APP

    # A NUL in the current part wins over an encoding error. A NUL
    # in a later part cannot mask an earlier encoding error.
    mixed = ['/a', '/沖縄'].product(['b', "\xff".b, "\xff\0".b])
    StaticRackChecks.compare('file-join-errors', mixed, oracle: :cruby, body: <<~'APP')
      def call(env)
        left = env['PATH_INFO'].to_s.dup
        left.force_encoding(Encoding::UTF_8)
        right = env['QUERY_STRING'].b
        [200, {}, [File.join(left, right, "tail\0")]]
      rescue Encoding::CompatibilityError
        [422, {}, ['incompatible encodings']]
      rescue ArgumentError
        [422, {}, ['invalid path']]
      end
    APP

    StaticRackChecks.compare('file-join-separators', [['/', '']], oracle: :cruby, body: <<~'APP')
      def call(env)
        part = 'a//'
        [200, {}, [File.join, '|', File.join(part, 'b'), '|', File.join(part, '//b'),
                   '|', File.join('root', ['x', 'y'], ''), '|', part]]
      end
    APP

    StaticRackChecks.compare('file-join-inputs', %w[/cycle /path /empty /nil /reuse].product(['']), oracle: :cruby, body: <<~'APP')
      class PathPart
        def to_path
          'item'
        end
      end

      def call(env)
        part = case env['PATH_INFO']
               when '/cycle'
                 array = []
                 array << array
               when '/path' then PathPart.new
               when '/empty' then []
               when '/reuse'
                 item = ['a']
                 [item, item]
               end
        [200, {}, [File.join('root', part)]]
      rescue ArgumentError
        [400, {}, ['recursive path']]
      rescue TypeError
        [400, {}, ['invalid part']]
      end
    APP
  end

  def self.check_mixed_inequality
    StaticRackChecks.compare('string-integer-inequality', [['/', ''], ['/', '443']], oracle: :cruby, body: <<~'APP')
      def call(env)
        port = env['QUERY_STRING']
        byte = port.getbyte(-1)
        [200, {}, [(port != 443).to_s, (443 != port).to_s, (byte != 51).to_s, (nil != byte).to_s]]
      end
    APP
  end

  def self.check_frozen_header_aliases
    cases = %w[/append /replace /frozen].product(['', 'x', '沖縄', '0123456789'])
    StaticRackChecks.compare('frozen-header-aliases', cases, oracle: :cruby, body: <<~'APP')
      def call(env)
        original = "a-long-header".dup.freeze
        value = original.dup
        alias_of_value = value
        independent = value.dup
        if env["PATH_INFO"] == "/append"
          alias_of_value << env["QUERY_STRING"].to_s
        elsif env["PATH_INFO"] == "/frozen"
          begin
            original.replace(env["QUERY_STRING"].to_s)
          rescue FrozenError
            alias_of_value.replace("frozen")
          end
        else
          value.replace(env["QUERY_STRING"].to_s)
        end
        [200, {}, [[original, value, alias_of_value, independent,
                     original.frozen?.to_s, value.frozen?.to_s,
                     value.equal?(alias_of_value).to_s, value.equal?(independent).to_s].join("|")]]
      end
    APP

    keys = %w[/first /second].product(['', 'ABC', '沖縄'])
    StaticRackChecks.compare('frozen-key-identity', keys, oracle: :cruby, body: <<~'APP')
      def call(env)
        first = 'same-header-value'.dup.freeze
        second = 'same-header-value'.dup.freeze
        chosen = env['PATH_INFO'] == '/first' ? first : second
        h = {chosen => env['QUERY_STRING'].to_s}
        entry = h.shift
        [200, {}, [entry[0].equal?(first).to_s, '|', entry[0].equal?(second).to_s, '|', entry[1]]]
      end
    APP
  end

  def self.check_terminal_capture
    paths = ["/other", "/a/", "/a/one/two", "/a/沖縄", "/a/\xff".b, "/a/\n", "/a/x\n", "/a/x\ny", "/a/\n\n"]
    StaticRackChecks.compare('terminal-wildcard-capture', paths.product(%w[binary text]),
                             oracle: :cruby, includes: %w[prefix_capture_spans], body: <<~'RUBY')
      def call(env)
        path = env['PATH_INFO'].to_s.dup
        path.force_encoding(env['QUERY_STRING'] == 'binary' ? Encoding::BINARY : Encoding::UTF_8)
        found = /\A\/a\/(?<rest>.*?)\Z/.match(path)
        [200, {}, found ? ['match:', found[0], '|', found[:rest]] : ['miss']]
      rescue ArgumentError
        [200, {}, ['invalid encoding']]
      end
    RUBY
  end

  def self.check_captureless_prefix
    paths = ["/other", "/section", "/section/", "/section/a/b", "/section/沖縄",
             "/section/\xff".b, "/section/\n", "/section/a\n", "/section/a\nb", "/section/\n\n"]
    StaticRackChecks.compare('captureless-path-prefix', paths.product(%w[binary text]),
                             oracle: :cruby, includes: %w[dotstar_spans], body: <<~'RUBY')
      def call(env)
        path = env['PATH_INFO'].to_s.dup
        path.force_encoding(env['QUERY_STRING'] == 'binary' ? Encoding::BINARY : Encoding::UTF_8)
        found = /\A(?-mix:(?-mix:\/section\/.*))\Z/.match(path)
        return [200, {}, ['miss']] unless found

        text = found[0]
        [200, {}, ['match:', text, ':', found.captures.empty?.to_s, ':', text.encoding.name]]
      rescue ArgumentError
        [200, {}, ['invalid encoding']]
      end
    RUBY
  end

  def self.check_ordinal_format
    samples = ['', 'foo', "a\tb\n", "a\0b\x7f", "沖縄💎\u0080"]
    StaticRackChecks.compare('ordinal-format', samples.map { |s| ['/', s] },
                             release_adapter: true, oracle: :cruby, body: <<~'APP')
      def call(env)
        bytes = env['QUERY_STRING'].to_s.b
        changed = bytes.gsub!(/[^[:print:]]/) { |c| sprintf("\\x%02X", c.ord) }
        [200, {}, [changed.nil?.to_s, bytes]]
      end
    APP
  end

  def self.check_line_prefix
    cases = ["", "abc", "    lead", "    a\n    b\n", "    \n  c\n", "    あ\r\n    い", "    x\ry"]
    StaticRackChecks.compare('line-prefix', cases.map { |s| ['/', s] }, release_adapter: true,
                             oracle: :cruby, body: <<~'APP')
      def call(env)
        text = env['QUERY_STRING'].to_s
        out = text.gsub(/^ {4}/, '')
        [200, {}, [out, '|', text]]
      end
    APP
  end

  def self.check_decimal_prefix
    StaticRackChecks.compare('decimal-prefix', [['/', ''], ['/', '12345'], ['/', '123456789']],
                             oracle: :cruby, body: <<~'APP')
      def call(env)
        number = env['QUERY_STRING'].to_s.bytesize * 1234
        [200, {}, [sprintf('%d/%d', number.to_s[0..3], (-number).to_s[0...4])]]
      end
    APP
  end

  def self.check_process_clock
    StaticRackChecks.compare('process-clock', [['/', ''], ['/', 'again']], release_adapter: true,
                             oracle: ->(_) { format('true:true:%.4f:-125:%.4f:%.4f', 0.125, 0.0625, 0.00125) }, body: <<~'APP')
      def call(env)
        start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        duration = Process.clock_gettime(Process::CLOCK_MONOTONIC, :float_second) - start
        fraction = (duration - duration) + 0.125
        [200, {}, [sprintf('%s:%s:%.4f:%d:%.4f:%.4f', duration.is_a?(Float).to_s, duration >= 0,
                         fraction, (-1000 * fraction).to_i, fraction / 2, fraction / 100)]]
      end
    APP

    StaticRackChecks.compare('process-ticks', [['/', '']], release_adapter: true,
                             oracle: ->(_) { 'true:true:true' }, body: <<~'APP')
      def call(env)
        m = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
        s = Process.clock_gettime(Process::CLOCK_REALTIME, :second)
        f = Process.clock_gettime(Process::CLOCK_REALTIME, :float_millisecond)
        [200, {}, [[m >= 0, s > 0, f > 0].join(':')]]
      end
    APP
  end

  def self.check_literal_format
    instants = [0, 951_782_400, 1_735_689_599]
    expected = ->(env) { Time.at(Integer(env['QUERY_STRING'])).utc.strftime('%d/%b/%Y:%H:%M:%S %z') }
    StaticRackChecks.compare('literal-format', instants.map { |t| ['/', t.to_s] }, oracle: expected,
                             timestamps: instants.map { |t| [t] }, release_adapter: true, body: <<~'APP')
      def call(env)
        [200, {}, [Time.now.utc.strftime('%d/%b/%Y:%H:%M:%S %z')]]
      end
    APP

    StaticRackChecks.compare('literal-format-fields', [['/hello', ''], ['/hello', 'a=1']], oracle: :cruby, body: <<~'APP')
      def call(env)
        path = env['PATH_INFO'].to_s
        query = env['QUERY_STRING'].to_s
        suffix = query.empty? ? '' : '?' + query
        [200, {}, [sprintf('%s%s %d %0.4f', path, suffix, '200', 0.025)]]
      end
    APP
  end

  def self.check_constrained_split
    StaticRackChecks.compare('normalized-request-field', [['', ''], ['', '', 'plain'], ['', 'change', 'plain']],
      oracle: :cruby, optional_request_fields: {'HTTP_X_SHIFT' => 'plain'}, excludes: %w[scanner_run], body: <<~'APP')
      require 'strscan'
      def call(env)
        original = env['HTTP_X_SHIFT']
        return [404, {}, ['missing']] unless original
        field = original.split(/[;,]/, 2).first
        trimmed = field.rstrip!
        lowered = field.downcase!
        if ['unknown', 'other'].include?(field)
          return [200, {}, [StringScanner.new(field).scan(/other/)]]
        end
        field.replace('new') if env['QUERY_STRING'] == 'change'
        [200, {}, [original, '|', field, '|', trimmed.to_s, '|', lowered.to_s]]
      end
    APP

    StaticRackChecks.compare('constrained-split-copy', [['', ''], ['', '', 'plain'], ['', 'mutate', 'plain']],
      oracle: :cruby, optional_request_fields: {'HTTP_X_SHIFT' => 'plain'}, body: <<~'APP')
      def call(env)
        value = env['HTTP_X_SHIFT']
        return [404, {}, ['missing']] unless value
        first = value.split(/[;, ]/, 2).first
        value.replace('A ;b') if env['QUERY_STRING'] == 'mutate'
        current = value.split(/[;,]/, 2).first
        current.rstrip!
        current.downcase!
        [200, {}, [first, '|', current, '|', value]]
      end
    APP
  end

  def self.check_each_string
    rows = ['', 'a', 'a,bc,,def', '沖縄,xy', 'stop', 'a,stop,b', (['ab'] * 100).join(',')].product([''])
    StaticRackChecks.compare('each-string-alias', rows, oracle: :cruby, excludes: %w[concat_encoding], body: <<~'APP')
      def call(env)
        output = +'['
        other = output
        env['PATH_INFO'].to_s.dup.force_encoding(Encoding::UTF_8).split(',').each do |item|
          output << '('
          break if item == 'stop'
          other << item << ')'
        end
        other << ']'
        [200, {}, [output, ':', output.equal?(other).to_s, ':', output.encoding.name]]
      end
    APP

    StaticRackChecks.compare('each-string-exit', rows, oracle: :cruby, body: <<~'APP')
      def call(env)
        output = +'['
        saved = env['PATH_INFO'].to_s.dup.force_encoding(Encoding::UTF_8).split(',').each do |item|
          output << item
          break output if item == 'stop'
        end
        return [204, {}, []] unless saved.is_a?(String)

        output << ']'
        [200, {}, [output, ':', saved, ':', saved.equal?(output).to_s]]
      end
    APP

    StaticRackChecks.compare('each-string-return', rows, oracle: :cruby, body: <<~'APP')
      def write(items)
        items.each do |item|
          @output << item
          return @output if item == 'stop'
        end
        @output
      end

      def call(env)
        @output = +'['
        saved = write(env['PATH_INFO'].to_s.dup.force_encoding(Encoding::UTF_8).split(','))
        @output << ']'
        [200, {}, [@output, ':', saved, ':', saved.equal?(@output).to_s]]
      end
    APP

    encodings = ['', 'x', '沖縄', 'x,沖縄', '沖縄,x', '沖縄,text', 'text,沖縄'].product([''])
    StaticRackChecks.compare('each-string-encoding', encodings, oracle: :cruby, body: <<~'APP')
      def call(env)
        text = +'['
        output = text
        env['PATH_INFO'].to_s.b.split(',').each do |item|
          if item == 'text'
            output << 'あ'
          else
            output << item
          end
        end
        [200, {}, [text.encoding.name, ':', text.b]]
      rescue Encoding::CompatibilityError
        [422, {}, [text.encoding.name, ':', text.b]]
      end
    APP

    StaticRackChecks.compare('each-string-restore', rows, oracle: :cruby, body: <<~'APP')
      def nested(item)
        previous = @output
        @output = +'<'
        @output << item << '>'
      ensure
        @output = previous
      end

      def call(env)
        @output = +'['
        env['PATH_INFO'].to_s.dup.force_encoding(Encoding::UTF_8).split(',').each do |item|
          @output << '('
          @output << nested(item)
          @output << ')'
        end
        [200, {}, [@output << ']']]
      end
    APP
  end

  def self.check_shared_replacement
    cases = [{ 'PATH_INFO' => 'old' }, { 'PATH_INFO' => 'old', 'QUERY_STRING' => '海' }]
    StaticRackChecks.compare('shared-replacement-encoding', cases, oracle: :cruby, body: <<~'APP')
      def call(env)
        text = env['PATH_INFO'].to_s
        other = text
        source = env['QUERY_STRING']
        result = text.replace(source ? source.b : nil.to_s)
        [200, {}, [other, '/', other.encoding.name, '/', result.equal?(other).to_s, '/', other.frozen?.to_s]]
      end
    APP
  end

  def self.run
    check_shared_replacement
    check_each_string
    check_path_join
    check_mixed_inequality
    check_constrained_split
    check_literal_format
    check_process_clock
    check_line_prefix
    check_decimal_prefix
    check_ordinal_format
    check_captureless_prefix
    check_terminal_capture
    check_frozen_header_aliases
    case_inputs = ['ab', 'abBBaB', 'aBcDeFZZZ', '0123456789aBaB'].product(['', 'other'])
    StaticRackChecks.compare('owned-ascii-conversion', case_inputs, oracle: :cruby, includes: %w[ascii_case], body: <<~'APP')
      def call(env)
        text = env['PATH_INFO'].to_s.b
        replacement = env['QUERY_STRING'].to_s.b
        text.replace(replacement) unless replacement.empty?
        [200, {}, [text.downcase, '|', text.upcase, '|', text]]
      end
    APP

    values = [['', ''], ['', '', 'form'], ['', 'replace', 'form'], ['', 'set'], ['', 'delete', 'form']]
    StaticRackChecks.compare('optional-request-field', values, oracle: :cruby,
      optional_request_fields: {'HTTP_X_SHIFT' => 'form'}, excludes: %w[scanner_run], body: <<~'APP')
        require 'strscan'
        def call(env)
          value = env['HTTP_X_SHIFT']
          if value && value.match?(/\Amultipart\//ni)
            return [200, {}, [StringScanner.new(value).scan(/multipart/)]]
          end
          case env['QUERY_STRING']
          when 'replace' then value.replace('multipart/mixed')
          when 'set' then env['HTTP_X_SHIFT'] = 'different'
          when 'delete' then env.delete('HTTP_X_SHIFT')
          end
          [200, {}, [env.key?('HTTP_X_SHIFT').to_s, '|', env['HTTP_X_SHIFT'].to_s, '|', value.to_s]]
        end
    APP

    repeats = [
      ['', 'A'], ['abc', ''], ['abc', '@'], ['abc', 'B'], ["a\0b", 'C'], ['沖縄', 'D'],
      ["\xff\xfe", 'E'], ['x', 'Z'], ['x', "\xff"], ['xx', 'ABC']
    ]
    searches = [
      ['', ''], ['', 'x'], ['abcabc', 'bc'], ['abc', 'd'], ["a\0b\0", "\0"],
      ['abc', ''], ['ab', 'abc'], ['abc', 'abc'], ['海a海b', '海'], ['海a海b', "\xe6"],
      ['海a海b', "\xb5"], ['🍎海🍎', "\x8d"], ["\xd1\xd1⓿a⓿", '⓿'],
      ["\xf0☀\xf1☁", '☁'], ["\x81a\x81", "\x81"], ['a' * 512 + '海' + 'a' * 512, '海']
    ]
    searches = searches.product([0, 1, 2, 3, 4, 6, 10]).map { |(text, needle), width| [text, needle, 'x' * width] }
    identity = [['ababaab', 'ab'], ['ab', 'z'], ['', ''], ["a\0b", "\0"], ['海山', '海']].map { |pair| [*pair, ''] }
    binary_index = ['abcabc', 'a', '', "\0\xff"].product(['b', '', "\xff"], [''])

    changes = %w[red blue other].product(%w[blue red])
    StaticRackChecks.compare('ordered-field-predicates', changes, oracle: :cruby, excludes: %w[scanner_run], body: <<~'APP')
      def call(env)
        text = env['PATH_INFO'].to_s
        before = text == 'red'
        prefix = before ? text.start_with?('r') : text == 'blue'
        text.replace(env['QUERY_STRING'].to_s)
        [200, {}, [before.to_s, '/', prefix.to_s, '/', (text == 'red').to_s]]
      end
    APP

    inputs = ['', 'x', 'ab', 'abc', '海ab', '海abc', 'abc!', 'b'].map { |text| [text, ''] }
    StaticRackChecks.compare('validated-regexp-spans', inputs, oracle: :cruby, release_adapter: true, body: <<~'APP')
      def call(env)
        text = env['PATH_INFO'].to_s.dup.force_encoding(Encoding::UTF_8)
        match = /(?<=a)b(c)?/.match(text)
        return [200, {}, ['miss']] unless match
        full = match.byteoffset(0)
        optional = match.byteoffset(1)
        first = text.byteslice(0, full[0]).length
        code = begin
          match.byteoffset(2)
          'ok'
        rescue IndexError
          'range'
        end
        [200, {}, [full[0].to_s, ',', full[1].to_s, '/', optional[0].to_s, ',', optional[1].to_s, '/', first.to_s, '/', code]]
      end
    APP

    positions = ['', 'a', '海a', 'a海a', '海海'].product(%w[default zero next last past])
    StaticRackChecks.compare('regexp-search-positions', positions, oracle: :cruby, release_adapter: true, body: <<~'APP')
      def call(env)
        text = env['PATH_INFO'].to_s.dup.force_encoding(Encoding::UTF_8)
        mode = env['QUERY_STRING']
        pattern = /a/
        if mode == 'default'
          hit = pattern.match(text)
          found = pattern.match?(text)
        elsif mode == 'zero'
          hit = pattern.match(text, 0)
          found = pattern.match?(text, 0)
        else
          pos = mode == 'next' ? 1 : (mode == 'last' ? -1 : 99)
          hit = pattern.match(text, pos)
          found = pattern.match?(text, pos)
        end
        [200, {}, [found.to_s, '/', hit ? hit.byteoffset(0)[0].to_s : 'miss']]
      end
    APP

    StaticRackChecks.compare('literal-regexp-host-elision', [['/', ''], ['other', '']], oracle: :cruby, body: <<~'APP')
      def call(env)
        hit = /(?<=:)(?<word>[A-Z]+)(?<digits>[0-9]+)?/.match("海:AB", 1)
        predicate = /(?<=day:)[a-z]{3}/i.match?("海day:Mon", -3)
        saved = $&
        miss = /(?<=:)[0-9]+/.match("海:AB")
        parts = [hit[1], hit[2].nil?.to_s, saved.to_s, predicate.to_s, miss.nil?.to_s, $~.nil?.to_s]
        [200, {}, [env['PATH_INFO'].to_s, *parts]]
      end
    APP

    cases = ["ascii", "海", "\xff".b].product(%w[utf8 binary ascii])
    StaticRackChecks.compare('request-tag-through-alias', cases, oracle: :cruby, body: <<~'APP')
      def call(env)
        text = env["PATH_INFO"].to_s
        key = env["QUERY_STRING"].to_s
        other = [text].first
        if key == "utf8"
          other.force_encoding(Encoding::UTF_8)
        elsif key == "ascii"
          other.force_encoding(Encoding::US_ASCII)
        else
          other.force_encoding(Encoding::BINARY)
        end
        copy = env["PATH_INFO"].to_s.dup
        result = copy.valid_encoding?.to_s
        [200, {}, [text.encoding.name, "/", copy.encoding.name, "/", result]]
      end
    APP

    encoding_cases = ["a:b", "海:a", "\xff:a".b, ""].product(%w[utf8 ascii binary], %w[test search index past])
    StaticRackChecks.compare('regexp-search-encoding', encoding_cases, oracle: :cruby, body: <<~'APP')
      def call(env)
        text = env['PATH_INFO'].to_s.dup
        tag = env['QUERY_STRING']
        if tag == 'utf8'
          text.force_encoding(Encoding::UTF_8)
        elsif tag == 'ascii'
          text.force_encoding(Encoding::US_ASCII)
        else
          text.force_encoding(Encoding::BINARY)
        end
        operation = env['HTTP_X_SHIFT']
        if operation == 'test'
          result = /a/.match?(text).to_s
        elsif operation == 'search'
          match = /[:]/.match(text)
          result = match ? match[0].encoding.name : 'miss'
        elsif operation == 'index'
          result = text.index(/[:]/).to_s
        else
          result = text.index(/[:]/, 99).to_s
        end
        [200, {}, [result]]
      rescue ArgumentError => e
        [200, {}, [e.message]]
      end
    APP

    StaticRackChecks.compare('regexp-text-binding', ["x", "雪", "\xff".b].product(%w[utf8 ascii]),
                             oracle: :cruby, body: <<~'APP')
      def assign(text, tag)
        @text = if tag == 'ascii'
                  text.dup.force_encoding(Encoding::US_ASCII)
                else
                  text.dup.force_encoding(Encoding::UTF_8)
                end
      end

      def call(env)
        assign(env['PATH_INFO'].to_s, env['QUERY_STRING'])
        [200, {}, [@text.encoding.name, '/', /x/.match?(@text).to_s]]
      rescue ArgumentError => e
        [200, {}, [e.message]]
      end
    APP

    scanner_inputs = ['', "海AA12", 'xA', 'AA', "x\xff".b, "multipart/mixed; boundary=\"a\\\"b\"",
                      "MuLtIpArT/form-data; B=\"\xff\"".b, 'multipart/text; name =x', 'multipart/text; name=""']
    StaticRackChecks.compare('string-scanner', scanner_inputs.product(%w[header cursor anchor replace invalid literal]),
                             oracle: :cruby, includes: %w[scanner_run byte_casecmp],
                             source: File.join(__dir__, 'string_scanner_app.rb'))

    StaticRackChecks.compare('ordered-byte-casecmp', [['Boundary', ''], ['OTHER', ''], ['', '']],
                             oracle: :cruby, includes: %w[byte_casecmp], body: <<~'APP')
      require 'strscan'

      def call(env)
        source = env['PATH_INFO'].to_s.b
        scanner = StringScanner.new(source)
        before = source.casecmp?('boundary')
        source.replace('other'.b)
        [200, {}, [before.to_s, '/', scanner.string.casecmp?('boundary').to_s]]
      end
    APP

    media_types = ['', 'MULTIPART/mixed', 'text/plain', 'xmultipart/form-data', "\xff".b]
    binary_prefixes = media_types + ["mUlTiPaRt/\xff".b, "\xffmultipart/".b, "multipart", "multi\0part/"]
    StaticRackChecks.compare('binary-anchored-prefix', binary_prefixes.map { |type| [type, ''] },
                             oracle: :cruby, release_adapter: true, body: <<~'APP')
      def call(env)
        text = env['PATH_INFO'].to_s.b
        pattern = /\Amultipart\//ni
        hit = pattern.match(text)
        [200, {}, [pattern.match?(text).to_s, '|', hit ? hit[0] : 'miss']]
      end
    APP

    StaticRackChecks.compare('string-regexp-predicate', media_types.map { |type| [type, ''] },
                             oracle: :cruby, release_adapter: true, body: <<~'APP')
      def call(env)
        /keep/.match("keep")
        first = env['PATH_INFO'].b.match?(/[Mm]/n)
        type = first ? 'MULTIPART/mixed' : 'text/plain'
        later = type.match?(/\Amultipart\//ni, 1)
        [200, {}, [first ? 'hit' : 'miss', later ? 'hit' : 'miss', $&]]
      end
    APP

    split_text = ['', 'first&  second& third', '  & &last', '&a&& b&', '海&  沖縄&  東京', "\tkeep& keep\t"]
    StaticRackChecks.compare('split-element-mutation', split_text.map { |text| ['', text] },
                             oracle: :cruby, release_adapter: true, body: <<~'APP')
      def call(env)
        parts = env['QUERY_STRING'].to_s.split('&')
        parts.each do |part|
          part.slice!(0, part.index(/[^ ]/) || part.length) if part.getbyte(0) == 32
        end
        [200, {}, [parts.join('|')]]
      end
    APP

    slice_inputs = ['あいう', 'text', '', 'a'].product(%w[utf8 binary])
    StaticRackChecks.compare('shared-slice-encoding', slice_inputs, oracle: :cruby, body: <<~'APP')
      def slice(env, text)
        env['app.text'] = text
        text.slice!(0, 1)
      end

      def call(env)
        text = env['PATH_INFO'].to_s.dup
        if env['QUERY_STRING'] == 'utf8'
          text.force_encoding(Encoding::UTF_8)
        else
          text.force_encoding(Encoding::BINARY)
        end
        original = text
        removed = slice(env, text)
        [200, {}, [original.bytesize.to_s, '/', removed.to_s.bytesize.to_s, '/', original.encoding.name]]
      end
    APP

    subjects = ['', 'ab[c', '海[山🍎]', "a\xff[".b, "\0[", '字].']
    class_offsets = subjects.product([0, 1, 2, 3, 4, 8]).map { |subject, width| [subject, 'x' * width] }
    StaticRackChecks.compare('regexp-class-index', class_offsets, oracle: :cruby,
                             includes: %w[char_class_index], body: <<~'APP')
      def call(env)
        source = env['PATH_INFO'].to_s
        offset = env['QUERY_STRING'].to_s.bytesize - 3
        text = source.dup.force_encoding(Encoding::UTF_8)
        binary_position = source.b.index(/[^a-z]/, offset)
        position = text.index(/[\[\]]/, offset)
        text_other = text.index(/[^a-z]/, offset)
        [200, {}, [binary_position.to_s, ':', position.to_s, ':', text_other.to_s]]
      rescue ArgumentError => error
        [200, {}, [error.message]]
      end
    APP

    decimals = ['', '0000', '+0_tail', ' +123', ' -123', '1_234', '9' * 70, '-' + '9' * 70]
    StaticRackChecks.compare('optional-decimal-comparison', %w[number nil constant].product(decimals),
                             oracle: :cruby, body: <<~'APP')
      def length(type, source)
        case type
        when 'number' then source.to_i
        when 'nil' then nil
        else 5
        end
      end

      def call(env)
        value = length(env['PATH_INFO'].to_s, env['QUERY_STRING'].to_s)
        order = value.nil? ? 'nil' : (value < 5 ? 'low' : 'high')
        [200, {}, [(0 == value).to_s, ':', (5 == value).to_s, ':', order]]
      end
    APP

    parts = ['', 'a', 'ab', 'a,bc,,def', '沖縄,xy', (['ab'] * 100).join(',')].map { |path| [path, ''] }
    StaticRackChecks.compare('each-captured-sum', parts, oracle: :cruby, body: <<~'APP')
      def call(env)
        total = 7
        items = env['PATH_INFO'].to_s.split(',').each do |item|
          total += item.bytesize if item.bytesize > 1
          nil
        end
        [200, {}, [total.to_s, ':', items.length.to_s, ':', total.to_s]]
      end
    APP

    StaticRackChecks.compare('each-captured-last', parts, oracle: :cruby, body: <<~'APP')
      def call(env)
        last = 'default'
        env['PATH_INFO'].to_s.split(',').each { |item| last = item }
        [200, {}, [last]]
      end
    APP

    StaticRackChecks.compare('each-captured-writes', parts, oracle: :cruby, body: <<~'APP')
      def call(env)
        total = 7
        env['PATH_INFO'].to_s.split(',').each do |item|
          total += item.bytesize
          total -= 1
          nil
        end
        [200, {}, [total.to_s]]
      end
    APP

    stops = parts + ['stop', 'stop,a', 'a,stop,b', 'a,b,stop'].product([''])
    StaticRackChecks.compare('each-captured-break', stops, oracle: :cruby, body: <<~'APP')
      def call(env)
        total = 7
        env['PATH_INFO'].to_s.split(',').each do |item|
          break if item == 'stop'
          total += item.bytesize
        end
        [200, {}, [total.to_s]]
      end
    APP

    StaticRackChecks.compare('map-ensure-break', stops, oracle: :cruby, body: <<~'APP')
      def call(env)
        last = 'none'
        result = env['PATH_INFO'].to_s.split(',').map do |item|
          begin
            break 'done' if item == 'stop'
            item
          ensure
            last = item
          end
        end
        text = result.is_a?(Array) ? result.join(':') : result
        [200, {}, [text, '/', last]]
      end
    APP

    sizes = [0, 1, 2, 511, 512, 16_500, 100_000]
    StaticRackChecks.compare('loop-carried-registers', sizes.map { |n| ['', 'x' * n] }, oracle: :cruby, body: <<~'APP')
      def count(text)
        remaining = text.bytesize
        total = 0
        while remaining > 0
          total = total + 1 if total < 100_001
          remaining = remaining - 1
        end
        total
      end

      def call(env)
        [200, {}, [count(env['QUERY_STRING'].to_s).to_s]]
      end
    APP

    queries = ['plain', '%00', '%41', '%FF', '%C3%A9', '%INVALID', 'x%41h%C3%A9z']
    StaticRackChecks.compare('hex-substitution-encoding', queries.map { |text| ['', text] },
                             oracle: :cruby, release_adapter: true, body: <<~'APP')
      def call(env)
        raw = env['QUERY_STRING'].to_s.dup.force_encoding('US-ASCII')
        enc = Encoding::UTF_8
        decoded = raw.gsub(/%[a-fA-F\d]{2}/) { [$&[1, 2]].pack('H2').force_encoding(enc) }
        [200, {}, [decoded.encoding.name, ':', decoded]]
      end
    APP

    route_bytes = ["", "/a/", "/a/one", "/%61/two", "/a/a/b", "/a/a?", "/a/a#", "/a/沖縄", "/a/\xff", "/a/a\n", "/a/\n", "/a/\0"]
    StaticRackChecks.compare('binary-prefix-capture', route_bytes.map { |path| [path, ''] }, oracle: :cruby, body: <<~'RUBY')
      def call(env)
        path = env['PATH_INFO'].b
        found = /\A(?-mix:\/(?:a|%61)\/(?<part>[^\/\?#]+))\Z/.match(path)
        [200, {}, [found ? found[1] : "miss"]]
      end
    RUBY

    text_paths = route_bytes + ["\uFEFF/a/one", "/a/🍎", "/a/end\n\n", "a\ntext/foo", "海;text/x"]
    StaticRackChecks.compare('utf8-regexp-spans', text_paths.map { |path| [path, ''] }, oracle: :cruby,
                             includes: %w[prefix_capture_spans], body: <<~'RUBY')
      def call(env)
        path = env['PATH_INFO'].to_s.dup.force_encoding('UTF-8')
        part = /\A(?-mix:\/(?:a|%61)\/(?<part>[^\/\?#]+))\Z/.match(path)
        whole = /\A(?-mix:(?-mix:.*))\Z/.match(path)
        root = /\A(?-mix:\/a\/)\Z/.match(path)
        line = /^text\//.match(path)
        separator = /[";,]/.match(path)
        [200, {}, [part ? part[1] : '-', '|', whole ? whole[0] : '-', '|',
                   root ? root[0] : '-', '|', line ? line[0] : '-', '|', separator ? separator[0] : '-']]
      rescue ArgumentError => error
        [200, {}, [error.message]]
      end
    RUBY

    StaticRackChecks.compare('required-route-capture', text_paths.map { |path| [path, ''] }, oracle: :cruby,
                             includes: %w[prefix_capture_spans], body: <<~'RUBY')
      def call(env)
        path = env['PATH_INFO'].to_s.dup.force_encoding(Encoding::UTF_8)
        match = /\A(?-mix:\/(?:a|%61)\/(?<part>[^\/\?#]+))\Z/.match(path)
        return [200, {}, ['no match']] unless match
        path.replace('changed')
        [200, {}, [match[:part], '|', match[0], '|', match[-1], '|', match[-2].nil?.to_s]]
      rescue ArgumentError
        [200, {}, ['invalid encoding']]
      end
    RUBY

    StaticRackChecks.compare('private-append', ['abc', '沖縄', "\xff".b].product(['', 'abc', "\xff".b]),
                             oracle: :cruby, body: <<~'RUBY')
      def call(env)
        left = env['PATH_INFO'].to_s.b
        right = env['QUERY_STRING'].to_s.b
        alias_of_left = left
        result = left.concat(right)
        alias_of_left << '!'.b
        [200, {}, [left, ':', alias_of_left, ':', result.equal?(left).to_s, ':', right]]
      end
    RUBY

    cases = ['abc', '海', '', "\xff".b].product(['', '1'])
    StaticRackChecks.compare('recursive-header', cases, oracle: :cruby, body: <<~'APP') do |manifest|
      def collect(out, key, depth)
        if depth == 0
          key || out['fallback']
        else
          collect(out, key[1, key.length], depth - 1)
        end
      end
      def call(env)
        text = env['PATH_INFO'].b
        text.force_encoding(Encoding::UTF_8) unless env['QUERY_STRING'].empty?
        result = collect({'fallback' => text}, text, 1)
        [200, {}, [result.nil?.to_s, ':', result.to_s.encoding.name, ':', result.to_s.b]]
      end
    APP
      functions = manifest.fetch('native_recursive_functions').select { |f| f['entry'].to_s.end_with?('#collect') }
      unless functions.one? && functions.first.fetch('arguments')[1] == 'retaggable_string'
        raise "expected one recursive body borrowing the String header, got #{functions.inspect}"
      end
    end

    StaticRackChecks.compare('recursive-encoding-name', [['ok', ''], ["\xff".b, ''], ['海', '']],
                             oracle: :cruby, body: <<~'APP') do |manifest|
      def retag(value, name)
        case value
        when Array
          value.each { |item| retag(item, name) }
        when String
          value.force_encoding(name)
        end
      end
      def call(env)
        text = env['PATH_INFO'].b
        label = 'uTf-8'.dup
        retag([text, env['ABSENT']], label)
        [200, {}, [text.encoding.name, ':', text.valid_encoding?.to_s, ':', label]]
      end
    APP
      functions = manifest.fetch('native_recursive_functions').select { |f| f['entry'].to_s.end_with?('#retag') }
      unless functions.any? { |f| f.fetch('arguments')[1] == 'borrowed_text' }
        raise "expected a borrowed encoding name, got #{functions.inspect}"
      end
    end

    StaticRackChecks.compare('recursive-retag', [['ok', ''], ["\xff".b, ''], ['', '']], oracle: :cruby, body: <<~'APP')
      def retag(value)
        case value
        when Array
          value.each { |item| retag(item) }
        when String
          value.force_encoding(Encoding::UTF_8)
        end
      end
      def call(env)
        text = env['PATH_INFO'].b
        retag([text, env['ABSENT']])
        [200, {}, [text.encoding.name, ':', text.valid_encoding?.to_s]]
      end
    APP

    inputs = %w[/discard /observe].product(['', 'plain', '&', '<a>&', "海'🍓&", "\xff&".b])
    StaticRackChecks.compare('table-gsub-bang-result', inputs, oracle: :cruby,
                             includes: %w[byte_substitute], body: <<~'APP')
      def call(env)
        text = env['QUERY_STRING'].to_s.b
        alias_of_text = text
        if env['PATH_INFO'] == '/discard'
          text.gsub!(/[&<>']/, {'&'=>'&amp;', '<'=>'&lt;', '>'=>'&gt;', "'"=>'&#39;'})
          status = 'discard'
        else
          returned = text.gsub!(/[&<>']/, {'&'=>'&amp;', '<'=>'&lt;', '>'=>'&gt;', "'"=>'&#39;'})
          status = returned.nil? ? 'no-match' : 'matched'
        end
        [200, {}, [status, '|', text, '|', alias_of_text, '|', $&.to_s, '|', $~.nil?.to_s]]
      end
    APP

    StaticRackChecks.compare('substitution-backref', [['xx', ''], ['yxy', ''], ['abc', '']], oracle: :cruby, body: <<~'APP')
      def call(env)
        input = env['PATH_INFO'].to_s.b
        output = input.gsub(/[xy]/, {'x' => 'X', 'y' => 'Y'})
        match = $~
        captured = $&
        repeated = $~
        untouched = input.gsub(/[q]/, {'q' => 'Q'})
        [200, {}, [output, ':', captured.to_s, ':', match.equal?(repeated).to_s, ':', $~.nil?.to_s, ':', untouched]]
      end
    APP

    StaticRackChecks.compare('nullable-class-compare', [['/', ''], ['', '']], oracle: :cruby, body: <<~'APP')
      def call(env)
        by_path = env['PATH_INFO'] == self.class
        by_header = env['HTTP_X_OPTIONAL'].eql?(self.class)
        [200, {}, [by_path.to_s, ':', by_header.to_s]]
      end
    APP

    StaticRackChecks.compare('string-repeat', repeats, source: File.join(__dir__, 'static_string_repeat.rb'))

    bytes = (0..255).to_a
    units = ['', *bytes.map { |byte| [byte].pack('C') }, bytes.pack('C*'), "abc\0def", 'hello world',
             '⎛るあ🚲é⎠', 'る', "é\0🚲", "á𐀀",
             "\xc0\xaf", "\xed\xa0\x80", "\xf4\x90\x80\x80", "\xe2\x82", "\xc3x", "a\xe2\x82\0z",
             "\xf7\xbf\xbf\xbf", "\xe0\x80\x80", "\xf0\x80\x80\x80", "\xf8\x80\x80\x80", 'る🚲abc' * 240]
    unit_cases = units.map { |value| [value, ''] }
    utf8_units = File.join(__dir__, 'static_string_units.rb')
    StaticRackChecks.compare('string-units-utf8', unit_cases, source: utf8_units)
    Dir.mktmpdir('chiburu-string-units-') do |directory|
      binary_units = File.join(directory, 'static_string_units_binary.rb')
      File.write(binary_units, File.read(utf8_units).sub('.dup.force_encoding(Encoding::UTF_8)', '.b'))
      StaticRackChecks.compare('string-units-binary', unit_cases, source: binary_units)
    end

    StaticRackChecks.compare('string-search', searches, includes: %w[string_index string_rindex string_needle_slice string_order], body: <<~'RUBY')

        def call(env)
          text = env['PATH_INFO'].to_s.dup.force_encoding('UTF-8')
          needle = env['QUERY_STRING'].to_s.dup.force_encoding('UTF-8')
          offset = env['HTTP_X_SHIFT'].to_s.bytesize - 3
          first = text.index(needle, offset)
          last = text.rindex(needle, offset)
          tail = text.rindex(needle)
          slice = text[needle]
          [200, {}, [first.to_s, ':', last.to_s, ':', tail.to_s, ':',
            (text <=> needle).to_s, ':', slice.nil?.to_s, ':', slice.to_s]]
        end
    RUBY

    StaticRackChecks.compare('string-slice-identity', identity, includes: %w[string_needle_slice], excludes: %w[string_index string_rindex string_order], body: <<~'RUBY')

        def call(env)
          text = env['PATH_INFO'].to_s.dup
          needle = env['QUERY_STRING'].to_s.dup
          piece = text.slice(needle)
          needle.replace('changed')
          text.replace('changed')
          [200, {}, [piece.nil?.to_s, ':', piece.to_s]]
        end
    RUBY

    StaticRackChecks.compare('string-index-only', binary_index, includes: %w[string_index], excludes: %w[string_rindex string_needle_slice string_order], body: <<~'RUBY')

        def call(env)
          text = env['PATH_INFO'].to_s.b
          needle = env['QUERY_STRING'].to_s.b
          [200, {}, [text.index(needle).to_s]]
        end
    RUBY
  end
end
