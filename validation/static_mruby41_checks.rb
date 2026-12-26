# frozen_string_literal: true
require_relative 'static_rack_checks'

module StaticMruby41Checks
  def self.run
    cases = [['/hello', 'value'], ['/あ', '']]
    StaticRackChecks.compare('kernel-and-condition', cases, oracle: [:mruby, :cruby], body: <<~'APP')
      def check
        nil? ? 'nil' : 'ok'
      end
      def call(env)
        [200, {}, [check + Kernel.String(Kernel.Integer('42')) + Kernel.Array('a').first]]
      end
    APP
    StaticRackChecks.compare('data-with', cases, oracle: [:mruby, :cruby], body: <<~'APP')
      Point = Data.define(:x, :y)
      ORIGIN = Point.new('left', 'top')
      def call(env)
        moved = ORIGIN.with(x: env['PATH_INFO'])
        copy = Point.new('right', 'bottom').with(y: moved.y)
        unknown = begin
          moved.with(z: 1)
          'accepted'
        rescue ArgumentError
          'rejected'
        end
        [200, {}, [ORIGIN.x, moved.x, moved.y, moved.frozen?.to_s,
                   moved.with.equal?(moved).to_s, copy.x, copy.y, unknown]]
      end
    APP
    StaticRackChecks.compare('wide-integers', cases, oracle: [:mruby, :cruby], body: <<~'APP')
      def call(env)
        x = 4611686018427387904
        y = 4611686018427387905
        [200, {}, [(x <=> y).to_s + [y, x].sort.join(',')]]
      end
    APP
    StaticRackChecks.compare('hash-add', cases, oracle: [:mruby, :cruby], body: <<~'APP')
      def call(env)
        base = {a: 'old'}
        data = {**base, a: env['PATH_INFO'], b: 'new'}
        [200, {}, [data[:a] + data[:b] + base[:a]]]
      end
    APP
    StaticRackChecks.compare('prism-backreferences', cases + [['/abc', ''], ['none', '']],
                             oracle: :cruby, release_adapter: true, body: <<~'APP')
      def call(env)
        text = env['PATH_INFO'].to_s.dup.force_encoding(Encoding::UTF_8)
        /\/(.)(b)?/ =~ text
        [200, {}, [$&.to_s, $1.to_s, $`.to_s, $'.to_s, $+.to_s]]
      end
    APP
    StaticRackChecks.compare('symbol-names', cases, oracle: [:mruby, :cruby], body: <<~'APP')
      def call(env)
        [200, {}, [:hello[1], :hello.slice(2, 2), (nil =~ 'x').nil?.to_s,
                   :hello.respond_to?(:slice).to_s, nil.respond_to?(:=~).to_s]]
      end
    APP
    StaticRackChecks.compare('symbol-regexp', cases, oracle: :cruby, body: <<~'APP')
      def call(env)
        index = :hello =~ /e(l+)/
        captured = $1
        text = :hello.match(/(o)/) { |match| match[1] }
        [200, {}, [index.to_s, captured, text, :hello.match?(/z/).to_s, $1]]
      end
    APP
    StaticRackChecks.compare('prism-patterns', cases, oracle: [:mruby, :cruby], body: <<~'APP')
      def call(env)
        values = ['first', env['PATH_INFO'], 'last'].map { _1 }
        case values
        in ['first', *rest, 'last']
          text = rest.each { break _1 }
        else
          text = 'no'
        end
        [200, {}, [text]]
      end
    APP
    StaticRackChecks.compare('hash-value-patterns', cases, oracle: [:mruby, :cruby], body: <<~'APP')
      def call(env)
        fields = {name: env['PATH_INFO'].to_s, value: env['QUERY_STRING'].to_s}
        case fields
        in {name: Integer}
          [500, {}, ['wrong type']]
        in {name: String => name, value: String => value}
          [200, {}, [name, value]]
        else
          [500, {}, ['missed strings']]
        end
      end
    APP
    StaticRackChecks.compare('hash-pattern-dispatch', cases, oracle: :cruby, body: <<~'APP')
      class Fields < Hash
        def key?(key)
          super(key.to_s)
        end

        def [](key)
          super(key.to_s)
        end
      end

      def call(env)
        fields = Fields.new
        fields['name'] = env['PATH_INFO'].to_s
        fields['value'] = env['QUERY_STRING'].to_s
        fields['extra'] = 1
        ordinary = {'name' => 'string key'}
        return [500, {}, ['converted ordinary key']] if ordinary in {name:}
        text = case fields
               in {name:, absent:}
                 'missing key matched'
               in {name:, value:} if !value.empty?
                 name + value
               else
                 'empty'
               end
        [200, {}, [text]]
      end
    APP
    StaticRackChecks.compare('protected-dispatch', cases, oracle: [:mruby, :cruby], body: <<~'APP')
      class Reader
        def read(other)
          other.value
        end
        protected
        def value
          'inside'
        end
      end
      class Missing
        private
        def method_missing(name, *args)
          'missing'
        end
      end
      def call(env)
        other = Reader.new
        outside = begin
          other.value
        rescue NoMethodError
          'outside'
        end
        [200, {}, [Reader.new.read(other) + outside + Missing.new.unknown]]
      end
    APP
    StaticRackChecks.compare('recursive-equality', cases, oracle: [:mruby, :cruby], body: <<~'APP')
      Pair = Struct.new(:link, :number)
      def call(env)
        a = []
        b = []
        a << a << 1
        b << b << 1
        h = {}
        k = {}
        h[:self] = h
        k[:self] = k
        result = (a == b).to_s + a.eql?(b).to_s + (h == k).to_s + h.eql?(k).to_s
        x = Pair.new(nil, 1)
        y = Pair.new(nil, 1)
        x.link = x
        y.link = y
        result += (x == y).to_s + x.eql?(y).to_s
        y.number = 2
        b[1] = 2
        k[:other] = true
        [200, {}, [result + (a == b).to_s + h.eql?(k).to_s + (x == y).to_s]]
      end
    APP
    StaticRackChecks.compare('unicode-successors', cases, oracle: [:mruby, :cruby], body: <<~'APP')
      def call(env)
        [200, {}, ['あ'.succ + 'a-z'.succ + '9-z'.next + 'zz99'.succ + "\xff\xff".b.succ.bytes.join(',')]]
      end
    APP
    strings = ['', 'z', 'zz99', 'a-z', '9-z', 'a-9', '9.9', 'あ', '９', 'Ω', '🔥',
               "\x7f", "\xff", "\xff\xff", "\xe3\x81", "\xc0\xaf", "\xed\xa0\x80",
               "z\xff", "x\x80z", "\u07ff", "\uffff", "\u{10ffff}"]
    StaticRackChecks.compare('request-successors', strings.product(['']), oracle: [:mruby, :cruby], body: <<~'APP')
      def call(env)
        text = env['PATH_INFO'].to_s.dup.force_encoding(Encoding::UTF_8)
        [200, {}, [text.next.b, '|'.b, text.b.succ, '|'.b, text.b]]
      end
    APP
    StaticRackChecks.compare('request-scrub', strings.product(['']), oracle: [:mruby, :cruby], body: <<~'APP')
      def call(env)
        text = env['PATH_INFO'].to_s.dup.force_encoding(Encoding::UTF_8)
        [200, {}, [text.scrub, '|', text.scrub(''), '|', text.scrub('??'), '|', text.scrub.valid_encoding?.to_s]]
      end
    APP
    StaticRackChecks.compare('utf8-scrub', cases, oracle: [:mruby, :cruby], body: <<~'APP')
      def call(env)
        text = env['PATH_INFO'].to_s.dup.force_encoding(Encoding::UTF_8) + "\xc0\xaf\xed\xa0\x80\xf4\x90\x80\x80\xe3\x81"
        [200, {}, [text.scrub + text.scrub('?') + "\xe3\x81".scrub { |s| s.bytesize.to_s }]]
      end
    APP
    StaticRackChecks.compare('string-on-left', cases + [['none', '']], oracle: :cruby, release_adapter: true, body: <<~'APP')
      def call(env)
        text = env['PATH_INFO'].to_s.dup.force_encoding(Encoding::UTF_8)
        index = text =~ /\/(.)/
        captured = $1
        text.match(/\/(..)/)
        [200, {}, [index.to_s, captured.to_s, $1.to_s, (text =~ nil).nil?.to_s]]
      end
    APP
    StaticRackChecks.compare('scrub-errors', cases, oracle: [:mruby, :cruby], body: <<~'APP')
      def call(env)
        result = begin
          "bad\x80".scrub("\xFF")
          'bad'
        rescue ArgumentError
          'invalid'
        end
        pieces = []
        clean = "a\x80b\x81c".scrub { |s| pieces << s.bytes.first; '?' }
        [200, {}, [result, clean, pieces.join(',')]]
      end
    APP
  end
end
