# frozen_string_literal: true
require 'json'
require 'fileutils'
require 'minitest/autorun'
require 'open3'
require 'rbconfig'
require 'tmpdir'
require_relative '../compiler/ruby/capture/load_dependencies'

class AutoloadReachabilityTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)

  def setup
    @dir = Dir.mktmpdir('autoload-test-')
    @build = File.join(@dir, 'build')
    @entry = File.join(@dir, 'app.rb')
    File.write(File.join(@dir, 'chosen.rb'), <<~RUBY_SOURCE)
      module Features
        raise 'constant reported as defined during its own autoload' if const_defined?(:Chosen, false)
        module Chosen
          TEXT = 'chosen'
        end
      end
    RUBY_SOURCE
    File.write(File.join(@dir, 'unused.rb'), "raise 'unused autoload executed'\n")
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def test_autoload_and_require_resolve_the_same_bundled_feature
    require_relative '../compiler/ruby/chiburu/lib/source_loader_plan'
    loader = ChiburuPrototype::SourceLoaderPlan
    %w[json rack/session/cookie chiburu/rack/session_data].each do |feature|
      required = loader.resolve_runtime('require', feature, [])
      assert_equal 'ruby', required.last
      assert_equal required, loader.resolve_runtime('autoload', "#{feature}.rb", [])
    end
  end

  def write_app(response)
    File.write(@entry, <<~RUBY_SOURCE)
      module Features
        autoload :Chosen, 'chosen'
        autoload :Unused, 'unused'
        raise 'symbol lookup lost autoload' unless const_defined?(:Unused)
        raise 'string lookup lost autoload' unless const_defined?('Unused', false)
        raise 'qualified lookup lost autoload' unless Object.const_defined?('Features::Unused')
        raise 'unexpected receiver' unless deprecate_constant(:Unused).equal?(self)
        raise 'absent constant' if const_defined?(:Missing)
        raise 'absent qualified constant' if Object.const_defined?('Features::Missing')
        begin
          deprecate_constant :Missing
          raise 'accepted undefined constant'
        rescue NameError
        end
      end
      class App
        def call(env)
          [200, {}, [#{response}]]
        end
        def never_called
          Features::Unused
        end
      end
      Chiburu.run App.new
    RUBY_SOURCE
  end

  def build(target, prepared: nil, verbose: false, **capture)
    env = {'APP' => @entry, 'BUILD_DIR' => @build, 'PREPARED' => prepared, 'RUBY_BOX' => '1', 'CHIBURU_VM_EXPERIMENTS' => '0',
           'CHIBURU_BUILD_OPTIONS' => JSON.generate(capture: {load_path: [@dir]}.merge(capture))}
    env['CHIBURU_STATIC_VERBOSE'] = '1' if verbose
    Open3.capture2e(env, 'rake', target, chdir: ROOT)
  end

  def assert_loaded(names)
    data = JSON.parse(File.read(File.join(@build, 'application.json'))).dig('snapshot', 'source_loader')
    fired = data.fetch('events').select { |row| row['kind'] == 'autoload_fire' }
    assert_equal names, fired.map { |row| row.fetch('constant') }
    assert_includes data.fetch('autoloads').map { |row| row.fetch('name') }, 'Unused'
  end

  def test_only_a_reachable_pending_read_resumes_capture
    write_app("'none'")
    log, result = build('static:compile')
    assert result.success?, log
    assert_loaded([])

    write_app("env['PATH_INFO'] == '/show' ? Features::Chosen::TEXT : 'none'")
    log, result = build('static:release')
    assert result.success?, log
    assert_loaded(['Chosen'])
    check_responses('none', 'chosen')
  end

  def check_responses(home, show)
    release = File.join(@build, 'static/release')
    assert_equal 'static-aot', JSON.parse(File.read(File.join(release, 'release.json'))).fetch('execution_backend')
    script = <<~'JS'
      import assert from 'node:assert/strict';
      import {readFileSync} from 'node:fs';
      import {pathToFileURL} from 'node:url';
      const base = process.argv[1];
      const {instantiate} = await import(pathToFileURL(base + '/app.mjs'));
      const app = await instantiate(readFileSync(base + '/app.wasm'));
      for (const [path, expected] of [['/', process.argv[2]], ['/show', process.argv[3]], ['/', process.argv[2]]]) {
        const response = await app.call({PATH_INFO: path});
        assert.equal(response.status, 200);
        assert.equal(new TextDecoder().decode(response.body), expected);
      }
    JS
    log, result = Open3.capture2e(ENV.fetch('NODE', 'node'), '--input-type=module', '-e', script, release, home, show)
    assert result.success?, log
  end

  def test_load_which_mutates_an_existing_object_and_redefines_a_method
    write_app("Features.message + Features::Chosen::TEXT")
    File.write(@entry, File.read(@entry).sub('module Features', <<~'GUEST'))
      module Features
        PARTS = ['old']
        def self.message
          'before'
        end
    GUEST
    File.write(File.join(@dir, 'chosen.rb'), <<~'GUEST')
      module Features
        PARTS[0] = 'new'
        def self.message
          PARTS.first
        end
        module Chosen
          TEXT = '!'
        end
      end
    GUEST
    log, result = build('static:release')
    assert result.success?, log
    assert_loaded(['Chosen'])
    check_responses('new!', 'new!')
  end

  def write_recursive_app
    write_app("tail(env['PATH_INFO'].to_s.b) + Features::Chosen::TEXT")
    File.write(@entry, File.read(@entry).sub('class App', <<~'GUEST'))
      class App
        def tail(text)
          return text if text.bytesize <= 1
          tail(text.byteslice(1, text.bytesize - 1))
        end
    GUEST
  end

  def test_reuses_a_completed_recursive_body_across_an_unrelated_load
    write_recursive_app
    log, result = build('static:release', verbose: true)
    assert result.success?, log
    assert_loaded(['Chosen'])
    check_responses('/chosen', 'wchosen')
    proof = JSON.parse(File.read(File.join(@build, 'static/compiled/manifest.json')))
    assert_operator proof.dig('native_body_reuse', 'restart_hits'), :>, 0, log
    assert_operator capture_bodies(log).fetch('instruction_visits_saved'), :>, 0
    rows = capture_events(log, 'capture_records')
    assert rows.any? { |row| row['reused'] > 0 && row['flows'] > 0 }, rows.inspect
  end

  def capture_events(log, event)
    log.each_line.filter_map do |line|
      next unless line.start_with?('[chiburu.static] ') && line.include?(event)
      row = JSON.parse(line.delete_prefix('[chiburu.static] '))
      row if row['event'] == event
    end
  end

  def capture_bodies(log)
    capture_events(log, 'capture_bodies').fetch(0)
  end

  def test_rebinds_recursive_calls_after_an_unrelated_method_moves_the_group
    write_recursive_app
    source = File.read(@entry).sub('def tail(text)', <<~'GUEST')
      def head(text)
        return text if text.bytesize <= 1
        head(text.byteslice(0, text.bytesize - 1))
      end
      def tail(text)
    GUEST
    # The second pass installs head and its expressions before reaching tail.
    prefix = "(respond_to?(:prefix_enabled) ? head(env['PATH_INFO'].to_s.b) : ''.b)"
    File.write(@entry, source.sub("tail(env", "#{prefix} + tail(env"))
    File.open(File.join(@dir, 'chosen.rb'), 'a') do |file|
      file.puts "class App; def prefix_enabled; true; end; end"
    end
    log, result = build('static:release', verbose: true)
    assert result.success?, log
    check_responses('//chosen', '/wchosen')
    stats = capture_bodies(log)
    assert_operator stats.dig('decisions', 'renumbered_functions').to_i, :>, 0, stats.inspect
    assert_operator stats.fetch('instruction_visits_saved'), :>, 0
  end

  def test_reuses_a_second_recursive_body_that_calls_the_first
    write_recursive_app
    source = File.read(@entry).sub('def tail(text)', <<~'GUEST')
      def twice(text)
        return tail(text) if text.bytesize <= 1
        twice(text.byteslice(1, text.bytesize - 1))
      end
      def tail(text)
    GUEST
    File.write(@entry, source.sub('+ Features::Chosen::TEXT', "+ twice(env['PATH_INFO'].to_s.b) + Features::Chosen::TEXT"))
    log, result = build('static:release', verbose: true)
    assert result.success?, log
    check_responses('//chosen', 'wwchosen')
    stats = capture_bodies(log)
    assert_operator stats.fetch('visits_saved_by_record').size, :>=, 2, stats.inspect
    assert_operator stats.dig('decisions', 'rebound_callees').to_i, :>, 0, stats.inspect
  end

  def write_generated_query_app
    write_recursive_app
    source = File.read(@entry).sub('def tail(text)', <<~'GUEST')
      class_eval("def enabled?; defined?(feature_enabled); end")
      def tail(text)
        return 'enabled' if enabled?
    GUEST
    File.write(@entry, source)
  end

  def test_generated_query_keeps_its_identity_across_an_unrelated_load
    write_generated_query_app
    log, result = build('static:release', verbose: true)
    assert result.success?, log
    assert_loaded(['Chosen'])
    stats = capture_bodies(log)
    assert_operator stats.dig('decisions', 'restored').to_i, :>, 0, stats.inspect
    check_responses('/chosen', 'wchosen')
  end

  def test_generated_query_still_observes_a_new_method
    write_generated_query_app
    File.write(@entry, File.read(@entry).sub('defined?(feature_enabled)', 'defined?(self.feature_enabled)'))
    File.open(File.join(@dir, 'chosen.rb'), 'a') do |file|
      file.puts "class App; def feature_enabled; true; end; end"
    end
    log, result = build('static:release', verbose: true)
    assert result.success?, log
    check_responses('enabledchosen', 'enabledchosen')
  end

  def test_generated_query_distinguishes_private_implicit_and_explicit_receivers
    write_generated_query_app
    source = File.read(@entry).sub('class App', <<~'GUEST')
      class App
        private def secret; raise 'defined? called the method'; end
    GUEST
    source.sub!('defined?(feature_enabled)', 'defined?(self.secret) || !defined?(secret) || defined?(self.feature_enabled)')
    File.write(@entry, source)
    log, result = build('static:release', verbose: true)
    assert result.success?, log
    assert_operator capture_bodies(log).dig('decisions', 'restored').to_i, :>, 0
    check_responses('/chosen', 'wchosen')
  end

  def test_recursive_method_observes_a_formerly_missing_method
    write_recursive_app
    source = File.read(@entry).sub('return text if', "return 'added' if respond_to?(:new_helper)\n    return text if")
    File.write(@entry, source)
    File.open(File.join(@dir, 'chosen.rb'), 'a') do |file|
      file.puts "class App; def new_helper; true; end; end"
    end
    log, result = build('static:release')
    assert result.success?, log
    check_responses('addedchosen', 'addedchosen')
  end

  def test_reuses_the_same_group_across_two_consecutive_loads
    write_recursive_app
    File.open(File.join(@dir, 'chosen.rb'), 'a') do |file|
      file.puts "module Features; autoload :More, 'more'; end"
    end
    File.write(File.join(@dir, 'more.rb'), "module Features; More = '!'; end")
    File.write(@entry, File.read(@entry).sub('Features::Chosen::TEXT', 'Features::Chosen::TEXT + Features::More'))
    log, result = build('static:release', verbose: true)
    assert result.success?, log
    assert_loaded(%w[Chosen More])
    assert_operator capture_bodies(log).dig('decisions', 'restored').to_i, :>=, 2
    check_responses('/chosen!', 'wchosen!')
  end

  def test_load_changes_a_callee_inlined_in_a_recursive_method
    write_recursive_app
    source = File.read(@entry).sub('def tail(text)', "def ending(text); text; end\n  def tail(text)")
    File.write(@entry, source.sub('return text if', 'return ending(text) if'))
    File.open(File.join(@dir, 'chosen.rb'), 'a') do |file|
      file.puts "class App; def ending(text); 'new'; end; end"
    end
    log, result = build('static:release')
    assert result.success?, log
    check_responses('newchosen', 'newchosen')
  end

  def test_redefinition_discards_a_completed_recursive_body
    write_recursive_app
    File.open(File.join(@dir, 'chosen.rb'), 'a') do |file|
      file.puts "class App; def tail(text); 'changed'; end; end"
    end
    log, result = build('static:release')
    assert result.success?, log
    check_responses('changedchosen', 'changedchosen')
  end

  def test_transfer_invalidates_recursive_callers_and_remaps_only_unchanged_arrays
    image = lambda do |definition, offset, members|
      snapshot = {
        'ireps'=>(0..6).map { |id| {'id'=>id, 'children'=>id == 2 ? [3] : []} },
        'irep_nesting'=>{}, 'methods'=>{'C#f'=>definition, 'D#f'=>4}, 'method_visibility'=>{}
      }
      {'program'=>Struct.new(:snapshot).new(snapshot), 'source_count'=>6,
       'references'=>{27=>{'ref'=>offset}, 28=>{'ref'=>offset + 1}},
       'arrays'=>{27=>{'elements'=>[]}, 28=>{'elements'=>members}}}
    end
    transfer = ChiburuPrototype::RubyIR::LoadDependencies.new(image.call(3, 5, []), image.call(5, 6, [1]))
    hints = {'calls'=>[[1, 2], [2, 1], [4, 5]], 'arrays'=>[5, 6], 'boundaries'=>[1, 2, 3, 4, 6],
             'environment'=>{'1'=>{'x'=>[true, []]}, '3'=>{'y'=>[true, []]}, '4'=>{'z'=>[false, []]}, '6'=>{'q'=>[false, []]}},
             'fields'=>{'reads'=>{'1'=>[['@a']], '4'=>[['@b']]}}}
    assert_equal({'calls'=>[[4, 5]], 'arrays'=>[6], 'boundaries'=>[4],
                  'environment'=>{'4'=>{'z'=>[false, []]}}, 'fields'=>{'reads'=>{'4'=>[['@b']]}}}, transfer.transfer(hints))
  end

  def test_standalone_prepared_image_does_not_execute_guest_files
    write_app('Features::Chosen::TEXT')
    log, result = build('prepare')
    assert result.success?, log
    _, result = build('static:compile', prepared: File.join(@build, 'prepared.json'))
    refute result.success?
    assert_includes File.read(File.join(@build, 'static/compile.log')),
                    'constant may require autoload: Features::Chosen (chosen)'
    assert_loaded([])
  end

  def test_explicit_preload_still_works
    write_app("'none'")
    log, result = build(File.join(@build, 'application.json'), preload_constants: ['::Features::Chosen::TEXT', 'Features::Chosen'])
    assert result.success?, log
    assert_loaded(['Chosen'])
  end

  def test_computed_feature_and_nested_registration
    write_app('Features.const_get(:Chosen, false).text')
    source = File.read(@entry).sub("autoload :Chosen, 'chosen'", "autoload :Chosen, ['cho', 'sen'].join")
    File.write(@entry, source)
    File.write(File.join(@dir, 'chosen.rb'), <<~RUBY_SOURCE)
      module Features
        module Chosen
          autoload :More, 'more'
          def self.text
            More.value
          end
        end
      end
    RUBY_SOURCE
    File.write(File.join(@dir, 'more.rb'), <<~RUBY_SOURCE)
      module Features::Chosen::More
        def self.value
          'nested'
        end
      end
    RUBY_SOURCE
    log, result = build('static:compile')
    assert result.success?, log
    assert_loaded(%w[Chosen More])
  end

  def test_directory_inferred_from_the_subclass_definition
    File.write(File.join(@dir, 'framework.rb'), <<~'GUEST')
      class Framework
        def self.inherited(child)
          child.instance_variable_set(:@file, caller_locations(1, 1).first.absolute_path)
        end

        def self.root
          File.expand_path(File.dirname(@file))
        end
      end
    GUEST
    File.write(@entry, <<~'GUEST')
      require_relative 'framework'
      class Site < Framework
        def self.call(env)
          path = File.join(root, 'templates')
          [200, {}, [path + env['PATH_INFO']]]
        end
      end
      Chiburu.run Site
    GUEST
    log, result = build('static:release')
    assert result.success?, log
    root = File.join(@dir, 'templates')
    check_responses(root + '/', root + '/show')
  end

  def test_constant_file_checks_observe_created_and_removed_directories
    path = File.join(@dir, 'assets')
    write_app(<<~GUEST)
      if File.exist?(#{path.dump})
        File.directory?(#{path.dump}) ? 'directory' : (File.file?(#{path.dump}) ? 'file' : 'other')
      else
        'missing'
      end
    GUEST

    check = lambda do |expected|
      log, result = build('static:release')
      assert result.success?, log
      check_responses(expected, expected)
    end
    check.call('missing')
    Dir.mkdir(path)
    check.call('directory')
    Dir.rmdir(path)
    File.write(path, 'hello')
    check.call('file')
    File.unlink(path)
    check.call('missing')
  end

  def test_root_fiber_identity_and_per_fiber_lookup
    File.write(@entry, <<~'GUEST')
      class Site
        def initialize
          @root = Fiber.current
        end

        def call(env)
          levels = {}
          level = levels[Fiber.current] || 'default'
          [200, {}, [Fiber.current.equal?(@root) ? level : 'different']]
        end
      end
      Chiburu.run Site.new
    GUEST
    log, result = build('static:release')
    assert result.success?, log
    check_responses('default', 'default')
  end

  def test_file_check_does_not_follow_a_symlink_on_rebuild
    path = File.join(@dir, 'assets')
    write_app("File.exist?(#{path.dump}) ? 'present' : 'missing'")
    log, result = build('static:compile')
    assert result.success?, log

    # Even a symlink to a missing pathname must invalidate the cached false.
    File.symlink('missing', path)
    log, result = build('static:compile')
    refute result.success?, log
    assert_includes File.read(File.join(@build, 'static/compile.log')), 'file predicate outside application'
  end

  def test_instance_eval_changes_self_and_preserves_the_method_definition_target
    File.write(@entry, <<~'GUEST')
      class Builder
        def initialize(&config)
          instance_eval(&config)
        end

        def path
          @path
        end
      end

      class Site
        def call(env)
          builder = Builder.new do |target|
            @path = env['PATH_INFO'] if self.equal?(target)
          end
          builder.instance_eval do
            def render
              'page' + path
            end
          end
          [200, {}, [builder.render]]
        end
      end
      Chiburu.run Site.new
    GUEST
    log, result = build('static:release')
    assert result.success?, log
    check_responses('page/', 'page/show')
  end

  def test_path_folding_respects_ruby_overrides
    write_app("File.expand_path('/ignored')")
    File.write(@entry, <<~'GUEST' + File.read(@entry))
      class File
        def self.expand_path(path)
          'custom'
        end
      end
    GUEST
    log, result = build('static:release')
    assert result.success?, log
    check_responses('custom', 'custom')
  end

  def test_appended_code_keeps_its_own_source_positions
    write_app('Features::Chosen::TEXT')
    File.write(File.join(@dir, 'chosen.rb'), <<~'GUEST')
      module Features::Chosen
        def self.origin
          site = caller_locations(1, 1).first
          raise 'wrong source' unless site.absolute_path == __FILE__
          File.basename(site.path) + ':' + site.lineno.to_s
        end
        TEXT = origin
      end
    GUEST
    log, result = build('static:release')
    assert result.success?, log
    assert_loaded(['Chosen'])
    check_responses('chosen.rb:7', 'chosen.rb:7')
  end

  def test_autoload_can_resolve_a_native_component_of_a_linked_library
    write_app("Features::Chosen::TEXT")
    File.write(@entry, "require 'digest'\n" + File.read(@entry))
    File.write(File.join(@dir, 'chosen.rb'), <<~'GUEST')
      module Features::Chosen
        TEXT = Digest::SHA1.name
      end
    GUEST
    log, result = build('static:release')
    assert result.success?, log
    assert_loaded(['Chosen'])
    check_responses('Digest::SHA1', 'Digest::SHA1')
  end

  def write_generator_app
    File.write(File.join(@dir, 'label.txt'), '"page"')
    File.write(@entry, <<~'GUEST')
      module Helpers
      end

      class Cache
        def initialize
          @values = {}
        end

        def fetch(key)
          @values.fetch(key) { @values[key] = yield }
        end

        def size
          @values.size
        end
      end

      class Printer
        def initialize(source)
          @source = source
        end

        def apply(target, fields)
          Helpers.module_eval("def output(values); #{@source} + values[:path]; end")
          body = Helpers.instance_method(:output)
          Helpers.module_eval { remove_method(:output) }
          body.bind_call(target, fields)
        end
      end

      class Entry
        include Helpers
        attr_reader :cache

        class << self
          alias new! new
          def new
            new!
          end

          def call(env)
            (@prototype ||= new).dup.call(env)
          end
        end

        def initialize
          super()
          @cache = Cache.new
        end

        def factory(name)
          cache.fetch(name) { Printer.new(File.read(File.join(__dir__, name))) }
        end

        def render(fields)
          writer = factory("label.txt")
          writer.apply(self, fields)
        end

        def call(env)
          result = render({path: env['PATH_INFO']})
          [200, {}, [result]]
        end
      end
      Chiburu.run Entry
    GUEST
  end

  def test_class_entry_builds_the_generator_receiver_on_first_call
    write_generator_app
    log, result = build('static:release')
    assert result.success?, log
    check_responses('page/', 'page/show')

    File.write(@entry, File.read(@entry).sub('[result]', '[result + cache.size.to_s]'))
    log, result = build('static:compile')
    refute result.success?, log
    assert_includes File.read(File.join(@build, 'static/compile.log')), 'request observes a partially evaluated table'
  end

  def test_generator_selects_the_saved_receiver_even_when_another_instance_exists
    write_generator_app
    File.write(@entry, File.read(@entry).sub('Chiburu.run Entry', <<~'GUEST'))
      OTHER = Entry.new
      Chiburu.run Entry.new
    GUEST
    log, result = build('static:release')
    assert result.success?, log
    check_responses('page/', 'page/show')
  end

  def test_generator_rejects_a_request_dependent_field
    write_generator_app
    source = File.read(@entry).sub('result = render', "@file = env['PATH_INFO']; result = render")
    File.write(@entry, source.sub('File.join(__dir__, name)', 'File.join(__dir__, @file)'))
    log, result = build('static:compile')
    refute result.success?, log
    assert_includes File.read(File.join(@build, 'static/compile.log')), 'generator needs request-dependent field @file'
  end

  def test_staged_require_replays_from_cached_capture_after_a_data_edit
    File.write(@entry, <<~'GUEST')
      module Features
        LOG = []
        autoload :Unavailable, 'unavailable'
        autoload :Missing, 'missing'
        autoload :Printer, 'printer'
        autoload :Unused, 'unused'
      end

      class Site
        def formatter(name)
          begin
            require 'unavailable'
          rescue LoadError
            # Try a second optional implementation.
          end
          begin
            require 'missing'
          rescue LoadError
            require 'printer'
          end
          Features::Printer.new(File.read(File.join(__dir__, name)))
        end

        def render(fields, &block)
          writer = formatter("label.txt")
          writer.apply(self, fields, &block)
        end

        def call(env)
          result = dup.render({path: env['PATH_INFO']}) { |v| "[" + v + "]" }
          [200, {}, [result]]
        end
      end
      Chiburu.run Site.new
    GUEST
    File.write(File.join(@dir, 'unavailable.rb'), "require 'uninstalled-feature'\n")
    File.write(File.join(@dir, 'missing.rb'), <<~'GUEST')
      Features::LOG << :missing
      require 'absent-optional-dependency'
    GUEST
    File.write(File.join(@dir, 'printer.rb'), <<~'GUEST')
      raise 'lost or repeated require' unless Features::LOG == [:missing]
      Features::LOG << :printer
      class Features::Printer
        def initialize(source)
          @source = source
        end
        def apply(target, fields, &block)
          field = fields.keys.first
          Features.module_eval("def format(values); #{@source} + yield(values[#{field.inspect}]); end")
          body = Features.instance_method(:format)
          Features.module_eval { remove_method(:format) }
          body.bind_call(target, fields, &block)
        end
      end
    GUEST
    hints = File.join(@build, 'static/compiled/load-hints.json')
    first_inputs = nil
    %w[before after].each do |prefix|
      File.write(File.join(@dir, 'label.txt'), prefix.dump)
      log, result = build('static:release')
      assert result.success?, log
      assert_loaded([])
      events = JSON.parse(File.read(File.join(@build, 'application.json'))).dig('snapshot', 'source_loader', 'events')
      loads = events.select { |row| row['kind'] == 'require' && %w[unavailable missing printer].include?(row['feature']) }
      assert_equal [['unavailable', true], ['missing', true], ['printer', nil]], loads.map { |row| row.values_at('feature', 'failed') }
      inputs = [File.binread(hints), File.mtime(File.join(@build, 'prepared.json'))]
      assert_equal first_inputs, inputs if first_inputs
      first_inputs = inputs
      check_responses("#{prefix}[/]", "#{prefix}[/show]")
    end

    write_app("'no generator'")
    log, result = build('static:compile')
    assert result.success?, log
    refute File.exist?(hints), 'discovery belongs to the old image'
    assert_loaded([])
  end

  def test_unread_computed_target_need_not_compile
    write_app("'none'")
    File.write(@entry, File.read(@entry).sub("autoload :Unused, 'unused'", "autoload :Unused, ['un', 'used'].join"))
    File.write(File.join(@dir, 'unused.rb'), 'syntax error (')
    log, result = build('static:compile')
    assert result.success?, log
    assert_loaded([])
  end

  def test_load_error_on_an_actual_constant_read_is_fatal
    write_app('Features::Chosen::TEXT')
    File.write(File.join(@dir, 'chosen.rb'), "require 'absent-required-dependency'\n")
    log, result = build('static:compile')
    refute result.success?
    assert_includes log, 'absent-required-dependency'
    refute File.exist?(File.join(@build, 'static/compiled/manifest.json'))
  end

  def test_const_defined_does_not_fire
    write_app("Features.const_defined?(:Unused) ? 'registered' : 'missing'")
    log, result = build('static:compile')
    assert result.success?, log
    assert_loaded([])
  end

  def test_unconstrained_reflective_read_does_not_preload_candidates
    write_app("Features.const_get(env['QUERY_STRING'], false).to_s")
    _, result = build('static:compile')
    refute result.success?
    assert_loaded([])
  end

  def test_presence_check_resolves_intermediate_namespace
    write_app("'none'")
    File.write(@entry, File.read(@entry).sub('Chiburu.run', "raise 'missing constant' unless Features.const_defined?('Chosen::TEXT', false)\nChiburu.run"))
    log, result = build(File.join(@build, 'application.json'))
    assert result.success?, log
    assert_loaded(['Chosen'])
  end

  def test_missing_or_malformed_selection_fails_capture
    write_app("'none'")
    target = File.join(@build, 'application.json')
    {['Features::Missing'] => 'preloaded constant is missing', ['Features::Chosen::TEXT::Bad'] => 'invalid namespace',
     'Features::Chosen' => 'expects an array', ['x + y'] => 'expects an array'}.each do |selection, expected|
      log, result = build(target, preload_constants: selection)
      refute result.success?
      assert_includes log, expected
    end
  end
end
