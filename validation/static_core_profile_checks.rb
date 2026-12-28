# frozen_string_literal: true

require_relative 'static_rack_checks'
require_relative 'static_array_alias_checks'

module StaticCoreProfileChecks
  def self.check_callback_recursion
    cases = [['', ''], ['xy', ''], ['沖縄', ''], ["\xff".b, '']]
    StaticRackChecks.compare('callback-recursion', cases, oracle: :cruby,
                             environment: { 'CHIBURU_NATIVE_ANALYSIS_TOTAL_BUDGET' => '250' }, body: <<~'RUBY')
      def first_byte(text)
        return text if text.bytesize <= 1
        method(:first_byte).call(text.byteslice(0, text.bytesize - 1))
      end

      def last_byte(text)
        return text if text.bytesize <= 1
        method(:last_byte).call(text.byteslice(1, text.bytesize - 1))
      end

      def call(env)
        text = env['PATH_INFO'].to_s.b
        [200, {}, [first_byte(text), last_byte(text)]]
      end
    RUBY

    unused = {
      'unused-recursive-callback' => '[].each(&method(:result)); { answer: text }',
      'ignored-recursive-block' => 'label = callback_label(&method(:result)); { answer: label + text }'
    }
    unused.each do |name, result_body|
      StaticRackChecks.compare(name, cases, oracle: :cruby,
                               environment: { 'CHIBURU_NATIVE_ANALYSIS_TOTAL_BUDGET' => '200' }, body: <<~RUBY)
        def visit(text)
          bounce(text)
        end

        def bounce(text)
          text.empty? ? text : visit(text.byteslice(1, text.bytesize - 1))
        end

        def callback_label(&callback)
          "ok"
        end

        def result(text)
          #{result_body}
        end

        def call(env)
          text = env['PATH_INFO'].to_s.b
          suffix = visit(text)
          [200, {}, [result(text)[:answer], suffix]]
        end
      RUBY
    end
  end

  def self.check_array_first_dispatch
    cases = [['/none', ''], ['/one', 'value'], ['/two', '沖縄']]
    StaticRackChecks.compare('array-first-dispatch', cases, oracle: :cruby, body: <<~'RUBY')
      class CustomFirst < Array
        def first
          'from first'
        end
      end

      def call(env)
        value = env['QUERY_STRING'].to_s
        items = case env['PATH_INFO']
        when '/none' then []
        when '/one' then [value]
        else [value, 'tail']
        end
        head = items.first
        same = head.equal?(value)
        [200, {}, [head.to_s, '/', same.to_s, '/', CustomFirst.new.first]]
      end
    RUBY
  end

  def self.check_forwarded_environment_reads
    cases = [['/plain', '', nil], ['/present', '', '沖縄']]
    StaticRackChecks.compare('forwarded-environment-reads', cases, oracle: :cruby, body: <<~'RUBY')
      class Reader
        KEY = 'HTTP_X_SHIFT'.freeze
        def initialize(fields); @fields = fields; end
        def field(key); @fields[key]; end
        def configured; field(KEY); end
      end

      class OverrideReader < Reader
        def field(key); key; end
      end

      def call(env)
        reader = Reader.new(env)
        before = reader.configured.to_s
        env['HTTP_X_SHIFT'] = 'written'
        after = reader.configured
        direct = reader.field('HTTP_X_SHIFT')
        overridden = OverrideReader.new(env).configured
        [200, {}, [before, '/', after, '/', direct, '/', overridden]]
      end
    RUBY
  end

  def self.check_composed_request_reads
    cases = [['/plain', '', nil], ['/present', '', 'other'], ['/error', '', 'raise']]
    StaticRackChecks.compare('composed-request-reads', cases, oracle: :cruby, body: <<~'RUBY')
      class Reader
        def initialize(env); @env = env; end
        def input; @env['HTTP_X_SHIFT']; end
        def parse(text)
          raise ArgumentError if text == 'raise'
          text ? [text, 'set'] : []
        end
        def result; parse(input)[0]; end
      end

      def call(env)
        reader = Reader.new(env)
        begin
          before = reader.result.to_s
        rescue ArgumentError
          before = 'rescued'
        ensure
          env['HTTP_X_SHIFT'] = 'changed'
        end
        [200, {}, [before, '/', reader.result.to_s]]
      end
    RUBY
  end

  def self.check_splat_continuation
    StaticRackChecks.compare('splat-with-trailing-argument', [['', ''], ['/x', 'v']], oracle: :cruby, body: <<~'RUBY')
      def fields(text)
        return [text, 'empty'] if text.empty?
        [text, 'full']
      end
      def format_fields(first, second, last)
        [200, {}, [first, '/', second, '/', last]]
      end
      def call(env)
        format_fields(*fields(env['QUERY_STRING'].to_s), 'end')
      end
    RUBY
  end

  def self.check_captured_reader
    StaticRackChecks.compare('captured-reader', [['/one', ''], ['/沖縄', '']], oracle: :cruby, body: <<~'RUBY')
      setting = 'first'
      define_method(:setting) { setting }
      define_method(:replace_setting) { |value| setting = value }

      def call(env)
        first = setting
        replace_setting(env['PATH_INFO'])
        second = setting
        replace_setting('last')
        last = setting
        replace_setting(first)
        [200, {}, [first, '/', second, '/', last]]
      end
    RUBY
  end

  def self.check_captured_continuations
    paths = ['', 'read'].product([''])
    StaticRackChecks.compare('restored-frame', paths, oracle: :cruby, join: 'joined_caller_state', body: <<~'RUBY')
      limit = 7
      define_method(:read_limit) { limit }
      def call(env)
        path = env['PATH_INFO']
        read_limit if path.empty?
        [200, {}, [read_limit.to_s, path]]
      end
    RUBY

    StaticRackChecks.compare('restored-reader', paths, oracle: :cruby, join: 'joined_caller_state', body: <<~'RUBY')
      setting = 'start'
      define_method(:read_setting) { setting }
      def call(env)
        path = env['PATH_INFO']
        read_setting.size if path.empty?
        [200, {}, [read_setting, path]]
      end
    RUBY

    cases = %w[read mutate freeze replace raise].product([''])
    StaticRackChecks.compare('restored-effects', cases, oracle: :cruby, body: <<~'RUBY')
      setting = 'start'
      define_method(:read_setting) { setting }
      define_method(:write_setting) { |text| setting = text }

      def call(env)
        path = env['PATH_INFO']
        begin
          read_setting.freeze if path == 'freeze'
          write_setting(path) if path == 'replace'
          if path == 'mutate'
            other = read_setting
            other << '!'
          end
          raise ArgumentError, read_setting if path == 'raise'
        rescue ArgumentError => error
          write_setting(error.message + '?')
        ensure
          current = read_setting
          write_setting('start')
        end
        [200, {}, [current, '/', current.frozen?.to_s]]
      end
    RUBY

    cases = %w[normal break return raise].product([''])
    StaticRackChecks.compare('restored-exits', cases, oracle: :cruby, body: <<~'RUBY')
      count = 7
      define_method(:count_now) { count }
      define_method(:set_count) { |n| count = n }

      def step
        yield
        'normal'
      end

      def run(path)
        result = step do
          begin
            count_now if path == 'normal'
            break 'break' if path == 'break'
            return 'return' if path == 'return'
            raise ArgumentError if path == 'raise'
          ensure
            set_count(count_now + 1)
          end
        end
        result + '!'
      rescue ArgumentError
        'rescue'
      end

      def call(env)
        result = run(env['PATH_INFO'])
        n = count_now
        set_count(7)
        [200, {}, [result, '/', n.to_s]]
      end
    RUBY
  end

  def self.check_guarded_store
    [
      ['guarded-store', %w[/array /wrap /error /side-effect /frozen /override], 'guarded_store'],
      ['guarded-store-native', ['', '/沖縄', '/ordinary'], 'native_guarded_store']
    ].each do |name, paths, decision|
      Dir.mktmpdir(name) do |directory|
        profile = File.join(directory, 'profile.json')
        source = File.join(__dir__, 'fixtures', name, 'app.rb')
        StaticRackChecks.compare(name, paths.map { |path| [path, ''] }, source: source,
                                 oracle: :cruby, release_adapter: true,
                                 environment: { 'CHIBURU_NATIVE_ANALYSIS_PROFILE' => profile })
        counts = JSON.parse(File.read(profile)).fetch('passes').last.fetch('join_decisions')
        raise "#{name} did not use #{decision}" unless counts.fetch(decision, 0).positive?
      end
    end
  end

  def self.check_tail_returns
    cases = [['/plain', ''], ['/error', ''], ['/沖縄', '']]
    StaticRackChecks.compare('tail-return-with-ensure', cases, oracle: :cruby, body: <<~'RUBY')
      def leaf(path)
        raise 'leaf error' if path == '/error'
        path + '!'
      end

      def middle(path); leaf(path); end
      def outer(path); middle(path); end

      def guarded(path)
        outer(path)
      ensure
        @seen = path + '?'
      end

      def call(env)
        path = env['PATH_INFO'].to_s
        first = path == '/error' ? '-' : outer(path)
        second = begin
          guarded(path)
        rescue RuntimeError => error
          error.message
        end
        [200, {}, [first, '/', second, '/', @seen]]
      end
    RUBY
  end

  def self.check_source_return_continuation
    inputs = [['/plain', ''], ['/error', ''], ['/沖縄', '']]
    Dir.mktmpdir('source-return-continuation') do |directory|
      profile = File.join(directory, 'profile.json')
      StaticRackChecks.compare('source-return-continuation', inputs, oracle: :cruby,
                               environment: { 'CHIBURU_NATIVE_ANALYSIS_PROFILE' => profile },
                               body: <<~'RUBY')
        def record_return(value)
          @seen = value
          raise 'record failed' if value == '/error'
          value
        ensure
          @closed = 'closed'
        end

        def call(env)
          result = record_return(env['PATH_INFO'])
          copy = result
          same = copy ? @seen.equal?(copy).to_s : 'absent'
          [200, {}, [copy.to_s, '/', same, '/', @closed]]
        rescue RuntimeError => error
          [200, {}, [error.message, '/', @closed]]
        end
      RUBY
      counts = JSON.parse(File.read(profile)).fetch('passes').last.fetch('join_decisions')
      unless ENV['CHIBURU_CONTINUE_SOURCE_RETURNS'] == '0' || counts.fetch('continued_source_return', 0).positive?
        raise 'expected a continued source return'
      end
    end
  end

  def self.check_forwarded_reader
    StaticRackChecks.compare('forwarded-reader', [['/one', ''], ['/沖縄', '']], oracle: :cruby, body: <<~'RUBY')
      class Item
        attr_reader :text
        def initialize(text); @text = text; end
      end
      class DerivedItem < Item
        def text; 'inner override'; end
      end
      class Reader
        def initialize(item); @item = item; end
        def value(other = nil)
          return 'block' if block_given?
          return other if other
          item.text
        end
        private
        attr_reader :item
      end
      class DerivedReader < Reader
        def item; Item.new('outer override'); end
      end
      class GuardReader < Reader
        def block_given?; true; end
      end

      def call(env)
        item = Item.new(env['PATH_INFO'])
        reader = Reader.new(item)
        [200, {}, [reader.value, '/', reader.value('argument'), '/', reader.value { 1 }, '/',
                   DerivedReader.new(item).value, '/', Reader.new(DerivedItem.new('unused')).value,
                   '/', GuardReader.new(item).value]]
      end
    RUBY
  end

  def self.check_optional_call_prefix
    StaticRackChecks.compare('optional-call-prefix', [['/one', ''], ['/沖縄', '']], oracle: :cruby, body: <<~'RUBY')
      class OptionalReader
        def read(value = nil, &block)
          return yield if block_given?
          value || 'default'
        end

        def supplied?(value = nil)
          return 'guard' if block_given?
          value || 'none'
        end
      end

      class OverrideReader < OptionalReader
        def block_given?
          true
        end
      end

      def call(env)
        reader = OptionalReader.new
        override = OverrideReader.new
        [200, {}, [reader.read, '/', reader.read(env['PATH_INFO']), '/',
                   reader.read { 'block' }, '/', reader.supplied?, '/', override.supplied?]]
      end
    RUBY
  end

  def self.check_saved_hash_index
    StaticRackChecks.compare('frozen-hash-index', [['/keep', ''], ['/replace', '']], oracle: :cruby, body: <<~'RUBY')
      KEY = 'a'.freeze
      TABLE = Hash.new('missing')
      TABLE[KEY] = KEY

      def call(env)
        first = TABLE['a']
        size = first.bytesize
        before = TABLE['a']
        if env['PATH_INFO'] == '/replace'
          TABLE['a'] = 'changed'
        end
        after = TABLE['a']
        [200, {}, [size.to_s, '/', before, '/', after, '/', TABLE['absent']]]
      end
    RUBY
  end

  def self.check_branch_continuations
    paths = (0...16).map do |mask|
      ['/' + %w[a b c d].each_with_index.filter_map { |letter, index| letter if mask[index] == 1 }.join, '']
    end
    StaticRackChecks.compare('branch-continuations', paths,
                             source: File.join(__dir__, 'branch_continuations.rb'),
                             oracle: :cruby, join: 'joined_caller_values')
  end

  def self.check_anchored_routes
    paths = ["/posts", "/posts\n", "/posts/", "/users/", "/users/one",
             "/users/one/two", "/users/沖縄", "", "/"].map { |path| [path, ''] }
    StaticRackChecks.compare('anchored-route-facts', paths,
                             source: File.join(__dir__, 'anchored_route_facts.rb'), oracle: :cruby)
  end

  def self.check_inherited_hash_lookup
    cases = [['', ''], ['/story', '', nil, 'slug'], ['/沖縄', '', nil, 'unknown']]
    StaticRackChecks.compare('inherited-hash-lookup', cases, oracle: :cruby, body: <<~'RUBY')
      class InputHash < Hash
        def key?(key)
          super(key)
        end

        def delete(key)
          super(key)
        end
      end

      def call(env)
        values = InputHash.new
        values['slug'] = 'named'
        values[nil] = 'nil'
        key = env['HTTP_X_ALT']
        found = values.key?(key)
        deleted = values.delete(key)
        [200, {}, [found.to_s, '/', deleted.to_s, '/', values.key?(key).to_s]]
      end
    RUBY
  end

  def self.check_shared_saved_array
    cases = [['/', '', nil, '1'], ['/', ''], ['/', '', nil, '1']]
    # Each Wasm request uses a new instance of the captured initialization state.
    expected = ->(env) { env['HTTP_X_ALT'] ? '0/1/0' : '0/0/0' }
    StaticRackChecks.compare('shared-saved-array', cases, oracle: expected, includes: %w[native0], body: <<~'RUBY')
      SHARED = []
      OTHER = []

      def expose(env)
        env['app.shared'] = SHARED
        env['app.other'] = OTHER
        SHARED << 7 if env['HTTP_X_ALT']
        nil
      end

      def call(env)
        previous = SHARED
        before = previous.size
        expose(env)
        [200, {}, [before.to_s, '/', previous.size.to_s, '/', OTHER.size.to_s]]
      end
    RUBY

    StaticRackChecks.compare('shared-saved-array-class', [['/', '']], oracle: :cruby, body: <<~'RUBY')
      SHARED = []

      def expose(env)
        env['app.shared'] = SHARED
        nil
      end

      def call(env)
        expose(env)
        SHARED << Object
        [200, {}, [SHARED.size.to_s]]
      end
    RUBY

    StaticRackChecks.compare('shared-saved-array-branch-limit', [['/', ''], ['/', '', nil, '1']],
                             oracle: :cruby, environment: {'CHIBURU_NATIVE_BRANCH_BUDGET' => '2'}, body: <<~'RUBY')
      SHARED = []

      def expose(env)
        env['app.shared'] = SHARED
        SHARED << 'one' if env['HTTP_X_ALT']
        nil
      end

      def call(env)
        expose(env)
        size = SHARED.size
        label = if size == 0
          'empty'
        elsif size == 1
          'one'
        elsif size == 2
          'two'
        elsif size == 3
          'three'
        else
          'many'
        end
        [200, {}, [label]]
      end
    RUBY
  end

  def self.check_request_field_contract
    Dir.mktmpdir('chiburu-request-fields-') do |dir|
      source = File.join(dir, 'app.rb')
      File.write(source, <<~'RUBY')
        class RequestFields
          def call(env)
            supplied = env.key?('app.internal')
            env['app.internal'] = 'written'
            path = env['PATH_INFO']
            binary = path.encoding == Encoding::BINARY
            [200, {}, [supplied.to_s, ':', binary.to_s, ':', path, ':', env['OTHER_KEY'].to_s, ':', env['app.internal']]]
          end
        end
        Chiburu.run RequestFields.new
      RUBY
      options = JSON.generate(request_field_names: %w[PATH_INFO OTHER_KEY MODE],
                              required_request_fields: %w[PATH_INFO], optional_request_fields: { 'MODE' => 'ok' },
                              request_fields_utf8: true)
      release = RackRelease.build(source, File.join(dir, 'build'), environment: {
        'CHIBURU_BUILD_OPTIONS' => options, 'WASM_OPT' => ''
      })
      sources = ['', '/admin/test', '/admin/%E6%B2%96%E7%B8%84', '/admin/%2F%FF',
                 '/admin/../public', '/admin/%2e%2e/public', '/沖縄']
      accepted = sources.map do |value|
        { 'PATH_INFO' => value }
      end
      # Equal-length keys must select distinct slots, independent of wire order.
      accepted << { 'OTHER_KEY' => '沖縄', 'MODE' => 'ok', 'PATH_INFO' => '/' }
      accepted << { 'PATH_INFO' => '/', 'OTHER_KEY' => 'second' }
      rejected = [
        {}, { 'OTHER_KEY' => 'only' }, { 'PATH_INFO' => '/', 'app.internal' => 'from-wire' },
        { 'PATH_INFO' => "\xff".b }, { 'PATH_INFO' => '/', 'OTHER_KEY' => "\xff".b },
        { 'PATH_INFO' => '/', 'MODE' => 'no' }, { 'PATH_INFO' => '/', 'rack.test' => '' },
        { 'PATH_INFO' => '/', 'PATH_INF0' => '' }, { 'PATH_INFO' => '/', "PATH_INF\xff".b => '' },
        [['PATH_INFO', ''], ['PATH_INFO', 'again']],
        [['OTHER_KEY', ''], ['PATH_INFO', '/'], ['OTHER_KEY', '']]
      ]
      path = File.join(dir, 'requests.json')
      frames = (accepted + rejected).map do |fields|
        values = fields.flat_map { |name, value| [StaticRackChecks.sized(name), StaticRackChecks.sized(value)] }
        [fields.size].pack('V') + values.join.b + [0].pack('V')
      end
      # Truncate the name, the value and the final body length.
      frames.concat([9, 18, frames[1].bytesize - 1].map { |length| frames[1].byteslice(0, length) })
      File.write(path, JSON.generate(frames.map.with_index do |payload, id|
        {id: id, raw_hex: payload.unpack1('H*'), host: []}
      end))
      actual = JSON.parse(StaticRackChecks.capture(ENV.fetch('NODE', 'node'),
        File.join(__dir__, 'execute_host.mjs'), File.join(release, 'app.wasm'), path, '--reject-imports'))
      accepted.zip(actual).each do |fields, reply|
        expected = StaticRackChecks.response_frame(200, "false:true:#{fields.fetch('PATH_INFO')}:#{fields['OTHER_KEY']}:written")
        raise "unexpected admitted request: #{reply}" unless reply['status'] == 0 && reply['hex'] == expected
      end
      rejected = actual.drop(accepted.size)
      raise "unexpected forbidden request: #{rejected}" unless rejected.size == frames.size - accepted.size && rejected.all? { |reply| reply['status'] == 1 && reply['hex'].empty? && reply['calls'].empty? }
      puts "request field contract: #{accepted.size + rejected.size} Wasm requests matched"
    end
  end

  def self.check_delegated_array_read
    cases = [['/default', '', nil], ['/single', '', 'one'], ['/many', '', 'one, two'], ['/blank', '', '  ']]
    StaticRackChecks.compare('delegated-array-read', cases, oracle: :cruby, body: <<~'APP') do |manifest|
      class Chooser
        def initialize(fields)
          @fields = fields
        end
        def fields(value)
          value.strip.split(/[, \t]+/)
        end
        def preferred
          value = @fields['HTTP_X_SHIFT']
          fields(value).last if value
        end
        def fallback
          @fields['PATH_INFO']
        end
        def choose
          preferred || fallback
        end
      end
      def call(env)
        [200, {}, [Chooser.new(env).choose]]
      end
    APP
      functions = manifest.fetch('native_recursive_functions')
      unless functions.any? { |f| f['source_environment'] && f['entry'].end_with?('#fields') }
        raise 'expected a shared method returning split fields'
      end
    end
  end

  def self.check_conditional_array_replacement
    cases = [['keep', 'one'], ['clear', 'two']]
    Dir.mktmpdir('chiburu-conditional-array') do |directory|
      profile = File.join(directory, 'profile.json')
      StaticRackChecks.compare('conditional-array-replacement', cases, oracle: :cruby,
                               environment: {'CHIBURU_NATIVE_ANALYSIS_PROFILE' => profile}, body: <<~'APP')
        def replace(pair, clear)
          previous = pair[1]
          if clear
            previous.release if previous.respond_to?(:release)
            pair[1] = []
          end
          pair
        end
        def call(env)
          previous = [env['QUERY_STRING'].to_s]
          pair = ['name', previous]
          result = replace(pair, env['PATH_INFO'] == 'clear')
          result[1] << '!'
          [200, {}, [result[0], '/', result[1].join, '/', previous.join, '/', pair[1].join]]
        end
      APP
      counts = JSON.parse(File.read(profile)).fetch('passes').last.fetch('join_decisions')
      raise 'expected a conditional Array store' unless counts.fetch('conditional_array_replacement', 0).positive?
    end

    StaticRackChecks.compare('conditional-array-hook', cases, oracle: :cruby, body: <<~'APP')
      class Observer
        attr_reader :events
        def initialize
          @events = []
        end
        def respond_to_missing?(name, all = false)
          @events << name.to_s
          false
        end
      end
      def call(env)
        observer = Observer.new
        values = [observer]
        if env['PATH_INFO'] == 'clear'
          observer.release if observer.respond_to?(:release)
          values[0] = []
        end
        [200, {}, [observer.events.join, '/', values[0].equal?(observer).to_s]]
      end
    APP
  end

  def self.check_key_delegation
    StaticRackChecks.compare('delegated-key-effects', [['known', ''], ['other', '']], oracle: :cruby, body: <<~'APP')
      class Labels < Hash
        TABLE = {'A' => 'a', 'B' => false}.freeze
        attr_reader :misses
        def initialize
          @misses = []
        end
        def [](key)
          super(normalize(key))
        end
        def []=(key, value)
          super(TABLE[key] || miss(key), value)
        end
        def delete(key)
          super(normalize(key))
        end
        def normalize(key)
          TABLE[key] || miss(key)
        end
        def miss(key)
          @misses << key
          key.downcase
        end
      end
      def call(env)
        labels = Labels.new
        labels['A'] = env['PATH_INFO']
        labels['B'] = 'other'
        labels['C'] = 'third'
        a = labels['A']
        b = labels['B']
        labels.delete('A')
        [200, {}, [a, '/', b, '/', labels['C'], '/', labels['A'].nil?.to_s, '/', labels.misses.join]]
      end
    APP
  end

  def self.check_delegated_collection
    cases = [['a,b', 'one'], ['a', 'two'], ['', 'three']]
    StaticRackChecks.compare('delegated-collection', cases, oracle: :cruby, body: <<~'APP')
      class Catalog < Hash
        def entries_by_name
          self
        end
      end
      class Builder
        def add(index, name, value)
          index[name] = name + value
        end
      end
      def call(env)
        catalog = Catalog.new
        builder = Builder.new
        value = env['QUERY_STRING'].to_s
        env['PATH_INFO'].to_s.split(',').each do |name|
          builder.add(catalog, name, value)
        end
        index = catalog.entries_by_name
        [200, {}, [index['a'].to_s, '/', index['b'].to_s, '/', index.class.name]]
      end
    APP

    StaticRackChecks.compare('map-decimal', [['1,23', ''], ['0,-2,x', ''], ['', '']], oracle: :cruby, body: <<~'APP')
      def call(env)
        words = env['PATH_INFO'].to_s.split(',')
        numbers = words.map(&:to_i)
        [200, {}, [numbers.join('/')]]
      end
    APP

    StaticRackChecks.compare('reverse-joined-predicate', [['a,b,c', ''], ['a,z', ''], ['x', ''], ['', '']],
                             oracle: :cruby, body: <<~'APP') do |manifest|
      class Reader
        ALLOWED = %w[a b].freeze
        def allowed(word)
          word if ALLOWED.include?(word)
        end
        def choose(env)
          env['PATH_INFO'].to_s.split(',').reverse_each do |word|
            return word if allowed(word)
          end
          'none'
        end
      end
      def call(env)
        [200, {}, [Reader.new.choose(env)]]
      end
    APP
      stats = manifest.fetch('native_admission').fetch('extended_continuation_join')
      raise 'iterator forced replay' if stats.fetch('replayed_separate_paths')
    end

    StaticRackChecks.compare('reverse-protocol', cases, oracle: :cruby, body: <<~'APP')
      def choose(words)
        words.reverse_each { |word| return word if word == 'b' }
        'none'
      end
      def call(env)
        [200, {}, [choose(env['PATH_INFO'].to_s.split(','))]]
      end
    APP
  end

  # The second call must see the first write even when it raises.
  def self.check_projected_writer
    cases = [['/one', 'two'], ['/沖縄', ''], ['/ok', 'too long'], ['/ab', 'x']]
    StaticRackChecks.compare('projected-writer', cases, oracle: :cruby, body: <<~'RUBY') do |manifest|
      class Writer
        attr_reader :value

        def initialize(open)
          @open = open
          @value = 'old'
        end

        def store(x)
          raise ArgumentError if !@open || x.bytesize > 5
          @value = x.b
        end
      end

      def call(env)
        writer = Writer.new(true)
        begin
          writer.store(env['PATH_INFO'])
          writer.store(env['QUERY_STRING'])
          writer.store(env['PATH_INFO'])
        rescue ArgumentError
          return [400, {}, [writer.value]]
        end
        [200, {}, [writer.value]]
      end
    RUBY
      admission = manifest.fetch('native_admission')
      raise 'missing private projection' unless admission.fetch('local_admissions').positive?
      raise 'expected one pass with all writer inputs' unless admission.fetch('passes') == 1 &&
        admission.fetch('projection_retries').zero?
    end
  end

  def self.check_restored_input
    cases = [['', ''], ['/a', 'ok'], ['/x', ''], ['/a', '/x']]
    fields = {required_request_fields: %w[PATH_INFO QUERY_STRING], request_fields_utf8: true}
    StaticRackChecks.compare('restored-input', cases, oracle: :cruby,
                             environment: {'CHIBURU_BUILD_OPTIONS' => JSON.generate(fields)}, body: <<~'RUBY')
      def use(env)
        value = env['PATH_INFO']
        raise ArgumentError if value == '/x'
        'result=' + value
      end

      def with_input(env)
        original = env['PATH_INFO']
        env['PATH_INFO'] = env['QUERY_STRING'] unless original.empty?
        use(env)
      rescue ArgumentError
        'invalid'
      ensure
        env['PATH_INFO'] = original
      end

      def call(env)
        value = with_input(env)
        [200, {}, [value, env['PATH_INFO']]]
      end
    RUBY
  end

  def self.check_rescued_hash
    cases = ['{', '{}', 'true', '{"note":"abc"}', 'null', '42'].map { |json| ['/', json] }
    StaticRackChecks.compare('rescued-hash', cases, oracle: :cruby, release_adapter: true, body: <<~'RUBY')
      require 'json'

      class Reader
        def read(input)
          record = JSON.parse(input)
          record if record.is_a?(Hash)
        rescue JSON::ParserError
          nil
        end
      end

      def call(env)
        data = Reader.new.read(env['QUERY_STRING']) || {}
        data["ok"] = "seen"
        [200, {}, [data.delete("note").to_s, data["ok"]]]
      end
    RUBY
  end

  # Multiple continuations reach the one send in format_item.
  def self.check_repeated_reader
    StaticRackChecks.compare('collection-reader', [['alpha,OK',''],['plain',''],['a,,b',''],['あ,い','']], oracle: :cruby, body: <<~'APP') do |manifest|
      class Display
        def initialize
          @options = {prefix: "item ", separator: "/"}
        end

        def pair(parts)
          first = parts[0].to_s
          second = parts[1].to_s
          prefix = @options[:prefix]
          separator = @options[:separator]
          [prefix + first, separator + second]
        end

        def item(parts)
          first, second = pair(parts)
          tail = parts[2].to_s
          x = first.to_s + second.to_s
          x = x + @options[:separator] + tail unless tail.empty?
          x
        end
      end

      def format_item(display, parts)
        display.item(parts)
      end

      def call(env)
        display = Display.new
        parts = env['PATH_INFO'].to_s.split(',')
        [200, {}, [
          format_item(display, parts), format_item(display, parts), format_item(display, parts),
          format_item(display, parts), format_item(display, parts), format_item(display, parts),
          format_item(display, parts), format_item(display, parts), format_item(display, parts)
        ]]
      end
    APP
      functions = manifest.fetch('native_recursive_functions')
      %w[item pair].each do |method|
        unless functions.any? { |f| f['entry'].end_with?("##{method}") && f.dig('instance_projection', 'reads') == ['@options'] }
          raise "expected a shared method for #{method}"
        end
      end
    end
  end

  # A guarded slice keeps its source identity when the successful result
  # is narrowed. Mutating the return must affect the field only on the
  # path where both came from the very same allocation.
  def self.check_return_string_fields
    { 'separate' => 'input.byteslice(-1, 1) || raise(ArgumentError)',
      'overlap' => 'input.start_with?("a") ? result : (input.byteslice(-1, 1) || raise(ArgumentError))' }.each do |name, field|
      StaticRackChecks.compare("string-outputs-#{name}", [['abc', ''], ['xyz', ''], ['x', '']],
                               oracle: :cruby, body: <<~APP) do |manifest|
        class Parts
          def cut(input)
            result = input.byteslice(0, input.bytesize - 1) || raise(ArgumentError)
            @last = #{field}
            result
          end

          def last
            @last
          end
        end

        def call(env)
          parts = Parts.new
          left = parts.cut(env['PATH_INFO'].to_s)
          left << "!"
          [200, {}, [left, "/", parts.last]]
        end
      APP
        counts = manifest.fetch('continuation_boundary_diagnostics').fetch('counts')
        expected = name == 'separate' ? 'Joined:outlined_instance_binding' : 'KeepSeparate:outline_instance_string_aliases'
        raise "missing #{expected} for #{name}" unless counts.fetch(expected, 0).positive?
      end
    end
  end

  def self.check_string_conversion
    StaticRackChecks.compare('derived-string', [['EXAMPLE', ''], ['hello  ', ''], ['', '']],
                             oracle: :cruby, body: <<~'APP') do |manifest|
      class Canonical
        def self.name_of(value)
          return nil if value.empty?
          copy = value.dup
          copy.rstrip!
          copy.downcase!
          copy
        end
      end
      def call(env)
        text = env['PATH_INFO'].to_s
        [200, {}, [Canonical.name_of(text).to_s, '/', text]]
      end
    APP
      functions = manifest.fetch('native_recursive_functions')
      unless functions.any? { |f| f['source_string_producer'] && f['entry'].end_with?('#name_of') }
        raise 'expected an independently analyzed String conversion'
      end
    end
  end

  # Partial evaluation can handle the conditional return before outlining.
  # Exercise the return join on the same source without the summary too.
  # Pass a presence flag when only the branch depends on the request.
  # Borrowing the String itself would keep its reads in the caller.
  def self.check_collection_return(name, cases, join:, residual: 'residual_branches', **options)
    StaticRackChecks.compare(name, cases, **options) do |manifest|
      writes = manifest.fetch('pure_summaries').fetch('memoized_writes')
      unless writes.fetch('residual_uses').positive? && writes.fetch(residual).positive?
        raise "#{name}: missing #{residual} for the conditional return"
      end
    end
    StaticRackChecks.compare("#{name}-without-summary", cases, **options, join: join,
                             environment: { 'CHIBURU_STATIC_MEMO_SUMMARIES' => '0' })
  end

  def self.run
    check_delegated_array_read
    check_delegated_collection
    check_string_conversion
    check_return_string_fields
    check_repeated_reader
    check_projected_writer
    check_restored_input
    check_rescued_hash
    check_conditional_array_replacement
    check_key_delegation
    check_callback_recursion
    check_array_first_dispatch
    check_captured_reader
    check_captured_continuations
    check_tail_returns
    check_source_return_continuation
    check_guarded_store
    check_forwarded_environment_reads
    check_composed_request_reads
    check_splat_continuation
    check_saved_hash_index
    check_optional_call_prefix
    check_forwarded_reader
    StaticArrayAliasChecks.run
    check_branch_continuations
    check_anchored_routes
    check_request_field_contract
    check_inherited_hash_lookup
    check_shared_saved_array
    cases = [['', ''], ['', '', '1'], ['', '', nil, '1'], ['', '', '1', '1']]
    StaticRackChecks.compare('binding-effects-at-return', cases, oracle: :cruby, body: <<~'RUBY')
      def helper(env)
        env['app.side'] = 9
      end
      def record(env)
        env['app.state'] = 1
        raise ArgumentError, 'before' if env['HTTP_X_ALT']
        env['app.state'] = 2
        helper(env)
        raise ArgumentError, 'after' if env['HTTP_X_SHIFT']
        nil
      end
      def call(env)
        begin
          record(env)
          outcome = 'ok'
        rescue ArgumentError => error
          outcome = error.message
        end
        [200, {}, [outcome, '/', env['app.state'].to_s, '/', env['app.side'].to_s]]
      end
    RUBY

    collections = ['', 'input', '沖縄'].map { |text| [text, '', ''] }
    profile = ['/first', '/second'].map { |text| [text, '', ''] }

    {
      'static_core_collections' => ['yes', 'no', 'different', '', '沖縄', 'yes,no', 'yes,no,yes'],
      'static_array_transforms' => ['', 'a', 'a,b', 'a,b,c', 'a,b,c,d', 'a,b,c,d,e', '沖縄,青', ',,,,b'],
      'static_array_compact' => ['', 'a', 'a,b', 'a,b,c', 'a,b,c,d', '沖縄,青'],
      'static_array_edges' => ['', 'a', 'a,b', '沖縄,青']
    }.each do |name, values|
      StaticRackChecks.compare(name.tr('_', '-'), values.map { |value| [value, ''] },
                               source: File.join(__dir__, "#{name}.rb"))
    end

    check_collection_return('array-return-join', [['/', ''], ['/', '', 'set']],
                            oracle: :cruby, join: 'joined_method_array_returns', body: <<~'RUBY')
      def wrap(value)
        [value, false]
      end

      def choose(flag)
        return wrap(7) if flag
        return wrap(2)
      end

      def call(env)
        selected = choose(env.key?('HTTP_X_SHIFT'))
        other = selected
        selected[0] += 1
        [200, {}, [other[0].to_s, ':', other[1].to_s]]
      end
    RUBY

    check_collection_return('nested-hash-return-join', [['/', ''], ['/', '', 'set']],
                            oracle: :cruby, join: 'joined_method_collection_returns', body: <<~'RUBY')
      def wrap(value)
        inner = [value, false]
        {first: inner, second: inner}
      end

      def choose(flag)
        return wrap(7) if flag
        return wrap(2)
      end

      def call(env)
        pair = choose(env.key?('HTTP_X_SHIFT'))
        pair[:first][0] += 1
        [200, {}, [pair[:second][0].to_s, ':', pair[:first][1].to_s]]
      end
    RUBY

    StaticRackChecks.compare('shared-array-argument-splat', [['', ''], ['a', 'x'], ['xyz', '日本語']],
                             oracle: :cruby, excludes: %w[runtime_shared_array_copy runtime_shared_array_shift],
                             body: <<~'RUBY')
      def tuple(depth, text)
        return [201, {'word' => text.dup}, [text.dup]] if depth <= 0
        tuple(depth - 1, text)
      end

      def header(hash = nil)
        hash ? hash['word'] : '-'
      end

      def call(env)
        original = tuple(env['PATH_INFO'].to_s.bytesize, env['QUERY_STRING'].to_s)
        copy = original.dup
        code = copy.shift
        body = copy.pop
        header_value = header(*copy)
        text = body.is_a?(Array) ? body[0].to_s : '-'
        [code.is_a?(Integer) ? code : 500, {}, [original[0].to_s, ':', text, ':', header_value.to_s]]
      end
    RUBY

    StaticRackChecks.compare('unpacked-hash-allocation', [['', 'x'], ['/123', '日本語']],
                             oracle: :cruby, body: <<~'RUBY')
      def triple(depth, text)
        return [201, {"word" => text.dup}, [text.dup]] if depth <= 0
        triple(depth - 1, text)
      end

      def initial(depth, text)
        return {"copied" => text.dup, "initial" => text.dup} if depth <= 0
        initial(depth - 1, text)
      end

      def unpack(headers)
        headers
      end

      def call(env)
        depth = env["PATH_INFO"].to_s.bytesize
        result = triple(depth, env["QUERY_STRING"].to_s)
        copy = result.dup
        status = copy.shift
        body = copy.pop
        headers = unpack(*copy)
        target = initial(depth, "keep".dup).dup
        headers.each { |_key, value| target["copied"] = value }
        [status, {}, [target["copied"], "|", body[0], "|", target["initial"]]]
      end
    RUBY

    StaticRackChecks.compare('optional-scalar-argument-splat', [['', ''], ['a', 'ok', 'set'], ['/', 'ok'], ['/', '', 'set']],
                             oracle: :cruby, body: <<~'RUBY')
      def values(*items)
        [items.length.to_s, '/', items[0].to_s]
      end

      def call(env)
        value = env['HTTP_X_SHIFT']
        optional = env['QUERY_STRING'].to_s == 'ok' ? false : nil
        [200, {}, values(*value) + values(*optional) + values(*[nil])]
      end
    RUBY

    StaticRackChecks.compare('borrowed-frozen-hash-return', [['/', ''], ['/', '', 'set']],
                             oracle: :cruby, join: 'joined_method_collection_returns', body: <<~'RUBY')
      def wrap(n)
        inner = [n].freeze
        {first: inner, again: inner, borrowed: @old, mode: :ready}
      end
      def choose(flag)
        return wrap(7) if flag
        return wrap(2)
      end
      def call(env)
        @old = [1]
        pair = choose(env['HTTP_X_SHIFT'])
        pair[:borrowed][0] = 9
        [200, {}, [pair[:again][0].to_s, ':', pair[:first].frozen?.to_s, ':', @old[0].to_s, ':', pair[:mode].to_s]]
      end
    RUBY

    %w[instance default].each do |name|
      check_collection_return("return-fields-#{name}", [['/', ''], ['/', '', 'set']],
                              source: File.join(__dir__, 'return-fields', "#{name}.rb"),
                              oracle: :cruby, join: 'joined_method_collection_returns')
    end
    StaticRackChecks.compare('return-fields-string', [['/', ''], ['/', '', 'set']],
                             source: File.join(__dir__, 'return-fields/string.rb'), oracle: :cruby)

    StaticRackChecks.compare('return-fields-partition', [['/', ''], ['/', '', 'x'], ['/', '', nil, 'y'], ['/', '', 'x', 'y']],
                             source: File.join(__dir__, 'return-fields/partition.rb'), oracle: :cruby,
                             join: 'joined_method_return_partitions')

    check_collection_return('return-fields-edges', [['/', ''], ['/', '', '1'], ['/', '', nil, 'set'], ['/', '', '1', 'set']],
                            source: File.join(__dir__, 'return-fields/edges.rb'), oracle: :cruby,
                            join: 'joined_method_return_edges', residual: 'residual_resumes')

    StaticRackChecks.compare('core-array-set-operations', collections, oracle: [:mruby, :cruby], body: <<~'RUBY')
      def call(env)
        first = 'one'
        data = [first, :t, 7, 7]
        merged = data.union(['one', :t, 8])
        common = [1,2,3].intersection([1,2], [3] * 33)
        value = data.fetch_values(2, 9) { |i| i + 4 }
        [200, {}, [merged.join(','), ':', merged[0].equal?(first).to_s,
          ':', data.difference([:t]).join(','),
          ':', data.intersection.inspect, ':', common.join(','), ':', value.join(','),
          ':', env['PATH_INFO'].to_s]]
      end
    RUBY

    StaticRackChecks.compare('core-set-operations', collections, body: <<~'RUBY')
      def call(env)
        original = Set[3, 1, 2, 1]
        copy = original.dup
        original.delete(1)
        merged = copy | [4, 2]
        copy.delete_if { |n| n == 3 }
        invalid = begin
          original.intersect?([3])
        rescue ArgumentError => e
          e.message
        end
        [200, {}, [original.to_a.join(','), ':', copy.to_a.join(','), ':', merged.to_a.join(','),
          ':', (original & copy).to_a.join(','), ':', merged.superset?(original).to_s,
          ':', invalid, ':', env['PATH_INFO'].to_s]]
      end
    RUBY

    StaticRackChecks.compare('core-inherited-fields', collections, body: <<~'RUBY')
      class Base
        Tag = :parent
      end
      class Child < Base
        def take; remove_instance_variable(:@tag); end
      end
      def call(env)
        obj = Child.new
        obj.instance_variable_set(:@tag, env['PATH_INFO'].to_s)
        value = obj.take
        begin
          obj.take
        rescue NameError => e
          field = e.name.to_s
        end
        [200, {}, [value, ':', field, ':', obj.instance_variable_defined?(:@tag).to_s,
          ':', Child.const_get('Tag').to_s, ':', Object.const_get(:Integer).superclass.to_s]]
      end
    RUBY

    StaticRackChecks.compare('core-unknown-set-key', [], refusal: 'Array set comparison needs known scalar keys', body: <<~'RUBY')
      def call(env)
        values = [env['PATH_INFO'].to_s].union(['one'])
        [200, {}, [values.join(',')]]
      end
    RUBY

    StaticRackChecks.compare('core-range-last', profile, oracle: [:cruby, :mruby], body: <<~'RUBY')
      def call(env)
        begin
          (1..).last
        rescue RangeError => e
          endless = e.message
        end
        begin
          (1...).last(0)
        rescue RangeError => e
          exclusive = e.message
        end
        [200, {}, [(1..5).last.to_s, ':', (1...5).last.to_s, ':',
          (1..5).last(2).inspect, ':', (1...5).last(2).inspect, ':',
          (2..3).last(8).inspect, ':', (2..3).last(0).inspect, ':',
          (5..2).last(2).inspect, ':', endless, ':', exclusive, ':', env['PATH_INFO'].to_s]]
      end
    RUBY

    StaticRackChecks.compare('core-range-tail', profile, oracle: :cruby, body: <<~'RUBY')
      def call(env)
        begin
          (1..4).last(-1)
        rescue ArgumentError => e
          negative = e.message
        end
        [200, {}, [(..2).last.to_s, ':', (..2).last(2).inspect, ':', (...2).last(2).inspect,
          ':', (..2).last(0).inspect, ':', (4...4).last(-1).inspect, ':', negative, ':',
          (1..1000000000).last(2).inspect, ':', env['PATH_INFO'].to_s]]
      end
    RUBY

    StaticRackChecks.compare('core-range-cover', profile, oracle: :cruby, body: <<~'RUBY')
      def call(env)
        values = [
          ("a".."z").cover?("c"),
          ("a".."z").cover?("5"),
          ("a".."z").cover?("cc"),
          ("a".."z").cover?(nil),
          ("a"..).cover?("c"),
          ("a"..).cover?("5"),
          ("a"..).cover?("cc"),
          (.."z").cover?("a"),
          (..."z").cover?("z"),
          (.."z").cover?("z"),
          (nil..nil).cover?(nil),
          ("a"..."c").cover?("b"..."c"),
          ("a".."c").cover?("b".."d"),
          ("a"..).cover?("b"..),
          ("a"..).cover?(1..),
          ("d"..).cover?(.."b"),
          (.."c").cover?("b".."d"),
          (.."c").cover?(.."d"),
          (.."c").cover?(..2),
          (.."c").cover?("d"..),
        ]
        [200, {}, [values.inspect, ':', env['PATH_INFO'].to_s]]
      end
    RUBY

    backquote_body = ->(request) { "NotImplementedError:NotImplementedError:#{request.fetch('PATH_INFO')}" }
    StaticRackChecks.compare('core-backquotes', profile, oracle: backquote_body, body: <<~'RUBY')
      def call(env)
        begin
          `chiburu_absent_command`
        rescue NotImplementedError => e
          fixed = e.class.to_s
        end
        begin
          `chiburu_absent_#{env['PATH_INFO']}`
        rescue NotImplementedError => e
          interpolated = e.class.to_s
        end
        [200, {}, [fixed, ':', interpolated, ':', env['PATH_INFO'].to_s]]
      end
    RUBY

    StaticRackChecks.compare('core-static-include', profile, body: <<~'RUBY')
      def call(env)
        mix = Module.new do
          def core_profile_label; 'applied'; end
        end
        Object.include(mix.dup)
        [200, {}, [Object.new.core_profile_label, ':', env['PATH_INFO'].to_s]]
      end
    RUBY

    StaticRackChecks.compare('core-captured-method', [], refusal: 'existing class method captures a runtime value', body: <<~'RUBY')
      def call(env)
        Object.define_method(:profile_request) { env }
        [200, {}, ['installed']]
      end
    RUBY

    StaticRackChecks.compare('core-captured-mixin', [], refusal: 'existing class method captures a runtime value', body: <<~'RUBY')
      def call(env)
        mix = Module.new
        mix.define_method(:profile_request) { env }
        Object.include(mix)
        [200, {}, ['installed']]
      end
    RUBY
  end
end
