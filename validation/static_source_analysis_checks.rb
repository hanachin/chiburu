# frozen_string_literal: true

require_relative 'static_rack_checks'

module StaticSourceAnalysisChecks
  module_function

  def run
    check_call_chain
    check_conditional_fields
    check_request_readers
    check_inline_returns
    check_return_consumers
    check_return_state
    check_return_observations
    check_pending_decisions
    check_continuation_parameters
    check_string_identity
    check_uri
    check_uri_delegation
  end

  def check_call_chain
    cases = [['/', 'abc'], ['/', 'other']]
    dispatch = cases + [['/', 'absent'], ['/', 'broken']]
    StaticRackChecks.compare('chained-dispatch', dispatch, oracle: :cruby, body: <<~'RUBY')
      class Card
        class << self
          KEY = 'abc'
          def find(text)
            raise ArgumentError if text == 'absent'
            return BrokenCard.new if text == 'broken'
            text == KEY ? NewCard.new : OldCard.new
          end
        end
      end
      class NewCard
        def rank; 3; end
      end
      class OldCard
        def rank; 5; end
      end
      class BrokenCard
        def rank; raise RangeError; end
      end

      def call(env)
        rank = Card.find(env['QUERY_STRING']).rank
        [200, {}, [rank.to_s]]
      rescue ArgumentError
        [400, {}, ['absent']]
      rescue RangeError
        [422, {}, ['broken']]
      end
    RUBY

    StaticRackChecks.compare('chained-mutation', cases, oracle: :cruby, body: <<~'RUBY')
      class Counter
        def initialize
          @n = 0
        end

        def add(text)
          @n += 1 if text == 'abc'
          self
        end

        def read
          @n
        end
      end

      def call(env)
        counter = Counter.new
        n = counter.add(env['QUERY_STRING']).read
        [200, {}, [n.to_s, ':', counter.read.to_s]]
      end
    RUBY
  end

  def check_conditional_fields
    cases = ['', 'one', '|two', 'one|two', '||three', 'red||青'].map { |query| ['/', query] }
    StaticRackChecks.compare('conditional-fields', cases, oracle: :cruby, body: <<~'RUBY') do |manifest|
      class Parts
        def load(text)
          @first = @last = nil
          a, b, c = text.split('|')
          @first = a if a && a.size > 0
          @created = b if b
          @last = c if c && c.size > 0
        end

        def describe
          [@first || '-', instance_variable_defined?(:@created).to_s, @last || '-'].join(':')
        end
      end

      def call(env)
        parts = Parts.new
        result = parts.load(env['QUERY_STRING'])
        [200, {}, [parts.describe, '/', result || '-']]
      end
    RUBY
      raise 'expected conditional writes to join' unless manifest.fetch('merged_forward_regions').positive?
    end
  end

  def check_request_readers
    cases = [['/', ''], ['/', '', '80'], ['/', '', '81']]
    StaticRackChecks.compare('request-reader-types', cases, oracle: :cruby, release_adapter: true, body: <<~'RUBY') do |manifest|
      class Reader
        def initialize(env)
          @env = env
          @cache = {}
        end

        def header
          @env['HTTP_X_SHIFT']
        end

        def default
          80
        end

        def port
          header || default
        end
      end

      def call(env)
        port = Reader.new(env).port
        [200, {}, [port != 80 ? 'text' : 'number', port != '80' ? '!' : '=']]
      end
    RUBY
      unless manifest.fetch('native_recursive_functions').any? { |body| body['entry']&.end_with?('Reader#port') }
        raise 'expected one shared request reader despite the unrelated cache'
      end
    end

    StaticRackChecks.compare('request-reader-conversion', cases, oracle: :cruby, release_adapter: true, body: <<~'RUBY') do |manifest|
      class Gate
        def initialize(env)
          @env = env
          @cache = {}
        end

        def accepts?
          token = @env['HTTP_X_SHIFT']
          return true unless token
          Array(nil).include?(token)
        end
      end

      class CustomGate < Gate
        def Array(value)
          ['80']
        end

        def custom?
          Array(nil).include?(@env['HTTP_X_SHIFT'])
        end
      end

      def call(env)
        [200, {}, [Gate.new(env).accepts?.to_s, ':', CustomGate.new(env).custom?.to_s]]
      end
    RUBY
      unless manifest.fetch('native_recursive_functions').any? { |body| body['entry']&.end_with?('Gate#accepts?') }
        raise 'expected a shared request reader using a Kernel conversion'
      end
    end
  end

  def check_inline_returns
    # Three independent ways past each guard. Compiling the next guard
    # separately for every return would visit the last response 3**5 times.
    keys = %w[A B C D E].map { |letter| "HTTP_X_#{letter}" }
    allowed = keys.to_h { |key| [key, 'open'] }
    cases = [{}, allowed, allowed.transform_values { 'other' }, *keys.map { |key| allowed.merge(key => 'stop') }]
    predicate = <<~'RUBY'
      def permitted?(input, allow:, other:)
        return true if input == allow
        return true if input == other
        return false if input == 'stop'
        true
      end
    RUBY
    guards = predicate + <<~'RUBY'
      def call(env)
        return [403, {}, ['a']] unless permitted?(env['HTTP_X_A'], allow: 'open', other: 'other')
        return [403, {}, ['b']] unless permitted?(env['HTTP_X_B'], allow: 'open', other: 'other')
        return [403, {}, ['c']] unless permitted?(env['HTTP_X_C'], allow: 'open', other: 'other')
        return [403, {}, ['d']] unless permitted?(env['HTTP_X_D'], allow: 'open', other: 'other')
        return [403, {}, ['e']] unless permitted?(env['HTTP_X_E'], allow: 'open', other: 'other')
        [200, {}, ['done']]
      end
    RUBY
    StaticRackChecks.compare('inline-guard-returns', cases, oracle: :cruby, release_adapter: true, body: guards) do |manifest|
      work = manifest.fetch('native_admission').fetch('work')
      raise "duplicated guard suffix: #{work}" if work.fetch('branch_forks') > keys.size * 5
    end

    # The value survives a call and an update. Make both the order and
    # number of updates observable, including on early failures.
    checks = keys.map do |key|
      <<~RUBY
        accepted = permitted?(env['#{key}'], allow: 'open', other: 'other')
        count += env['QUERY_STRING'].bytesize + 1
        return [403, {}, ['#{key}', count.to_s]] unless accepted
      RUBY
    end
    delayed = predicate + <<~RUBY
      def call(env)
        count = 0
        #{checks.join}
        [200, {}, ['done', count.to_s]]
      end
    RUBY
    delayed_cases = cases.map { |env| env.merge('QUERY_STRING' => 'abc') }
    StaticRackChecks.compare('saved-guard-returns', delayed_cases, oracle: :cruby, release_adapter: true, body: delayed) do |manifest|
      work = manifest.fetch('native_admission').fetch('work')
      raise "duplicated saved guards: #{work}" if work.fetch('instruction_visits') > 500
    end

    # The number of compatible early exits exceeds the arrival buffer.
    # Exercise returns on both sides of a partial reduction and the late
    # failing path, including the second guard after an early success.
    alternatives = 24.times.map { |i| "return true if text == 'v#{i}'" }.join("\n    ")
    pairs = [%w[v0 v23], %w[v17 stop], %w[stop v1], %w[v23 other], %w[other stop]]
    rows = pairs.map { |a, b| { 'HTTP_X_A' => a, 'HTTP_X_B' => b } }
    StaticRackChecks.compare('wide-guard-returns', rows, oracle: :cruby, release_adapter: true, body: <<~RUBY) do |manifest|
      def permitted?(text, reject:)
        #{alternatives}
        return false if text == reject
        true
      end
      def call(env)
        return [403, {}, ['a']] unless permitted?(env['HTTP_X_A'], reject: 'stop')
        return [403, {}, ['b']] unless permitted?(env['HTTP_X_B'], reject: 'stop')
        [200, {}, ['ok']]
      end
    RUBY
      work = manifest.fetch('native_admission').fetch('work')
      raise "duplicated wide guards: #{work}" if work.fetch('branch_forks') > 100
    end

    # The same split inside a separately analyzed method can exhaust the
    # per-body budget, causing every outer call to retry the entire chain.
    delegated = guards.sub('def call(env)', 'def check(env)') + <<~'RUBY'
      def forward(env)
        check(env)
      end
      def call(env)
        forward(env)
      end
    RUBY
    StaticRackChecks.compare('delegated-guard-returns', cases, oracle: :cruby, release_adapter: true, body: delegated) do |manifest|
      work = manifest.fetch('native_admission').fetch('work')
      raise "duplicated delegated guards: #{work}" if work.fetch('instruction_visits') > 1_000
    end

    StaticRackChecks.compare('inline-return-effects', [['/', 'left'], ['/', 'right'], ['/', 'error'], ['/', '']],
                             oracle: :cruby, release_adapter: true, body: <<~'RUBY')
      def choose(text, default:)
        @value = default
        if text == 'left'
          @value = 'L'
          return true
        end
        raise ArgumentError if text == 'error'
        return true if text == 'right'
        false
      ensure
        @value = @value + '!'
      end
      def call(env)
        result = choose(env['QUERY_STRING'], default: 'R')
        [200, {}, [result.to_s, @value]]
      rescue ArgumentError
        [400, {}, [@value]]
      end
    RUBY
  end

  def check_return_state
    cases = %w[early late first second].map { |word| ['/', word] }
    # The late path creates a regexp with a frozen source. On both paths
    # the caller consumes only the truth of the result.
    StaticRackChecks.compare('temporary-freeze', cases, oracle: :cruby, release_adapter: true,
                             join: 'joined_return_state',
                             body: <<~'RUBY')
      def allowed?(value, fallback:)
        return false if value == 'early'
        return false unless 'text/plain' =~ /json/
        fallback
      end
      def call(env)
        status = allowed?(env['QUERY_STRING'], fallback: true) ? 403 : 200
        [status, {}, ['ok']]
      end
    RUBY

    # Both exits fail the guard, but the caller can still see the write.
    StaticRackChecks.compare('return-fields', cases, oracle: :cruby, release_adapter: true,
                             join: 'joined_return_values', body: <<~'RUBY')
      class Check
        attr_reader :number
        def initialize
          @number = 0
        end
        def allowed?(value, fallback:)
          if value == 'early'
            @number = 3
            return false
          end
          @number = fallback
          return false unless 'text/plain' =~ /json/
          true
        end
      end
      def call(env)
        check = Check.new
        status = check.allowed?(env['QUERY_STRING'], fallback: 5) ? 200 : 403
        [status, {}, [check.number.to_s]]
      end
    RUBY

    # A write before the exception survives the unwind. Both the normal
    # caller and its handler must use the values from the incoming edge.
    program = <<~'RUBY'
      def update(key, fallback:)
        if key == 'early'
          @number = 3
          return false
        end
        @number = 5
        return false if key == 'late'
        if key == 'first'
          @number = 7
          raise ArgumentError, 'A'
        end
        @number = fallback
        raise ArgumentError, 'B'
      end
      def call(env)
        @number = 0
        result = update(env['QUERY_STRING'], fallback: 9)
        [200, {}, [result.to_s, @number.to_s]]
      rescue ArgumentError => e
        [400, {}, [e.message, @number.to_s]]
      end
    RUBY

    %w[adaptive breadth depth reverse random:42].each do |order|
      StaticRackChecks.compare("return-and-rescue-state-#{order}", cases, oracle: :cruby,
                               release_adapter: true, body: program,
                               environment: { 'CHIBURU_ANALYSIS_ORDER' => order })
    end

    StaticRackChecks.compare('rescue-inputs', cases, oracle: :cruby, release_adapter: true,
                             join: 'joined_handler_inputs', body: <<~'RUBY')
      def call(env)
        if env['QUERY_STRING'] == 'early'
          number = 11
          raise ArgumentError, 'left'
        else
          number = 22
          raise ArgumentError, 'right'
        end
      rescue ArgumentError => error
        [400, {}, [error.message, number.to_s]]
      end
    RUBY
  end

  def check_return_consumers
    # An unused value can still raise. A value consumed by arithmetic can
    # share an ordinary stop without breaking up an optimized instruction.
    keys = %w[A B C D E].map { |letter| "HTTP_X_#{letter}" }
    calls = keys.map { |key| "points(env['#{key}'], fallback: 1)" }
    cases = [{}, keys.to_h { |key| [key, 'yes'] }, { 'HTTP_X_B' => 'also' },
             { 'HTTP_X_E' => 'error' }, { 'HTTP_X_BAD' => 'error' }]
    StaticRackChecks.compare('return-consumers', cases, oracle: :cruby, release_adapter: true, body: <<~RUBY) do |manifest|
      def points(text, fallback:)
        return 1 if text == 'yes'
        return 1 if text == 'also'
        raise ArgumentError if text == 'error'
        fallback
      end
      def call(env)
        total = 0
        points(env['HTTP_X_BAD'], fallback: 0)
        #{calls.map { |call| "total += #{call}" }.join("\n")}
        [200, {}, [total.to_s]]
      rescue ArgumentError
        [400, {}, [total.to_s]]
      end
    RUBY
      work = manifest.fetch('native_admission').fetch('work')
      raise "duplicated arithmetic consumers: #{work}" if work.fetch('instruction_visits') > 500
    end
  end

  def check_return_observations
    cases = %w[first second error].product(%w[truth nil exact]).map do |choice, use|
      { 'QUERY_STRING' => choice, 'HTTP_X_USE' => use }
    end
    # All three callers share the same predicate. The two normal returns
    # agree on truth but differ both as Ruby values and under a nil test.
    StaticRackChecks.compare('return-observations', cases, oracle: :cruby, release_adapter: true, body: <<~'RUBY')
      def pick(first)
        return false if first
        nil
      end
      def relay(first)
        pick(first)
      end
      def guarded(input)
        raise ArgumentError if input == 'error'
        relay(input == 'first')
      ensure
        @recorded = 'finished'
      end
      def call(env)
        input = env['QUERY_STRING']
        first = input == 'first'
        answer = case env['HTTP_X_USE']
        when 'truth'
          flag = relay(first)
          flag ? 'yes' : 'no'
        when 'nil'
          relay(first)&.to_s || 'missing'
        else
          value = relay(first)
          value ? 'yes' : value.to_s
        end
        guarded(input)
        [200, {}, [answer, @recorded]]
      rescue ArgumentError
        [400, {}, [answer, @recorded]]
      end
    RUBY
  end

  def check_pending_decisions
    routes = [{}, { 'HTTP_X_A' => 'a' }, { 'HTTP_X_B' => 'b' }, { 'HTTP_X_C' => 'c' }]
    cases = routes.product(%w[yes no]).map { |route, text| route.merge('QUERY_STRING' => text) }
    # A deeper elsif can still reach the first callee. Keep the input open
    # until the remaining callers have had a chance to supply their values.
    StaticRackChecks.compare('pending-decisions', cases, oracle: :cruby, release_adapter: true,
                             join: 'joined_pending_decision', body: <<~'RUBY') do |manifest|
      def decide(test, default:)
        return 'accept' if test
        default
      end
      def call(env)
        test = env['QUERY_STRING'] == 'yes'
        fallback = 'reject'
        answer = if env['HTTP_X_A'] == 'a'
          decide(test, default: fallback)
        elsif env['HTTP_X_B'] == 'b'
          decide(test, default: fallback)
        elsif env['HTTP_X_C'] == 'c'
          decide(test, default: fallback)
        else
          decide(test, default: fallback)
        end
        [200, {}, [answer]]
      end
    RUBY
      work = manifest.fetch('native_admission').fetch('work')
      raise "repeated callee split: #{work}" if work.fetch('branch_forks') > 4
    end

    StaticRackChecks.compare('forwarded-decisions', cases.first(4), oracle: :cruby, release_adapter: true,
                             join: 'joined_pending_decision', body: <<~'RUBY')
      def choose(test, fallback:)
        return 'pass' if test
        fallback
      end
      def left(test, fallback:)
        choose(test, fallback: fallback)
      end
      def right(test, fallback:)
        choose(test, fallback: fallback)
      end
      def call(env)
        test = env['QUERY_STRING'] == 'yes'
        fallback = 'reject'
        answer = if env['HTTP_X_A'] == 'a'
          left(test, fallback: fallback)
        else
          right(test, fallback: fallback)
        end
        [200, {}, [answer]]
      end
    RUBY

    # The same instruction and condition do not identify a continuation.
    # Both the normal result and the rescue must observe the right write.
    StaticRackChecks.compare('observable-decisions', cases.first(4), oracle: :cruby, release_adapter: true,
                             body: <<~'RUBY')
      def choose(test, fallback:)
        raise ArgumentError if test
        fallback
      end
      def call(env)
        test = env['QUERY_STRING'] == 'yes'
        answer = if env['HTTP_X_A'] == 'a'
          @label = 'first'
          choose(test, fallback: 'a')
        else
          @label = 'second'
          choose(test, fallback: 'b')
        end
        [200, {}, [@label, answer]]
      rescue ArgumentError
        [400, {}, [@label]]
      end
    RUBY
  end

  def check_continuation_parameters
    cases = %w[yes no].product(%w[a other], %w[b other]).map do |query, first, second|
      { 'QUERY_STRING' => query, 'HTTP_X_A' => first, 'HTTP_X_B' => second }
    end
    # The test, the fallback and the caller local vary independently. A
    # conditional on the first path's guard would give the wrong response.
    StaticRackChecks.compare('continuation-arguments', cases, oracle: :cruby, release_adapter: true,
                             join: 'joined_parameterized_decision', body: <<~'RUBY') do |manifest|
      def decide(test, fallback:)
        return 'accept' if test
        fallback
      end
      def call(env)
        left = env['HTTP_X_A'] == 'a'
        right = env['HTTP_X_B'] == 'b'
        if env['QUERY_STRING'] == 'yes'
          n = 1
          amount = decide(left, fallback: 30)
        else
          n = 2
          amount = decide(right, fallback: 40)
        end
        [200, {}, [amount.to_s, n.to_s]]
      end
    RUBY
      work = manifest.fetch('native_admission').fetch('work')
      raise "independent tests expanded twice: #{work}" if work.fetch('branch_forks') > 2
    end

    StaticRackChecks.compare('continuation-depth', cases.reverse, oracle: :cruby, release_adapter: true,
                             join: 'joined_parameterized_decision', body: <<~'RUBY')
      def decide(test, fallback:)
        return 'accept' if test
        fallback
      end
      def outer(test, fallback:)
        inner(test, fallback: fallback)
      end
      def inner(test, fallback:)
        decide(test, fallback: fallback)
      end
      def call(env)
        left = env['HTTP_X_A'] == 'a'
        right = env['HTTP_X_B'] == 'b'
        amount = if env['QUERY_STRING'] == 'yes'
          outer(left, fallback: 30)
        else
          decide(right, fallback: 40)
        end
        [200, {}, [amount.to_s]]
      end
    RUBY
  end

  def check_string_identity
    StaticRackChecks.compare('private-delete', [['/', 'abc'], ['/', 'a_b'], ['/', '猫__'], ['/', '']],
                             oracle: :cruby, release_adapter: true, body: <<~'RUBY')
      def call(env)
        text = env['QUERY_STRING'].to_s.dup
        other = text
        text.delete!('_')
        changed = text.delete!('b')
        [200, {}, [other, ':', changed.nil?.to_s, ':', text]]
      end
    RUBY

    cases = [['/', ''], ['/', 'changed'], ['/', 'α']]
    StaticRackChecks.compare('chain-freeze', cases, oracle: :cruby, body: <<~'RUBY')
      class Note
        def self.build(text)
          text.freeze unless text.empty?
          new
        end

        def count
          2
        end
      end

      def call(env)
        text = env['QUERY_STRING'].dup
        count = Note.build(text).count
        [200, {}, [text.frozen?.to_s, count.to_s]]
      end
    RUBY

    StaticRackChecks.compare('alias-fields', cases, oracle: :cruby, body: <<~'RUBY')
      class Note
        def pick(text)
          @value = nil
          @value = text if text.size > 0
        end

        def report
          @value || 'empty'
        end
      end

      def call(env)
        text = env['QUERY_STRING'].dup
        note = Note.new
        value = note.pick(text)
        text << '!'
        [200, {}, [note.report, ':', value || '-']]
      end
    RUBY
  end

  def check_uri
    urls = ['https://example.org:443/doc?q#part', '//user@host:80/', 'https://[::1]/',
            'ldap://server/dn?a?one?c?d', 'relative', '', 'http://bad host/', '%',
            'https://example.com?x=+', 'https://h?#', 'http://localhost', 'file://localhost/a',
            'file://server/a', 'ftp://user@ftp.example.org/pub/x', 'https://host/犬']
    read_host = <<~'RUBY'
      def call(env)
        host = URI.parse(env['QUERY_STRING']).host
        [200, {}, [host.to_s]]
      rescue URI::InvalidURIError
        [400, {}, ['invalid']]
      end
    RUBY
    compare_uri('uri-host', urls.map { |url| ['/', url] }, read_host)
    override = <<~'RUBY'
      class URI::File
        def set_host(value)
          @host = 'custom'
        end
      end
    RUBY
    compare_uri('uri-overridden-host', [['/', 'file://localhost/a'], ['/', 'https://example.org/']],
                read_host, setup: override)

    compare_uri('uri-setters', [['/a', ''], ["/b\n", "a+b\t\n"], ['/a b', 'x=#%20'], ['/犬', '猫']], <<~'RUBY')
      class Address < URI::Generic
        def initialize
        end
      end

      def call(env)
        address = Address.new
        address.query = env['QUERY_STRING']
        address.fragment = env['PATH_INFO']
        [200, {}, [address.query, ':', address.fragment]]
      end
    RUBY

    queries = ['', 'a', '?one', '??(date=*)', '???d', 'a??c?', 'a?b?c?d', 'a?b?c?d?e', '犬?猫?魚?鳥']
    compare_uri('ldap-fields', queries.map { |query| ['/', query] }, <<~'RUBY')
      class Directory < URI::LDAP
        def initialize
        end

        def unpack(query)
          @query = query
          result = parse_query
          [@attributes, @scope, @filter, @extensions, result].map { |v| v || '-' }.join(':')
        end
      end

      def call(env)
        [200, {}, [Directory.new.unpack(env['QUERY_STRING'])]]
      end
    RUBY
  end

  def check_uri_delegation
    cases = %w[a+b %2B%00 %FF %E6%B2%96 %ZZ].map { |query| ['/', query] }
    decoders = <<~'RUBY'
      def call(env)
        input = env['QUERY_STRING'].to_s
        [200, {}, [URI.decode_www_form_component(input), '|', URI.decode_uri_component(input)]]
      rescue ArgumentError => error
        [400, {}, [error.message]]
      end
    RUBY
    compare_uri('uri-delegated', cases, decoders, uri_host: true)
    # Both public methods still have their original bytecode.
    override = <<~'RUBY'
      module URI
        def self._decode_uri_component(pattern, input, encoding)
          'custom-' + input
        end
      end
    RUBY
    compare_uri('uri-replaced-decoder', cases, decoders, uri_host: true, expect_import: false, setup: override)
    table = <<~'RUBY'
      module URI
        TBLDECWWWCOMP_ = { '+' => 'plus', '%2B' => 'escaped' }.freeze
      end
    RUBY
    compare_uri('uri-custom-table', [['/', 'a+b'], ['/', '%2B']], <<~'RUBY', uri_host: true, expect_import: false, setup: table)
      def call(env)
        [200, {}, [URI.decode_www_form_component(env['QUERY_STRING'].to_s)]]
      end
    RUBY
  end

  def compare_uri(name, cases, body, uri_host: false, expect_import: uri_host, setup: '')
    Dir.mktmpdir(name) do |directory|
      app = File.join(directory, 'app.rb')
      File.write(app, "require 'uri'\n#{setup}\nclass Site\n#{body}\nend\nChiburu.run(Site.new)\n")
      environment = { 'CHIBURU_URI_HOST' => uri_host ? '1' : '0', 'WASM_OPT' => ENV['WASM_OPT'] }
      StaticRackChecks.compare(name, cases, source: app, oracle: :cruby, release_adapter: true,
                              environment: environment) do |manifest|
        imported = manifest.fetch('host_imports').any? { |_, op| op == 'decode-component' }
        raise "#{name}: unexpected URI delegation" unless imported == expect_import
      end
    end
  end
end
