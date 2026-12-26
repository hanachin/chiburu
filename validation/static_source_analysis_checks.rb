# frozen_string_literal: true

require_relative 'static_rack_checks'

module StaticSourceAnalysisChecks
  module_function

  def run
    check_call_chain
    check_conditional_fields
    check_request_readers
    check_inline_returns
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
    guards = <<~'RUBY'
      def permitted?(input, allow:, other:)
        return true if input == allow
        return true if input == other
        return false if input == 'stop'
        true
      end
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
