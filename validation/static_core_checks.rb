# frozen_string_literal: true

require_relative 'static_rack_checks'
require_relative 'static_source_analysis_checks'

module StaticCoreChecks
  def self.check_struct_slots
    StaticRackChecks.compare('captured-struct-slots', [['one', 'two'], ['海', '空']], oracle: :cruby, body: <<~'APP')
      Pair = Struct.new(:text, :items)
      EMPTY = Pair.new(nil, [])
      def call(env)
        p = Pair.new(env['PATH_INFO'].to_s, [])
        p.items << env['QUERY_STRING'].to_s
        p.text = p.text + p.items[0]
        [200, {}, [p.text, '/', EMPTY.text.nil?.to_s, '/', EMPTY.items.empty?.to_s,
          '/', EMPTY.items.equal?(EMPTY.items).to_s, '/', p.items.equal?(EMPTY.items).to_s]]
      end
    APP
  end

  def self.check_request_lifetime
    cases = [['first', ''], ['second', ''], ['first', '']]
    # The key and the mutable value have no strong path from the app.
    # A CRuby oracle could lose either at any collection.
    StaticRackChecks.compare('state-weak-chain', cases, oracle: ->(env) { "initial/#{env['PATH_INFO']}" }, body: <<~'RUBY')
      class Item
        attr_accessor :name
        def initialize
          @name = 'initial'
        end
      end

      def initialize
        @values = ObjectSpace::WeakMap.new
        @keys = ObjectSpace::WeakMap.new
        key = Object.new
        @keys[:key] = key
        @values[key] = Item.new
      end

      def call(env)
        GC.start
        item = @values[@keys[:key]]
        before = item.name
        item.name = env['PATH_INFO']
        GC.start(full_mark: false, immediate_sweep: true)
        [200, {}, [before, '/', @values[@keys[:key]].name]]
      end
    RUBY

    StaticRackChecks.compare('state-finalizers', cases, oracle: ->(_) { '0/true/true/ensure' }, body: <<~'RUBY')
      def initialize
        @events = []
        ObjectSpace.define_finalizer(self) { @events << 'init' }
      end

      def call(env)
        object = Object.new
        registration = ObjectSpace.define_finalizer(object) { @events << 'request' }
        removed = ObjectSpace.undefine_finalizer(object)
        begin
          ObjectSpace.define_finalizer(Object.new, registration[1])
          GC.start
        ensure
          @events << 'ensure'
        end
        [200, {}, [registration[0].to_s, '/', registration.frozen?.to_s, '/',
                   removed.equal?(object).to_s, '/', @events.join]]
      end
    RUBY
  end

  def self.check_weak_cache
    StaticRackChecks.compare('saved-weak-identity', [['', ''], ['new', '']], oracle: :cruby, body: <<~'RUBY') do |manifest|
      class Item
        attr_accessor :name
        def initialize(name)
          @name = name
        end
      end

      def initialize
        @left = 'key'.dup
        @right = 'key'.dup
        @item = Item.new('first')
        @other = Item.new('other')
        @table = ObjectSpace::WeakMap.new
        @table[@left] = @other
        @table[@right] = @other
        @table[@left] = @item
      end

      def label
        @label ||= @table[@left].name + @table[@right].name
      end

      def call(env)
        path = env['PATH_INFO']
        @item.name = path unless path.empty?
        first = label
        @item.name = 'later'
        [200, {}, [first, '/', label, '/', @table[@left].name]]
      end
    RUBY
      stats = manifest.dig('pure_summaries', 'memoized_writes')
      raise 'expected a changed input to prevent memo reuse' unless stats['uses'].positive? && stats['context_misses'].positive?
    end

    {
      'miss' => ['@table[@key.dup]', 'captured identity hit'],
      'write' => ["@table[@key] = env['PATH_INFO']", 'captured read-only lookup'],
      'delete' => ['@table.delete(@key)', 'captured read-only lookup']
    }.each do |operation, (expression, refusal)|
      StaticRackChecks.compare("saved-weak-#{operation}", [], refusal: refusal, body: <<~RUBY)
        def initialize
          @key = 'key'.dup
          @table = ObjectSpace::WeakMap.new
          @table[@key] = 'hit'
        end
        def call(env)
          value = #{expression}
          [200, {}, [value || 'missing']]
        end
      RUBY
    end
  end

  # The first two receivers differ in an unrelated field. Sharing the
  # computation must still give each receiver its own mutable result.
  def self.check_static_block_summaries
    {
      'fields' => ['[1, 2, 3].map { |x| x * @rate }', 1],
      'seed' => ['[[1, 2].inject(@note) { |n, x| n + x * @rate }]', 0],
      'order' => ['a = @note == 3 ? [1, 2] : [2, 1]; a.map { |x| x * @rate }', 0],
      'capture' => ['rate = @note; [1, 2].map { |x| x * rate }', 0],
      'write' => ['[1, 2].map { |x| @count += 1; x * @rate }', 0]
    }.each do |name, (expression, hits)|
      StaticRackChecks.compare("memo-block-#{name}", [['', ''], ['x', '']], oracle: :cruby, body: <<~RUBY) do |manifest|
        class Item
          def initialize(rate, note)
            @rate = rate
            @note = note
            @count = 0
          end

          def compute
            @table ||= (#{expression})
          end

          def count
            @count
          end
        end

        def initialize
          @a = Item.new(2, 3)
          @b = Item.new(2, 5)
          @c = Item.new(3, 6)
        end

        def call(env)
          one = @a.compute
          two = @b.compute
          three = @c.compute
          one << 40
          [200, {}, [one.join(','), '/', two.join(','), '/', three.join(','), '/',
                     @a.compute.join(','), '/', @a.count.to_s, '/', @b.count.to_s]]
        end
      RUBY
        stats = manifest.dig('pure_summaries', 'memoized_writes', 'static_blocks')
        raise "unexpected sharing for #{name}: #{stats}" unless stats['hits'] == hits
        if name == 'fields'
          raise "expected two projections: #{stats}" unless stats['attempts'] == 2 && stats['uses'] == 3
        end
      end
    end

    # A constant is also a path to mutable state. Restore it before the
    # next request because the CRuby reference shares constants.
    StaticRackChecks.compare('memo-block-external', [['', ''], ['x', '']], oracle: :cruby, body: <<~'RUBY') do |manifest|
      class Config
        def initialize
          @rate = 2
        end
        def rate
          @rate
        end
        def change(rate)
          @rate = rate
        end
      end

      CONFIG = Config.new
      class Item
        def compute
          @table ||= [1, 2].map { |x| x * CONFIG.rate }
        end
      end

      def initialize
        @a = Item.new
        @b = Item.new
      end

      def call(env)
        one = @a.compute
        CONFIG.change(3)
        two = @b.compute
        CONFIG.change(2)
        [200, {}, [one.join(','), '/', two.join(',')]]
      end
    RUBY
      stats = manifest.dig('pure_summaries', 'memoized_writes')
      raise "expected a nested read to invalidate the caller: #{stats}" unless
        stats.dig('static_blocks', 'hits').positive? && stats['context_misses'].positive?
    end
  end

  def self.check_static_call_graphs
    # The first two inputs have different identities and equal graphs.
    # The third has a different scalar, back edge, argument or alias set.
    checks = {
      'back-edge' => ['@root = Node.new(n); @root.link(@root)',
                      '[@root, @root].map { |x| x.peer.step }'],
      'aliases' => ['@root = Node.new(2); @other = n == 3 ? Node.new(2) : @root',
                    '[@root, @other].map { |x| x.step }'],
      'local' => ['@n = n', 'x = Node.new(@n); x.link(x); [x, x].map { |y| y.peer.step }'],
      'nested' => ['@root = [{slot: Node.new(n)}]', '@root.map { |h| h[:slot].value }'],
      'array-cycle' => ['@root = [n]; @root << @root', '[@root].map { |x| x[1][0] }'],
      'hash-order' => ['@root = n == 3 ? {b: 2, a: 1} : {a: 1, b: 2}', '[@root].map { |h| h.keys[0].to_s }'],
      'hash-default' => ['@root = Hash.new(n)', '[@root].map { |h| h[:missing] }'],
      'frozen' => ['@root = Node.new(2); @root.freeze if n == 3', '[@root].map { |x| x.frozen? ? 1 : 0 }'],
      'encoding' => ['@root = n == 3 ? "a".b : "a"', '[@root].map { |x| x.encoding.name }'],
      'string' => ['@root = n == 3 ? "abcd".dup : "abc".dup', '[@root].map { |x| x.size }'],
      'yield' => ['@root = Node.new(n)', '[@root.apply(3) { |x| x * 5 }]'],
      'argument' => ['@root = Node.new(n)', '[[1, 2].inject(@root) { |acc, i| acc.step; acc }.value]'],
      'class-arguments' => ['@root = Node.new(2); @root.link(@root); @other = n == 3 ? Node.new(2) : @root',
                            '[Transform.calc([@root], @other)]'],
      'self-cycle' => ['@root = [self]', '@root.map { |x| x.tag }'],
      'array-write' => ['@root = [n]', '[@root].map { |x| x << 9; x[1] }']
    }
    checks.each do |name, (setup, computation)|
      StaticRackChecks.compare("graph-#{name}", [['', '']], oracle: :cruby, body: <<~RUBY) do |manifest|
        class Node
          def initialize(n)
            @n = n
          end
          def link(node)
            @peer = node
          end
          def peer
            @peer
          end
          def value
            @n
          end
          def step
            @n += 1
          end
          def apply(n)
            yield @n + n
          end
        end
        class Transform
          def self.calc(pair, other)
            pair[0].peer.step + other.value
          end
        end
        class Item
          def initialize(n, tag)
            @tag = tag
            #{setup}
          end
          def tag
            @tag
          end
          def compute
            @table ||= (#{computation})
          end
        end
        def initialize
          @a = Item.new(2, 3)
          @b = Item.new(2, 5)
          @c = Item.new(3, 6)
        end
        def call(env)
          [200, {}, [@a.compute.join(','), '/', @b.compute.join(','), '/', @c.compute.join(',')]]
        end
      RUBY
        cache = name == 'class-arguments' ? 'static_methods' : 'static_blocks'
        stats = manifest.dig('pure_summaries', 'memoized_writes', cache)
        hits = %w[self-cycle array-write].include?(name) ? 0 : 1
        raise "unexpected sharing for #{name}: #{stats}" unless stats['hits'] == hits
        if %w[back-edge aliases local argument class-arguments].include?(name)
          raise "missing graph stores in #{name}: #{stats}" unless stats['with_stores'] == 3
        end
        raise "shared an array mutation: #{stats}" if name == 'array-write' && stats['uses'].positive?
      end
    end
  end

  def self.check_rebound_graphs
    # Store a new object on the input, give the new object a back edge,
    # then mutate the returned graph to check which identities escaped.
    StaticRackChecks.compare('graph-rebind', [['', ''], ['x', '']], oracle: :cruby, body: <<~'RUBY') do |manifest|
      class Node
        def initialize(n)
          @n = n
        end
        def link(node)
          @peer = node
        end
        def peer
          @peer
        end
        def value
          @n
        end
        def step
          @n += 1
        end
        def build(node)
          @peer = Node.new(node.value + 5)
          @peer.link(node)
          @peer
        end
      end
      class Item
        def initialize(n)
          @root = Node.new(n)
        end
        def root
          @root
        end
        def compute
          @table ||= [@root.build(@root)]
        end
      end
      def initialize
        @a = Item.new(2)
        @b = Item.new(2)
        @c = Item.new(3)
      end
      def call(env)
        x = @a.compute[0]
        y = @b.compute[0]
        z = @c.compute[0]
        [200, {}, [x.peer.step.to_s, @a.root.value.to_s, y.peer.value.to_s, z.value.to_s, @b.root.peer.value.to_s]]
      end
    RUBY
      stats = manifest.dig('pure_summaries', 'memoized_writes', 'static_methods')
      raise "failed to rebind method stores: #{stats}" unless stats['hits'].positive? && stats['with_stores'] >= 3
    end

    # The third input is also loaded independently through the constant.
    # Only the first two can use a private copy of the argument.
    StaticRackChecks.compare('graph-constant-alias', [['', '']], oracle: :cruby, body: <<~'RUBY') do |manifest|
      class Counter
        def initialize
          @n = 2
        end
        def step
          @n += 1
        end
        def value
          @n
        end
      end
      FIXED = Counter.new
      class Item
        def initialize(root)
          @root = root
        end
        def compute
          @table ||= [@root].map { |x| x.step; FIXED.value }
        end
      end
      def initialize
        @a = Item.new(Counter.new)
        @b = Item.new(Counter.new)
        @c = Item.new(FIXED)
      end
      def call(env)
        [200, {}, [@a.compute.join, @b.compute.join, @c.compute.join]]
      end
    RUBY
      stats = manifest.dig('pure_summaries', 'memoized_writes', 'static_blocks')
      raise "missed external alias: #{stats}" unless stats['uses'] == 2 && stats['hits'] == 1
    end

    # dup reads a complete layout even though the caller mentions no
    # individual fields of the source.
    StaticRackChecks.compare('graph-whole-copy', [['', ''], ['x', '']], oracle: :cruby, body: <<~'RUBY') do |manifest|
      class Source
        attr_accessor :payload
      end
      def initialize
        @source = Source.new
        @source.payload = 'old'
      end
      def copy
        @source.dup
      end
      def snapshot
        @snapshot ||= copy
      end
      def call(env)
        @source.payload = env['PATH_INFO']
        [200, {}, [snapshot.payload]]
      end
    RUBY
      stats = manifest.dig('pure_summaries', 'memoized_writes')
      raise "missed a whole-object read: #{stats}" unless stats['context_misses'].positive?
    end
  end

  def self.check_memoized_writes
    cases = [['', ''], ['x', '']]
    StaticRackChecks.compare('memo-graph', cases, oracle: :cruby, body: <<~'RUBY') do |manifest|
      def build
        @list = ['prefix']
        {first: @list, second: @list, fixed: 'ok'.freeze}
      end

      def table
        @table ||= build
      end

      def call(env)
        if env['PATH_INFO'].empty?
          table[:first] << 'left'
        else
          table[:first] << 'right'
        end
        [200, {}, [table[:second].join('/'), @list.join('/'), @table[:fixed].frozen?.to_s]]
      end
    RUBY
      stats = manifest.dig('pure_summaries', 'memoized_writes')
      raise 'expected both branches to share one initializer' unless stats['proved'] == 1 && stats['hits'].positive?
    end

    StaticRackChecks.compare('memo-arguments', cases, oracle: :cruby, body: <<~'RUBY') do |manifest|
      def number(seed)
        @number ||= seed + 1
      end

      def call(env)
        first = env['PATH_INFO'].empty? ? number(1) : number(2)
        [200, {}, [first.to_s, number(3).to_s, @number.to_s]]
      end
    RUBY
      stats = manifest.dig('pure_summaries', 'memoized_writes', 'after_effect')
      raise "calls with different seeds did not join: #{stats}" unless stats['joins'].positive?
    end

    # A field present on only one arm prevents a joint proof. The calls
    # must still distinguish their seeds when analyzed independently.
    StaticRackChecks.compare('memo-distinct-arguments', cases, oracle: :cruby, body: <<~'RUBY') do |manifest|
      def number(seed)
        @number ||= seed + 1
      end

      def call(env)
        if env['PATH_INFO'].empty?
          first = number(1)
        else
          first = number(2)
          @extra = first
        end
        [200, {}, [first.to_s, number(3).to_s, @number.to_s, @extra.to_s]]
      end
    RUBY
      raise 'expected two initial argument signatures' unless manifest.dig('pure_summaries', 'memoized_writes', 'proved') == 2
    end

    StaticRackChecks.compare('memo-aliases', cases, oracle: :cruby, body: <<~'RUBY') do |manifest|
      def initialize
        @input = ['first']
      end

      def build
        ring = [@input, @input.first]
        ring << ring
        ring
      end

      def wrapped
        @out ||= build
      end

      def call(env)
        wrapped[2][0] << env['PATH_INFO']
        [200, {}, [@input.join('/'), @out[1]]]
      end
    RUBY
      raise 'expected a cyclic result with a saved input' unless manifest.dig('pure_summaries', 'memoized_writes', 'uses').positive?
    end

    StaticRackChecks.compare('memo-input-mutation', cases, oracle: :cruby, body: <<~'RUBY') do |manifest|
      def initialize
        @input = []
      end

      def build
        @input << 1
        7
      end

      def result
        @result ||= build
      end

      def call(env)
        [200, {}, [result.to_s, @input.length.to_s]]
      end
    RUBY
      raise 'a saved array was mutated' unless manifest.dig('pure_summaries', 'memoized_writes', 'proved').zero?
    end

    StaticRackChecks.compare('memo-caller', cases, oracle: :cruby, body: <<~'RUBY') do |manifest|
      def result
        @result ||= caller.empty?
      end
      def call(env)
        [200, {}, [result.to_s]]
      end
    RUBY
      raise 'caller needs the full stack' unless manifest.dig('pure_summaries', 'memoized_writes', 'proved').zero?
    end
  end

  def self.check_residual_boundary
    # Only one path creates @amount. The suffix reads a field already
    # changed by the caller, so it must use the current caller state.
    cases = [['', 'abc'], ['x', ''], ['abc', 'xy']]
    StaticRackChecks.compare('residual-one-sided', cases, oracle: :cruby, body: <<~'RUBY') do |manifest|
      def initialize
        @base = 7
        @label = 'before'
      end
      def prepare(n)
        value = n + @base
        @amount = value if n > 1
        [@label, @amount]
      end
      def call(env)
        @label = env['QUERY_STRING'].to_s
        result = prepare(env['PATH_INFO'].to_s.bytesize)
        [200, {}, [result[0], '/', result[1].to_s, '/', @amount.nil?.to_s]]
      end
    RUBY
      stats = manifest.dig('pure_summaries', 'memoized_writes')
      unless stats['residual_resumes'].positive? && stats['disjoint_uses'].positive?
        raise "residual prefix included a later read: #{stats}"
      end
    end
  end

  def self.check_partial_admission
    cases = ['', 'a', 'abc', '沖縄'].map { |path| [path, 'x' + path] }
    # The continuation only updates local registers. Alternate two
    # request inputs with the same domain, keeping the current value.
    calls = 12.times.map { |i| "a#{i} = wrap(#{i.even? ? 'n' : 'm'}) { |x| x + 1 }" }
    StaticRackChecks.compare('partial-repeated-inputs', cases, oracle: :cruby, body: <<~APP) do |manifest|
      def wrap(n)
        base = yield n
        adjusted = base * 3 + 7
        adjusted * 2
      end
      def call(env)
        n = env['PATH_INFO'].bytesize
        m = env['QUERY_STRING'].bytesize
        #{calls.join("\n")}
        [200, {}, [#{12.times.map { |i| "a#{i}.to_s" }.join(', ')}]]
      end
    APP
      stats = manifest.dig('pure_summaries', 'memoized_writes', 'after_effect')
      unless stats['repeated'].positive? && stats['linear'].positive? && stats['hits'].positive?
        raise "expected a reused arithmetic continuation, got #{stats}"
      end
    end

    # The same PC with different integer bounds gives no evidence of reuse.
    StaticRackChecks.compare('partial-distinct-inputs', cases, oracle: :cruby, body: <<~'APP') do |manifest|
      def wrap(n)
        base = yield n
        adjusted = base * 3 + 7
        adjusted * 2
      end
      def call(env)
        n = env['PATH_INFO'].bytesize
        a = wrap(n) { |x| x + 1 }
        b = wrap(n) { |x| x + 4 }
        [200, {}, [a.to_s, '/', b.to_s]]
      end
    APP
      stats = manifest.dig('pure_summaries', 'memoized_writes', 'after_effect')
      unless stats['deferred'].positive? && stats['repeated'].zero? && stats['probe_visits'].zero?
        raise "unrelated inputs triggered a speculative proof, got #{stats}"
      end
    end

    # A write on one arm prevents replay of the join. The receiver's
    # existing @tag must still allow the prefix that only reads @base.
    StaticRackChecks.compare('partial-later-write', cases, oracle: :cruby, body: <<~'APP') do |manifest|
      def initialize
        @base = 7
      end
      def choose(n)
        result = n + @base
        @tag = 'selected' if n > 1
        [result, @tag]
      end
      def call(env)
        @tag = env['QUERY_STRING']
        x = choose(env['PATH_INFO'].bytesize)
        [200, {}, [x[0].to_s, '/', x[1], '/', @tag]]
      end
    APP
      stats = manifest.dig('pure_summaries', 'memoized_writes')
      unless stats['residual_resumes'].positive? && stats['disjoint_uses'].positive?
        raise "a later write blocked the prefix, got #{stats}"
      end
    end

    # A failed probe after yield can exhaust the work budget before
    # the next register transfer. Report the limit without publishing Wasm.
    StaticRackChecks.compare('partial-probe-budget', [], refusal: 'request analysis total budget',
                             environment: { 'CHIBURU_NATIVE_ANALYSIS_TOTAL_BUDGET' => '16' }, body: <<~'APP')
      def change(n)
        v = yield n
        @stored = v.to_s + v.to_s
        @stored
      end
      def call(env)
        v = env['PATH_INFO'].bytesize
        [200, {}, [change(v) { |i| i + 1 }]]
      end
    APP
  end

  def self.check_residual_representations
    cases = ['', 'a', 'ab', 'あ', 'abcd'].map { |path| [path, ''] }
    StaticRackChecks.compare('residual-representations', cases, oracle: :cruby, body: <<~'APP') do |manifest|
      def call(env)
        n = env['PATH_INFO'].bytesize
        @count = n > 1 ? -12 : 4
        text = @count.to_s
        [200, {}, [text, '/', text.bytesize.to_s, '/', text.length.to_s,
                   '/', text.empty?.to_s, '/', (n * 3 - 5).to_s]]
      end
    APP
      raise 'no integer projection' unless manifest.dig('emission_optimization', 'direct_integer_sites').positive?
      raise 'no byte projection' unless manifest.dig('wit_outputs', 'byte_choices').positive?
    end

    StaticRackChecks.compare('residual-string-alias', cases, oracle: :cruby, body: <<~'APP')
      def call(env)
        n = env['PATH_INFO'].bytesize
        number = n > 1 ? -12 : 4
        a = number.to_s
        b = number.to_s
        before = a.bytesize
        same = a.equal?(b)
        alias_of_a = a
        alias_of_a.replace('changed')
        [200, {}, [a, '/', b, '/', before.to_s, '/', a.bytesize.to_s, '/', same.to_s, '/', b.encoding.name]]
      end
    APP

    # The clock supplies an ordered result. Only the decimal components
    # of the formatted string can go directly to the integer formatter.
    clock = [-1, 0, 951_782_400, 1_793_877_600]
    requests = clock.each_index.map { |i| ['x' * i, ''] }
    oracle = ->(env) { Time.at(clock.fetch(env['PATH_INFO'].bytesize)).getutc.strftime('%Y-%m-%dT%H:%M:%S') }
    StaticRackChecks.compare('residual-time-digits', requests, release_adapter: true,
                             timestamps: clock.map { |n| [n] }, oracle: oracle, body: <<~'APP')
      def call(env)
        [200, {}, [Time.now.getutc.strftime('%Y-%m-%dT%H:%M:%S')]]
      end
    APP
  end

  def self.check_native_continuations
    # Two specializations differ in the back edge of an argument graph.
    # A prefix needs only n. The branch must bind the current field paths,
    # and a later read must still distinguish a cycle from a self-link.
    calls = 8.times.map do |i|
      <<~RUBY
        a = Link.new(#{10 - i})
        b = Link.new(#{i - 15})
        a.link(b)
        b.link(#{i.even? ? 'a' : 'b'})
        y#{i} = visitor.run(a, b, key, key.bytesize)
      RUBY
    end
    guards = 12.times.map { |i| "return #{i} if key == 'skip#{i}'" }
    cases = [''].product(['', 'abc', 'abcd', 'skip7', 'とまと'])
    StaticRackChecks.compare('native-continuations', cases, oracle: :cruby, body: <<~APP) do |manifest|
      class Link
        attr_reader :value, :child
        def initialize(value)
          @value = value
        end
        def link(child)
          @child = child
        end
      end
      class Visit
        def run(left, right, key, n)
          delta = n * 3 + 12
          #{guards.join("\n")}
          if n > 3
            result = left.value + delta
          else
            result = left.child.value - delta
          end
          right.child.value + result
        end
      end
      def call(env)
        key = env['QUERY_STRING'].to_s
        visitor = Visit.new
        #{calls.join("\n")}
        [200, {}, [#{8.times.map { |i| "y#{i}.to_s" }.join(', ')}]]
      end
    APP
      native = manifest.dig('pure_summaries', 'memoized_writes', 'after_effect', 'native')
      %w[entries projected hits joins].each do |metric|
        raise "missing native continuation #{metric} in #{native}" unless native.fetch(metric).positive?
      end
    end
  end

  def self.check_flow_continuations
    cases = ['', 'a', 'ab', 'abc'].map { |path| [path, ''] }
    verify = lambda do |name, body, metrics, replies = nil, answers = nil|
      oracle = answers ? ->(env) { answers.fetch(env['PATH_INFO'].bytesize) } : :cruby
      StaticRackChecks.compare("continuation-#{name}", cases, oracle: oracle, body: body,
                               release_adapter: !replies.nil?, timestamps: replies) do |manifest|
        stats = manifest.dig('pure_summaries', 'memoized_writes', 'after_effect')
        metrics.each do |key, minimum|
          raise "#{name}: missing #{key} in #{stats}" unless stats.fetch(key.to_s) >= minimum
        end
      end
    end

    # Each yield reads the value written by the preceding invocation.
    verify.call('yield', <<~'APP', { joins: 2, capture_writes: 2 })
      def visit(n)
        yield n
        yield n + 1
      end
      def sum(n)
        value = n
        visit(n) do |x|
          if x > 1
            value = value + 7
          else
            value = value + 3
          end
        end
        value.to_s
      end
      def call(env)
        n = env['PATH_INFO'].bytesize
        [200, {}, [sum(n), '/', sum(n + 1)]]
      end
    APP

    # The unassigned arm must demand the previous value at the join.
    verify.call('one', <<~'APP', { joins: 1, capture_writes: 1 })
      def visit
        yield
      end
      def call(env)
        n = env['PATH_INFO'].bytesize
        a = n
        visit do
          a = n + 5 if n > 1
          a
        end
        [200, {}, [a.to_s]]
      end
    APP

    # A cached proof must rebind the suspended caller and the clock reply.
    verify.call('repeat', <<~'APP', { hits: 1, capture_writes: 2 }, [[10, 35], [35, 10], [45, 43], [3, 1]], %w[3/7 8/4 9/9 6/6])
      def visit
        yield
      end
      def sample(n)
        value = 0
        visit do
          visit do
            if Time.now.to_i > 20
              value = n + 7
            else
              value = n + 3
            end
          end
        end
        value.to_s
      end
      def call(env)
        n = env['PATH_INFO'].bytesize
        [200, {}, [sample(n), '/', sample(n)]]
      end
    APP

    # Straight-line updates need no conditional to restart evaluation.
    verify.call('linear', <<~'APP', { linear: 1, capture_writes: 1 }, [[10, 2], [30, 1], [3, 29], [10, 42]], %w[19 40 43 65])
      def visit
        yield Time.now.to_i
      end
      def call(env)
        n = env['PATH_INFO'].bytesize
        a = 0
        visit { |x| a = x + n + 7 }
        visit { |x| a = a + x + n }
        [200, {}, [a.to_s]]
      end
    APP

    # Return from a block, normal return and raised errors all run ensure.
    verify.call('unwind', <<~'APP', { joins: 1, capture_writes: 1 }, [['first'], [12], ['third'], []], %w[first/3 ok/4 third/9 early/10])
      def visit
        yield
      end
      def sample(n)
        value = n
        begin
          visit do
            if n > 1
              value = n + 7
            else
              value = n + 3
            end
            return 'early' if n > 2
            Time.now.to_i
          end
          'ok'
        rescue RuntimeError
          $!.message
        ensure
          @result = value
        end
      end
      def call(env)
        result = sample(env['PATH_INFO'].bytesize)
        [200, {}, [result, '/', @result.to_s]]
      end
    APP

    # An error enters rescue with its own exception and then runs ensure.
    verify.call('handlers', <<~'APP', { handlers: 2, joins: 2 }, [['x'], [23], ['y'], [4]], %w[x/3/2 ok/24/2 y/9/4 ok/7/4])
      def sample(n)
        begin
          @value = Time.now.to_i + n
          'ok'
        rescue RuntimeError => e
          if n > 1
            @value = n + 7
          else
            @value = n + 3
          end
          e.message
        ensure
          if n > 1
            @count = 4
          else
            @count = 2
          end
        end
      end
      def call(env)
        result = sample(env['PATH_INFO'].bytesize)
        [200, {}, [result, '/', @value.to_s, '/', @count.to_s]]
      end
    APP

    # A reply returns through two frames before the first fork.
    verify.call('return', <<~'APP', { flow_uses: 1, joins: 1 }, [[10], [35], [45], [3]], %w[3 8 9 6])
      def leaf
        Time.now.to_i
      end
      def parent
        leaf
      end
      def call(env)
        n = env['PATH_INFO'].bytesize
        if parent > 20
          @total = n + 7
        else
          @total = n + 3
        end
        [200, {}, [@total.to_s]]
      end
    APP

    # A dynamic upper bound must converge even for zero or one iteration.
    verify.call('loop', <<~'APP', { loops: 1, joins: 1 })
      def sample(n)
        i = 0
        value = 0
        while i < n
          if i > 1
            value = n + 7
          else
            value = n + 3
          end
          i += 1
        end
        value
      end
      def call(env)
        [200, {}, [sample(env['PATH_INFO'].bytesize).to_s]]
      end
    APP

    # A failed clock read must leave the loop immediately.
    verify.call('loop-error', <<~'APP', { loops: 1, joins: 1 }, [[], ['first'], [10, 'second'], [4, 31, 19]], %w[0 first second 6])
      def sample(n)
        i = 0
        value = 0
        while i < n
          if Time.now.to_i > 20
            value = n + 7
          else
            value = n + 3
          end
          i += 1
        end
        value
      end
      def call(env)
        begin
          value = sample(env['PATH_INFO'].bytesize).to_s
        rescue RuntimeError => e
          value = e.message
        end
        [200, {}, [value]]
      end
    APP

    # A runtime iterator invokes the same block with new operands.
    verify.call('iterator', <<~'APP', { blocks: 1, capture_writes: 1 })
      def call(env)
        sum = 0
        env['PATH_INFO'].split('b').each do |item|
          n = item.bytesize
          if n > 0
            sum = n + 7
          else
            sum = n + 3
          end
        end
        [200, {}, [sum.to_s]]
      end
    APP

    # Hash aliases and later array updates remain on the ordered graph.
    verify.call('array', <<~'APP', { flow_uses: 1, joins: 1 })
      def call(env)
        parts = env['PATH_INFO'].split('b')
        sizes = {}
        alias_map = sizes
        sizes['n'] = parts.length
        n = alias_map['n']
        if n > 1
          @total = n + 7
        else
          @total = n + 3
        end
        parts << @total.to_s
        [200, {}, [parts.join('/'), '/', sizes['n'].to_s]]
      end
    APP
  end

  def self.check_loop_continuations
    cases = [0, 1, 2, 3, 4, 8, 33].map { |n| ['a' * n, ''] }
    # The inner loop returns to the same activation. The third loop
    # starts after the outer one and uses both live outputs.
    StaticRackChecks.compare('continuation-nested-loops', cases, oracle: :cruby, body: <<~'APP')
      def sum(n)
        i = value = 0
        while i < n
          j = 0
          while j < i
            break if j > 4
            value += j + 1
            j += 1
          end
          value += i
          i += 1
        end
        while i > 0
          value += i
          i -= 1
        end
        value
      end
      def call(env)
        [200, {}, [sum(env['PATH_INFO'].bytesize).to_s]]
      end
    APP

    # next and break run ensure exactly once. A rescue can read the
    # pre-raise value even when normal execution overwrites it.
    StaticRackChecks.compare('continuation-loop-handlers', cases, oracle: :cruby, body: <<~'APP')
      def sum(n)
        i = value = 0
        while i < n
          i += 1
          begin
            raise 'bad' if i == 2
            next if i == 3
            break if i == 7
            value += i
          rescue RuntimeError
            value += 10
          ensure
            value += 2
          end
        end
        value
      end
      def call(env)
        [200, {}, [sum(env['PATH_INFO'].bytesize).to_s]]
      end
    APP

    StaticRackChecks.compare('continuation-loop-unwind', cases, oracle: :cruby, body: <<~'APP')
      def sum(n)
        i = value = 0
        while i < n
          i += 1
          begin
            raise 'bad' if i == 3
            value += i
          ensure
            value += 1
          end
        end
        value
      rescue RuntimeError
        value + 12
      end
      def call(env)
        [200, {}, [sum(env['PATH_INFO'].bytesize).to_s]]
      end
    APP

    # No normal latch is ever taken. The loop still has to consume
    # the pending transfer, including the write performed by ensure.
    StaticRackChecks.compare('continuation-ensure-only-backedge', cases, oracle: :cruby, body: <<~'APP')
      def sum(n)
        i = value = 0
        while i < n
          begin
            i += 1
            next
          ensure
            value += i
          end
        end
        value
      end
      def call(env)
        [200, {}, [sum(env['PATH_INFO'].bytesize).to_s]]
      end
    APP

    StaticRackChecks.compare('continuation-loop-identity', cases, oracle: :cruby, body: <<~'APP')
      def sum(n)
        before = [n]
        i = 0
        while i < n
          i += 1
          if i > 2
            selected = before
            break
          end
        end
        while i < n
          i += 1
        end
        selected.equal?(before) ? 1 : 0
      end
      def call(env)
        [200, {}, [sum(env['PATH_INFO'].bytesize).to_s]]
      end
    APP
  end

  def self.check_graph_continuations
    cases = ['', 'a', 'ab', 'abc', 'abcdef', 'あいう'].map { |path| [path, ''] }
    graph = <<~'APP'
      class Box
        attr_accessor :child, :item
      end
      def call(env)
        n = env['PATH_INFO'].bytesize
        a = [n]
        b = [n, n]
        root = Box.new
        node = Box.new
        root.child = node
        node.child = root
        if n < 2
          root.child.item = a
        else
          root.child.item = b
        end
        size = node.item.length
        root.child.child.child.item = nil
        [200, {}, [size.to_s, '/', (n+1).to_s, '/', node.item.nil?.to_s]]
      end
    APP
    StaticRackChecks.compare('continuation-cycle', cases, oracle: :cruby, body: graph, join: 'joined_control_flow_values')
    # Both aliases can outlive the last direct register reference.
    indirect = graph.gsub('root', '@root').gsub('node', '@node')
    StaticRackChecks.compare('continuation-saved-parent', cases, oracle: :cruby,
                             body: indirect, join: 'joined_control_flow_values')
    # A different owner with the same field name is not a kill.
    retained = graph.sub('root.child.child.child.item = nil', 'root.item = nil')
                    .sub('node.item.nil?', 'node.item.equal?(a)')
    StaticRackChecks.compare('continuation-cycle-retained', cases, oracle: :cruby, body: retained)
    collection = graph.sub('if n < 2', "roots = [root]\nif n < 2")
                      .sub('root.child.child.child.item = nil', 'roots[0].child.item = nil')
    StaticRackChecks.compare('continuation-array', cases, oracle: :cruby, body: collection, join: 'joined_control_flow_values')

    # The entry plan does not contain diagnostics for nested bodies.
    shared = lambda do |name, body|
      StaticRackChecks.compare("continuation-#{name}", cases, oracle: :cruby, body: body) do |manifest|
        stats = manifest.fetch('native_admission').fetch('extended_continuation_join')
        raise "#{name}: no sharing in nested body" unless stats.fetch('committed_joins').positive?
        raise "#{name}: replayed separate paths" if stats.fetch('replayed_separate_paths')
        if name == 'recursive' && manifest.fetch('native_recursive_functions').empty?
          raise 'expected a separate recursive function'
        end
      end
    end
    shared.call('recursive', <<~'APP')
      def score(n)
        return '' if n < 1
        a = [n]
        b = [n, n]
        val = n > 2 ? a : b
        len = val.length
        len.to_s + score(n - 1)
      end
      def call(env)
        [200, {}, [score(env['PATH_INFO'].bytesize)]]
      end
    APP
    # A pure map can be reduced to an expression before graph analysis.
    # Keep its result check and exercise the nested join with an observable
    # append, which must run exactly once for each element.
    StaticRackChecks.compare('continuation-map', cases, oracle: :cruby, body: <<~'APP')
      def call(env)
        n = env['PATH_INFO'].bytesize
        text = env['PATH_INFO'].split('b').map do |piece|
          a = [n]
          b = [n, n]
          val = piece.bytesize > 1 ? a : b
          len = val.length
          (len + n).to_s + '/' + (n + 1).to_s
        end
        [200, {}, [text.join(',')]]
      end
    APP
    shared.call('callback', <<~'APP')
      def call(env)
        n = env['PATH_INFO'].bytesize
        text = []
        env['PATH_INFO'].split('b').each do |piece|
          a = [n]
          b = [n, n]
          val = piece.bytesize > 1 ? a : b
          len = val.length
          text << (len + n).to_s + '/' + (n + 1).to_s
        end
        [200, {}, [text.join(',')]]
      end
    APP
    shared.call('loop-cycle', <<~'APP')
      class Box
        attr_accessor :child, :item
      end
      def sum(n)
        i = 0
        value = 0
        while i < n
          i += 1
          root = Box.new
          node = Box.new
          root.child = node
          node.child = root
          if i < 4
            root.child.item = [n]
          else
            root.child.item = [n, n]
          end
          size = node.item.length
          root.child.child.child.item = nil
          value += size
        end
        value
      end
      def call(env)
        [200, {}, [sum(env['PATH_INFO'].bytesize).to_s]]
      end
    APP
    shared.call('loop-arithmetic', <<~'APP')
      def sum(n)
        value = 0
        while n > 0
          if n > 2
            value += 3
          else
            value += 1
          end
          n -= 1
        end
        value
      end
      def call(env)
        [200, {}, [sum(env['PATH_INFO'].bytesize).to_s]]
      end
    APP
    # The caller needs the union of normal exit ranges for subtraction.
    # Only Chiburu overflows here, at its 61-bit Integer boundary.
    expected = lambda do |env|
      n = env['PATH_INFO'].bytesize
      delta = [n, 2].min + [n - 2, 0].max * 3
      delta > 7 ? 'overflow' : delta.to_s
    end
    StaticRackChecks.compare('continuation-loop-overflow', cases, oracle: expected, body: <<~'APP')
      def sum(n)
        value = 1152921504606846968
        while n > 0
          if n > 2
            value += 3
          else
            value += 1
          end
          n -= 1
        end
        value
      end
      def call(env)
        n = env['PATH_INFO'].bytesize
        result = (sum(n) - 1152921504606846968).to_s
        [200, {}, [result]]
      rescue RangeError
        [200, {}, ['overflow']]
      end
    APP

    # Both latches carry i, but the early one replaces the running sum.
    StaticRackChecks.compare('continuation-next', cases, oracle: :cruby, body: <<~'APP')
      def sum(n)
        value = 0
        i = 0
        while i < n
          i += 1
          if i == 2
            value = 8
            next
          end
          value += 3
        end
        value
      end
      def call(env)
        [200, {}, [sum(env['PATH_INFO'].bytesize).to_s]]
      end
    APP
  end

  def self.check_continuation_dependencies
    cases = [['', ''], ['a', ''], ['ab', ''], ['abc', '']]
    StaticRackChecks.compare('overwritten-ivar', cases, oracle: :cruby, join: 'joined_continuation_state', body: <<~'RUBY')
      class Box
        def choose(n, a, b)
          if n < 2
            @item = a
          else
            @item = b
          end
          @item = nil
          @item.nil?.to_s
        end
      end
      def call(env)
        n = env['PATH_INFO'].bytesize
        [200, {}, [Box.new.choose(n, [n], [n, n])]]
      end
    RUBY

    StaticRackChecks.compare('continuation-object-graph', cases, oracle: :cruby, body: <<~'RUBY')
      LABEL = 'tag'.freeze
      def initialize
        @items = [LABEL]
        @lookup = { label: LABEL }
      end
      class Link
        attr_accessor :child, :payload
      end
      def call(env)
        n = env['PATH_INFO'].bytesize
        parent = Link.new
        child = Link.new
        parent.child = child
        child.child = parent
        if n < 2
          child.payload = [@items, @lookup, LABEL]
        else
          child.payload = [@items.dup, @lookup.dup, LABEL.dup]
        end
        values = parent.child.child.child.payload
        values[0] << n if n > 0
        [200, {}, [values[0].equal?(@items).to_s, '/', values[1].equal?(@lookup).to_s,
                   '/', values[2].equal?(LABEL).to_s, '/', values[2].frozen?.to_s,
                   '/', @items.length.to_s, '/', values[1][:label].equal?(LABEL).to_s]]
      end
    RUBY

    StaticRackChecks.compare('continuation-captured-identity', cases, oracle: :cruby, body: <<~'RUBY')
      LABEL = 'snapshot'.freeze
      def observe(n)
        saved = LABEL
        copy = saved.dup
        chosen = nil
        begin
          if n < 2
            chosen = saved
          else
            chosen = copy
          end
          [n].each do |i|
            return 'early' if i == 1
            raise 'stop' if i == 2
          end
          'done'
        rescue RuntimeError => e
          e.message
        ensure
          @path = chosen.equal?(saved).to_s + '/' + chosen.frozen?.to_s
        end
      end
      def call(env)
        text = observe(env['PATH_INFO'].bytesize)
        [200, {}, [text, '/', @path]]
      end
    RUBY

    # The nearest meeting lies beyond the small straight-line probe.
    StaticRackChecks.compare('long-continuation', cases, oracle: :cruby, join: 'joined_control_flow_state', body: <<~RUBY)
      class Box
        def choose(n, a, b)
          if n < 2
            @item = a
            #{Array.new(28, "@item = b\n@item = a").join("\n")}
          else
            @item = b
          end
          @item = nil
          a = n + 1
          b = n + 2
          (a + b).to_s + "/" + (n + 4).to_s + "/" + (n + 5).to_s
        end
      end
      def call(env)
        n = env['PATH_INFO'].bytesize
        [200, {}, [Box.new.choose(n, [n], [n, n])]]
      end
    RUBY

    # The arrays cannot merge. Their lengths can be passed to a shared tail.
    StaticRackChecks.compare('continuation-last-read', cases, oracle: :cruby, join: 'joined_control_flow_values', body: <<~'RUBY')
      def call(env)
        n = env['PATH_INFO'].bytesize
        a = [n]
        b = [n, n]
        if n < 2
          @item = a
        else
          @item = b
        end
        value = @item.length
        @item = nil
        [200, {}, [value.to_s, '/', (n + 3).to_s, '/', (n + 1).to_s]]
      end
    RUBY

    # Both exceptions enter the same clause. A second raise must keep
    # the original object and its class as the implicit cause.
    StaticRackChecks.compare('continuation-rescue-cause', cases, oracle: :cruby, body: <<~'APP')
      def check(n)
        begin
          raise ArgumentError, 'first' if n < 2
          raise RuntimeError, 'second'
        rescue ArgumentError, RuntimeError => original
          begin
            raise 'wrapped'
          rescue RuntimeError => wrapped
            return (wrapped.cause.equal?(original) ? wrapped.cause.class.name : 'wrong')
          end
        end
      end
      def call(env)
        [200, {}, [check(env['PATH_INFO'].bytesize)]]
      end
    APP

    StaticRackChecks.compare('continuation-rescue', cases, oracle: :cruby, join: 'joined_control_flow_state', body: <<~'RUBY')
      def call(env)
        n = env['PATH_INFO'].bytesize
        @item = [n]
        begin
          raise 'stop' if n < 2
        rescue RuntimeError
          @item = [n, n]
        end
        @item = nil
        [200, {}, [(n + 1).to_s, (n + 2).to_s, (n + 3).to_s]]
      end
    RUBY

    expected = ->(env) { "true/#{env.fetch('PATH_INFO').bytesize + 1}" }
    StaticRackChecks.compare('continuation-host-rescue', cases, oracle: expected, release_adapter: true,
                             timestamps: [[42], ['no'], [12], ['stop']], join: 'joined_control_flow_state', body: <<~'RUBY')
      def choose(n)
        begin
          @item = [n]
          Time.now.to_i
        rescue RuntimeError
          @item = [n, n]
        end
        @item = nil
        [@item.nil?.to_s, (n + 1).to_s].join('/')
      end
      def call(env)
        n = env['PATH_INFO'].bytesize
        [200, {}, [choose(n)]]
      end
    RUBY

    # The return edge carries the String pointer with its encoding tag.
    StaticRackChecks.compare('return-encoding-tags', [['/', ''], ['/', '', 'set']],
                             oracle: :cruby, join: 'joined_method_returns', body: <<~'RUBY')
      def make(text)
        value = text.dup
        value
      end
      def choose(flag)
        return make('set'.b) if flag
        return make('none')
      end
      def call(env)
        value = choose(env['HTTP_X_SHIFT'])
        pair = [value, value, 200]
        mode = pair[0].encoding.name
        [200, {}, [mode, ':', pair[1], ':', pair[2].to_s]]
      end
    RUBY
  end

  def self.check_call_path_continuations
    cases = [['', 'q'], ['a', 'x', 'value'], ['abc', 'y', nil, 'alt'],
             ['abcd', 'z', '値', 'y'], ['', '', '', ''], ['f', 'q', 'same', 'same'], ['abc', 'q', 'same', 'same']]

    shared = lambda do |manifest|
      counts = manifest.fetch('continuation_boundary_diagnostics').fetch('counts')
      raise "expected two shared continuations: #{counts}" unless counts.fetch('Joined:joined_continuation_values', 0) >= 2
      raise 'replayed separate paths' if manifest.dig('native_admission', 'extended_continuation_join', 'replayed_separate_paths')
    end

    # Different callees return to one consumer. Mutating the original
    # after the call must also update the selected reference. Two missing
    # fields compare equal even though they came from different lookups.
    StaticRackChecks.compare('call-path-returns', cases, oracle: :cruby, join: 'joined_caller_values', body: <<~'APP')
      def left(env)
        env['HTTP_X_SHIFT']
      end
      def right(env)
        env['HTTP_X_ALT']
      end
      def call(env)
        x = env['HTTP_X_SHIFT']
        y = env['HTTP_X_ALT']
        result = env['PATH_INFO'].bytesize > 1 ? left(env) : right(env)
        text = result.to_s
        x << '!' if x
        y << '?' if y
        [200, {}, [text, '/', text.bytesize.to_s, '/', result.equal?(x).to_s, '/',
                   result.equal?(y).to_s, '/', text.equal?(result).to_s]]
      end
    APP

    # The first read precedes the join that makes the input shared.
    # A subsequent write through either alias must not change that read.
    StaticRackChecks.compare('call-path-earlier-read', cases, oracle: :cruby, body: <<~'APP')
      def call(env)
        left = env['HTTP_X_SHIFT']
        return [200, {}, ['missing']] unless left
        before = left.bytesize
        text = (env['PATH_INFO'].bytesize > 1 ? left : env['HTTP_X_ALT']).to_s
        text << '!' unless text.frozen?
        left << '?'
        [200, {}, [text, '/', before.to_s, '/', left.bytesize.to_s]]
      end
    APP

    # Independent optional calls should meet before the next lookup. The
    # consumer can still distinguish an absent value from a mutable empty String.
    StaticRackChecks.compare('call-path-optional', cases, oracle: :cruby, body: <<~'APP', &shared)
      def call(env)
        a = env['HTTP_X_SHIFT'].to_s
        b = env['HTTP_X_ALT'].to_s
        [200, {}, [a, '/', b, '/', a.frozen?.to_s, '/', b.frozen?.to_s, '/',
                   a.equal?(env['HTTP_X_SHIFT']).to_s, '/', env['HTTP_X_ALT'].equal?(b).to_s]]
      end
    APP

    # Each new call should add one fork, regardless of the preceding results.
    # Exercise every combination so swapped, missing or reused slots are visible.
    keys = Array.new(8) { |i| "HTTP_X_#{i}" }
    requests = (0...2**keys.size).map do |bits|
      keys.each_with_index.with_object({}) do |(key, i), env|
        env[key] = "v#{i}" if bits[i] == 1
      end
    end
    StaticRackChecks.compare('call-path-sequence', requests, oracle: :cruby, body: <<~'APP') do |manifest|
      def call(env)
        a = env['HTTP_X_0'].to_s
        b = env['HTTP_X_1'].to_s
        c = env['HTTP_X_2'].to_s
        d = env['HTTP_X_3'].to_s
        e = env['HTTP_X_4'].to_s
        f = env['HTTP_X_5'].to_s
        g = env['HTTP_X_6'].to_s
        h = env['HTTP_X_7'].to_s
        [200, {}, [a, b, c, d, e, f, g, h]]
      end
    APP
      forks = manifest.fetch('native_admission').fetch('work').fetch('branch_forks')
      raise "duplicated optional calls: #{forks} forks" if forks > keys.size
    end

    # Only one path aliases the two results. Mutating through one result
    # must affect the other on that path, including across ensure.
    StaticRackChecks.compare('call-path-alias', cases, oracle: :cruby, join: 'joined_control_flow_values', body: <<~'APP')
      def left(env)
        env['HTTP_X_SHIFT'].to_s
      end
      def right(env)
        env['HTTP_X_ALT'].to_s
      end
      def call(env)
        if env['PATH_INFO'].bytesize < 2
          a = left(env)
          b = a
        else
          a = right(env)
          b = left(env)
        end
        begin
          a << '!'
          status = 'mutated'
        rescue FrozenError
          status = 'frozen'
        ensure
          tail = b.bytesize
        end
        [200, {}, [status, '/', a, '/', b, '/', tail.to_s, '/', a.equal?(b).to_s]]
      end
    APP

    # One meeting for the optional value and one for the assignment to pair.a.
    StaticRackChecks.compare('call-path-fields', cases, oracle: :cruby, body: <<~'APP', &shared)
      class Pair
        attr_accessor :a, :b
      end
      def call(env)
        pair = Pair.new
        x = env['PATH_INFO']
        y = env['QUERY_STRING'].to_s
        if x.bytesize < 2
          pair.a = x
          pair.b = x
        else
          pair.a = y
          pair.b = x
        end
        pair.a << '!'
        [200, {}, [pair.a, '/', pair.b, '/', x, '/', y, '/', pair.a.equal?(pair.b).to_s]]
      end
    APP
  end

  def self.check_effect_continuations
    # Each call has two independent replies. Reuse the code between events
    # with a different live argument and a different receiver overlay.
    # Repeat the first argument explicitly so reuse does not depend on
    # splitting the second call into separate paths for String and nil.
    limit = 8_640_000_000_000
    clock = {
      '' => [1, 2, 31, 4, 10, 3], 'x' => [35, 7, 5, 9, 27, 1], 'abc' => [13, 1, 22, 2, 32, 5],
      'limits' => [limit, -limit, -limit, limit, 0, -limit]
    }
    expected = lambda do |env|
      n = env['PATH_INFO'].bytesize
      clock.fetch(env['PATH_INFO']).each_slice(2).with_index.map do |(first, second), i|
        size = i == 1 ? env['QUERY_STRING'].bytesize : n
        price = size + (first > 20 ? 7 : 3)
        [first, price, price + second].join('/')
      end.join('|')
    end
    StaticRackChecks.compare('residual-events', clock.keys.map { |path| [path, path + 'x'] }, oracle: expected,
                             release_adapter: true, timestamps: clock.values, body: <<~'RUBY') do |manifest|
      def initialize
        @rate = 7
        @base = 3
      end
      def quote(n)
        @price = n
        first = Time.now.to_i
        if first > 20
          @price = @price + @rate
        else
          @price = @price + @base
        end
        second = Time.now.to_i
        total = @price + second
        first.to_s + '/' + @price.to_s + '/' + total.to_s
      end
      def call(env)
        n = env['PATH_INFO'].bytesize
        a = quote(n)
        b = quote(env['QUERY_STRING'].to_s.bytesize)
        c = quote(n)
        [200, {}, [a, '|', b, '|', c]]
      end
    RUBY
      stats = manifest.dig('pure_summaries', 'memoized_writes', 'after_effect')
      unless stats['uses'] >= 6 && stats['joins'] >= 3 && stats['hits'].positive?
        raise "missing ordered partial evaluation: #{stats}"
      end
    end
  end

  def self.check_effect_projection
    check = lambda do |manifest|
      stats = manifest.dig('pure_summaries', 'memoized_writes', 'after_effect')
      raise "missing projected continuation: #{stats}" unless stats['joins'].positive? && stats['carried'].positive?
      stats
    end

    # env stays live both in a register and in the receiver, without any
    # dependency on its contents between the two clock reads.
    cases = [['', 'z'], ['a', 'xx'], ['abc', 'y']]
    clock = [[1, 4], [25, 2], [40, 7]]
    oracle = ->(env) { { '' => '3//z/4', 'a' => '8/a/xx/2', 'abc' => '10/abc/y/7' }.fetch(env['PATH_INFO']) }
    StaticRackChecks.compare('residual-opaque-env', cases, oracle: oracle, release_adapter: true,
                             timestamps: clock, body: <<~'RUBY', &check)
      def call(env)
        @unrelated = env
        n = env['PATH_INFO'].bytesize
        t = Time.now.to_i
        if t > 20
          @total = n + 7
        else
          @total = n + 3
        end
        later = Time.now.to_i
        [200, {}, [@total.to_s, '/', env['PATH_INFO'], '/', @unrelated['QUERY_STRING'], '/', later.to_s]]
      end
    RUBY

    # Different input shapes share code. Mutating the copied register
    # after the cut must update the current array via its original alias.
    expected = { '' => 'a!/3/4|b!/7/2', 'a' => 'a!/8/2|b!/4/1', 'abc' => 'a!/10/7|b!/10/5' }
    oracle = ->(env) { expected.fetch(env['PATH_INFO']) }
    StaticRackChecks.compare('residual-opaque-reuse', cases, oracle: oracle, release_adapter: true,
                             timestamps: [[1, 4, 40, 2], [25, 2, 5, 1], [40, 7, 25, 5]], body: <<~'RUBY') do |manifest|
      def measure(items, n)
        @items = items
        @total = n
        stamp = Time.now.to_i
        later = items
        if stamp > 20
          @total = n + 7
        else
          @total = n + 3
        end
        last = Time.now.to_i
        later[0] = later[0] + '!'
        @items[0] + '/' + @total.to_s + '/' + last.to_s
      end
      def call(env)
        n = env['PATH_INFO'].bytesize
        a = measure(['a'], n)
        b = measure(['b', env], n)
        [200, {}, [a, '|', b]]
      end
    RUBY
      stats = check.call(manifest)
      raise "different arrays prevented reuse: #{stats}" unless stats['hits'] >= 2
    end

    # Both a reader and an ordinary Ruby method can demand a single
    # nested field while a sibling points into the request environment.
    cases = [['', 'b'], ['aa', 'x'], ['abc', 'y']]
    [
      ['graph', 'attr_reader :weight', { '' => '3/b/4', 'aa' => '9/x/2', 'abc' => '10/y/7' }],
      ['method', 'def weight = @weight + 2', { '' => '5/b/4', 'aa' => '11/x/2', 'abc' => '12/y/7' }]
    ].each do |kind, method, answers|
      oracle = ->(env) { answers.fetch(env['PATH_INFO']) }
      StaticRackChecks.compare("residual-opaque-#{kind}", cases, oracle: oracle, release_adapter: true,
                               timestamps: clock, body: <<~RUBY, &check)
        class Input
          attr_reader :env
          #{method}
          def initialize(env)
            @env = env
            @weight = env['PATH_INFO'].bytesize
          end
        end
        def call(env)
          @input = Input.new(env)
          t = Time.now.to_i
          if t > 20
            @total = @input.weight + 7
          else
            @total = @input.weight + 3
          end
          later = Time.now.to_i
          [200, {}, [@total.to_s, '/', @input.env['QUERY_STRING'], '/', later.to_s]]
        end
      RUBY
    end
  end

  def self.check_effect_checked_arithmetic
    # Two overflow checks, with observable writes between the checks.
    cases = ['', 'a', 'aa', 'aaa', 'aaaa'].map { |path| [path, ''] }
    expected = ->(env) { %w[ok/3 ok/6 error/7 error/8 error/4].fetch(env['PATH_INFO'].bytesize) }
    StaticRackChecks.compare('residual-checked-products', cases, oracle: expected, body: <<~'RUBY') do |manifest|
      def product(n)
        @stage = n
        big = n * 288230376151711744
        if big > 0
          @stage = n + 5
        else
          @stage = n + 3
        end
        @value = big * 2
        'ok'
      rescue RangeError
        'error'
      end
      def call(env)
        result = product(env['PATH_INFO'].bytesize)
        [200, {}, [result, '/', @stage.to_s]]
      end
    RUBY
      stats = manifest.dig('pure_summaries', 'memoized_writes', 'after_effect')
      raise "missing evaluation after integer check: #{stats}" unless stats['joins'].positive?
    end
  end

  def self.check_rescue_after_block
    cases = [['one', ''], ['two', '']]
    StaticRackChecks.compare('rescue-after-block', cases, oracle: :cruby, body: <<~'APP') do |manifest|
      def call(env)
        path = env['PATH_INFO']
        1.times { |i| i + 1 }
        if path == 'one'
          raise ArgumentError, 'first'
        else
          raise ArgumentError, 'second'
        end
      rescue ArgumentError => error
        [200, {}, [error.message, path]]
      end
    APP
      raise 'missing shared rescue entry after block' unless manifest.fetch('merged_handler_arrivals').positive?
    end

    StaticRackChecks.compare('rescue-with-distinct-traces', cases, oracle: :cruby, body: <<~'APP') do |manifest|
      def call(env)
        path = env['PATH_INFO']
        if path == 'one'
          raise ArgumentError, 'first', ['a', 'b']
        else
          raise ArgumentError, 'second', ['c', 'd']
        end
      rescue ArgumentError => error
        [200, {}, [error.message, error.backtrace.first, error.backtrace.last]]
      end
    APP
      raise 'expanded a virtual backtrace on incoming paths' if manifest.fetch('merged_handler_arrivals').positive?
    end
  end

  def self.check_effect_exceptions
    # A failed import unwinds from its own instruction. The handler sees
    # exactly the writes that preceded that call, including joined writes.
    cases = [['', ''], ['a', ''], ['ab', ''], ['abc', '']]
    replies = [['first'], [40, 'second'], [10, 'second'], [40, 23]]
    expected = lambda do |env|
      { '' => 'first/0/1', 'a' => 'second/41/1', 'ab' => 'second/8/1', 'abc' => 'ok/66/1' }.fetch(env['PATH_INFO'])
    end
    StaticRackChecks.compare('residual-event-errors', cases, oracle: expected,
                             release_adapter: true, timestamps: replies, body: <<~'RUBY') do |manifest|
      def initialize
        @count = 0
      end
      def sample(n)
        @value = n
        begin
          first = Time.now.to_i
          if first > 20
            @value = first + n
          else
            @value = first - n
          end
          second = Time.now.to_i
          @value += second
          'ok'
        rescue RuntimeError => error
          error.message
        ensure
          @count += 1
        end
      end
      def call(env)
        result = sample(env['PATH_INFO'].bytesize)
        [200, {}, [result, '/', @value.to_s, '/', @count.to_s]]
      end
    RUBY
      stats = manifest.dig('pure_summaries', 'memoized_writes', 'after_effect')
      raise "missing evaluation inside protected region: #{stats}" unless stats['joins'].positive?
    end
  end

  def self.check_effect_local_aliases
    cases = [['', ''], ['a', ''], ['abc', '']]
    expected = ->(env) { { '' => '6/2/0', 'a' => '36/3/1', 'abc' => '31/3/3' }.fetch(env['PATH_INFO']) }
    StaticRackChecks.compare('residual-local-identity', cases, oracle: expected, release_adapter: true,
                             timestamps: [[6, 2], [35, 3], [28, 3]], body: <<~'RUBY') do |manifest|
      class Box
        attr_reader :amount
        def initialize(n)
          @amount = n
          @link = self
        end
        def update
          first = Time.now.to_i
          if first > 20
            @amount += first
          else
            @amount = first
          end
          second = Time.now.to_i
          @link.amount.to_s + "/" + second.to_s
        end
      end
      def call(env)
        n = env['PATH_INFO'].bytesize
        box = Box.new(n)
        other = Box.new(n)
        result = box.update
        [200, {}, [result, '/', other.amount.to_s]]
      end
    RUBY
      stats = manifest.dig('pure_summaries', 'memoized_writes', 'after_effect')
      raise "missing cyclic receiver update: #{stats}" unless stats['joins'].positive?
    end
  end

  def self.check_residual_host
    # Reply order and count are part of the assertion. Two distinct replies
    # also detect a folded, replayed or duplicated external read.
    times = [[], [41, 42], [71, 79]]
    cases = [['', ''], ['x', ''], ['abc', '']]
    expected = ->(env) { { '' => '1/7', 'x' => '1/8/41/42', 'abc' => '1/10/71/79' }.fetch(env['PATH_INFO']) }
    StaticRackChecks.compare('residual-host', cases, oracle: expected, release_adapter: true,
                             timestamps: times, body: <<~'RUBY') do |manifest|
      def initialize
        @base = 7
        @count = 0
      end
      def sample(n)
        @count += 1
        amount = n + @base
        return amount.to_s if n == 0
        first = Time.now.to_i
        second = Time.now.to_i
        amount.to_s + '/' + first.to_s + '/' + second.to_s
      end
      def call(env)
        result = sample(env['PATH_INFO'].to_s.bytesize)
        [200, {}, [@count.to_s, '/', result]]
      end
    RUBY
      stats = manifest.dig('pure_summaries', 'memoized_writes')
      raise "missing residual Host continuation: #{stats}" unless stats['residual_resumes'].positive?
    end
  end

  # A cache hit requires two actual calls with the same input domain.
  # Optional String conversions may share the second call as part of a
  # continuation instead. Exercise both contracts with the same Ruby code.
  def self.compare_summary_inputs(name, cases, body:, &check)
    required = { 'CHIBURU_BUILD_OPTIONS' => JSON.generate(required_request_fields: %w[PATH_INFO QUERY_STRING]) }
    StaticRackChecks.compare(name, cases, oracle: :cruby, environment: required, body: body, &check)
    StaticRackChecks.compare("#{name}-optional", cases, oracle: :cruby, body: body, join: 'joined_continuation_values')
  end

  def self.check_residual_joins
    # Each diamond must close before the next one. These ten tests exceed
    # the speculation depth even along a single path if suffixes are copied.
    cases = [['', 'abc'], ['x', ''], ['abc', 'xy'], ['海', '🌸'], ['0123456789', '']]
    compare_summary_inputs('residual-sequence', cases, body: <<~'RUBY') do |manifest|
      def initialize
        @base = 7
      end
      def quote(n)
        price = @base
        price += 1 if n > 0
        price += 2 if n > 1
        price += 3 if n > 2
        price += 4 if n > 3
        price += 5 if n > 4
        price += 6 if n > 5
        price += 7 if n > 6
        price += 8 if n > 7
        price += 9 if n > 8
        price += 10 if n > 9
        price * 2
      end
      def call(env)
        a = quote(env['PATH_INFO'].bytesize)
        b = quote(env['QUERY_STRING'].to_s.bytesize)
        [200, {}, [a.to_s, '/', b.to_s]]
      end
    RUBY
      stats = manifest.dig('pure_summaries', 'memoized_writes')
      unless stats['residual_joins'] >= 20 && stats['hits'].positive?
        raise "repeated suffix after a join: #{stats}"
      end
    end

    # The first merge is usable even though the second changes field
    # presence. Neither arm of the failed merge may publish its writes.
    StaticRackChecks.compare('residual-joined-cut', cases, oracle: :cruby, body: <<~'RUBY') do |manifest|
      def initialize
        @base = 7
        @count = 0
      end
      def bulk_price(n)
        n * @base
      end
      def record(n)
        @count += 1
        if n > 1
          @amount = bulk_price(n)
        else
          @amount = @base
        end
        @last = @amount if n > 0
        @amount + @count
      end
      def call(env)
        amount = record(env['PATH_INFO'].bytesize)
        [200, {}, [amount.to_s, '/', @count.to_s, '/', @last.nil?.to_s]]
      end
    RUBY
      stats = manifest.dig('pure_summaries', 'memoized_writes')
      unless stats['residual_joins'].positive? && stats['residual_resumes'].positive?
        raise "lost complete join before a rejected arm: #{stats}"
      end
    end

    times = [[40, 41], [50, 52], [60, 63]]
    expected = ->(env) { { '' => '1/7/8/40/41', 'x' => '1/8/10/50/52', 'abc' => '1/21/23/60/63' }.fetch(env['PATH_INFO']) }
    StaticRackChecks.compare('residual-joined-host', [['', ''], ['x', ''], ['abc', '']],
                             oracle: expected, release_adapter: true, timestamps: times, body: <<~'RUBY') do |manifest|
      def initialize
        @base = 7
        @count = 0
      end
      def sample(n)
        if n > 0
          if n > 1
            @price = n * @base
          else
            @price = n + @base
          end
          delta = 2
        else
          @price = @base
          delta = 1
        end
        @count += 1
        amount = @price + delta
        first = Time.now.to_i
        second = Time.now.to_i
        amount.to_s + '/' + first.to_s + '/' + second.to_s
      end
      def call(env)
        result = sample(env['PATH_INFO'].bytesize)
        [200, {}, [@count.to_s, '/', @price.to_s, '/', result]]
      end
    RUBY
      stats = manifest.dig('pure_summaries', 'memoized_writes')
      unless stats['residual_joins'] >= 2 && stats['residual_resumes'].positive?
        raise "lost joined state before Host: #{stats}"
      end
    end
  end

  def self.check_residual_programs
    cases = [['', 'abc'], ['x', ''], ['abc', 'xy'], ['海', '🌸']]

    compare_summary_inputs('residual-branches', cases, body: <<~'RUBY') do |manifest|
      def initialize
        @base = 7
        @extra = 5
      end
      def quote(n)
        price = @base * n
        if n > 1
          price + @extra
        elsif n == 1
          price
        else
          @base
        end
      end
      def call(env)
        n = env['PATH_INFO'].bytesize
        a = quote(n)
        b = quote(env['QUERY_STRING'].to_s.bytesize)
        @extra = 8
        [200, {}, [a.to_s, '/', b.to_s, '/', quote(n).to_s]]
      end
    RUBY
      stats = manifest.dig('pure_summaries', 'memoized_writes')
      raise "missing residual arms: #{stats}" unless stats['residual_branches'] >= 4 && stats['hits'].positive?
      raise "lost dependencies from an arm: #{stats}" unless stats['context_misses'].positive?
    end

    compare_summary_inputs('residual-allocations', cases, body: <<~'RUBY') do |manifest|
      def initialize
        @base = 4
      end
      def make(n)
        row = []
        row << row
        if n > 1
          row << n + @base
        else
          row << @base
        end
        [row, row]
      end
      def call(env)
        x = make(env['PATH_INFO'].to_s.bytesize)
        y = make(env['QUERY_STRING'].to_s.bytesize)
        x[0] << 12
        [200, {}, [x[1][0][1].to_s, '/', x[1].length.to_s, '/', y[0][1].to_s, '/', y[1].length.to_s]]
      end
    RUBY
      stats = manifest.dig('pure_summaries', 'memoized_writes')
      raise "fresh graph not joined: #{stats}" unless stats['residual_branches'] >= 2 && stats['hits'].positive?
    end

    fields = ->(input) { <<~RUBY }
      def initialize
        @base = 9
      end
      def record(text)
        if text.empty?
          @price = @base
          @sale = false
        else
          @price = text.bytesize + @base
          @sale = true
        end
        @price + 1
      end
      def call(env)
        result = record(#{input})
        [200, {}, [result.to_s, '/', @price.to_s, '/', @sale.to_s]]
      end
    RUBY
    # A borrowed field stays in the caller so its reads remain ordered.
    # An owned copy lets the summary join the two sets of instance writes.
    input = "env['PATH_INFO'].to_s"
    compare_summary_inputs('residual-fields', cases, body: fields.call(input))
    required = { 'CHIBURU_BUILD_OPTIONS' => JSON.generate(required_request_fields: %w[PATH_INFO QUERY_STRING]) }
    StaticRackChecks.compare('residual-fields-owned', cases, oracle: :cruby, environment: required,
                             body: fields.call("#{input}.dup")) do |manifest|
      stats = manifest.dig('pure_summaries', 'memoized_writes')
      raise "missing residual field values: #{stats}" unless stats['residual_branches'].positive? && stats['residual_joins'].positive?
    end

    StaticRackChecks.compare('residual-resume', cases, oracle: :cruby, body: <<~'RUBY') do |manifest|
      def initialize
        @base = 7
        @count = 0
      end
      def total(n)
        @count += 1
        row = [n + @base]
        @saved = row
        raise 'empty' if n == 0
        row << n
        row[0]
      end
      def call(env)
        begin
          value = total(env['PATH_INFO'].bytesize)
        rescue RuntimeError
          value = @saved[0]
        ensure
          @count += 10
        end
        [200, {}, [value.to_s, '/', @count.to_s, '/', @saved.length.to_s]]
      end
    RUBY
      stats = manifest.dig('pure_summaries', 'memoized_writes')
      raise "missing residual continuation: #{stats}" unless stats['residual_resumes'].positive?
    end
  end

  def self.check_partial_evaluation
    cases = [['', 'abc'], ['x', ''], ['abc', 'xy']]
    # The first write is unrelated to any initializer. A different return
    # slot, early return or delegated assignment must not change eligibility.
    StaticRackChecks.compare('partial-initializers', cases, oracle: :cruby, body: <<~'RUBY') do |manifest|
      def direct
        @direct ||= [3]
      end
      def early
        return @early if @early
        @early = [4]
        @early
      end
      def conditional
        unless @conditional
          @conditional = [5]
        end
        @conditional
      end
      def delegated
        install unless @delegated
        @delegated
      end
      def install
        @delegated = [6]
        @other = @delegated
        nil
      end
      def call(env)
        @trace = env['PATH_INFO']
        direct << 'a'
        early << 'b'
        conditional << 'c'
        delegated << 'd'
        [200, {}, [direct.join, early.join, conditional.join, @other.join, @trace]]
      end
    RUBY
      stats = manifest.dig('pure_summaries', 'memoized_writes')
      %w[direct early conditional delegated].each do |name|
        raise "missing #{name} proof: #{stats}" unless stats['methods'].keys.any? { |key| key.end_with?("##{name}") }
      end
      raise 'unrelated write invalidated a proof' unless stats['disjoint_uses'] >= 4
    end

    compare_summary_inputs('partial-price', cases, body: <<~'RUBY') do |manifest|
      class Settings
        attr_accessor :multiplier, :trace
        def initialize
          @multiplier = 4
        end
      end
      def initialize
        @settings = Settings.new
        @alias = @settings
      end
      def rate
        @settings.multiplier * 30
      end
      def price(quantity)
        rate * quantity + 1
      end
      def call(env)
        @alias.trace = 7
        a = price(env['PATH_INFO'].length)
        b = price(env['QUERY_STRING'].to_s.length)
        @alias.multiplier = 2
        c = price(env['PATH_INFO'].length)
        [200, {}, [a.to_s, '/', b.to_s, '/', c.to_s]]
      end
    RUBY
      stats = manifest.dig('pure_summaries', 'memoized_writes')
      raise "missing residual expressions: #{stats}" unless stats['residual_uses'] >= 2 && stats['hits'].positive?
      raise 'changed rate reused' unless stats['context_misses'].positive?
    end

    compare_summary_inputs('partial-fresh-graphs', cases, body: <<~'RUBY') do |manifest|
      def initialize
        @offset = 8
      end
      def make(n)
        ring = [n + @offset]
        ring << ring
        { first: ring, second: ring }
      end
      def call(env)
        a = make(env['PATH_INFO'].length)
        b = make(env['QUERY_STRING'].to_s.length)
        a[:first] << 'x'
        [200, {}, [a[:second][1][0].to_s, '/', b[:first][0].to_s, '/',
                   a[:second].length.to_s, '/', b[:second].length.to_s]]
      end
    RUBY
      stats = manifest.dig('pure_summaries', 'memoized_writes')
      raise "missing fresh allocation replay: #{stats}" unless stats['residual_uses'] >= 2 && stats['hits'].positive?
    end

    compare_summary_inputs('partial-borrow', cases, body: <<~'RUBY') do |manifest|
      class Calculator
        def initialize(rate)
          @rate = rate
          @self = self
        end
        def rate
          @rate
        end
        def price(n)
          @self.rate * n + 1
        end
        def update(n)
          @rate = n
        end
        def expose(n)
          [@self, n]
        end
      end
      def call(env)
        n = env['PATH_INFO'].length
        a = Calculator.new(3)
        b = Calculator.new(3)
        x = a.price(n)
        y = b.price(env['QUERY_STRING'].to_s.length)
        a.expose(n)[0].update(n)
        [200, {}, [x.to_s, '/', y.to_s, '/', a.rate.to_s, '/', b.rate.to_s]]
      end
    RUBY
      stats = manifest.dig('pure_summaries', 'memoized_writes')
      raise "missing borrowed proof: #{stats}" unless stats['residual_uses'] >= 2 && stats['hits'].positive?
      raise 'changed or exposed a borrowed input' if stats['methods'].keys.any? { |key| key.end_with?('#update', '#expose') }
    end

    StaticRackChecks.compare('partial-writes', cases, oracle: :cruby, body: <<~'RUBY') do |manifest|
      def initialize
        @factor = 3
      end
      def prepare(n, flag)
        @snapshot = [n * @factor, flag]
        @other = @snapshot
        n + @factor
      end
      def call(env)
        path = env['PATH_INFO']
        value = prepare(path.length, path.empty?)
        @snapshot << 'end'
        [200, {}, [value.to_s, '/', @other[0].to_s, '/', @other[1].to_s, '/', @other[2]]]
      end
    RUBY
      stats = manifest.dig('pure_summaries', 'memoized_writes')
      raise "missing residual writes: #{stats}" unless stats['residual_uses'].positive?
    end

    # Reading one slot doesn't authorize replay of a copy of the whole object.
    StaticRackChecks.compare('partial-copy', cases, oracle: :cruby, body: <<~'RUBY') do |manifest|
      class Config
        attr_accessor :count
        def initialize
          @name = 1
          @count = 2
        end
        def snapshot
          [@name, dup]
        end
      end
      def initialize
        @config = Config.new
      end
      def call(env)
        first = @config.snapshot
        @config.count = env['PATH_INFO'].length
        second = @config.snapshot
        [200, {}, [first[1].count.to_s, '/', second[1].count.to_s]]
      end
    RUBY
      stats = manifest.dig('pure_summaries', 'memoized_writes')
      raise "whole-object read lost: #{stats}" unless stats['context_misses'].positive?
    end

    # The caller is unchanged. A redefinition in the input-independent
    # prefix invalidates a summary that read the original callee.
    StaticRackChecks.compare('partial-dispatch', [['abc', '']], oracle: :cruby, body: <<~'RUBY')
      def rate
        3
      end
      def snapshot
        [rate]
      end
      def call(env)
        old = snapshot
        self.class.define_method(:rate) { 7 }
        [200, {}, [old[0].to_s, '/', snapshot[0].to_s, '/', env['PATH_INFO']]]
      end
    RUBY

    StaticRackChecks.compare('partial-false-and-exception', cases, oracle: :cruby, body: <<~'RUBY')
      def initialize
        @reads = 0
      end
      def lookup
        return @result if @result
        @reads += 1
        @result = false
      end
      def failing
        @reads += 1
        raise 'stop'
      ensure
        @reads += 10
      end
      def call(env)
        lookup
        lookup
        begin
          failing
        rescue RuntimeError
          [200, {}, [@reads.to_s, '/', lookup.to_s, '/', @reads.to_s]]
        end
      end
    RUBY
  end

  def self.check_read_summaries
    cases = [['', ''], ['x', ''], ['xxxx', ''], ['xxxxxx', '']]
    StaticRackChecks.compare('field-predicates', cases, oracle: :cruby, body: <<~'RUBY') do |manifest|
      class Ticket
        BONUS = [4, 9].freeze
        def initialize(points)
          @points = points
          @rules = {'enabled' => true}
          @items = []
        end
        def points; @points; end
        def window?; points >= 1 && points < 3; end
        def bonus?; BONUS.include?(points); end
        def accepted?; window? || bonus?; end
        def rules; @rules; end
        def items; @items; end
        def active?; rules['enabled'] && !rules['blocked'] && Array === items; end
        def change
          @points = 9
          @rules['blocked'] = true
        end
      end
      class Audited < Ticket
        def points
          @reads = (@reads || 0) + 1
          @points
        end
        def reads; @reads; end
      end
      def call(env)
        n = env['PATH_INFO'].length
        ticket = Ticket.new(n)
        audit = Audited.new(n)
        before = [ticket.accepted?.to_s, ticket.active?.to_s]
        ticket.change
        [200, {}, before + [ticket.accepted?.to_s, ticket.active?.to_s,
                          audit.accepted?.to_s, audit.reads.to_s]]
      end
    RUBY
      raise 'expected a field predicate' unless manifest.dig('pure_summaries', 'read_predicate_hits').positive?
    end

    StaticRackChecks.compare('inherited-empty-iteration', cases, oracle: :cruby, body: <<~'RUBY') do |manifest|
      class Parent
        @lists = {idle: [], busy: ['parent']}
        def self.lists; @lists; end
      end
      class Child < Parent
        @lists = {idle: [], busy: []}
      end
      def initialize
        @root = Child
      end
      def root; @root; end
      def visit(key, node = root, &block)
        visit(key, node.superclass, &block) if node.superclass.respond_to?(:lists)
        node.lists[key].each { |item| @seen << item }
      end
      def call(env)
        @seen = []
        idle = visit(:idle)
        visit(:busy)
        Child.lists[:idle] << env['PATH_INFO']
        visit(:idle)
        length = idle.length
        Child.lists[:idle].pop # The CRuby oracle keeps classes between requests.
        [200, {}, [length.to_s, @seen.join('/')]]
      end
    RUBY
      raise 'expected an empty iteration' unless manifest.dig('pure_summaries', 'empty_iteration_hits').positive?
    end

    StaticRackChecks.compare('string-assignment', cases, oracle: :cruby, body: <<~'RUBY') do |manifest|
      class Ledger
        def initialize
          @entries = {}
          @writes = 0
        end
        def entries
          @writes += 1
          @entries
        end
        def publish(label)
          text = label.dup
          text << '-ok'
          entries['label'] = text
        end
        def report; @entries['label'] + @writes.to_s; end
      end
      def call(env)
        ledger = Ledger.new
        value = ledger.publish('first')
        value << '!' unless env['PATH_INFO'].empty?
        [200, {}, [ledger.report]]
      end
    RUBY
      unless manifest.fetch('native_recursive_functions', []).any? { |f| f['assignment_continuation'] }
        raise 'expected a shared string computation with a source assignment'
      end
    end

    StaticRackChecks.compare('tuple-guard', cases, oracle: :cruby, body: <<~'RUBY') do |manifest|
      def match?(size, text)
        return true if size == 1
        text.respond_to?(:upcase) && text.respond_to?(:missing)
      end
      def call(env)
        path = env['PATH_INFO']
        pair = [path.length, path]
        return [200, {}, ['skip']] unless path.length < 5 && match?(*pair)
        [200, {}, ['match']]
      end
    RUBY
      raise 'expected a shared splat guard' unless manifest.dig('pure_summaries', 'splat_guard_hits').positive?
    end
  end

  def self.check_exception_cause
    cases = %w[one two three].product(['', 'pass']).map { |shift, query| ['a', query, shift] }
    counts = {}
    actions = { wrap: 'raise RuntimeError, "outer"', rethrow: 'raise errors.first', read: 'errors.first.cause.message' }
    actions.each do |mode, action|
      StaticRackChecks.compare("exception-cause-#{mode}", cases, oracle: :cruby, body: <<~RUBY) do |manifest|
        class Handler
          def initialize(env)
            @env = env
          end

          def dispatch(error)
            return 'gone' if @env['PATH_INFO'] == 'gone'
            handle([error])
          end

          def handle(errors)
            path = @env['PATH_INFO'].to_s
            query = @env['QUERY_STRING']
            return errors.first.message if query == 'pass' || path == 'missing'
            #{action}
          end
        end

        def call(env)
          handler = Handler.new(env)
          begin
            begin
              if env['HTTP_X_SHIFT'] == 'one'
                raise TypeError, 'first'
              elsif env['HTTP_X_SHIFT'] == 'two'
                raise RangeError, 'second'
              else
                raise NoMethodError, 'third'
              end
            rescue StandardError
              raise ArgumentError, 'middle'
            end
          rescue ArgumentError => error
            begin
              result = handler.dispatch(error)
            rescue ArgumentError => again
              result = again.equal?(error) ? again.cause.message : 'wrong identity'
            rescue RuntimeError => outer
              inner = outer.cause.cause
              result = inner.is_a?(RangeError) ? 'range' : inner.message
              result = 'wrong identity' unless outer.cause.equal?(error)
            end
          end
          [200, {}, [result]]
        end
      RUBY
        functions = manifest.fetch('native_recursive_functions')
        %w[dispatch handle].each do |name|
          handlers = functions.select { |f| f['entry'].to_s.end_with?("Handler##{name}") }
          counts[[mode, name]] = handlers.size
          raise "expected a native #{name}" if handlers.empty?
          # Reading a cause through [error] can share the body as long
          # as it retains the three possible causes in the input domain.
          if name == 'handle' && mode == :read
            raise 'lost cause alternatives' unless handlers.any? { |f| f['input_partitions'] == 3 }
          end
          kind = name == 'dispatch' ? 'shared_exception' : 'exception_array'
          handlers.each do |function|
            index = function.fetch('arguments').index(kind)
            raise "expected #{kind}" unless index
            expected = mode == :read ? nil : index
            raise "unexpected cause sharing for #{mode}" unless function['forwarded_exception_cause'] == expected
          end
        end
      end
    end
    %i[wrap rethrow].each do |mode|
      raise 'unused cause specialized in dispatch' unless counts[[mode, 'dispatch']] < counts[[:read, 'dispatch']]
      raise 'unused cause specialized in handle' unless counts[[mode, 'handle']] <= counts[[mode, 'dispatch']]
    end
  end

  def self.check_partitioned_inputs
    cases = %w[one two three].product(%w[q pass other])
    actions = {
      read: 'error.message',
      classify: 'error.is_a?(RangeError) ? error.message : false',
      rethrow: 'raise error',
      wrap: 'raise RuntimeError, "wrapped"',
      split: 'raise TypeError, "conditional" if query == "other"; raise error'
    }
    source_body = <<~'RUBY'
      if env['PATH_INFO'] == 'one'
        raise TypeError, 'first'
      elsif env['PATH_INFO'] == 'two'
        raise RangeError, 'second'
      else
        raise ArgumentError, 'third'
      end
    RUBY
    actions.each do |mode, action|
      # Exercise both known singleton inputs and a dynamic status from
      # another native method with its own ordering of the three codes.
      from_call = %i[wrap split].include?(mode)
      StaticRackChecks.compare("partitioned-#{mode}", cases, oracle: :cruby, body: <<~RUBY) do |manifest|
        class Handler
          def initialize(env)
            @env = env
          end

          def source
            env = @env
            #{source_body}
          end

          def handle(errors)
            path = @env['PATH_INFO'].to_s
            query = @env['QUERY_STRING']
            error = errors.first
            return error.message if query == 'pass' || path == 'missing'
            #{action}
          end
        end

        def call(env)
          handler = Handler.new(env)
          begin
            #{from_call ? 'handler.source' : source_body}
          rescue StandardError => error
            begin
              result = handler.handle([error])
            rescue StandardError => again
              result = if again.equal?(error)
                again.class.name + ':' + again.message
              elsif again.cause.equal?(error)
                again.class.name + ':' + again.cause.class.name + ':' + again.cause.message
              else
                'wrong identity'
              end
            end
          end
          [200, {}, [result.to_s]]
        end
      RUBY
        functions = manifest.fetch('native_recursive_functions')
        if from_call
          source = functions.find { |f| f['entry'].to_s.end_with?('Handler#source') }
          raise 'expected a dynamic exception input' unless source && source['exceptions'].size == 3
        end
        handlers = functions.select { |f| f['entry'].to_s.end_with?('Handler#handle') }
        raise 'expected a shared input domain' unless handlers.size.between?(1, 2) &&
          handlers.all? { |f| f['input_partitions'] == 3 }
        case mode
        when :rethrow, :wrap
          raise 'lost logical exception results' unless handlers.all? { |f| f['exceptions'].size == 3 }
          raise 'redundant exception status' unless handlers.all? { |f| f['exception_statuses'] == 1 }
        when :split
          raise 'independent result choice lost' unless handlers.all? do |f|
            f['exceptions'].size == 6 && f['exception_statuses'] == 2
          end
        when :classify
          rows = handlers.filter_map { |f| f['return_partitions'] }.first
          raise 'expected a narrower return for RangeError' unless rows && rows.map(&:last).uniq.size == 2
        end
      end
    end
  end

  def self.check_exception_environment
    cases = %w[one two three].product(['keep', 'replace'])
    StaticRackChecks.compare('exception-environment', cases, oracle: :cruby, body: <<~'RUBY') do |manifest|
      class Reporter
        def initialize(env)
          @env = env
        end

        def save(error)
          @env['app.error'] = error
          @env['PATH_INFO'] == 'one' ? 'one' : error.message
        end
      end

      def call(env)
        reporter = Reporter.new(env)
        begin
          begin
            if env['PATH_INFO'] == 'one'
              raise RangeError, 'range'
            elsif env['PATH_INFO'] == 'two'
              raise TypeError, 'type'
            else
              raise NoMethodError, 'method'
            end
          rescue StandardError
            raise ArgumentError, 'wrapped'
          end
        rescue ArgumentError => error
          reporter.save(error)
          first = env['app.error']
          expected = error
          if env['QUERY_STRING'] == 'replace'
            begin
              raise RuntimeError, 'second'
            rescue RuntimeError => second
              reporter.save(second)
              expected = second
            end
          end
          result = env['app.error']
          text = first.cause.message + '/' + result.cause.message + '/' + result.message
          text = 'wrong identity' unless first.equal?(error) && result.equal?(expected)
        end
        [200, {}, [text]]
      end
    RUBY
      unless manifest.fetch('native_recursive_functions').any? { |f| f['forwarded_exception_stores'] == ['app.error'] }
        raise 'expected the reporter to store the exception parameter'
      end
      raise 'exception replacement restarted the entry' if manifest.dig('native_admission', 'passes') > 3
    end
  end

  def self.check_conditional_exception_store
    cases = %w[one two three].product(%w[save keep raise]).map { |shift, query| ['a', query, shift] }
    counts = {}
    %i[write_only read_before read_cause].each do |mode|
      StaticRackChecks.compare("exception-store-#{mode}", cases, oracle: :cruby, body: <<~RUBY) do |manifest|
        class Reporter
          def initialize(env)
            @env = env
          end

          def save(error)
            #{"return 'already' if @env['app.error']" if mode == :read_before}
            return 'unchanged' if @env['QUERY_STRING'] == 'keep'
            @env['app.error'] = error
            raise error if @env['QUERY_STRING'] == 'raise'
            #{mode == :read_cause ? "@env['app.error'].cause.message" : 'error.message'}
          end
        end

        def call(env)
          reporter = Reporter.new(env)
          begin
            begin
              if env['HTTP_X_SHIFT'] == 'one'
                raise RangeError, 'range'
              elsif env['HTTP_X_SHIFT'] == 'two'
                raise TypeError, 'type'
              else
                raise NoMethodError, 'method'
              end
            rescue StandardError
              raise ArgumentError, 'wrapped'
            end
          rescue ArgumentError => error
            begin
              text = reporter.save(error)
            rescue ArgumentError => caught
              text = caught.equal?(error) ? 'caught' : 'different'
            end
            result = env['app.error']
            if result
              text = text + '/' + result.cause.message
              text = 'wrong object' unless result.equal?(error)
            end
          end
          [200, {}, [text]]
        end
      RUBY
        functions = manifest.fetch('native_recursive_functions').select { |f| f['entry'].to_s.end_with?('Reporter#save') }
        counts[mode] = functions.size
        raise 'missing native reporter' if functions.empty?
        functions.each do |function|
          expected = mode == :write_only ? ['app.error'] : nil
          raise "unexpected exception store for #{mode}" unless function['forwarded_exception_stores'] == expected
        end
      end
    end
    raise 'exception store did not share causes' unless counts[:write_only] < counts[:read_cause]
  end

  def self.check_context_fields
    scenarios = %w[a skip].product(%w[read update other fail stop predicate])
    StaticRackChecks.compare('forwarded-fields', scenarios, oracle: :cruby, body: <<~'APP') do |manifest|
      class Handler
        def initialize(env, value)
          @env = env
          @value = value
        end

        def outer(keep)
          return -1 if @env['PATH_INFO'] == 'skip'
          return -2 if @env['QUERY_STRING'] == 'stop'
          inner(keep)
        rescue ArgumentError
          7
        end

        def inner(keep)
          key = @env['QUERY_STRING'].to_s
          if keep == :read
            return @value if key == 'read'
            return check ? 1 : 2 if key == 'predicate'
          end
          @value = 4
          raise ArgumentError if key == 'fail'
          return @value if key == 'update'
          42
        end

        def check
          @value == 10
        end

        def value
          @value
        end
      end

      def call(env)
        a = Handler.new(env, 10)
        b = Handler.new(env, 20)
        c = Handler.new(env, 30)
        d = Handler.new(env, 40)
        x = a.outer(:read)
        y = b.outer(:read)
        z = c.outer(:write)
        w = d.outer(:write)
        [200, {}, [x.to_s, y.to_s, z.to_s, w.to_s, a.value.to_s, b.value.to_s, c.value.to_s, d.value.to_s, a.check.to_s,
          a.instance_variable_get(:@value).to_s, c.instance_variable_get(:@value).to_s,
          c.instance_variable_defined?(:@value).to_s]]
      end
    APP
      layout = manifest.fetch('emission_optimization').fetch('field_storage')
      %w[scalar_cells addressed_cells omitted_fields].each do |field|
        raise "missing field storage case #{field}" unless layout.fetch(field).positive?
      end
      # Reads distinguish a and b. Only the write to 4 matters for c and d,
      # including when inner raises and outer catches it.
      functions = manifest.fetch('native_recursive_functions')
      %w[inner outer].each do |name|
        count = functions.count { |f| f['entry'].to_s.end_with?("Handler##{name}") }
        raise "missing shared write-only context for #{name}" unless count.between?(1, 3)
      end
    end
  end

  def self.check_ordered_inputs
    scenarios = %w[a skip].product(%w[read update other fail stop predicate])
    # One input straddles the threshold after the store. The other three
    # may share a body while retaining their different values on reads.
    %w[abcd dbca abcdefgh hgfedcba].each do |order|
      values = [201, 409, 411, 503, 420, 430, 440, 450].first(order.size)
      init = order.chars.sort.zip(values).map { |name, n| "#{name} = Handler.new(env, #{n})" }
      calls = order.chars.map { |name| "result_#{name} = #{name}.outer(:read)" }
      results = order.chars.sort.flat_map { |name| ["result_#{name}.to_s", "#{name}.value.to_s"] }
      StaticRackChecks.compare("field-order-#{order}", scenarios, oracle: :cruby, body: <<~APP) do |manifest|
        class Handler
          def initialize(env, value)
            @env = env
            @value = value
          end

          def outer(keep)
            return -1 if @env['PATH_INFO'] == 'skip'
            return -2 if @env['QUERY_STRING'] == 'stop'
            inner(keep)
          rescue ArgumentError
            7
          end

          def inner(keep)
            key = @env['QUERY_STRING'].to_s
            return @value if keep == :read && key == 'read'
            return check ? 1 : 2 if key == 'predicate'
            @value = 500
            raise ArgumentError if key == 'fail'
            return @value if key == 'update'
            42
          end

          def check
            @value >= 400
          end

          def value
            @value
          end
        end

        def call(env)
          #{init.join("\n")}
          #{calls.join("\n")}
          [200, {}, [#{results.join(', ')}, a.check.to_s]]
        end
      APP
        functions = manifest.fetch('native_recursive_functions')
        %w[outer inner].each do |name|
          count = functions.count { |f| f.fetch('entry').end_with?("Handler##{name}") }
          # With seven high values and a common store, two finite sets
          # are necessary even though all comparisons fold the same way.
          expected = order.size == 4 ? 2 : 3
          raise "#{order} #{name} expected #{expected} input groups, got #{count}" unless count == expected
        end
      end
    end
  end

  def self.check_snapshot_dependencies
    # Make the reader large enough to outline. A constant result can still
    # depend on an object that changed between calls.
    branches = 12.times.map { |i| "return #{i} if key == 'skip#{i}'" }
    %w[OTHER SAVED].each do |target|
      cases = %w[next skip3].product(%w[yes no])
      StaticRackChecks.compare("snapshot-#{target}", cases, oracle: :cruby, body: <<~APP) do |manifest|
        class Counter
          def initialize
            @n = 10
          end

          def change(n)
            @n = n
          end

          attr_reader :n
        end
        SAVED = Counter.new
        OTHER = Counter.new

        class Visit
          def initialize(env)
            @env = env
          end

          def run
            key = @env['PATH_INFO'].to_s
            #{branches.join("\n")}
            SAVED.n
          end
        end

        def call(env)
          visit = Visit.new(env)
          x = visit.run
          #{target}.change(20)
          y = visit.run
          #{target}.change(10)
          [200, {}, [x.to_s, '/', y.to_s]]
        end
      APP
        next unless target == 'OTHER'

        bodies = manifest.fetch('native_recursive_functions').count { |f| f['entry'].to_s.end_with?('Visit#run') }
        raise "expected shared snapshot reader, got #{bodies} bodies" unless (1..2).cover?(bodies)
      end
    end
  end

  def self.check_graph_inputs
    # Eight different int values exceed the finite-set capacity. Traversing
    # a cycle must find the original node. Equal roots are a separate shape.
    [%w[01234567 distinct], %w[76543210 distinct], %w[37250614 mixed]].each do |order, mode|
      calls = order.chars.map(&:to_i).map do |i|
        right = mode == 'mixed' && i.odd? ? 'a' : 'b'
        <<~RUBY
          a = Link.new(#{10 + i}, #{i.even?})
          b = Link.new(#{20 + (i * 3 + 1) % 8}, #{i.odd?})
          a.link(b)
          b.link(a)
          y#{i} = visit.run(a, #{right}, key, #{i + 1})
        RUBY
      end
      # Make outlining profitable even after charging for all inputs.
      branches = 12.times.map { |i| "return #{i} if key == 'skip#{i}'" }
      cases = %w[path].product(%w[first second flag other skip7])
      StaticRackChecks.compare("graph-#{order}", cases, oracle: :cruby, body: <<~APP) do |manifest|
        class Link
          attr_reader :value, :flag, :child
          def initialize(value, flag)
            @value = value
            @flag = flag
          end

          def link(other)
            @child = other
          end
        end
        class Visit
          def run(left, right, key, n)
            #{branches.join("\n")}
            return left.child.child.value if key == 'first'
            return right.value if key == 'second'
            return left.flag ? 1 : 0 if key == 'flag'
            left.value + right.value + n
          end
        end
        def call(env)
          key = env['QUERY_STRING'].to_s
          visit = Visit.new
          #{calls.join("\n")}
          [200, {}, [#{8.times.map { |i| "y#{i}.to_s" }.join(', ')}]]
        end
      APP
        functions = manifest.fetch('native_recursive_functions')
        bodies = functions.select { |f| f['entry'].to_s.end_with?('Visit#run') }
        expected = mode == 'mixed' ? 2 : 1
        raise "#{order} expected #{expected} graph groups, got #{bodies.size}" unless bodies.size == expected
        groups = manifest.fetch('native_admission').fetch('graph_partitions')
        raise "#{order} missing graph partition proof" unless groups.sum { |g| g.fetch('groups') } == expected
      end
    end
  end

  def self.check_ordered_blocks
    inputs = ['', 'a', 'a,b,c', '海,,空', 'bad,a', 'a,bad,c', 'a,b,bad', 'a,other,c', 'bad,other'].product([''])

    field_inputs = inputs + %w[skip skip,other other stop a,stop,b].product([''])
    StaticRackChecks.compare('ordered-field-through-alias', field_inputs, oracle: :cruby, body: <<~'APP')
      class Writer
        attr_reader :saved
        def save(value)
          @saved = value
        end
      end
      def call(env)
        writer = Writer.new
        ref = writer
        text = env['PATH_INFO'].to_s.split(',').map { |s| ref.save(s); s }.join
        [200, {}, [text, "/", writer.instance_variable_defined?(:@saved).to_s, "/", writer.saved.to_s]]
      end
    APP

    StaticRackChecks.compare('ordered-saved-receiver', field_inputs, oracle: :cruby, body: <<~'APP')
      def save(s)
        @saved = s
      end
      def call(env)
        ref = self
        text = env['PATH_INFO'].to_s.split(',').map { |s| ref.save(s); s }.join
        [200, {}, [text, "/", @saved.to_s, "/", (defined?(@saved) ? "P" : "A"),
          "/", ref.instance_variable_defined?(:@saved).to_s, "/", ref.instance_variable_get(:@saved).to_s]]
      end
    APP

    StaticRackChecks.compare('ordered-field-snapshots', field_inputs, oracle: :cruby, body: <<~'APP')
      class Writer
        attr_accessor :previous, :current
      end
      def call(env)
        a = Writer.new
        b = a
        values = env["PATH_INFO"].to_s.split(",")
        values.each do |s|
          b.previous = a.current
          a.current = s
        end
        copy = a.dup
        b.current = "replaced"
        [200, {}, [copy.instance_variable_defined?(:@previous).to_s, "/", copy.previous.to_s,
          "/", copy.current.to_s, "/", a.current]]
      end
    APP

    StaticRackChecks.compare('ordered-conditional-field', field_inputs, oracle: :cruby, body: <<~'APP')
      class Writer
        attr_reader :saved
        def save(s)
          @saved = s
        end
      end
      def call(env)
        writer = Writer.new
        ref = writer
        begin
          text = env["PATH_INFO"].to_s.split(",").map do |s|
            begin
              raise ArgumentError, "bad" if s == "bad"
              writer.instance_variable_defined?(:@saved) ? "Y" : "N"
            ensure
              ref.save(s == "other" ? nil : s) unless s == "skip"
            end
          end.join
        rescue ArgumentError
          text = "error"
        end
        [200, {}, [text, "/", writer.instance_variable_defined?(:@saved).to_s, "/", writer.saved.to_s]]
      end
    APP

    StaticRackChecks.compare('ordered-nil-field', field_inputs, oracle: :cruby, body: <<~'APP')
      class Writer
        def save
          @saved = nil
        end
      end
      def call(env)
        writer = Writer.new
        env['PATH_INFO'].to_s.split(',').each { |s| writer.save }
        [200, {}, [writer.instance_variable_defined?(:@saved).to_s]]
      end
    APP

    StaticRackChecks.compare('ordered-break-field', field_inputs, oracle: :cruby, body: <<~'APP')
      class Writer
        attr_reader :saved
        def save(s)
          @saved = s
        end
      end
      def call(env)
        writer = Writer.new
        env['PATH_INFO'].to_s.split(',').each do |s|
          begin
            break if s == "stop"
          ensure
            writer.save(s)
          end
        end
        [200, {}, [writer.instance_variable_defined?(:@saved).to_s, "/", writer.saved.to_s]]
      end
    APP

    StaticRackChecks.compare('ordered-restore-buffer', inputs, oracle: :cruby, body: <<~'APP')
      class Renderer
        attr_reader :buffer, :last
        def initialize
          @buffer = "outer"
          @last = "none"
        end
        def wrap(item)
          prev = @buffer
          @buffer = item
          yield
        ensure
          @last = @buffer
          @buffer = prev
        end
      end
      def call(env)
        fields = env["PATH_INFO"].to_s.split(",")
        r = Renderer.new
        ref = r
        begin
          text = fields.collect do |s|
            r.wrap(s) do
              raise ArgumentError, "bad" if ref.buffer == "bad"
              ref.buffer
            end
          end.join("!")
        rescue ArgumentError
          text = "error"
        end
        [200, {}, [text, "/", r.buffer, "/", r.last]]
      end
    APP

    StaticRackChecks.compare('ordered-ensure-prefix', inputs, oracle: :cruby, body: <<~'APP')
      def call(env)
        fields = env["PATH_INFO"].to_s.split(",")
        last = "start"
        log = []
        ref = log
        begin
          text = fields.map do |s|
            begin
              raise ArgumentError, "after " + last if s == "bad"
              raise TypeError, "other" if s == "other"
              last
            ensure
              last = s
              log << s
            end
          end.join("-")
        rescue ArgumentError => e
          text = "raised/" + e.message
        rescue TypeError => e
          text = "type/" + e.message
        end
        [200, {}, [text, "/", last, "/", ref.join("!")]]
      end
    APP

    StaticRackChecks.compare('ordered-parallel-assignment', inputs, oracle: :cruby, body: <<~'APP')
      def call(env)
        last = "initial"
        prev = "previous"
        text = env["PATH_INFO"].to_s.split(",").map do |s|
          old = prev
          prev = last
          last = s
          old
        end.join("!")
        [200, {}, [text, "/", last, "/", prev]]
      end
    APP

    StaticRackChecks.compare('ordered-each-raise', inputs, oracle: :cruby, body: <<~'APP')
      def call(env)
        fields = env["PATH_INFO"].to_s.split(",")
        last = "start"
        begin
          fields.each do |s|
            begin
              raise ArgumentError, "bad" if s == "bad"
              raise TypeError, "other" if s == "other"
            ensure
              last = s
            end
          end
          text = "ok"
        rescue ArgumentError => e
          text = "argument/" + e.message
        rescue TypeError => e
          text = "type/" + e.message
        end
        [200, {}, [text, "/", last]]
      end
    APP

    StaticRackChecks.compare('ordered-alias-after-map', inputs, oracle: :cruby, body: <<~'APP')
      def call(env)
        fields = env['PATH_INFO'].to_s.split(',')
        initial = 'start'
        last = initial
        items = fields.map { |s| last = s }
        initial << '?'
        last << '!'
        [200, {}, [initial, '/', last, '/', items.join(':'), '/', fields.join('-')]]
      end
    APP

    StaticRackChecks.compare('ordered-string-identity', inputs, oracle: :cruby, body: <<~'APP')
      class Writer
        attr_reader :value
        def write
          @value = "same".dup
        end
      end
      def call(env)
        writer = Writer.new
        initial = writer.write
        n = env["PATH_INFO"].to_s.split(",").map { |s| writer.write }.length
        [200, {}, [n.to_s, "/", initial.equal?(writer.value).to_s]]
      end
    APP

    StaticRackChecks.compare('ordered-integer-state', inputs, oracle: :cruby, body: <<~'APP')
      class Writer
        attr_reader :n
        def initialize
          @n = 0
        end
        def tick
          @n += 1
        end
      end
      def call(env)
        writer = Writer.new
        values = env["PATH_INFO"].to_s.split(",").map { |s| writer.tick }
        [200, {}, [values.join("!"), "/", writer.n.to_s]]
      end
    APP

    StaticRackChecks.compare('ordered-hash-alias', inputs, oracle: :cruby, body: <<~'APP')
      def call(env)
        fields = env["PATH_INFO"].to_s.split(",")
        log = {}
        ref = log
        begin
          text = fields.map do |s|
            log["current"] = s
            raise ArgumentError, "bad" if s == "bad"
            s
          end.join
        rescue ArgumentError
          text = "error"
        end
        [200, {}, [text, "/", ref["current"].to_s]]
      end
    APP
  end

  def self.check_iterator_pipelines
    inputs = [['', ''], ['a,bb,ccc', 'ok'], ['海,空', '沖縄']]
    # Check both the result and whether the optimizer proved the stages
    # independent. The counter can include multiple analysis passes.
    cases = {
      chain: [3, 'a.collect { |s| s.bytesize }.map { |n| n * 2 + 1 }.inject(4) { |t, n| t - n }'],
      local: [2, 'p = a.map { |s| s.bytesize }; p.reduce(0) { |t, n| t + n }'],
      filter: [3, 'a.filter { |s| s.bytesize > 1 }.map(&:bytesize).reduce(0, :+)'],
      dynamic: [3, "x.split(',').map(&:bytesize).select { |n| n > 1 }.reduce(0, :+)"],
      count: [2, "x.split(',').reject(&:empty?).size"],
      array: [2, "x.split(',').map(&:bytesize).map { |n| n + 1 }.first"],
      empty: [2, '[].map(&:bytesize).reduce(7, :+)'],
      encoding: [2, "a = [x.b, y.dup.force_encoding('UTF-8')]; a.map { |s| s.size }.reduce(0, :+)"],
      mutable: [2, "n = a.map(&:bytesize).reduce(1, :+); x << '7'; n"],
      lengths: [2, <<~'RUBY'],
        fields = x.split(',')
        items = fields.map { |s| s.bytesize }
        n = fields.size
        copy = items
        size = copy.length
        empty = items.empty?
        total = items.reduce(0) { |t, i| t + i }
        [total, copy.size, n, size, empty].join('/')
      RUBY
      # These maps must retain their generation-time values. Exercise the
      # item interval proof independently of map/fold fusion.
      stored: [0, <<~'RUBY'],
        items = x.split(',').map { |s| s.bytesize }
        n = x.bytesize
        items.reduce(0) { |t, i| t + i } + n
      RUBY
      filtered: [0, <<~'RUBY'],
        items = x.split(',').select { |s| s.bytesize > 1 }
        n = items.length
        items.reduce(0) { |t, s| t + s.bytesize } + n
      RUBY
      overflow: [0, '[1, 2].map { |v| v }.reduce(1152921504606846975, :+)'],
      alias: [0, 'p = a.map(&:bytesize); b = p; total = p.reduce(0, :+); b[1] + total'],
      captured: [0, 'p = a.map(&:bytesize); p.reduce(0) { |t, n| t + p[0] }'],
      write: [0, 'd = 2; a.map(&:bytesize).reduce(d = 9) { |t, n| t + n + d }'],
      break: [0, 'a.map(&:bytesize).reduce(0) { |t, n| break 13 if n > 1; t + n }'],
      exception: [0, "a.map { |s| raise 'unused' if s.empty?; s.bytesize }.size rescue -1"],
      effects: [0, <<~'RUBY']
        log = ''
        t = a.map { |s| log << 'm'; s.bytesize }.reduce(0) { |t, n| log << 'r'; t + n }
        log + t.to_s
      RUBY
    }
    cases.each do |name, (minimum, expression)|
      body = <<~RUBY
        def call(env)
          x = env['PATH_INFO'].to_s
          y = env['QUERY_STRING'].to_s
          a = [x, y, 'ab']
          result = begin
            #{expression}
          end
          [200, {}, [result.to_s]]
        end
      RUBY
      StaticRackChecks.compare("iterator-pipeline-#{name}", inputs, oracle: :cruby, body: body) do |manifest|
        stages = manifest.fetch('pure_summaries').fetch('local_effects').fetch('fused_stages')
        expected = minimum.zero? ? stages.zero? : stages >= minimum
        raise "#{name} unexpectedly fused #{stages} stages" unless expected
      end
    end
  end

  def self.check_live_instances
    cases = [['', ''], ['a', 'a'], ['a,b', 'b'], ['a,b', 'a'], ['a,b', 'z'],
             ['x,x,y', 'x'], ['海,星', '海'], [(['a'] * 257).join(','), 'a']]
    definitions = <<~'APP'
      class Post
        attr_reader :slug, :title
        def initialize(s)
          @slug = s
          @title = s
        end
        def rename(t)
          @title = t
        end
      end
    APP
    # A single column suffices until an assignment replaces just one
    # reference. The last match wins even among rows with identical values.
    StaticRackChecks.compare('retained-row', cases, oracle: :cruby, body: definitions + <<~'APP')
      def select_post(posts, key)
        found = nil
        posts.each { |p| found = p if p.slug == key }
        found
      end
      def call(env)
        posts = env['PATH_INFO'].to_s.split(',').map { |s| Post.new(s) }
        chosen = select_post(posts, env['QUERY_STRING'].to_s)
        chosen.rename('new') if chosen
        text = posts.map { |p| p.equal?(chosen) ? p.slug + ':' + p.title : p.title }.join('/')
        [200, {}, [text]]
      end
    APP
    StaticRackChecks.compare('retained-projection', cases, oracle: :cruby, body: definitions + <<~'APP')
      def find(posts, key)
        posts.each { |p| return p if p.slug == key }
        nil
      end
      def call(env)
        posts = env['PATH_INFO'].to_s.split(',').map { |s| Post.new(s) }
        chosen = find(posts, env['QUERY_STRING'].to_s)
        aliases = posts.map { |p| chosen || p }
        aliases.each { |p| p.rename('new') }
        [200, {}, [posts.map { |p| p.title }.join('/')]]
      end
    APP
    StaticRackChecks.compare('retained-break', cases, oracle: :cruby, body: definitions + <<~'APP')
      def call(env)
        posts = env['PATH_INFO'].to_s.split(',').map { |s| Post.new(s) }
        key = env['QUERY_STRING'].to_s
        match = posts.each { |p| break p if p.slug == key }
        match.rename('new') unless match.equal?(posts)
        [200, {}, [posts.map { |p| p.title }.join('/')]]
      end
    APP
    StaticRackChecks.compare('retained-incompatible', cases, oracle: :cruby,
                             refusal: 'instance write escapes the represented field domain',
                             body: definitions + <<~'APP')
      def call(env)
        posts = env['PATH_INFO'].to_s.split(',').map { |s| Post.new(s) }
        posts.each { |p| p.rename(42) }
        [200, {}, [posts.map { |p| p.title.to_s }.join('/')]]
      end
    APP
    # An earlier read is a snapshot. The object itself remains shared.
    StaticRackChecks.compare('retained-index', cases, oracle: :cruby, body: definitions + <<~'APP')
      def call(env)
        posts = env['PATH_INFO'].to_s.split(',').map { |s| Post.new(s) }
        key = env['QUERY_STRING'].to_s
        first = posts.first
        if first
          old = first.title
          first.rename('before')
        end
        posts.each { |p| p.rename('after') if p.slug == key }
        text = first ? old + '|' + first.title + '|' + posts.first.equal?(first).to_s : 'none'
        [200, {}, [text]]
      end
    APP
    StaticRackChecks.compare('retained-cycle', cases, oracle: :cruby, body: <<~'APP')
      class Parent
        attr_reader :child
        def initialize(text)
          @child = Child.new(self, text)
        end
      end
      class Child
        attr_reader :parent, :title
        def initialize(parent, text)
          @parent = parent
          @title = text
        end
        def rename(title)
          @title = title
        end
      end
      def call(env)
        rows = env['PATH_INFO'].to_s.split(',').map { |s| Parent.new(s) }
        previous = current = nil
        rows.each { |p| previous = current; current = p.child }
        previous.rename('new') if previous
        text = rows.map do |p|
          p.child.parent.equal?(p) && !p.equal?(p.child) ? p.child.title : 'wrong'
        end.join('/')
        [200, {}, [text]]
      end
    APP
  end

  def self.check_object_pipelines
    # Same byte sequences, distinct identities. Include an empty runtime
    # array, a short field and a multibyte field in the request set.
    inputs = [['', ''], ['a,bb,ccc', 'ok'], ['海,空', '沖縄'], ['single', ''], ['a,a', 'ok']]
    definitions = <<~'APP'
      class Element
        attr_reader :item
        def initialize(item)
          @item = item
        end
        def width
          @item.bytesize
        end
        def replace(value)
          @item = value
        end
      end
      class Stats
        attr_reader :total, :count
        def initialize(total, count)
          @total = total
          @count = count
        end
        def add(width)
          @total += width
          @count += 1
          self
        end
      end
      class Other < Element
        def width
          super + 2
        end
      end
      class Ring
        attr_reader :item, :link
        def initialize(item)
          @item = item
          @link = self
        end
      end
    APP
    cases = {
      dead_reads: <<~'APP',
        c = fields.map { |s| Element.new(s) }
        size = c.size
        unused = c[0]
        also_unused = unused
        other = c[2]
        c.reduce(0) { |t, o| t + o.width } + size
      APP
      size_after: <<~'APP',
        c = fields.map { |s| Element.new(s) }
        sum = c.reduce(0) { |t, o| t + o.width }
        sum + c.length
      APP
      dispatch: 'a.map(&:width).reduce(0, :+)',
      heterogeneous: "[1, 'ok', Element.new(x)].map { |v| Element.new(v) }.map(&:item)[2].width",
      frozen: 'b.map { |s| Element.new(s).freeze }.map { |o| o }.first.frozen?',
      cycle: <<~'APP',
        c = b.map { |s| Ring.new(s) }.map(&:link)
        c[0].equal?(c[0].link) && !c[0].equal?(c[1])
      APP
      retained: <<~'APP',
        c = b.map { |s| Element.new(s) }.map { |o| Element.new(o) }
        c[0].item.replace('hi')
        [c[0].equal?(c[1]), c[0].item.item, c[1].item.item].join('/')
      APP
      alias: <<~'APP',
        c = a.map { |o| Element.new(o) }.map(&:item)
        c[0].replace('changed')
        [c[0].equal?(a[0]), a[0].item].join('/')
      APP
      fixed_fold: <<~'APP',
        seed = Element.new(0)
        a.map(&:width).reduce(seed) { |t, w| Element.new(t.item + w) }.item
      APP
      dynamic: <<~'APP',
        fields.map { |s| Element.new(s) }.select { |o| o.width > 1 }.reduce(0) { |t, o| t + o.width }
      APP
      conditional: <<~'APP',
        fields.map { |s| s.bytesize > 2 ? Element.new('ok') : Element.new(s) }.map(&:width).reduce(0, :+)
      APP
      local_write: <<~'APP',
        fields.map { |s| Element.new(s) }.map { |o| o.replace(o.width); o.item }.reduce(0, :+)
      APP
      runtime_fold: <<~'APP',
        seed = Element.new(0)
        fields.map { |s| Element.new(s) }.reduce(seed) { |t, o| Element.new(t.item + o.width) }.item
      APP
      mutable_fold: <<~'APP',
        seed = Element.new(0)
        fields.map { |s| Element.new(s) }.reduce(seed) { |t, o| t.replace(t.item + o.width); t }.item
      APP
      retained_rows: <<~'APP',
        c = fields.map { |s| Element.new(s) }.map { |o| Element.new(o) }
        if (e = c.first)
          e.item.replace('changed')
          [c[0].item.item, e.equal?(c.last), c.last.item.item].join('/')
        else
          'empty'
        end
      APP
      fresh_stats: <<~'APP',
        seed = Stats.new(1, 0)
        holder = Element.new(seed)
        q = fields.map { |s| Element.new(s) }.select { |e| e.width > 2 }.reduce(seed) do |t, e|
          Stats.new(t.total + e.width, t.count + 1)
        end
        q.add(7)
        [q.total, q.count, q.equal?(holder.item), holder.item.total, seed.count].join('/')
      APP
      mutated_stats: <<~'APP',
        seed = Stats.new(1, 0)
        q = fields.map { |s| Element.new(s) }.reduce(seed) { |t, e| t.add(e.width) }
        q.add(7)
        [q.total, q.count, q.equal?(seed), seed.total, seed.count].join('/')
      APP
      parallel_fields: <<~'APP',
        seed = Stats.new(1, 0)
        q = fields.map { |s| Element.new(s) }.reduce(seed) do |t, e|
          Stats.new(t.total + e.width, t.count + (t.total > 4 ? 1 : 0))
        end
        [q.total, q.count, q.equal?(seed)].join('/')
      APP
      replacement_field: <<~'APP',
        seed = Stats.new(0, 0)
        q = fields.map { |s| Element.new(s) }.reduce(seed) do |t, e|
          Stats.new(t.total + e.width, e.width)
        end
        [q.total, q.count, q.equal?(seed)].join('/')
      APP
      text_field: <<~'APP',
        seed = Stats.new(0, '')
        q = fields.map { |s| Element.new(s) }.reduce(seed) do |t, e|
          Stats.new(t.total + 1, e.item)
        end
        [q.total, q.count, q.equal?(seed)].join('/')
      APP
      reject_all: <<~'APP',
        seed = Stats.new(1, 0)
        q = fields.map { |s| Element.new(s) }.reject { |o| true }.reduce(seed) { |t, o| t.add(o.width) }
        [q.total, q.count, q.equal?(seed)].join('/')
      APP
      captured_seed: <<~'APP',
        seed = Element.new(5)
        q = fields.map { |s| Element.new(s) }.reduce(seed) do |t, e|
          Element.new(t.item + e.width + seed.item)
        end
        [q.item, seed.item, seed.equal?(q)].join('/')
      APP
      first_identity: <<~'APP',
        seed = Element.new(3)
        q = fields.map { |s| Element.new(s) }.reduce(seed) do |t, e|
          Element.new(t.item + (seed.equal?(t) ? 7 : 1))
        end
        [q.item, seed.item, seed.equal?(q)].join('/')
      APP
      aggregate: 'fields.map { |s| {val: [s, s.bytesize]} }.map { |obj| obj[:val][1] }.reduce(0, :+)',
      outer_write: <<~'APP',
        a.map { |o| Element.new(o) }.map { |o| o.item.replace('xx'); o.item.width }.reduce(0, :+)
        a[0].item
      APP
      escape: <<~'APP'
        list = []
        b.map { |s| e = Element.new(s); list << e; e }.map(&:item)
        list[1].item
      APP
    }
    # Direct folds and arrays that remain observable between sends must
    # work independently of the optimization for dead intermediate arrays.
    visible = {
      adjacent: <<~'APP',
        c = fields.map { |s| Element.new(s) }
        alias_of_c = c
        i = y.bytesize - 2
        left = c[i - 1]
        item = c[i]
        right = alias_of_c[i + 1]
        left.replace('left') if left
        right.replace('right') if right
        total = c.reduce(0) { |t, e| t + e.width }
        [left.equal?(right), left && left.item, item && item.item, total].join('/')
      APP
      adjacent_walk: <<~'APP',
        c = fields.map { |s| Element.new(s) }
        total = 0
        c.each_index do |i|
          following = c[i + 1]
          total += c[i - 1].width + c[i].width + (following ? following.width : 0)
        end
        total
      APP
      adjacent_deltas: <<~'APP',
        c = fields.map { |s| Element.new(s.bytesize) }
        copy = c
        total = 0
        c.each_index do |i|
          following = copy[i + 1]
          total += following.item - c[i].item if following
        end
        total
      APP
      adjacent_columns: <<~'APP',
        c = fields.map { |s| Stats.new(s.bytesize, s.bytesize + 1) }
        total = 0
        c.each_index do |i|
          total += c[i - 1].count + c[i].total
        end
        total
      APP
      adjacent_equality: <<~'APP',
        c = fields.map { |s| Element.new(s) }
        total = 0
        c.each_index do |i|
          item = c[i]
          following = c[i + 1]
          total += 1 if following && item.item == following.item
        end
        total
      APP
      walk_after_update: <<~'APP',
        c = fields.map { |s| Element.new(s) }
        head = c.first
        head.replace('changed') if head
        total = 0
        c.each_index do |i|
          total += c[i].width + c[i - 1].width
        end
        total
      APP
      shifted_update: <<~'APP',
        c = fields.map { |s| Element.new(s) }
        copy = c
        edit = c[y.bytesize - 2]
        edit.replace('changed') if edit
        total = 0
        c.each_index do |i|
          before = copy[i - 2]
          following = c[i + 1]
          total += (before ? before.width : 0) + (following ? following.width : 0)
        end
        total
      APP
      shifted_identity: <<~'APP',
        c = fields.map { |s| Element.new(s) }
        edit = c[y.bytesize - 2]
        total = 0
        c.each_index do |i|
          total += c[i - 1].equal?(edit) ? 1 : c[i].width
        end
        total
      APP
      scan_final: <<~'APP',
        c = fields.map { |s| s.bytesize }
        copy = c
        c.each_index do |i|
          c[i] += copy[i - 1] if i > 0
        end
        copy.last
      APP
      scan_full: <<~'APP',
        c = fields.map { |s| s.bytesize }
        c.each_index do |i|
          c[i] = c[i] + c[i - 1]
        end
        [c.last, c.join('/')].join(':')
      APP
      scan_rows: <<~'APP',
        c = fields.map { |s| Element.new(s.bytesize) }
        copy = c
        c.each_index do |i|
          c[i].replace(c[i].item + copy[i - 1].item) if i > 0
        end
        [copy.last && copy.last.item, c.map(&:item).join('/')].join(':')
      APP
      scan_window: <<~'APP',
        c = fields.map { |s| s.bytesize }
        c.each_index do |i|
          c[i] = c[i] + (c[i - 3] || 0) - (c[i + 2] || 0)
        end
        c.last
      APP
      scan_split_limit: <<~'APP',
        c = x.split(',', 257).map { |s| s.bytesize }
        c.each_index { |i| c[i] += c[i - 1] }
        [c[0], c[128], c[-2], c.last].join('/')
      APP
      scan_split_empty: <<~'APP',
        c = x.split(',', -1).map { |s| s.bytesize }
        c.each_index { |i| c[i] += (c[i - y.bytesize] || 7) }
        c.join('/')
      APP
      scan_split_shared: <<~'APP',
        c = fields.map { |s| s.bytesize }
        c.each_index { |i| c[i] += (c[i - 3] || 0) }
        [c.last, fields.join('/')].join(':')
      APP
      scan_multiple_distances: <<~'APP',
        c = fields.map { |s| s.bytesize }
        c.each_index do |i|
          near = c[i - 2] || 0
          far = c[i - 5] || 0
          c[i] += (near < far ? far : near)
        end
        [c[0], c[-3], c.last].join('/')
      APP
      scan_positions: <<~'APP',
        c = fields.map { |s| s.bytesize }
        c.each_index { |i| c[i] += (c[i - 3] || 0) }
        [c[0], c[1], c[-3], c.last, c[1_000_000], c[-1_000_000]].join(':')
      APP
      scan_sparse_rows: <<~'APP',
        c = fields.map { |s| Element.new(s.bytesize) }
        c.each_index do |i|
          previous = c[i - 2]
          c[i].replace(previous.item + 1) if previous
        end
        left = c[1]
        right = c[-2]
        left.replace(77) if left
        [left.equal?(right), left && left.item, right && right.item].join('/')
      APP
      scan_window_full: <<~'APP',
        c = fields.map { |s| Element.new(s.bytesize) }
        copy = c
        c.each_index do |i|
          other = copy[i - 3]
          c[i].replace(c[i].item + (other ? other.item : 0))
        end
        copy.map(&:item).join('/')
      APP
      scan_guarded: <<~'APP',
        c = fields.map { |s| s.bytesize }
        c.each_index do |i|
          c[i] += c[i - 2] if i >= 2
          c[i] += c[i + 2] if i + 2 < c.size
        end
        c.join('/')
      APP
      scan_variable: <<~'APP',
        k = y.bytesize
        c = fields.map { |s| s.bytesize }
        c.each_index do |i|
          other = c[i - k]
          c[i] += other if other
        end
        c.join('/')
      APP
      scan_scalar_same_iteration: <<~'APP',
        c = fields.map { |s| s.bytesize }
        c.each_index do |i|
          c[i] += 1
          c[i] = (c[i - 3] || c[i - 1]) + 2
        end
        c.join('/')
      APP
      scan_wrapped: <<~'APP',
        c = fields.map { |s| Element.new(s.bytesize) }
        c.each_index do |i|
          c[i].replace(c[i].item + 1)
          previous = c[i - 3]
          c[i].replace(previous.item + 2) if previous
        end
        c.map(&:item).join('/')
      APP
      scan_window_identity: <<~'APP',
        c = fields.map { |s| Element.new(s) }
        c.each_index do |i|
          left = c[i - 2]
          right = c[i + 1]
          c[i].replace(left && left.equal?(right) ? 'same' : 'other')
        end
        c.map(&:item).join('/')
      APP
      scan_window_capture: <<~'APP',
        c = fields.map { |s| Element.new(s.bytesize) }
        total = 0
        c.each_index do |i|
          previous = c[i - 3]
          total += previous.item if previous
          c[i].replace(c[i].item + 1)
        end
        total
      APP
      scan_window_strings: <<~'APP',
        c = fields.map { |s| Element.new(s) }
        c.each_index do |i|
          left = c[i - 2]
          right = c[i + 1]
          c[i].replace((left ? left.item : '-') + (right ? right.item : '!'))
        end
        c.map(&:item).join('/')
      APP
      scan_singleton: <<~'APP',
        c = fields.map { |s| Element.new(s.bytesize) }
        c.each_index do |i|
          c[i].replace(c[i].item + 1)
          c[i].replace(c[i - 1].item + 2)
        end
        c.map(&:item).join('/')
      APP
      scan_capture: <<~'APP',
        c = fields.map { |s| Element.new(s) }
        total = 0
        c.each_index do |i|
          c[i].replace('changed')
          total += c[i].width
        end
        total
      APP
      scan_previous_feeds_capture: <<~'APP',
        c = fields.map { |s| Element.new(s.bytesize) }
        total = 0
        c.each_index do |i|
          total += 1 if c[i - 1].item == 7
          c[i].replace(7)
        end
        total
      APP
      scan_capture_feeds_column: <<~'APP',
        c = fields.map { |s| Element.new(s) }
        counter = 0
        c.each_index do |i|
          c[i].replace(counter > 0 ? 'later' : 'first')
          counter += 1
        end
        c.map(&:item).join('/')
      APP
      scan_capture_and_rows: <<~'APP',
        c = fields.map { |s| Element.new(s) }
        copy = c
        total = 0
        result = c.each_index do |i|
          c[i].replace('changed')
          total += c[i].width
        end
        [total, result.equal?(copy), copy.map(&:item).join('/')].join(':')
      APP
      scan_before_mutation: <<~'APP',
        c = fields.map { |s| Element.new(s) }
        total = 0
        c.each_index do |i|
          total += c[i].width
          c[i].replace(c[i].item + '!')
        end
        first = fields.first
        first.clear if first
        [total, c.map(&:item).join('/')].join(':')
      APP
      scan_saved_widths: <<~'APP',
        c = fields.map { |s| Element.new(s.bytesize) }
        first = fields.first
        first.clear if first
        c.each_index do |i|
          c[i].replace(c[i].item + c[i - 1].item) if i > 0
        end
        c.last && c.last.item
      APP
      scan_chain: <<~'APP',
        c = fields.map { |s| s.bytesize }
        c.each_index { |i| c[i] = c[i] + 1 }
        c.each_index { |i| c[i] += c[i - 1] if i > 0 }
        c.last ? c.last + 7 : -1
      APP
      computed_column: <<~'APP',
        c = fields.map { |s| Element.new(s.bytesize) }
        e = c.first
        e.replace(9) if e
        c.reduce(0) { |t, o| t + o.item }
      APP
      conditional_escape: <<~'APP',
        c = fields.map { |s| Element.new(s) }
        copy = c
        if y == 'ok'
          e = copy.first
          e.replace('changed') if e
        end
        c.reduce(0) { |t, o| t + o.width } + copy.size
      APP
      source_version: <<~'APP',
        c = fields.map { |s| Element.new(s) }
        fields.map! { |s| 'replaced' }
        c.reduce(0) { |t, o| t + o.width } + fields.size
      APP
      opposite_ends: <<~'APP',
        c = fields.map { |s| Element.new(s) }
        first = c[0]
        last = c[-1]
        first.replace('changed') if first
        [first.equal?(last), last && last.item, c.reduce(0) { |t, o| t + o.width }].join('/')
      APP
      indexed_update: <<~'APP',
        c = fields.map { |s| Element.new(s) }
        e = c[0]
        e.replace('hi') if e
        f = c[1]
        f.replace('world') if f
        [e.equal?(f), c.reduce(0) { |t, o| t + o.width }].join('/')
      APP
      direct_fold: <<~'APP',
        seed = Stats.new(1, 0)
        q = fields.reduce(seed) { |t, s| Stats.new(t.total + s.bytesize, t.count + 1) }
        [q.total, q.count, seed.equal?(q)].join('/')
      APP
      retained_fold: <<~'APP',
        c = fields.map { |s| Element.new(s) }
        seed = Stats.new(0, 0)
        q = c.reduce(seed) { |t, e| t.add(e.width) }
        [c.size, q.total, q.count, q.equal?(seed)].join('/')
      APP
      observed_fold: <<~'APP',
        c = fields.map { |s| Element.new(s) }
        seed = Stats.new(0, 0)
        first = c.first
        first.replace('hi') if first
        q = c.reduce(seed) { |t, e| t.add(e.width) }
        [c.size, q.total, q.count, q.equal?(seed)].join('/')
      APP
      observed_identity: <<~'APP',
        c = fields.map { |s| Element.new(s) }
        seed = Stats.new(1, 0)
        first = c.first
        q = c.reduce(seed) do |t, e|
          Stats.new(t.total + (e.equal?(first) ? 42 : e.width), t.count + 1)
        end
        [c.size, q.total, q.count, q.equal?(seed)].join('/')
      APP
      shared_leaf: <<~'APP',
        c = fields.map { |s| text = s + 'a'; Stats.new(text, text) }
        e = c.first
        e && [e.total.equal?(e.count), e.total, e.count].join('/')
      APP
      shared_child: <<~'APP',
        c = fields.map { |s| child = Element.new(s); Stats.new(child, child) }
        if (e = c.first)
          e.total.replace('ok')
          [e.total.equal?(e.count), e.count.item].join('/')
        end
      APP
      frozen_row: <<~'APP',
        c = fields.map { |s| Element.new(s).freeze }
        e = c.first
        e && e.frozen?
      APP
      indexed: <<~'APP',
        c = fields.map { |s| Element.new(s) }
        alias_of_c = c
        if (e = c[y.bytesize - 1])
          e.replace('changed')
          [alias_of_c[0].item, c.last.item, c.at(-1).item].join('/')
        else
          'missing'
        end
      APP
      cyclic_element: <<~'APP',
        c = fields.map { |s| Ring.new(s) }
        e = c.first
        e && [e.equal?(e.link), e.link.item, c.size].join('/')
      APP
      identical_rows: <<~'APP',
        c = fields.map { |s| Element.new(1) }
        e = c.first
        e.replace(5) if e
        c.reduce(0) { |t, o| t + o.item }
      APP
      observed_map: <<~'APP',
        c = fields.map { |s| Element.new(s) }
        e = c.first
        e.replace('ok') if e
        c.map(&:width).reduce(0, :+)
      APP
      observed_alias: <<~'APP',
        c = fields.map { |s| Element.new(s) }
        e = c.first
        c.reduce(0) { |t, o| t + (o.equal?(e) ? 7 : o.width) }
      APP
    }
    cases.merge(visible).each do |name, expression|
      body = definitions + <<~RUBY
        def call(env)
          x = env['PATH_INFO'].to_s
          y = env['QUERY_STRING'].to_s
          b = [x, y, 'ab']
          a = [Element.new(x), Other.new(y), Element.new('ab')]
          fields = x.split(',')
          result = begin
            #{expression}
          end
          [200, {}, [result.to_s]]
        end
      RUBY
      samples = if name.to_s.start_with?('scan_split_') || name == :scan_window
        # Cross both sides of every extension, including a short final
        # reservation. Empty fields and out-of-bounds reads differ.
        runs = [127, 128, 129, 255, 256, 257, 513].map { |n| (['海'] * n).join(',') }
        (['', ',', ',,', 'a', 'a,bb', 'a,b,c', 'a,bb,ccc,沖縄', 'a,b,c,d,e,f,g,h,i',
          ',a,,沖縄,,', ',' * 258, ',' * 512 + 'b'] + runs).product(['', 'q', 'ok', 'abc', 'abcd', 'q' * 12])
      elsif name.to_s.start_with?('scan_')
        ['', 'a', 'a,bb', 'a,b,c', 'a,bb,ccc,沖縄', 'a,b,c,d,e,f,g,h,i'].product(['', 'q', 'ok', 'abc', 'abcd', 'q' * 12])
      elsif %i[adjacent shifted_update shifted_identity].include?(name)
        ['', 'a', 'a,a', 'a,b,c', 'a,bb,ccc,沖縄'].product(['', 'q', 'ok', 'abc', 'abcd'])
      else
        inputs
      end
      StaticRackChecks.compare("object-pipeline-#{name}", samples, oracle: :cruby, body: body) do |manifest|
        stages = manifest.fetch('pure_summaries').fetch('local_effects').fetch('fused_stages')
        expected = !visible.key?(name) && !%i[outer_write escape].include?(name)
        raise "#{name} unexpectedly fused #{stages} stages" unless expected == stages.positive?
      end
    end
    # A write through a different position cannot be discarded at the back edge.
    StaticRackChecks.compare('scan-write-previous', [], refusal: 'writes caller state', body: definitions + <<~'APP')
      def call(env)
        list = env['PATH_INFO'].to_s.split(',').map { |s| Element.new(s) }
        list.each_index { |i| list[i - 1].replace('changed') }
        [200, {}, [list.map(&:item).join('/')]]
      end
    APP
    StaticRackChecks.compare('scan-write-future', [], refusal: 'writes caller state', body: definitions + <<~'APP')
      def call(env)
        list = env['PATH_INFO'].to_s.split(',').map { |s| Element.new(s) }
        list.each_index do |i|
          future = list[i + 2]
          future.replace('changed') if future
        end
        [200, {}, [list.map(&:item).join('/')]]
      end
    APP
    StaticRackChecks.compare('scan-mixed-tags', [], refusal: 'Encoding::CompatibilityError', body: definitions + <<~'APP')
      def call(env)
        list = env['PATH_INFO'].to_s.split(',').map { |s| Element.new(s) }
        list.each_index do |i|
          left = list[i - 2]
          list[i].replace(left ? left.item + list[i].item : '沖')
        end
        [200, {}, [list.map(&:item).join('/')]]
      end
    APP
    StaticRackChecks.compare('scan-multiple-priors', [], refusal: 'unproven scan recurrence', body: <<~'APP')
      def call(env)
        list = env['PATH_INFO'].to_s.split(',').map { |s| s.bytesize }
        list.each_index { |i| list[i] = list[i - 2] + list[i - 1] if i >= 2 }
        [200, {}, [list.last.to_s]]
      end
    APP
    StaticRackChecks.compare('scan-unbounded', [], refusal: 'unproven scan recurrence', body: <<~'APP')
      def call(env)
        list = env['PATH_INFO'].to_s.split(',').map { |s| s.bytesize }
        list.each_index { |i| list[i] = list[i - 1] + list[i - 1] if i > 0 }
        [200, {}, [list.last.to_s]]
      end
    APP
  end

  def self.check_effect_intervals
    source = <<~'APP'
      class Packet
        attr_reader :items, :status, :saved, :index
        def initialize(items, status)
          @items = items
          @status = status
          @index = {}
        end
        def enabled?
          status >= 200 && status < 300
        end
        def pack
          if enabled?
            @saved = items.map(&:bytesize).reduce(0, :+).to_s
            @index[:size] = @saved
          end
          [status, @saved, @index]
        end
        def change(other)
          @status = 400
          @saved = other.enabled? ? 'yes' : 'no'
        end
        def run(table, value)
          @saved = [value]
          table.delete('missing')
          yield @saved
          @items = [@saved, value]
          @index = {first: @items}
        end
      end
      def call(env)
        x = env['PATH_INFO'].to_s
        y = env['QUERY_STRING'].to_s
        packet = Packet.new([x, y], 201)
        empty = Packet.new([], 200).pack
        first = packet.pack
        second = packet.pack
        first[1] << '!'
        same = second[1] == second[2][:size] && first[1] != second[1]
        a = packet.change(packet)
        b = packet.change(Packet.new([], 205))
        table = {}
        packet.run(table, x) { |list| list << y }
        previous = packet.index[:first]
        table['missing'] = nil
        packet.run(table, y) { |list| list << x }
        ok = packet.items.equal?(packet.index[:first]) && !table.key?('missing')
        [200, {}, ["#{same}/#{empty[1]}/#{first[1]}/#{a}/#{b}/#{previous[0][1]}/#{packet.items[0][1]}/#{ok}"]]
      end
    APP
    %w[all hash,writer].each do |mode|
      StaticRackChecks.compare("effect-interval-#{mode.tr(',', '-')}", %w[left right].product(%w[one two]),
                               oracle: :cruby, body: source, environment: { 'CHIBURU_SOURCE_LEAF_RESULTS' => mode }) do |manifest|
        stats = manifest.fetch('pure_summaries').fetch('local_effects')
        if mode == 'all'
          %w[intervals absent_deletes reductions predicates].each do |field|
            raise "missing #{field} in #{stats}" unless stats.fetch(field).positive?
          end
        elsif stats.values.any?(&:positive?)
          raise 'disabled effect interval was applied'
        end
      end
    end

    # Removing an element from a copy changes the copy and every alias
    # of it. The original array keeps the same references and length.
    StaticRackChecks.compare('effect-array-interval', %w[left right].product(%w[one two]), oracle: :cruby, body: <<~'APP') do |manifest|
      class Slice
        def split(source)
          copy = source.dup
          other = copy
          first = copy.shift
          yield first
          last = other.pop
          [first, last, copy, other]
        end
        def take(items)
          items.shift
        rescue FrozenError
          'frozen'
        end
      end
      def call(env)
        x = env['PATH_INFO'].to_s
        y = env['QUERY_STRING'].to_s
        input = [[x], y, x].freeze
        cut = Slice.new
        parts = cut.split(input) { |a| a << y }
        alias_ok = parts[0].equal?(input[0]) && parts[2].equal?(parts[3])
        [200, {}, ["#{alias_ok}/#{input.size}/#{input[0][1]}/#{parts[1]}/#{parts[2].length}/#{cut.take(input)}"]]
      end
    APP
      stats = manifest.fetch('pure_summaries').fetch('local_effects')
      raise "array effects missing #{stats}" unless stats.fetch('array_copies').positive? && stats.fetch('array_edits').positive?
    end

    # Invalidation through an alias, frozen misses and overrides all need
    # their original call sites. The write before an exception must survive.
    StaticRackChecks.compare('effect-interval-barriers', %w[left right].product(%w[one two]), oracle: :cruby, body: <<~'APP')
      class Bag
        attr_reader :seen
        def discard(a, b, x)
          a['token'] = x
          @seen = b.delete('token')
        end
        def update(table, x)
          @seen = [x]
          table.delete('absent')
          @seen = ['after']
        rescue FrozenError
          @seen << 'frozen'
        end
      end
      class Special < Hash
        def delete(key)
          'custom'
        end
      end
      def call(env)
        x = env['PATH_INFO'].to_s
        bag = Bag.new
        table = {}
        value = bag.discard(table, table, x)
        custom = bag.discard({}, Special.new, x)
        bag.update({}.freeze, x)
        absent = table.delete('absent') { |key| key }
        [200, {}, ["#{value}/#{custom}/#{table.empty?}/#{bag.seen[0]}/#{bag.seen[1]}/#{absent}"]]
      end
    APP

    # The call can edit a different object or this very receiver.
    # The value flowing to y must be read after the possible write.
    source = <<~'APP'
      class Point
        attr_accessor :x, :y, :z
        def compute(other, input)
          self.x = 1
          result = yield(other, input)
          self.y = self.x + 1
          self.z = result
          [@x, @y, @z]
        end
      end
      def call(env)
        text = env['PATH_INFO'].to_s
        a = Point.new
        b = Point.new
        u = a.compute(b, text) { |target, x| target.x = 6; x }
        v = a.compute(a, text) { |target, x| target.x = 9; x }
        [200, {}, ["#{u[0]}:#{u[1]}:#{u[2]}/#{v[0]}:#{v[1]}:#{v[2]}/#{b.x}"]]
      end
    APP
    %w[all hash,writer].each do |mode|
      StaticRackChecks.compare("effect-resume-#{mode.tr(',', '-')}", %w[left right].product(%w[one two]),
                               oracle: :cruby, body: source, environment: { 'CHIBURU_SOURCE_LEAF_RESULTS' => mode }) do |manifest|
        stats = manifest.fetch('pure_summaries').fetch('local_effects')
        raise "missing resumed operation #{stats}" if mode == 'all' && stats.fetch('integer_ops') < 2
      end
    end

    # Guard failure after a long prefix. The fallback changes the same
    # object, and the following assignment depends on its new value.
    increments = Array.new(24, '@x = @x + 1').join("\n")
    StaticRackChecks.compare('effect-prefix', %w[left right].product(%w[one two]), oracle: :cruby, body: <<~APP) do |manifest|
      class Counter
        def run(input)
          @x = 0
          #{increments}
          change
          @x = @x + 1
          [input, @x]
        end
        def change
          @x = @x + 5
        end
      end
      def call(env)
        values = Counter.new.run(env['PATH_INFO'].to_s)
        [200, {}, [values[0], values[1].to_s]]
      end
    APP
      stats = manifest.fetch('pure_summaries').fetch('local_effects')
      raise "expected a long interval #{stats}" unless stats.fetch('interval_instructions') > 16 &&
        stats.fetch('integer_ops') >= 24 && stats.fetch('prefixes').positive?
    end
  end

  def self.check_local_effects
    # Old fields and aliases must refer to the objects from this invocation.
    builder = <<~'APP'
      class Envelope
        attr_reader :items, :other, :link, :name, :old
        def initialize(name, extra = [])
          @name = name.dup.freeze
          @items = [name, extra]
          @other = @items
          @link = self
        end
        def replace(value)
          @old = @items
          @items = [value, @old]
          @other = @items
          @items
        end
      end
      def call(env)
        path = env['PATH_INFO'].to_s
        key = env['QUERY_STRING'].to_s
        a = Envelope.new(path)
        b = Envelope.new(key)
        a.items[1] << 'tag'
        same = a.other.equal?(a.items) && a.link.equal?(a)
        items = a.replace(key)
        ok = a.other.equal?(items) && a.old.equal?(items[1]) && b.items[1].empty?
        [200, {}, ["#{same}/#{ok}/#{a.name}/#{a.name.frozen?}/#{a.old[1][0]}/#{b.name}/#{a.items[0]}"]]
      end
    APP

    # Pick known arms first. The following request-dependent test still
    # needs a split and must keep the stored and returned Array identical.
    conditional = <<~'APP'
      class Package
        attr_reader :before, :picked
        def initialize(first = nil)
          @memo = first
        end
        def get(input)
          @memo ||= {'items' => [input]}
        end
        def pick(test, left, right)
          @before = @picked
          if test
            @picked = [left]
          else
            @picked = [right]
          end
          @picked
        end
      end
      def call(env)
        x = env['PATH_INFO'].to_s
        y = env['QUERY_STRING'].to_s
        a = Package.new
        b = Package.new(false)
        one = a.get(x)
        two = a.get(y)
        three = b.get(y)
        one['items'] << 'after'
        l = a.pick(true, x, y)
        r = a.pick(false, x, y)
        branch = b.pick(x == 'left', x, y)
        [200, {}, ["#{one.equal?(two)}/#{two['items'].size}/#{three['items'].size}/#{a.before.equal?(l)}/#{r[0]}/#{branch[0]}"]]
      end
    APP

    # Constructor arguments, return values and accessors may all designate
    # the same object. A second call must get a disjoint graph.
    nested = <<~'APP'
      class Entry
        attr_reader :owner, :items, :prior
        def initialize(owner, items, keep = true)
          @owner = owner
          @items = items
          @prior = keep ? items : nil
        end
        def items=(value)
          @items = value
        end
      end
      class Book
        attr_reader :entry, :last, :copy
        def initialize(text)
          @entry = Entry.new(self, [text])
          @copy = @entry.items
        end
        def change(left, right, item)
          left.items = [item, left.items]
          @last = right.items
          @last
        end
      end
      def call(env)
        x = env['PATH_INFO'].to_s
        y = env['QUERY_STRING'].to_s
        a = Book.new(x)
        b = Book.new(y)
        first = a.change(a.entry, a.entry, y)
        other = b.change(a.entry, b.entry, x)
        ok = a.entry.owner.equal?(a) && a.copy.equal?(first[1]) && a.entry.prior.equal?(a.copy)
        ok &&= a.last.equal?(first) && other.equal?(b.copy) && !b.copy.equal?(a.copy)
        [200, {}, ["#{ok}/#{a.entry.items[0]}/#{first[0]}/#{other[0]}/#{a.copy[0]}"]]
      end
    APP

    indexed = <<~'APP'
      class Index
        attr_reader :table, :seen
        def initialize
          @table = {}
          @table[:base] = ['start']
          @seen = @table[:base]
        end
        def update(table, key, item)
          table[key] = [item, @seen]
          @seen = @table[key]
        end
        def store(key, item)
          @table[key] = item
        end
        def read(key)
          @table[key]
        end
        def pair(value)
          @items = [value]
        end
      end
      def call(env)
        x = env['PATH_INFO'].to_s
        y = env['QUERY_STRING'].to_s
        a = Index.new
        b = Index.new
        first = a.store(:a, a.pair(x))
        before = a.read(:a)
        b.store('s', y)
        a.store(:a, y)
        updated = a.update(a.table, :base, x)
        b.update(a.table, :base, y)
        same = updated.equal?(a.seen) && b.seen.equal?(b.table[:base])
        [200, {}, ["#{same}/#{updated[0]}/#{a.table[:base][0]}/#{first.equal?(before)}/#{before[0]}/#{a.read(:a)}/#{b.read('s')}/#{b.read(:a).nil?}"]]
      end
    APP

    { 'builder' => builder, 'conditional' => conditional, 'nested' => nested, 'indexed' => indexed }.each do |name, source|
      work = {}
      %w[all hash,writer].each do |mode|
        cases = %w[left right].product(%w[one two])
        StaticRackChecks.compare("local-#{name}-#{mode.tr(',', '-')}", cases, oracle: :cruby, body: source,
                                 environment: { 'CHIBURU_SOURCE_LEAF_RESULTS' => mode }) do |manifest|
          work[mode] = manifest.fetch('native_admission').fetch('work')
          stats = manifest.fetch('pure_summaries').fetch('local_effects')
          if mode == 'all'
            %w[initializers methods field_writes fresh_values].each do |key|
              raise "missing #{key} in #{name}" unless stats.fetch(key).positive?
            end
            if name == 'nested'
              raise "missing nested allocation or accessors #{stats}" unless stats.fetch('nested_instances').positive? &&
                                                                         stats.fetch('accessors') > stats.fetch('nested_instances')
            elsif name == 'indexed'
              raise "missing hash effects #{stats}" unless stats.fetch('hash_reads').positive? && stats.fetch('hash_writes').positive?
            end
            raise 'missing guarded updates' if name == 'conditional' && stats.fetch('conditional').zero?
          elsif stats.values.any?(&:positive?)
            raise 'unexpected local effects when disabled'
          end
        end
      end
      optimized = work.fetch('all')
      baseline = work.fetch('hash,writer')
      raise 'local effects saved no work' unless optimized.fetch('instruction_visits') < baseline.fetch('instruction_visits')
      raise 'extra speculative branch' if optimized.fetch('branch_forks') > baseline.fetch('branch_forks')
    end

    # A failed nested proof must discard the staged prefix. In particular,
    # the rescue must see exactly the writes preceding the frozen store.
    StaticRackChecks.compare('local-effects-guards', %w[left right].product(%w[one two]), oracle: :cruby, body: <<~'APP')
      class Factory
        def self.new(value)
          [value, 'custom']
        end
      end
      class Hook
        attr_reader :item
        def item=(value)
          @item = ['hook', value]
        end
      end
      class Ledger
        attr_reader :first, :old, :item
        def initialize
          @first = ['original']
        end
        def item=(value)
          @item = value
        end
        def assign(target, x)
          @old = @first
          @first = [x]
          target.item = @first
          @item = target.item
        end
        def make(x)
          @first = Factory.new(x)
        end
        def store(table, value)
          @old = @first
          @first = [value]
          table[:last] = @first
        end
        def read(table, key)
          table[key]
        end
      end
      def call(env)
        x = env['PATH_INFO'].to_s
        y = env['QUERY_STRING'].to_s
        a = Ledger.new
        a.assign(Hook.new, x)
        b = Ledger.new
        b.make(y)
        c = Ledger.new
        d = Ledger.new
        begin
          c.assign(Ledger.new.freeze, x)
        rescue FrozenError
          begin
            d.store({}.freeze, y)
          rescue FrozenError
            missing = a.read(Hash.new('absent'), :missing)
            return [200, {}, ["#{a.item[0]}/#{b.first[1]}/#{c.old[0]}/#{c.first[0]}/#{d.old[0]}/#{d.first[0]}/#{missing}"]]
          end
        end
        [500, {}, ['failed']]
      end
    APP

    # A user-defined dup and a frozen destination require ordinary dispatch.
    StaticRackChecks.compare('local-effects-fallback', %w[left right].product(%w[one two]), oracle: :cruby, body: <<~'APP')
      class CopyHook
        def dup
          'my own'
        end
      end
      class Parcel
        attr_reader :a, :b
        def initialize(text)
          @a = text.dup.freeze
          @b = @a
        end
        def assign(x)
          @a = x
          @b = @a
        end
      end
      def call(env)
        a = Parcel.new(CopyHook.new)
        source = env['PATH_INFO'].to_s.dup
        b = Parcel.new(source)
        source.replace('changed')
        b.freeze
        begin
          b.assign('ignored')
        rescue FrozenError
          return [200, {}, ["#{a.a}/#{b.b}/#{a.b.frozen?}/#{source}/#{b.a.equal?(b.b)}"]]
        end
        [500, {}, ['failed']]
      end
    APP
  end

  def self.check_caller_retries
    # The child writes through the current environment before returning
    # or raising. The parent discovers additional fields after that call.
    # Keep the child above the retry cache's retention threshold even
    # when both optional inputs join before the loop.
    cases = %w[short another].product(%w[zero length write raise other])
    body = <<~'RUBY'
      class Worker
        def initialize(env)
          @env = env
        end

        def compute
          key = @env['QUERY_STRING'].to_s
          n = @env['PATH_INFO'].to_s.size
          last = 0
          200.times do |i|
            last = i + 2
          end
          @env['seen'] = key
          raise ArgumentError, 'bad' if key == 'raise'
          return 0 if key == 'zero'
          return n if key == 'length'
          last
        end
      end

      class Report
        def initialize(env)
          @env = env
          @a = 1
          @b = 2
          @c = 3
        end

        def run
          n = Worker.new(@env).compute
          return -1 if @a == @b || @c == 0
          return 4 if @env['seen'] == 'write'
          n
        rescue ArgumentError
          @env['seen'] == 'raise' ? -7 : -8
        end
      end

      def call(env)
        [200, {}, [Report.new(env).run.to_s]]
      end
    RUBY
    visits = {}
    %w[1 0].each do |mode|
      StaticRackChecks.compare("caller-retry-#{mode}", cases, oracle: :cruby, body: body,
                               environment: { 'CHIBURU_STATIC_NATIVE_REUSE' => mode }) do |manifest|
        admission = manifest.fetch('native_admission')
        visits[mode] = admission.fetch('work').fetch('instruction_visits')
        retries = admission.fetch('work_attempts').filter_map { |attempt| attempt['caller_retry'] }
        if mode == '1'
          raise 'child group never reused' unless retries.any? { |r| r.fetch('hits').positive? && r.fetch('recorded_visits').positive? }
        elsif !retries.empty?
          raise 'disabled native reuse retained a child group'
        end
      end
    end
    raise 'unchanged child was solved again' unless visits.fetch('1') < visits.fetch('0')
  end

  def self.check_dependency_graph
    # Both siblings are expensive enough to be retained. The second also
    # calls the first, and the parent discovers more fields after both.
    cases = %w[short another].product(%w[zero three other])
    StaticRackChecks.compare('retry-siblings', cases, oracle: :cruby, body: <<~'RUBY') do |manifest|
      class Helper
        def initialize(env)
          @env = env
        end

        def compute
          key = @env['QUERY_STRING'].to_s
          n = @env['PATH_INFO'].to_s.size
          70.times do |i|
            y = i + 2
            z = y + 3
          end
          return 0 if key == 'zero'
          return n if key == 'other'
          8
        end
      end

      class Worker
        def initialize(env)
          @env = env
        end

        def compute
          key = @env['QUERY_STRING'].to_s
          70.times do |i|
            y = i + 2
            z = y + 3
          end
          return Helper.new(@env).compute if key == 'three'
          8
        end
      end

      class Report
        def initialize(env)
          @env = env
          @p = 1
          @q = 2
          @r = 3
        end

        def run
          a = Helper.new(@env).compute
          n = Worker.new(@env).compute
          return -1 if @p == @q || @r == 0
          return 33 if a == 0
          n
        end
      end

      def call(env)
        [200, {}, [Report.new(env).run.to_s]]
      end
    RUBY
      attempts = manifest.fetch('native_admission').fetch('work_attempts')
      raise 'only the first sibling was reused' unless attempts.any? { |a| a.dig('caller_retry', 'later_hits').to_i.positive? }
    end

    # An empty provisional result can become a return or an exception.
    # Run the same cycle with the worklist and with full iteration.
    cases = ['', 'q', 'ab', 'abc', 'abcd', 'abcd1234'].product([''])
    %w[1 0].each do |mode|
      StaticRackChecks.compare("recursive-dependencies-#{mode}", cases, oracle: :cruby,
                               environment: { 'CHIBURU_STATIC_NATIVE_REUSE' => mode }, body: <<~'RUBY') do |manifest|
        def even(text)
          return 'a' if text.empty?
          odd(text.byteslice(1, text.bytesize - 1))
        end

        def odd(text)
          raise ArgumentError, 'odd' if text.empty?
          even(text.byteslice(1, text.bytesize - 1))
        end

        def call(env)
          text = env['PATH_INFO'].to_s.b
          [200, {}, [even(text)]]
        rescue ArgumentError => error
          [422, {}, [error.message]]
        end
      RUBY
        reuse = manifest.fetch('native_body_reuse')
        if mode == '1'
          raise 'missing recursive dependencies' unless reuse.fetch('dependency_edges').positive? &&
            reuse.fetch('changed_summaries').positive?
        elsif reuse.fetch('dependency_edges').positive?
          raise 'unexpected dependency reuse in full iteration'
        end
      end
    end
  end

  # The even/odd cycle forces another pass after tail and walk converge.
  # walk first returns true or raises, then its self-edge also admits false.
  # Both changes must reach the caller before we emit a fresh body.
  def self.check_recursive_restarts
    cases = ['', 'q', 'xx', 'abc', 'abcd'].product(['', 'a', 'two', 'four'])
    visits = {}
    %w[1 0].each do |mode|
      StaticRackChecks.compare("recursive-restart-#{mode}", cases, oracle: :cruby,
                               environment: { 'CHIBURU_STATIC_NATIVE_REUSE' => mode }, body: <<~'APP') do |manifest|
        def even(text)
          return 'even' if text.empty?
          odd(text.byteslice(1, text.bytesize - 1))
        end

        def odd(text)
          return 'odd' if text.empty?
          even(text.byteslice(1, text.bytesize - 1))
        end

        def tail(text)
          return text if text.bytesize <= 1
          tail(text.byteslice(1, text.bytesize - 1))
        end

        def walk(text)
          return true if text.empty?
          raise ArgumentError, 'odd' if text.bytesize == 1
          !walk(text.byteslice(2, text.bytesize - 2))
        end

        def call(env)
          text = env['PATH_INFO'].to_s.b
          last = tail(text)
          n = walk(text) ? 'true' : 'false'
          [200, {}, [last, n, even(env['QUERY_STRING'].to_s.b)]]
        rescue ArgumentError => e
          [422, {}, [e.message]]
        end
      APP
        visits[mode] = manifest.fetch('native_admission').fetch('work').fetch('instruction_visits')
        reuse = manifest.fetch('native_body_reuse')
        if mode == '1'
          raise 'missing recursive transition' unless reuse.fetch('transition_hits') >= 3 &&
            reuse.fetch('transition_visits').positive?
        elsif reuse.fetch('transition_hits').positive?
          raise 'unexpected transition in full iteration'
        end
      end
    end
    raise 'recursive restart did not reduce work' unless visits.fetch('1') < visits.fetch('0')
  end

  def self.check_intervals
    # The same instructions are reached with different graphs. The final
    # edge can point back at either node. Neither actual value is a constant
    # in the shared code. Reversing order must keep just the two shapes.
    [%w[01234567 forward], %w[76543210 reverse]].each do |order, label|
      calls = order.chars.map(&:to_i).map do |i|
        <<~RUBY
          a = Link.new(#{10 - i})
          b = Link.new(#{i - 15})
          a.link(b)
          b.link(#{i.even? ? 'a' : 'b'})
          y#{i} = visitor.run(a, b, key)
        RUBY
      end
      skips = 12.times.map { |i| "return #{i} if key == 'skip#{i}'" }
      cases = %w[path].product(%w[first second cycle other skip7])
      StaticRackChecks.compare("graph-output-#{label}", cases, oracle: :cruby, body: <<~APP) do |manifest|
        class Link
          attr_reader :value, :child
          def initialize(value)
            @value = value
          end
          def link(child)
            @child = child
          end
        end
        class Visit
          def run(left, right, key)
            #{skips.join("\n")}
            return left.value if key == 'first'
            return right.value if key == 'second'
            return left.child.child.value if key == 'cycle'
            right.child.value + left.value
          end
        end
        def call(env)
          key = env['QUERY_STRING'].to_s
          visitor = Visit.new
          #{calls.join("\n")}
          [200, {}, [#{8.times.map { |i| "y#{i}.to_s" }.join(', ')}]]
        end
      APP
        attempts = manifest.fetch('native_admission').fetch('work_attempts')
        raise "unexpected replay or duplicate bodies: #{attempts}" unless attempts.size == 1 &&
          attempts.first.fetch('native_body_analyses') == 2
        intervals = manifest.fetch('pure_summaries').fetch('source_intervals')
        raise "no cross-body reuse: #{intervals}" unless intervals.fetch('sites').positive? &&
          intervals.fetch('uses') > intervals.fetch('sites')
      end
    end
  end

  def self.check_interval_exits
    # The two classes need separate bodies. Their shared comparisons and
    # reads determine the store, non-local break and rethrow in the caller.
    calls = 8.times.map do |i|
      klass = i.even? ? 'Choice' : 'Alternative'
      "y#{i} = selector.run(#{klass}.new(#{i + 1}), key)"
    end
    cases = %w[normal override].product(%w[plain break raise])
    StaticRackChecks.compare('interval-exits', cases, oracle: :cruby, body: <<~APP) do |manifest|
      class Choice
        attr_reader :id
        def initialize(id)
          @id = id
        end
      end
      class Alternative < Choice
      end
      class Selector
        def run(choice, key)
          #{12.times.map { |i| "return #{i} if key == 'other#{i}'" }.join("\n")}
          return choice.id if key == 'break'
          return choice.id + 10 if key == 'raise'
          0
        end
      end
      class Box
        attr_accessor :value
        def initialize
          @value = 'initial'
        end
      end
      class Derived < Box
        def value
          @value + '!'
        end
      end
      def call(env)
        box = env['PATH_INFO'] == 'normal' ? Box.new : Derived.new
        alias_box = box
        selector = Selector.new
        key = env['QUERY_STRING'].to_s
        log = ''
        #{calls.join("\n")}
        begin
          [y0, y1, y2, y3, y4, y5, y6, y7].each do |action|
            begin
              alias_box.value = box.value + action.to_s
              break if action == 2
              raise ArgumentError, box.value if action == 13
            rescue ArgumentError
              raise RuntimeError, 'outer'
            ensure
              log = log + box.value
            end
          end
        rescue RuntimeError => e
          log = log + e.cause.message
        ensure
          alias_box.value = box.value + 'end'
        end
        [200, {}, [box.value, log]]
      end
    APP
      bodies = manifest.fetch('native_recursive_functions').count { |f| f['entry'].to_s.end_with?('Selector#run') }
      intervals = manifest.fetch('pure_summaries').fetch('source_intervals')
      raise "expected both classes to share source intervals: #{intervals}" unless bodies == 2 &&
        intervals.fetch('sites').positive? && intervals.fetch('uses') > intervals.fetch('sites')
    end
  end

  def self.check_context_errors
    cases = %w[type range arg other].product(%w[plain skip raise])
    StaticRackChecks.compare('shared-error-rows', cases, oracle: :cruby, body: <<~'APP') do |manifest|
      class Reporter
        def initialize(env)
          @env = env
        end

        def ignore?(kind, error)
          return false if kind == ArgumentError
          return false if kind == TypeError
          return false if kind == RangeError
          @env['QUERY_STRING'] == 'skip'
        end

        def rethrow(error)
          return error.message if @env['QUERY_STRING'] == 'plain'
          raise error if @env['QUERY_STRING'] == 'raise'
          error.class.to_s
        end
      end

      def call(env)
        reporter = Reporter.new(env)
        begin
          case env['PATH_INFO']
          when 'type' then raise TypeError, 'type'
          when 'range' then raise RangeError, 'range'
          when 'arg' then raise ArgumentError, 'arg'
          else raise RuntimeError, 'other'
          end
        rescue StandardError => error
          flag = reporter.ignore?(error.class, error)
          begin
            text = reporter.rethrow(error)
          rescue StandardError => again
            text = again.equal?(error) ? again.message : 'wrong'
          end
          [200, {}, [flag.to_s, text]]
        end
      end
    APP
      functions = manifest.fetch('native_recursive_functions')
      grouped = functions.select { |f| f['entry'].to_s.end_with?('Reporter#ignore?') }
      raise 'expected shared constant exits' unless grouped.size.between?(1, 3)
    end
  end

  def self.check_request_readers
    cases = %w[first second].product(%w[plain raw])
    StaticRackChecks.compare('request-reader-options', cases, oracle: :cruby, body: <<~'APP') do |manifest|
      class Reader
        attr_reader :settings
        def initialize(settings)
          @settings = settings
        end
        def choose(env)
          query = env['QUERY_STRING']
          return 'off' unless settings[:enabled]
          return env['PATH_INFO'] if query == 'raw'
          settings[:label]
        end
      end
      def call(env)
        opts = {enabled: true, label: env['QUERY_STRING'].to_s}
        reader = Reader.new(opts)
        first = reader.choose(env)
        opts[:enabled] = false
        second = reader.choose(env)
        opts[:enabled] = true
        env['QUERY_STRING'] = 'raw'
        [200, {}, [first, second, reader.choose(env)]]
      end
    APP
      bodies = manifest.fetch('native_recursive_functions').select { |f| f['entry'].to_s.end_with?('Reader#choose') }
      raise 'request reader was always inlined' if bodies.empty?
    end

    StaticRackChecks.compare('request-reader-selected-keys', cases, oracle: :cruby, body: <<~'APP') do |manifest|
      class Reader
        attr_reader :options
        def initialize(options)
          @options = options
        end
        def enabled?
          options[:enabled]
        end
        def choose(env)
          query = env['QUERY_STRING']
          return 'disabled' unless enabled?
          return options[:label] if query == 'raw'
          options[:missing] || 'empty'
        end
      end
      def call(env)
        path = env['PATH_INFO']
        opts = {enabled: true, label: path, extra: path + 'a'}
        reader = Reader.new(opts)
        first = reader.choose(env)
        other = opts
        other[:extra] = false
        second = reader.choose(env)
        other[:missing] = 'added'
        other[:label] = 'changed'
        third = reader.choose(env)
        other[:enabled] = false
        [200, {}, [first, '/', second, '/', third, '/', reader.choose(env)]]
      end
    APP
      bodies = manifest.fetch('native_recursive_functions').select { |f| f['entry'].to_s.end_with?('Reader#choose') }
      raise 'projected reader missing' if bodies.empty?
      reads = manifest.fetch('native_admission').fetch('fields').fetch('reads')
      paths = reads.fetch(bodies.first.fetch('record').to_s)
      %w[enabled label missing].each do |key|
        raise "missing key dependency #{key}" unless paths.include?(['@options', ":#{key}"])
      end
      raise 'unobserved key became a dependency' if paths.flatten.include?(':extra')
    end

    StaticRackChecks.compare('request-reader-nested-symbols', cases, oracle: :cruby, body: <<~'APP') do |manifest|
      class Item
        attr_accessor :name
        def initialize(name)
          @name = name
        end
      end
      class Reader
        attr_reader :settings
        def initialize(settings)
          @settings = settings
        end
        def pick(env)
          key = env['QUERY_STRING']
          return 'disabled' unless settings[:child][:parent][:enabled]
          return settings[:child][:item].name if key == 'raw'
          settings[:alias][:label]
        end
      end
      def call(env)
        item = Item.new(env['PATH_INFO'])
        child = {item: item, label: 'first'}
        settings = {child: child, alias: child, enabled: true, unused: [item]}
        child[:parent] = settings
        reader = Reader.new(settings)
        before = reader.pick(env)
        item.name = 'updated'
        settings[:child][:label] = 'second'
        after = reader.pick(env)
        child[:parent][:enabled] = false
        [200, {}, [before, '/', after, '/', reader.pick(env)]]
      end
    APP
      bodies = manifest.fetch('native_recursive_functions').select { |f| f['entry'].to_s.end_with?('Reader#pick') }
      raise 'nested reader was always inlined' if bodies.empty?
      paths = manifest.dig('native_admission', 'fields', 'reads', bodies.first.fetch('record').to_s)
      raise 'lost object field below Hash' unless paths.any? { |path| path.last(2) == %w[:item @name] }
      raise 'lost aliased key' unless paths.any? { |path| path.last == ':label' }
      raise 'cycle duplicated root' unless paths.include?(%w[@settings :enabled])
    end

    StaticRackChecks.compare('request-reader-key-presence', cases, oracle: :cruby, body: <<~'APP')
      class Reader
        def initialize(settings)
          @settings = settings
        end
        def pick(env)
          query = env['QUERY_STRING']
          return @settings[:label] if query == 'raw'
          @settings.key?(:missing) ? 'present' : 'absent'
        end
      end
      def call(env)
        settings = {label: env['PATH_INFO']}
        reader = Reader.new(settings)
        before = reader.pick(env)
        settings[:missing] = nil
        [200, {}, [before, '/', reader.pick(env)]]
      end
    APP

    StaticRackChecks.compare('request-reader-write-through-alias', cases, oracle: :cruby, body: <<~'APP')
      class Reader
        attr_reader :settings
        def initialize(settings)
          @settings = settings
          @alias = settings
        end
        def choose(env)
          value = env['QUERY_STRING']
          settings[:label] = value if value == 'raw'
          @alias[:label]
        end
      end
      def call(env)
        options = {label: env['PATH_INFO']}
        result = Reader.new(options).choose(env)
        [200, {}, [result, '/', options[:label]]]
      end
    APP
  end

  def self.check_object_inputs
    depth = 5
    cases = %w[first second].product(%w[plain raw stop2 quick1])
    links = (0...depth).map do |i|
      <<~RUBY
        def step#{i}(left, right, key)
          return 'skip' if key == 'skip#{i}'
          return 'quick' if key == 'quick#{i}'
          return 'stop' if key == 'stop#{i}'
          #{i + 1 == depth ? 'render(left.profile, right, key)' : "step#{i + 1}(right, left, key)"}
        end
      RUBY
    end.join
    model = <<~RUBY
      class Profile
        attr_accessor :name
        def initialize(name, unused)
          @name = name
          @unused = unused
        end
      end
      class Person
        attr_reader :profile
        def initialize(profile)
          @profile = profile
        end
      end
      class Walk
        #{links}
        def render(profile, person, key)
          name = profile.name
          other = person.profile.name
          return name if key == 'raw'
          name + ':' + other
        end
      end
    RUBY
    StaticRackChecks.compare('transitive-object-inputs', cases, oracle: :cruby, body: <<~RUBY) do |manifest|
      #{model}
      def call(env)
        a = Person.new(Profile.new(env['PATH_INFO'].to_s, :x))
        b = Person.new(Profile.new(env['QUERY_STRING'].to_s, :y))
        walk = Walk.new
        key = env['QUERY_STRING'].to_s
        c = Person.new(Profile.new('third:' + key, :z))
        result = walk.step0(a, b, key) + '/' + walk.step0(b, a, key)
        result += '/' + walk.step0(b, c, key) + '/' + walk.step0(c, b, key)
        result += '/' + walk.step0(a, a, key)
        [200, {}, [result]]
      end
    RUBY
      admission = manifest.fetch('native_admission')
      inputs = admission.fetch('fields').fetch('argument_reads')
      functions = manifest.fetch('native_recursive_functions')
      entry = functions.find { |f| f['entry'].to_s.end_with?('Walk#step0') }
      raise 'missing object argument projection' unless entry && entry.fetch('arguments').count('instance_argument') == 2
      raise 'single-use delegates should remain inline' if functions.any? { |f| f['entry'].to_s.match?(/Walk#step[1-9]/) }
      fields = inputs.fetch(entry.fetch('record').to_s)
      %w[0 1].each do |slot|
        paths = fields.fetch(slot)
        raise 'missing transitive read' unless paths.include?(%w[@profile @name])
        raise 'unread field became an input' if paths.flatten.include?('@unused')
      end
      raise 'expected one object demand walk' unless admission.fetch('projection_retries').zero?
    end

    # Different conditions at each site prevent the caller from reusing a
    # previous branch outcome. Inlining all four copies exhausts the fork budget.
    sites = 4.times.map do |i|
      <<~RUBY
        left = Person.new(Profile.new(env['PATH_INFO'].to_s + '/#{i}', :x#{i}))
        right = Person.new(Profile.new(env['QUERY_STRING'].to_s + ':#{i}', :y#{i}))
        result += walk.step0(left, right, key + '#{i}')
      RUBY
    end.join
    cases = %w[first second].product(%w[plain skip quick stop])
    StaticRackChecks.compare('independent-object-inputs', cases, oracle: :cruby, body: <<~RUBY)
      #{model}
      def call(env)
        walk = Walk.new
        key = env['QUERY_STRING'].to_s
        result = ''
        #{sites}
        [200, {}, [result]]
      end
    RUBY

    cases = %w[first second].product(%w[plain raw early other])
    guards = (0...16).map { |i| "return node.next_node if query == 'pick#{i}'" }.join("\n")
    StaticRackChecks.compare('object-edges', cases, oracle: :cruby, body: <<~RUBY) do |manifest|
      class Node
        attr_accessor :next_node, :name
        def initialize(name, unused)
          @name = name
          @unused = unused
          @next_node = self
        end
      end
      class Tagged < Node
        def name
          'tag:' + @name
        end
      end
      class Printer
        def print(left, right, query)
          return left.name if query == 'early'
          return right.name if query == 'other'
          format(right.next_node, left, query)
        end
        def format(first, second, query)
          return first.name if query == 'raw'
          first.name + '/' + second.next_node.name
        end
        def pick(node, query)
          #{guards}
          node.next_node
        end
        def update(node, other, query)
          other.name = 'updated:' + query
          return node.name if query == 'other'
          node.name + '|' + other.name
        end
      end
      def call(env)
        key = env['QUERY_STRING'].to_s
        first = Node.new(env['PATH_INFO'].to_s, :first)
        second = Node.new(key, :second)
        third = Tagged.new(key, :third)
        first.next_node = second
        printer = Printer.new
        text = printer.print(first, second, key) + ':' + printer.print(second, first, key)
        text += ':' + printer.print(first, first, key) + ':' + printer.print(first, third, key)
        child = printer.pick(first, key)
        child.name = 'new'
        text += ':' + printer.pick(second, key).name
        text += ':' + printer.pick(third, key).name
        first.next_node = third
        printer.pick(first, key).name = 'after'
        text += ':' + printer.pick(third, key).name + ':' + second.name
        text += ':' + printer.update(second, second, key)
        [200, {}, [text, ':', first.next_node.name]]
      end
    RUBY
      functions = manifest.fetch('native_recursive_functions')
      raise 'missing caller-relative return' unless functions.any? { |f|
        f['entry'].to_s.end_with?('Printer#pick') && f['exact_result'] == 'projected_object'
      }
      raise 'small repeated methods should stay inline' if functions.any? { |f| f['entry'].to_s.end_with?('Printer#print') }
      raise 'borrowed inputs cannot absorb a write' if functions.any? { |f| f['entry'].to_s.end_with?('Printer#update') }
    end

    # Enough repeated decisions to exercise a caller-relative result across a method boundary.
    guards = (0...16).map { |i| "return box.settings[:child][:item] if query == 'pick#{i}'" }.join("\n")
    StaticRackChecks.compare('object-key-result', cases, oracle: :cruby, body: <<~RUBY) do |manifest|
      class Box
        attr_reader :settings
        def initialize(item)
          @settings = {child: {item: item}}
        end
      end
      class Reader
        def select_item(box, query)
          #{guards}
          box.settings[:child][:item]
        end
      end
      class Item
        attr_accessor :value
      end
      def call(env)
        item = Item.new
        item.value = env['PATH_INFO']
        key = env['QUERY_STRING'].to_s
        reader = Reader.new
        box = Box.new(item)
        before = reader.select_item(box, key).value
        reader.select_item(box, key).value = key
        changed = reader.select_item(box, key).value
        other = Item.new
        other.value = 'different'
        box.settings[:child][:item] = other
        reader.select_item(box, key).value = 'updated'
        saved = reader.select_item(box, key).value
        box.settings[:child][:item] = item
        reader.select_item(box, key).value = 'again'
        [200, {}, [before, '/', changed, '/', item.value, '/', other.value, '/', saved]]
      end
    RUBY
      bodies = manifest.fetch('native_recursive_functions').select { |f| f['entry'].to_s.end_with?('Reader#select_item') }
      raise 'aliased result was always inlined' unless bodies.any? { |f| f['exact_result'] == 'projected_object' }
    end
  end

  def self.check_object_input_fallback
    prefix = (0...18).map { |i| "return node.label if key == 'alt#{i}'" }.join("\n")
    %w[public write reflect].each do |mode|
      edit = mode == 'write' ? "node.label = 'written' + key" : ''
      body = mode == 'reflect' ? "node.instance_variable_get(:@label)" : 'Access.display(node)'
      cases = %w[a b].product(%w[plain alt1 alt14])
      StaticRackChecks.compare("object-input-#{mode}", cases, oracle: :cruby, body: <<~RUBY) do |manifest|
        class Access
          def self.display(item)
            item.label
          end
        end
        class Text
          attr_accessor :label
          def initialize(text, extra)
            @label = text
            @extra = extra
          end
        end
        class Special < Text
          def label
            'secret:' + @extra
          end
        end
        class Printer
          def output(node, key)
            #{edit}
            #{prefix}
            #{body}
          end
        end
        def call(env)
          key = env['QUERY_STRING'].to_s
          p = Printer.new
          a = Text.new(env['PATH_INFO'].to_s, 'unused')
          b = Special.new('hidden', key)
          c = Text.new('body:' + key, 'unused')
          value = p.output(a, key) + '/' + p.output(b, key)
          value += '/' + p.output(c, key) + '/' + p.output(b, key)
          value += '/' + p.output(a, key) + '/' + a.label
          [200, {}, [value]]
        end
      RUBY
        methods = manifest.fetch('native_recursive_functions').select { |fn| fn['entry'].to_s.end_with?('Printer#output') }
        admission = manifest.fetch('native_admission')
        reads = admission.fetch('fields').fetch('argument_reads')
        if mode == 'public'
          raise 'missing projected body' if methods.empty?
          paths = reads.fetch(methods.first.fetch('record').to_s).fetch('0')
          raise 'missed a subclass read' unless paths.include?(['@extra']) && paths.include?(['@label'])
        else
          raise "unsafe object input for #{mode}" unless methods.empty?
        end
      end
    end
  end

  def self.run
    StaticSourceAnalysisChecks.run
    check_context_fields
    check_ordered_inputs
    check_graph_inputs
    check_snapshot_dependencies
    check_local_effects
    check_effect_intervals
    check_ordered_blocks
    check_iterator_pipelines
    check_live_instances
    check_object_pipelines
    check_caller_retries
    check_dependency_graph
    check_recursive_restarts
    check_intervals
    check_interval_exits
    check_context_errors
    check_request_readers
    check_object_inputs
    check_object_input_fallback
    check_exception_cause
    check_partitioned_inputs
    check_exception_environment
    check_conditional_exception_store
    check_read_summaries
    check_request_lifetime
    check_struct_slots
    check_weak_cache
    check_memoized_writes
    check_static_block_summaries
    check_static_call_graphs
    check_rebound_graphs
    check_partial_evaluation
    check_residual_programs
    check_residual_joins
    check_residual_host
    check_partial_admission
    check_residual_representations
    check_native_continuations
    check_flow_continuations
    check_graph_continuations
    check_loop_continuations
    check_continuation_dependencies
    check_call_path_continuations
    check_effect_continuations
    check_effect_projection
    check_effect_checked_arithmetic
    check_rescue_after_block
    check_effect_exceptions
    check_effect_local_aliases
    check_residual_boundary
    responses = [['', ''], ['x', 'text', nil, 'yes']]
    StaticRackChecks.compare('core-class-guards-and-arguments', responses, oracle: :cruby, body: <<~'RUBY')
      class ParentMatcher
        def self.===(value); value.nil? ? 'missing' : 'present'; end
      end
      class ChildMatcher < ParentMatcher; end

      class CustomKind
        def is_a?(target); target == String ? 'overridden' : false; end
      end

      def matching_kind(value)
        value.is_a?(String) ? 'string' : 'other'
      end

      def describe(value)
        case value
        when String then 'text'
        when Array then 'array'
        when FalseClass then 'false'
        when TrueClass then 'true'
        when NilClass then 'nil'
        else 'other'
        end
      end

      def optional(value = (@default = 'ran'), &callback)
        block_given? ? callback.call(value) : value
      end

      def call(env)
        value = env['HTTP_X_ALT']
        @default = 'skipped'
        supplied = optional('given') { |v| v + '!' }
        after_supplied = @default
        omitted = optional
        any = value.nil? ? false : value
        [200, {}, [describe(value), '/', describe(value.nil?), '/', describe([value]), '/',
          ChildMatcher.===(value), '/', supplied, '/', after_supplied, '/', omitted, '/', @default,
          '/', matching_kind(value), '/', matching_kind(value.to_s), '/', CustomKind.new.is_a?(String), '/',
          any ? 'truthy' : 'falsey']]
      end
    RUBY

    StaticRackChecks.compare('core-hash-delegate-table', [['known', ''], ['MiSs', ''], ['mixed', '', nil, 'runtime']], oracle: :cruby, body: <<~'RUBY')
      class MappedHash < Hash
        KEYS = {'KNOWN' => 'known', 'known' => 'known'}

        def [](key)
          super(mapped(key))
        end

        def []=(key, value)
          super(KEYS[key] || key.downcase, value)
        end
        alias store []=

        private

        def mapped(key)
          key.is_a?(String) ? KEYS[key] || key.downcase : key
        end
      end

      class OtherMapping < MappedHash
        def mapped(key)
          key.upcase
        end
      end

      def call(env)
        h = MappedHash.new
        h.store('KNOWN', 'hit')
        h['MiSs'] = env['PATH_INFO']
        h['MIXED'] = env['HTTP_X_ALT']
        other = OtherMapping.new
        other.store('KNOWN', 'lowercase only')
        known = env['PATH_INFO'] == 'known'
        supplied = !env['HTTP_X_ALT'].nil?
        [200, {}, [h['KNOWN'], '/', h['known'], '/', h['MISS'].to_s, '/', h['mixed'].to_s,
          '/', h[42].nil?.to_s, '/', other['known'].nil?.to_s, '/', (known == supplied).to_s,
          '/', (known == false).to_s, '/', (supplied == nil).to_s]]
      end
    RUBY

    StaticRackChecks.compare('scalar-respond-to', responses, oracle: :cruby, body: <<~'RUBY')
      def call(env)
        value = env['HTTP_X_ALT']
        [200, {}, [value.respond_to?(:nil?).to_s, ":", value.respond_to?(:unknown_name).to_s,
                   ":", value.respond_to?(:bytesize).to_s]]
      end
    RUBY

    StaticRackChecks.compare('scalar-respond-hook', responses, oracle: :cruby, body: <<~'RUBY')
      class ::NilClass
        def respond_to_missing?(selector, include_private = false)
          selector == :extra_name && include_private
        end
      end

      def call(env)
        value = env['HTTP_X_ALT']
        [200, {}, [value.respond_to?(:extra_name).to_s, ":", value.respond_to?(:extra_name, true).to_s]]
      end
    RUBY

    StaticRackChecks.compare('literal-protocol-guards', [['/known', ''], ['/missing', '']], oracle: :cruby, body: <<~'APP')
      class StandardQuery
        def self.label; 'known'; end
        def label; 'instance'; end
      end
      class HookQuery
        def self.respond_to_missing?(name, all = false)
          name == :virtual || all
        end
      end
      class OverrideQuery
        def self.respond_to?(name)
          name == :unlisted
        end
      end
      class MaskedQuery < StandardQuery
        class << self
          undef_method :label
        end
      end
      def answer(receiver)
        receiver.respond_to?(:label) ? 'yes' : 'no'
      end
      def call(env)
        name = env['PATH_INFO']
        @standard, @masked = StandardQuery, MaskedQuery
        result = if name == '/known'
          @standard.respond_to?(:label) ? 'yes' : 'no'
        else
          @masked.respond_to?(:label) ? 'yes' : 'no'
        end
        [200, {}, [result, '/', answer(StandardQuery.new), '/',
                   HookQuery.respond_to?(:virtual) ? 'hook' : 'wrong', '/',
                   HookQuery.respond_to?(:label) ? 'wrong' : 'missing', '/',
                   OverrideQuery.respond_to?(:unlisted) ? 'override' : 'wrong', '/',
                   answer(OverrideQuery)]]
      end
    APP

    StaticRackChecks.compare('captured-method-lookup', [['x', ''], ['沖縄', '']], oracle: :cruby, body: <<~'APP')
      module Prefix
        def label(text)
          'prefix/' + super(text)
        end
      end
      class Parent
        def label(text)
          text
        end
        prepend Prefix
        def secret; 'hidden'; end
        private :secret
        def shared; 'shared'; end
        protected :shared
        class_eval("def dynamic(text)\n  text + '/eval'\nend", 'virtual.rb', 23)
      end
      class Child < Parent
      end
      def call(env)
        child = Child.new
        [200, {}, [child.label(env['PATH_INFO']), '/', child.dynamic('ok'), '/',
                   child.respond_to?(:secret, true).to_s, '/', child.respond_to?(:shared, true).to_s]]
      end
    APP

    StaticRackChecks.compare('evaluated-methods', [['x', ''], ['沖縄', '']], oracle: :cruby, body: <<~'APP')
      OFFSET = 1
      class Probe
        x = 37
        eval("x += 1")
        eval("x += 1", binding)
        eval("def base; BASE + OFFSET; end")
        class_eval("BASE = 1; define_method(:hi) { |s| s + (x + base).to_s }")
        class_eval("define_method(:literal) { 42 }")
        x += 1
        class_eval('define_method(:adjust) { |delta| x += delta }')
      end
      def call(env)
        probe = Probe.new
        before = probe.hi(env['PATH_INFO'])
        probe.adjust(1)
        after = probe.hi(env['PATH_INFO'])
        probe.adjust(-1)
        [200, {}, [before, '/', after, '/', probe.literal.to_s]]
      end
    APP

    StaticRackChecks.compare('nested-eval-closures', [['x', '']], oracle: :cruby, body: <<~'APP')
      class Probe
        x = 10
        class_eval('2.times { |n| y = n; define_method("inc#{n}") { x += 1; y += x }; define_method("get#{n}") { y } }')
        x = 20
      end
      def call(env)
        p = Probe.new
        [200, {}, [p.inc0.to_s, '/', p.get0.to_s, '/', p.inc1.to_s, '/', p.get1.to_s]]
      end
    APP

    StaticRackChecks.compare('eval-procs', [['x', ''], ['沖縄', '']], oracle: :cruby, body: <<~'APP')
      x = 1
      INC = eval('proc { |n| x += n }')
      READ = eval('->(s) { s + x.to_s }')
      x = 39
      INC.call(1)
      def call(env)
        before = INC.call(1)
        text = READ.call(env['PATH_INFO'])
        INC.call(-1)
        [200, {}, [before.to_s, '/', text]]
      end
    APP

    StaticRackChecks.compare('stored-eval-lambdas', [['x', ''], ['沖縄', '']], oracle: :cruby, body: <<~'APP')
      HANDLERS = eval('list = []; 2.times { |n| list << ->(s) { s + n.to_s } }; list')
      def call(env)
        [200, {}, [HANDLERS[0].call(env['PATH_INFO']), HANDLERS[1].call(env['PATH_INFO'])]]
      end
    APP

    StaticRackChecks.compare('eval-shadowed-cells', [['x', '']], oracle: :cruby, body: <<~'APP')
      x = 99
      PAIRS = binding.eval('2.times.map { |x| y = 0; [-> { y += 1 }, proc { y + x }] }')
      OUTER = eval('-> { x }')
      def call(env)
        PAIRS[0][0].call
        [200, {}, [PAIRS[0][1].call.to_s, '/', PAIRS[1][1].call.to_s, '/', OUTER.call.to_s]]
      end
    APP

    StaticRackChecks.compare('installed-eval-procs', [['x', '']], oracle: :cruby, body: <<~'APP')
      class Helper
        callbacks = eval('2.times.map { |n| proc { n += 1 } }')
        define_method(:first, callbacks[0])
        define_method(:second, callbacks[1])
      end
      def call(env)
        h = Helper.new
        [200, {}, [h.first.to_s, h.first.to_s, h.second.to_s]]
      end
    APP

    StaticRackChecks.compare('class-reader-after-transfer', [['/value', ''], ['/沖縄', '']], oracle: :cruby, body: <<~'APP')
      class ReaderParent; end
      class ReaderChild < ReaderParent
        @label = 'initial'
        class << self
          attr_accessor :label
        end
      end
      class ReaderOverride < ReaderParent
        def self.superclass
          String
        end
      end

      def call(env)
        @type = ReaderChild
        @override = ReaderOverride
        ReaderChild.label = "initial"
        before = @type.label
        ReaderChild.label = env['PATH_INFO']
        after = @type.label
        same_parent = @type.superclass == ReaderParent
        overridden = @override.superclass == String
        [200, {}, [before, '/', after, '/', same_parent.to_s, '/', overridden.to_s]]
      end
    APP

    StaticRackChecks.compare('local-collection-reads-and-backedges', [['/array', ''], ['/override', '']], oracle: :cruby, body: <<~'APP')
      class ReadOverride < Array
        def length
          1
        end

        def [](position)
          position == 0 ? 'override' : nil
        end
      end

      def collect(input)
        result = []
        index = 0
        while index < input.length
          result << input[index]
          input << 'added' if index == 0
          index += 1
        end
        result << input[-1]
        result << input[20].nil?.to_s
        result.join('/')
      end

      def call(env)
        path = env['PATH_INFO']
        array = path == '/array' ? [path, 'tail'] : ReadOverride[path, 'tail']
        [200, {}, [collect(array)]]
      end
    APP

    StaticRackChecks.compare('small-hash-class-keys', [['/present', ''], ['/missing', '']], oracle: :cruby, body: <<~'APP')
      class PresentKey; end
      class MissingKey; end
      LOOKUP = {PresentKey => 'found'}

      def call(env)
        @table = LOOKUP
        key = env['PATH_INFO'] == '/present' ? PresentKey : MissingKey
        value = @table[key]
        callback = Hash.new { |_hash, _key| 'callback' }
        [200, {}, [value || 'missing', '/', callback[key]]]
      end
    APP

    batch = ['', 'nonempty', "\x00\xff", '日本語'].map { |text| [text, '', ''] }
    classes = ['', 'go', '沖縄'].map { |text| [text, '', ''] }
    ranges = [['', ''], ['', 'aaaaa'], ['aaaa', 'aaa'], ['aaaa', 'aaaa'],
              ['aaaaa', 'aaa'], ['aaaaa', 'aaaaaaa'], ['海', '山']]
    hash_rows = ['', 'a=1', 'a', 'z=0&a=1&z=4&b=', '=blank&b=two',
                 '海=🍎&山=林&海=船', 'x=&y&z=3', "a=\0&x=y", '&a=1']
    hash_rows << 74.times.map { |index| "k#{index}=v#{index}" }.join('&')
    comparisons = ['', 'a', 'a=1', 'a=1&b=2', 'b=2&a=1', 'a=1&b', 'a=9&b=2',
                   'a=2&a=1&b=2', 'b', 'c=0', '&a=1', '海=空&海=林']

    StaticRackChecks.compare('core-methods', [],
                             refusal: 'existing class method change depends on runtime execution', body: <<~'RUBY')

        LABEL = 'scope'
        def call(env)
          text = env['PATH_INFO'].to_s
          if text.empty?
            def example(value); yield('empty:' + value + ':' + LABEL); end
          else
            def example(value); yield('full:' + value + ':' + LABEL); end
          end
          alias original example
          def example(value); 'replacement:' + value; end
          first = original(text) { |value| value }
          current = example(text)
          undef original
          begin
            original('missing')
          rescue NoMethodError => error
            removed = error.name.to_s + ':' + error.args.first
          end
          [200, {}, [first, ':', current, ':', respond_to?(:original).to_s, ':', removed]]
        end
    RUBY

    StaticRackChecks.compare('core-procs', batch, body: <<~'RUBY')

        def forward(&block)
          begin
            yield
          ensure
            @ensured = 'ensure'
          end
        end

        def lexical
          -> { -> { block_given? }.call }.call
        end

        def escaped_lexical
          -> { block_given? }
        end

        def call(env)
          text = env['PATH_INFO'].to_s
          captured = []
          pr = Proc.new { |first, *middle, tail| captured << first; [tail, middle.size] }
          value = pr.call([text, 'a', 'b', 'expected'])
          fixed = ->(first, last='!') { first + last }
          duplicate = Proc.new(&fixed)
          begin
            Proc.new { break 'escaped' }.call
          rescue LocalJumpError
            escaped = 'jump error'
          end
          stopped = forward { break 'returned' }
          [200, {}, [captured.first, ':', value[0], ':', value[1].to_s,
            ':', pr.arity.to_s, ':', fixed.arity.to_s, ':', duplicate.call('x'),
            ':', duplicate.lambda?.to_s, ':', (duplicate == fixed).to_s, ':',
            duplicate.equal?(fixed).to_s, ':', escaped, ':', stopped, ':', @ensured,
            ':', lexical.to_s, ':', lexical {}.to_s, ':', escaped_lexical {}.call.to_s]]
        end
    RUBY

    StaticRackChecks.compare('core-booleans', batch, body: <<~'RUBY')

        def call(env)
          text = env['PATH_INFO'].to_s
          empty = text.empty?
          evaluations = 0
          ignored = false & (evaluations += 1)
          definite = true | (evaluations += 1)
          [200, {}, [(nil & text).to_s, ':', (nil | text).to_s, ':',
            (false ^ text).to_s, ':', (true ^ empty).to_s, ':', (empty & nil).to_s,
            ':', (empty | false).to_s, ':', (empty ^ true).to_s,
            ':', ignored.to_s, ':', definite.to_s, ':', evaluations.to_s]]
        end
    RUBY

    StaticRackChecks.compare('core-exceptions', batch, body: <<~'RUBY')

        def call(env)
          text = env['PATH_INFO'].to_s
          error = Exception.exception
          alias_ref = error
          error.__send__(:initialize, text)
          duplicate = error.exception('copy')
          named = NameError.new('named', :specific)
          missing = NoMethodError.new('custom', :method, [1, 2])
          begin
            missing_from_fixture(text, 'arg')
          rescue NoMethodError => caught
            recovered = caught.name.to_s + ':' + caught.args[1]
          end
          begin
            raise error
          rescue Exception => raised
            same_error = raised.equal?(error)
            raised_text = raised.message
          end
          [200, {}, [alias_ref.message, ':', error.inspect, ':', duplicate.to_s,
            ':', error.exception.equal?(error).to_s, ':', named.message, ':', named.name.to_s,
            ':', missing.args[1].to_s, ':', recovered, ':', same_error.to_s, ':', raised_text]]
        end
    RUBY

    StaticRackChecks.compare('core-super-dispatch', classes, body: <<~'RUBY')

        class Parent
          def label(head, prefix = 'default', *rest, tail)
            [head, prefix, *rest, tail].join('/')
          end
          def marked(value, mark:)
            [value, mark, yield(value)].join('/')
          end
          def deferred(first, *more)
            [first, *more].join('/')
          end
        end
        class Child < Parent
          def label(head, prefix = 'default', *rest, tail)
            [nil].each { return super }
          end
          def marked(value, mark:)
            super(value, mark: mark) { |text| text }
          end
          def deferred(first, *more)
            proc { super }
          end
        end
        DEFERRED = Child.new.deferred('saved', 'argument')
        class FallbackParent
          def method_missing(selector, value, mark:)
            [selector.to_s, value, mark, yield(value)].join('/')
          end
        end
        class FallbackChild < FallbackParent
          def unknown(value, mark:)
            super(value, mark: mark) { |text| text }
          end
        end
        class Missing
          def unknown(value, mark:)
            super(value, mark: mark)
          end
        end

        def call(env)
          input = env['PATH_INFO'].to_s
          child = Child.new
          begin
            Missing.new.unknown(input, mark: 'keyword')
          rescue NoMethodError => error
            missing = [error.message, error.name.to_s, error.args.join('/')].join('/')
          end
          [200, {}, [child.label(input, 'end'), ':', child.label(input, 'pre', 'middle', 'end'), ':',
            child.marked(input, mark: 'keyword'), ':', DEFERRED.call, ':',
            FallbackChild.new.unknown(input, mark: 'keyword'), ':', missing]]
        end
    RUBY

    StaticRackChecks.compare('core-unwind', classes, body: <<~'RUBY')

        def call(env)
          input = env['PATH_INFO'].to_s
          seen = 'before'
          marker = 'unreached'
          begin
            [1].each do
              [2].each do
                seen = input
                raise 'interrupted'
              end
            end
          rescue RuntimeError => error
            [3].each { marker = error.message }
          end
          [200, {}, [seen, ':', marker]]
        end
    RUBY

    StaticRackChecks.compare('core-yield-control', [['/normal', ''], ['/next', ''], ['/break', ''], ['/return', '']], oracle: :cruby, body: <<~'RUBY')
        VALUES = [1, 2, 3].freeze

        def total(path)
          sum = 0
          yielded = VALUES.each do |number|
            next if path == '/next' && number == 2
            break 7 if path == '/break' && number == 2
            return 11 if path == '/return' && number == 2
            sum += number
          end
          if yielded == 7
            sum + 100
          else
            sum
          end
        end

        def call(env)
          [200, {}, [total(env['PATH_INFO']).to_s]]
        end
    RUBY

    StaticRackChecks.compare('core-block-parameters', classes, body: <<~'RUBY')

        def plain(value, &callback)
          raise ArgumentError, 'unexpected block' if callback
          value
        end
        def keyword(value, flag:, &callback)
          raise ArgumentError, 'unexpected block' if callback
          [value, flag].join('/')
        end
        def call(env)
          input = env['PATH_INFO'].to_s
          messages = []
          begin
            plain(input) { |value| raise 'unexpected callback' }
          rescue ArgumentError => error
            messages << error.message
          end
          begin
            keyword(input, flag: 'flag') { nil }
          rescue ArgumentError => error
            messages << error.message
          end
          runner = ->(value, &callback) { raise ArgumentError, 'unexpected block' if callback; value }
          begin
            runner.call(input) { nil }
          rescue ArgumentError => error
            messages << error.message
          end
          [200, {}, [plain(input, &nil), ':', keyword(input, flag: 'flag'), ':', runner.call(input), ':',
            :same.eql?(:same) && !:same.eql?(input) ? '&nil' : 'wrong', ':', messages.join('/')]]
        end
    RUBY

    StaticRackChecks.compare('core-range-numeric', ranges, oracle: :cruby, body: <<~'RUBY')

        def call(env)
          lower = env['PATH_INFO'].to_s.bytesize - 4
          upper = env['QUERY_STRING'].to_s.bytesize - 3
          interval = Range.new(lower, upper, true)
          copy = interval.dup
          literal = (lower...upper)
          tail = (lower..)
          ordered = lower <=> upper
          included = interval.include?(0)
          steps = []
          (1..3).each { |n| steps << n.to_s }
          [200, {}, [copy.begin.to_s, ':', copy.end.to_s, ':', copy.exclude_end?.to_s,
            ':', copy.eql?(literal).to_s, ':', ordered.to_s, ':', included.to_s,
            ':', (tail === 0).to_s, ':', lower.succ.to_s, ':', steps.join(',')]]
        end
    RUBY

    StaticRackChecks.compare('core-hash-flatten', hash_rows.product(['', 'x', 'xxx']), oracle: :cruby, includes: %w[hash_pair_array collection_flatten], excludes: %w[hash_compare], body: <<~'RUBY')

        def call(env)
          source = env['PATH_INFO'].to_s
          h = {}
          source.split('&').each do |item|
            pair = item.split('=', 2)
            value = pair[1]
            h[pair[0]] = value.nil? ? nil : value.dup
          end
          pair_rows = h.to_a
          first = pair_rows.first
          second = pair_rows.last
          values = h.flatten
          depth = env['QUERY_STRING'].to_s.bytesize
          selected = h.flatten(depth)
          flattened = pair_rows.flatten(2)
          h.clear
          [200, {}, [values.length.to_s, ':', values[0].to_s, ':', values[1].to_s, ':', values[-1].to_s,
            ':', pair_rows.length.to_s, ':', first.nil? ? '-' : first[0].to_s,
            ':', second.nil? ? '-' : second[1].to_s,
            ':', selected.length.to_s, ':', flattened.length.to_s, ':', flattened[-2].to_s,
            ':', first.nil? ? '-' : first[0].frozen?.to_s, ':', h.empty?.to_s]]
        end
    RUBY

    StaticRackChecks.compare('core-hash-pairs', [['', ''], ['a::b::a', '']], oracle: :cruby, includes: %w[hash_pair_array], excludes: %w[collection_flatten flatten_walk hash_compare], body: <<~'RUBY')

        def call(env)
          hash = {}
          env['PATH_INFO'].to_s.split('::').each { |key| hash[key] = nil }
          rows = hash.to_a
          first = rows.first
          [200, {}, [rows.length.to_s, ':', first.nil? ? '-' : first[0].to_s]]
        end
    RUBY

    StaticRackChecks.compare('core-hash-compare', comparisons.product(comparisons), oracle: :cruby, includes: %w[hash_compare], excludes: %w[hash_pair_array collection_flatten], body: <<~'RUBY')

        def call(env)
          a = {}
          env['PATH_INFO'].to_s.split('&').each do |item|
            pair = item.split('=', 2)
            value = pair[1]
            a[pair[0]] = value.nil? ? nil : value.dup
          end
          b = {}
          env['QUERY_STRING'].to_s.split('&').each do |item|
            pair = item.split('=', 2)
            value = pair[1]
            b[pair[0]] = value.nil? ? nil : value.dup
          end
          known = {'a' => '1'}
          results = [a == b, a.eql?(b), a != b, a <= b, a < b, a >= b, a > b,
            a == known, known <= b, known.eql?(a), b > known]
          a.clear
          [200, {}, [results[0].to_s, '|', results[1].to_s, '|', results[2].to_s, '|',
            results[3].to_s, '|', results[4].to_s, '|', results[5].to_s, '|', results[6].to_s,
            '|', results[7].to_s, '|', results[8].to_s, '|', results[9].to_s, '|', results[10].to_s]]
        end
    RUBY

    StaticRackChecks.compare('core-local-flatten', ['', 'x', 'z', '海'].product(['']), oracle: :cruby, body: <<~'RUBY')

        def call(env)
          text = env['PATH_INFO'].to_s
          source = [text, ['a', ['b']], []]
          alias_value = source
          copy = source.flatten(1)
          original_length = source.length
          changed = source.flatten!
          changed_again = source.flatten!
          hash = {tag: [text, ['end']], name: 'value'}
          probe = {'a' => [1, text]} <= {'a' => [1, 'x'], 'b' => 'x'}
          cycle = []
          cycle << cycle
          recursive = begin
            cycle.flatten
            false
          rescue ArgumentError
            true
          end
          frozen = begin
            [1].freeze.flatten!
            false
          rescue FrozenError
            true
          end
          [200, {}, [
            copy.length.to_s, ':', original_length.to_s, ':', alias_value.join('|'), ':',
            changed.nil?.to_s, ':', changed_again.nil?.to_s, ':',
            hash.flatten(2)[4].to_s, ':', hash.flatten(-1)[2], ':', probe.to_s,
            ':', recursive.to_s, ':', frozen.to_s
          ]]
        end
    RUBY
  end
end
