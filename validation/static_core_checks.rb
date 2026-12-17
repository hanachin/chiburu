# frozen_string_literal: true

require_relative 'static_rack_checks'

module StaticCoreChecks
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
    %w[dispatch handle].each do |name|
      %i[wrap rethrow].each do |mode|
        raise "unused cause specialized in #{name}" unless counts[[mode, name]] < counts[[:read, name]]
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

  def self.run
    check_exception_cause
    check_exception_environment
    check_conditional_exception_store
    check_read_summaries
    check_request_lifetime
    check_weak_cache
    check_memoized_writes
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

        def plain(value, &nil); value; end
        def keyword(value, flag:, &nil); [value, flag].join('/'); end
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
          runner = ->(value, &nil) { value }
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
