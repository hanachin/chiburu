# frozen_string_literal: true

require_relative 'static_rack_checks'

module StaticArrayAliasChecks
  def self.run
    # The snapshot keeps the middle child shared even after the original
    # header changes. An intervening edit or another pop keeps the header.
    {
      'shared-child' => ['last = same.pop; original.pop', 'copy.first'],
      'interleaved' => ['original.pop; last = same.pop', 'copy.first'],
      'extra-pop' => ['last = same.pop; original.pop', 'copy.pop']
    }.each do |name, (operations, middle)|
      expectation = name == 'shared-child' ? :excludes : :includes
      StaticRackChecks.compare("array-copy-#{name}", [['', 'one'], ['xx', '沖縄']],
                               oracle: :cruby, expectation => %w[runtime_shared_array_copy], body: <<~RUBY_SOURCE)
        def packet(depth, text)
          return [[text.dup], [text.dup, "last".dup], ["third".dup]] if depth <= 0
          packet(depth - 1, text)
        end

        def call(env)
          original = packet(env['PATH_INFO'].to_s.bytesize, env['QUERY_STRING'].to_s)
          copy = original.dup
          first = copy.shift
          same = copy
          #{operations}
          #{middle}.pop
          [200, {}, [first.first, ":", last.first, ":", original.last.last.to_s, ":",
                     copy.equal?(same).to_s, ":", original.length.to_s]]
        end
      RUBY_SOURCE
    end

    StaticRackChecks.compare('array-copy-variable-length', [['', 'one'], ['x', 'two'], ['xx', 'three']],
                             oracle: :cruby, includes: %w[runtime_shared_array_copy], body: <<~'RUBY_SOURCE')
      def packet(depth, text)
        return [text.dup, "two".dup] if depth == 0
        return [text.dup, "two".dup, "three".dup] if depth == 1
        packet(depth - 2, text)
      end

      def call(env)
        original = packet(env['PATH_INFO'].to_s.bytesize, env['QUERY_STRING'].to_s)
        copy = original.dup
        first = copy.shift
        last = copy.pop
        [200, {}, [first, ":", last, ":", original.first]]
      end
    RUBY_SOURCE

    # A method call may receive the same header, a shallow copy, or a copy
    # sharing a nested Array. Exercise each through return and rescue.
    {
      'alias' => ['watched', 'target.pop', 'watched.last.to_s'],
      'dup' => ['watched.dup', 'target.pop', 'watched.last.to_s'],
      'conditional' => ["env['HTTP_X_ALT'] ? watched : watched.dup", 'target.pop', 'watched.last.to_s'],
      'nested-dup' => ['watched.dup', 'target.last.pop', 'watched.last.last.to_s']
    }.each do |kind, (receiver, write, observation)|
      tuple = kind == 'nested-dup' ? '[[text.dup], [text.dup, "tail".dup]]' : '[text.dup, "tail".dup]'
      cases = [['', 'a'], ['x', 'b'], ['', '沖縄', '1'], ['xx', 'c', '1']]
      cases += cases.map { |path, query, fail_after| [path, query, fail_after, '1'] } if kind == 'conditional'
      StaticRackChecks.compare("array-writes-#{kind}", cases,
                               oracle: :cruby, includes: %w[runtime_shared_array_copy], body: <<~RUBY_SOURCE)
        def tuple(depth, text)
          return #{tuple} if depth <= 0
          tuple(depth - 1, text)
        end

        def edit(target, fail_after)
          #{write}
          raise ArgumentError, "after write" if fail_after
          nil
        end

        def call(env)
          watched = tuple(env['PATH_INFO'].to_s.bytesize, env['QUERY_STRING'].to_s).dup
          previous = #{observation}
          target = #{receiver}
          begin
            edit(target, env['HTTP_X_SHIFT'])
            exit_kind = "returned"
          rescue ArgumentError
            exit_kind = "raised"
          end
          [200, {}, [exit_kind, ":", previous, ":", #{observation}]]
        end
      RUBY_SOURCE
    end

    # A shared tuple can carry several integers without admitting every value
    # between them. The unused send makes an imprecise proof fail compilation.
    StaticRackChecks.compare('array-integer-choices', [['', 'a'], ['x', 'b'], ['xx', 'c'], ['xxx', 'd']],
                             oracle: :cruby, excludes: %w[runtime_shared_array_copy runtime_shared_array_shift runtime_shared_array_pop],
                             body: <<~'RUBY_SOURCE')
      def tuple(depth, text)
        return [201, text.dup, 31] if depth == 0
        return [404, text.dup, 47] if depth == 1
        tuple(depth - 2, text)
      end

      def call(env)
        original = tuple(env['PATH_INFO'].to_s.bytesize, env['QUERY_STRING'].to_s)
        copy = original.dup
        first = copy.shift
        last = copy.pop
        if first < 200 || first == 204 || first == 304 || last == 35
          impossible_tuple_value
        end
        [first, {}, [copy.first.to_s, ":", last.to_s, ":", original.first.to_s]]
      end
    RUBY_SOURCE

    StaticRackChecks.compare('array-integer-write-through-alias', [['', 'a'], ['x', 'b', nil, '1']],
                             oracle: :cruby, includes: %w[runtime_shared_array_copy], body: <<~'RUBY_SOURCE')
      def tuple(depth, text)
        return [11, 22, text.dup] if depth <= 0
        tuple(depth - 1, text)
      end

      def change(values)
        values.shift
      end

      def call(env)
        array = tuple(env['PATH_INFO'].to_s.bytesize, env['QUERY_STRING'].to_s).dup
        alias_or_copy = env['HTTP_X_ALT'] ? array.dup : array
        original = array.first
        change(alias_or_copy)
        [200, {}, [original.to_s, ":", array.first.to_s]]
      end
    RUBY_SOURCE

    StaticRackChecks.compare('array-thrown-integers', [['', 'a'], ['x', 'b'], ['xx', 'c']],
                             oracle: :cruby, includes: %w[runtime_shared_array_copy], body: <<~'RUBY_SOURCE')
      def packet(depth, text)
        throw :packet, [11, text.dup] if depth == 0
        throw :packet, [33, text.dup] if depth == 1
        packet(depth - 2, text)
      end

      def call(env)
        data = catch(:packet) { packet(env['PATH_INFO'].to_s.bytesize, env['QUERY_STRING'].to_s) }
        copy = data.dup
        code = copy.shift
        impossible_packet_value if code == 22
        [200, {}, [code.to_s, ":", copy.first.to_s]]
      end
    RUBY_SOURCE

    StaticRackChecks.compare('array-known-splat', [['', 'a'], ['xx', '沖縄']], oracle: :cruby,
                             includes: %w[runtime_shared_array_copy], body: <<~'RUBY_SOURCE')
      def tuple(depth, text)
        return [text.dup, "b".dup, "c".dup] if depth <= 0
        tuple(depth - 1, text)
      end

      def rest_count(_first, *tail)
        tail.length
      end

      def single(one)
        one
      end

      def call(env)
        values = tuple(env['PATH_INFO'].to_s.bytesize, env['QUERY_STRING'].to_s).dup
        values.pop
        count = rest_count(*values)
        begin
          single(*values)
          message = "accepted"
        rescue ArgumentError
          message = "arity error"
        end
        [200, {}, [values.first.to_s, ":", count.to_s, ":", message]]
      end
    RUBY_SOURCE

    StaticRackChecks.compare('tuple-child-hash-keys', [['', 'a'], ['xx', 'b'], ['x', 'later']],
                             oracle: :cruby, includes: %w[runtime_shared_array_copy], body: <<~'RUBY_SOURCE')
      def tuple(depth, text)
        return [11, {"known" => text.dup}, {}] if depth == 0
        tuple(depth - 1, text)
      end

      def call(env)
        original = tuple(env['PATH_INFO'].to_s.bytesize, env['QUERY_STRING'].to_s)
        copy = original.dup
        copy.shift
        watched = copy.first
        impossible_before_write if watched.key?("later")
        empty = copy.pop
        empty.each { |k, v| impossible_empty_iteration }
        watched[env['QUERY_STRING'].to_s] = nil
        [200, {}, [original[1].key?("later").to_s, ":", watched.key?("known").to_s]]
      end
    RUBY_SOURCE

    StaticRackChecks.compare('tuple-hash-key-table', [['', 'one'], ['x', 'two'], ['xx', 'three']],
                             oracle: :cruby, includes: %w[runtime_shared_array_copy], body: <<~'RUBY_SOURCE')
      NAMES = { "A" => "first", "B" => "second", "C" => "third", "D" => "fourth",
                "E" => "fifth", "F" => "sixth", "G" => "seventh", "H" => "eighth" }.freeze

      def packet(n, text)
        return [11, {"A" => text.dup}] if n == 0
        return [22, {"J" => text.dup}] if n == 1
        packet(n - 2, text)
      end

      def call(env)
        data = packet(env['PATH_INFO'].to_s.bytesize, env['QUERY_STRING'].to_s).dup
        data.shift
        result = {}
        data.first.each { |key, value| result[NAMES[key] || key.downcase] = value }
        [200, {}, [result['first'].to_s, ":", result['j'].to_s, ":", result.key?('unused').to_s]]
      end
    RUBY_SOURCE
  end
end
