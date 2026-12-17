# frozen_string_literal: true

require_relative 'static_rack_checks'

module StaticHashChecks
  def self.run
    tables = [
      ['', '', ''], ['a=1', 'a', ''], ['a=1', '1', ''], ['a=1&b=1&c=2', '1', ''],
      ['a=1&b=2&a=3', 'a', ''], ['a&b&c=2', '', ''], ['=blank&b=two', 'blank', ''],
      ['z=0&z=1&z=2&a=3&z=4', 'z', ''], ["\0=\xff&x=\xff", "\xff", ''],
      ['海=赤&山=青&風=赤', '赤', ''], ['&nil&', '', ''],
      [73.times.map { |index| "k#{index}=v#{index}" }.join('&'), 'k16', '']
    ]
    shift = 'runtime_hash_shift'
    search = 'runtime_hash_search_ordered'

    # Storing a String in the Hash makes it escape. The encoding guard
    # requires a precise alias analysis before the lookup can be narrowed.
    lookups = [['red&blue', 'red'], ['red&blue', 'fixed'], ['海&水', '水'], ['', 'absent']]
    StaticRackChecks.compare('hash-string-encoding', lookups, oracle: :cruby, body: <<~'RUBY') do |manifest|
      def call(env)
        path = env['PATH_INFO'].to_s
        query = env['QUERY_STRING'].to_s
        values = {}
        path.split('&').each { |key| values[key] = 'hello'.dup }
        text = 'text'.dup
        values['fixed'] = text
        return [422, {}, [text.encode('UTF-16LE')]] unless text.encoding == Encoding::UTF_8

        item = values[query]
        [200, {}, [item ? item.encoding.name : 'miss']]
      end
    RUBY
      raise 'expected a narrower Hash string encoding' unless manifest.fetch('native_admission')['heap_encoding_replay']
    end

    branches = [['', 'a'], ['', 'b', 'yes'], ['', 'c', nil, 'yes'], ['', 'd', 'yes', 'yes']]
    StaticRackChecks.compare('hash-writes-across-branches', branches, oracle: :cruby, body: <<~'RUBY')
      def call(env)
        table = {}
        alias_table = table
        if env['HTTP_X_SHIFT']
          table['value'] = env['QUERY_STRING'].to_s
        else
          alias_table['value'] = 7
        end
        before = table.key?('value')
        alias_table.delete('value') if env['HTTP_X_ALT']
        [200, {}, [before.to_s, '/', table.key?('value').to_s, '/', table['value'].to_s]]
      end
    RUBY

    defaults = [
      ['', 'unused'], ['x-other', 'unused'], ['content-type', 'text/html'],
      ['content-type', ''], ['x-other,content-type', 'application/json'],
      ['content-type', 'text/html', 'remove']
    ]
    StaticRackChecks.compare('hash-lazy-default-join', defaults, oracle: [:cruby, :mruby],
                             release_adapter: true, body: <<~'RUBY')
      def call(env)
        headers = {}
        env['PATH_INFO'].to_s.split(',').each do |key|
          headers[key] = env['QUERY_STRING'].to_s.dup
        end
        headers['content-type'] ||= 'text/plain'
        value = headers['content-type']
        alias_headers = headers
        alias_headers.delete('content-type') if env['HTTP_X_SHIFT']
        second = headers['content-type']
        result = value.nil? ? 'bad type' : value
        [200, {}, [result, ':', second.nil? ? 'removed' : second]]
      end
    RUBY

    StaticRackChecks.compare('hash-ordered', tables, includes: [shift, search], body: <<~'RUBY')

        def call(env)

          h = {}
          env['PATH_INFO'].to_s.split('&').each do |item|
            pair = item.split('=', 2)
            value = pair[1]
            h[pair[0]] = value.nil? ? nil : value.dup
          end

          query = env['QUERY_STRING'].to_s
          match = h.assoc(query)
          reverse = h.rassoc(query)
          known = h.has_value?(query)
          key = h.key(query)
          first = h.shift
          second = h.shift
          left = first.nil? ? nil : first[0]
          [200, {}, [match.nil? ? '-' : match[1].to_s,
            ':', reverse.nil? ? '-' : reverse[0].to_s,
            ':', known.to_s, ':', key.to_s,
            ':', left.to_s, ':', left.nil? ? '-' : left.frozen?.to_s,
            ':', first.nil? ? '-' : first[1].to_s,
            ':', second.nil? ? '-' : second[0].to_s,
            ':', h.key?(left).to_s, ':', h.size.to_s]]
        end
    RUBY

    StaticRackChecks.compare('hash-copy-domain', [['a,b', 'q'], ['', ''], ['z', 'abc']], oracle: :cruby, body: <<~'APP')
      def call(env)
        original = {}
        env['PATH_INFO'].to_s.split(',').each { |key| original[key] = nil }
        copy = original.dup
        copy['new'] = env['QUERY_STRING'].to_s.b
        [200, {}, [original.key?('new').to_s, ':', copy['new'], ':', original.size.to_s]]
      end
    APP

    StaticRackChecks.compare('hash-lookup-only', tables, includes: [search], excludes: [shift], body: <<~'RUBY')

        def call(env)

          h = {}
          env['PATH_INFO'].to_s.split('&').each do |item|
            pair = item.split('=', 2)
            value = pair[1]
            h[pair[0]] = value.nil? ? nil : value.dup
          end

          query = env['QUERY_STRING'].to_s
          a = h.assoc(query)
          b = h.rassoc(query)
          [200, {}, [h.value?(query).to_s, ':', a.nil? ? '-' : a[0].to_s, ':', b.nil? ? '-' : b[0].to_s]]
        end
    RUBY

    StaticRackChecks.compare('hash-shift-only', tables, includes: [shift], excludes: [search], body: <<~'RUBY')

        def call(env)

          h = {}
          env['PATH_INFO'].to_s.split('&').each do |item|
            pair = item.split('=', 2)
            value = pair[1]
            h[pair[0]] = value.nil? ? nil : value.dup
          end

          first = h.shift
          [200, {}, [first.nil? ? '-' : first[1].to_s, ':', h.size.to_s]]
        end
    RUBY

    StaticRackChecks.compare('hash-defaults', tables.first(9), excludes: [shift, search], body: <<~'RUBY')

        def call(env)
          calls = 0
          h = Hash.new { |hash, key| calls += 1; [hash, key] }
          h[:present] = 'hit'
          absent = h.default
          existing = h[:present]
          explicit = h.default(:present)
          dynamic = h[env['PATH_INFO'].to_s]
          copy = h.dup
          another = copy[7]
          replacement = Hash.new('old').replace(h)
          replaced = replacement[nil]
          callback = h.default_proc
          copy.default = 'constant'
          copy_has_callback = !copy.default_proc.nil?
          copy.default_proc = callback
          via_setter = copy[:absent]
          copy.default_proc = nil
          none = copy[:absent]
          callback_as_value = Hash.new(callback)
          value_matches = callback.equal?(callback_as_value[:absent])
          h.freeze
          begin
            h.default_proc = nil
          rescue FrozenError
            frozen = 'frozen'
          end
          [200, {}, [absent.nil?.to_s, ':', existing, ':', explicit[0].equal?(h).to_s,
             ':', explicit[1].to_s, ':', dynamic[1].to_s, ':', another[0].equal?(copy).to_s,
             ':', another[1].to_s, ':', replaced[0].equal?(replacement).to_s, ':', replaced[1].nil?.to_s,
             ':', copy_has_callback.to_s, ':', via_setter[0].equal?(copy).to_s,
             ':', none.nil?.to_s, ':', value_matches.to_s, ':', calls.to_s, ':', frozen]]
        end
    RUBY

    StaticRackChecks.compare('hash-aliases', tables, includes: [search], excludes: [shift], body: <<~'RUBY')

        def call(env)

          h = {}
          env['PATH_INFO'].to_s.split('&').each do |item|
            pair = item.split('=', 2)
            value = pair[1]
            h[pair[0]] = value.nil? ? nil : value.b
          end

          query = env['QUERY_STRING'].to_s
          pair = h.assoc(query)
          unless pair.nil?
            value = pair[1]
            value.replace('updated'.b) unless value.nil?
          end
          h.freeze
          begin
            h.shift
            frozen = false
          rescue FrozenError
            frozen = true
          end
          [200, {}, [h[query].to_s, ':', h.size.to_s, ':', frozen.to_s]]
        end
    RUBY

    StaticRackChecks.compare('hash-super', tables.first(6), excludes: [shift, search], body: <<~'RUBY')

        class CallbackHash < Hash
          def [](key)
            super(key)
          end
        end

        def call(env)
          h = CallbackHash.new { |hash, key| [hash, key] }
          h[:present] = 'found'
          absent = h['fixed missing key']
          [200, {}, [env['PATH_INFO'].to_s, ':', h[:present], ':', absent[0].equal?(h).to_s, ':', absent[1]]]
        end
    RUBY

    StaticRackChecks.compare('hash-any', [['', ''], ['a', ''], ['a,b,a', '']], oracle: :cruby, body: <<~'RUBY')
      def call(env)
        hash = {}
        alias_hash = hash
        env['PATH_INFO'].to_s.split(',').each { |key| hash[key] = nil }
        before = alias_hash.any?
        hash.clear
        [200, {}, [before.to_s, ':', alias_hash.any?.to_s]]
      end
    RUBY

    StaticRackChecks.compare('hash-super-key', [['', 'hit'], ['hit', 'hit'], ['hit,other', 'miss']], oracle: :cruby, body: <<~'RUBY')
      class FieldMap < Hash
        def key?(key)
          super(key.to_s)
        end
      end

      def call(env)
        known = FieldMap.new
        known['seed'] = nil
        hash = FieldMap.new
        env['PATH_INFO'].to_s.split(',').each { |key| hash[key] = nil }
        [200, {}, [known.key?(:seed).to_s, ':', hash.key?(env['QUERY_STRING']).to_s,
                   ':', (hash.class == FieldMap).to_s, ':', (FieldMap === hash).to_s]]
      end
    RUBY

    StaticRackChecks.compare('hash-iteration-distinct-copy', [['', ''], ['first', ''], ['first,second,first', '']],
                             oracle: :cruby, body: <<~'RUBY')
      def call(env)
        target = {}
        env['PATH_INFO'].to_s.split(',').each { |key| target[key] = 'found' }
        source = target.dup
        source.each { |key, value| target[key.to_s + '!'] = value }
        [200, {}, [source.size.to_s, ':', target.size.to_s, ':', target['first!'].to_s]]
      end
    RUBY

    StaticRackChecks.compare('hash-iteration-alias', [],
                             refusal: 'runtime Hash iteration may modify its source with a different key', body: <<~'RUBY')
      def call(env)
        hash = {}
        env['PATH_INFO'].to_s.split(',').each { |key| hash[key] = 'found' }
        target = hash
        hash.each { |key, value| target[key.to_s + '!'] = value }
        [200, {}, [target.size.to_s]]
      end
    RUBY

    StaticRackChecks.compare('hash-values', [['', ''], ['hole', ''], ['x,hole,b,x', '']],
                             oracle: :cruby, body: <<~'RUBY')
      def call(env)
        hash = {}
        env['PATH_INFO'].to_s.split(',').each { |key| hash[key] = key == 'hole' ? nil : key.dup }
        values = hash.values
        hash.clear
        [200, {}, [values.size.to_s, ':', values.join(',')]]
      end
    RUBY

    StaticRackChecks.compare('hash-callback-name-error', [['good', ''], ['good,bad', '']],
                             oracle: :cruby, body: <<~'RUBY')
      def call(env)
        hash = {}
        env['PATH_INFO'].to_s.split(',').each { |key| hash[key] = key.dup }
        begin
          hash.each_value do |value|
            value.undefined_callback(7, value) if value == 'bad'
          end
          [200, {}, ['ok']]
        rescue NoMethodError => error
          [200, {}, [error.name.to_s, ':', error.args.join(',')]]
        end
      end
    RUBY
  end
end
