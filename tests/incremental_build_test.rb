# frozen_string_literal: true

require 'json'
require 'digest'
require 'minitest/autorun'
require 'open3'
require 'tmpdir'
require 'timeout'
require_relative '../compiler/ruby/build/pipeline'
require_relative '../compiler/ruby/build/edit_checkpoints'
require_relative '../compiler/ruby/build/edit_predicates'
require_relative '../compiler/ruby/build/text_parameters'

class IncrementalBuildTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)

  def build(source = nil, files = {})
    Dir.mktmpdir('chiburu-incremental') do |dir|
      @entry = File.join(dir, 'app.rb')
      @release = File.join(dir, 'build/incremental/static/release')
      @source = source || <<~'APP'
        class Example
          PREFIX = 'initial'
          def message
            'hello'
          end
          def fits?(value, limit)
            value.bytesize <= limit
          end
          def call(env)
            text = message
            [fits?(text, 200) && env["PATH_INFO"] == "/" ? 200 : 400, {}, [PREFIX, text]]
          end
        end
        Chiburu.run Example.new
      APP
      File.write(@entry, @source)
      files.each { |name, contents| File.write(File.join(dir, name), contents) }
      env = {'APP'=>@entry, 'BUILD_DIR'=>File.join(dir, 'build'), 'RUBY_BOX'=>'1',
             'CHIBURU_BUILD_OPTIONS'=>'{}', 'PREPARED'=>nil, 'CHIBURU_EDIT_TRACE'=>'1'}
      Open3.popen2e(env, 'rake', 'static:edit', chdir: ROOT) do |input, output, wait|
        @input, @output = input, output
        begin
          expect_event('ready')
          yield
        ensure
          input.close
        end
        log = output.read
        assert wait.value.success?, log
        refute File.exist?(File.join(dir, 'build/static/release'))
      end
    end
  end

  def expect_event(event)
    log = +''
    Timeout.timeout(150) do
      while (line = @output.gets)
        log << line
        next unless line.start_with?('chiburu.edit ')
        assert_equal event, line.split[1], log
        return
      end
    end
    flunk log
  end

  def edit(source, event)
    File.write(@entry, source)
    @input.puts
    @input.flush
    expect_event(event)
  end

  def check(status, body, path = '/')
    bytes = File.binread(File.join(@release, 'app.wasm'))
    report = JSON.parse(File.read(File.join(@release, 'release.json')))
    assert_equal 'static-aot', report.fetch('execution_backend')
    assert_equal bytes.bytesize, report.fetch('wasm_bytes')
    assert_equal Digest::SHA256.hexdigest(bytes), report.fetch('wasm_sha256')
    script = <<~JS
      import {readFileSync} from 'node:fs';
      import {instantiate} from './app.mjs';
      const app = await instantiate(readFileSync('app.wasm'));
      const r = await app.call({REQUEST_METHOD: "GET", PATH_INFO: #{JSON.generate(path)}});
      console.log(JSON.stringify([r.status, new TextDecoder().decode(r.body)]));
    JS
    log, errors, result = Open3.capture3(ENV.fetch('NODE', 'node'), '--input-type=module', '-e', script, chdir: @release)
    assert result.success?, errors
    assert_equal [status, body], JSON.parse(log)
  end

  def test_export_edits_preserve_the_entry_contract
    build('Chiburu.export(:label) { |s| s + "!" }') do
      check_export = lambda do |name, expected|
        script = <<~JS
          import {readFileSync} from "node:fs";
          import {instantiate} from "./app.mjs";
          const app = await instantiate(readFileSync("app.wasm"));
          console.log(JSON.stringify([Object.keys(app), app[#{name.to_json}]("🍣")]));
        JS
        log, status = Open3.capture2e(ENV.fetch('NODE', 'node'), '--input-type=module', '-e', script, chdir: @release)
        assert status.success?, log
        assert_equal [[name], expected], JSON.parse(log)
      end
      check_export.call('label', '🍣!')
      edit(@source.sub('!', '?'), 'resumed')
      check_export.call('label', '🍣?')
      edit(@source.sub(':label', ':title'), 'rebuild')
      expect_event('ready')
      check_export.call('title', '🍣!')
    end
  end

  def test_incremental_wasm_rebinds_literals_and_invalidates_changed_code
    build(<<~'APP') do
      class Example
        def call(env)
          path = env["PATH_INFO"].to_s
          [200, {}, [path]]
        end
      end
      Chiburu.run Example.new
    APP
      log = File.join(@release, '..', 'compile.log')
      appended = @source.sub('[path]', '[path + "first"]')
      edit(appended, 'resumed')
      check(200, '/first')
      first = File.binread(File.join(@release, 'app.wasm'))
      edit(appended.sub('first', 'other'), 'resumed')
      check(200, '/other')
      refute_equal first, File.binread(File.join(@release, 'app.wasm'))
      assert_match(/^edit wasm relinked literals$/, File.read(log))
      edit(appended.sub('path + "first"', '"other" + path'), 'resumed')
      check(200, 'other/')
      edit(appended, 'resumed')
      assert_equal first, File.binread(File.join(@release, 'app.wasm'))
      edit(@source, 'resumed')
      check(200, '/')
    end
  end

  def test_rejoin_after_an_edit_checks_the_live_input
    build(<<~'APP') do
      class Example
        def call(env)
          path = env["PATH_INFO"].to_s
          @prefix = path
          if path == "/"
            [200, {}, [@prefix, path]]
          else
            [404, {}, [path]]
          end
        end
      end
      Chiburu.run Example.new
    APP
      compiled = File.join(@release, '..', 'compiled')
      wasm = File.join(compiled, 'application.wasm')
      proof = -> { JSON.parse(File.read(File.join(compiled, 'manifest.json'))) }
      original = File.binread(wasm)
      initial = proof.call
      # Same suffix and inputs. The temporary value is dead at the test.
      edit(@source.sub('if path', 'path.bytesize; if path'), 'resumed')
      check(200, '//')
      check(404, '/other', '/other')
      log = File.join(@release, '..', 'compile.log')
      assert_match(/^edit rejoin /, File.read(log))
      assert_match(/^edit wasm original graph$/, File.read(log))
      assert_equal original, File.binread(wasm)
      current = proof.call
      refute_equal initial.fetch('prepared_sha256'), current.fetch('prepared_sha256')
      assert_equal current.fetch('input_sha256'), current.fetch('prepared_sha256')
      assert_operator current.fetch('analysis_instruction_visits'), :>, 0
      # One direction of a new branch joins, the other has its own response.
      edit(@source.sub('if path', 'return [403, {}, [path]] if path == "/deny"; if path'), 'resumed')
      refute_equal original, File.binread(wasm)
      check(403, '/deny', '/deny')
      check(200, '//')
      check(404, '/other', '/other')
      # The initial module is still available after a different structural edit.
      edit(@source.sub('if path', 'path.bytesize; if path'), 'resumed')
      assert_equal original, File.binread(wasm)
      check(404, '/deny', '/deny')
      edit(@source.sub('if path', 'return [403, {}, [path]] if path == "/deny"; if path'), 'resumed')
      assert_equal 0, proof.call.fetch('analysis_instruction_visits')
      check(403, '/deny', '/deny')
      # A changed literal can have the same pool index in the new body.
      edit(@source.sub('if path', 'path.bytesize; if path').sub('"/"', '"/new"'), 'resumed')
      check(200, '/new/new', '/new')
      check(404, '/')
      # The suffix is still identical but observes the new store.
      edit(@source.sub('if path', '@prefix = path + "!"; if path'), 'resumed')
      check(200, '/!/')
      check(404, '/other', '/other')
      edit(@source.sub('if path', 'path = path.upcase; if path'), 'resumed')
      check(404, '/OTHER', '/other')
      edit(@source, 'resumed')
      check(200, '//')
    end
  end

  def test_rejoin_in_caller_waits_for_another_edited_call
    build(<<~'APP') do
      class Example
        def save(text, last)
          @value = text
        end

        def call(env)
          path = env["PATH_INFO"].to_s
          save(path, false)
          save(path, true)
          [200, {}, [@value]]
        end
      end
      Chiburu.run Example.new
    APP
      check(200, '/a', '/a')
      # Both calls leave the same store. The new return value is unused.
      edit(@source.sub('@value = text', '@value = text; nil'), 'resumed')
      check(200, '/a', '/a')
      assert_match(/^edit rejoin /, File.read(File.join(@release, '..', 'compile.log')))
      # Matching the store after the first call must not skip the second.
      edit(@source.sub('@value = text', '@value = last ? text.upcase : text'), 'resumed')
      check(200, '/A', '/a')
      edit(@source, 'resumed')
      check(200, '/a', '/a')
    end
  end

  def test_rejoin_after_editing_a_guard_with_an_earlier_validation
    build(<<~'APP') do
      class Example
        def accepted?(text, limit)
          text.bytesize <= limit && !text.strip.empty?
        end
        def call(env)
          path = env["PATH_INFO"].to_s
          return [404, {}, [path]] unless %r{\A/[a-z]+\z}.match?(path.b)
          return [422, {}, [path]] unless accepted?(path, 8)
          [200, {}, [path]]
        end
      end
      Chiburu.run Example.new
    APP
      check(200, '/deny', '/deny')
      edit(@source.sub('!text.strip.empty?', '!text.strip.empty? && text != "/deny"'), 'resumed')
      check(422, '/deny', '/deny')
      check(200, '/ok', '/ok')
      check(404, '/INVALID', '/INVALID')
      check(422, '/longpath', '/longpath')
      assert_match(/^edit rejoin /, File.read(File.join(@release, '..', 'compile.log')))
    end
  end

  def test_new_calls_and_writes_recompute_the_continuation
    build(<<~'APP') do
      class Example
        def decorate(text)
          text
        end
        def call(env)
          @result = "first"
          value = decorate(env["PATH_INFO"])
          [200, {}, [value, @result]]
        end
      end
      Chiburu.run Example.new
    APP
      check(200, '/first')
      edit(@source.sub("  text\n", "  @result = text.upcase; text + '!'\n"), 'resumed')
      check(200, '/!/')
      edit(@source.sub("  text\n", "  @result = 'second'; text\n"), 'resumed')
      check(200, '/second')
      multiline = @source.sub("  text\n", "  @result = 'color'.upcase\n    text + '?'\n")
      edit(multiline, 'resumed')
      check(200, '/?COLOR')
      both = multiline.sub('value, @result', '@result, value')
      edit(both, 'resumed')
      check(200, 'COLOR/?')
      block = @source.sub("  text\n", "  [text].map { |item| item + '!' }.first\n")
      edit(block, 'resumed')
      check(200, '/!first')
      captured = @source.sub("  text\n", "  ['!'].map { |item| text + item }.first\n")
      edit(captured, 'resumed')
      check(200, '/!first')
      rescued = @source.sub("  text\n", "  raise 'oops'\n  rescue RuntimeError\n    'rescued'\n")
      edit(rescued, 'resumed')
      check(200, 'rescuedfirst')
      edit(@source, 'resumed')
      check(200, '/first')
    end
  end

  SHARED_METHOD = <<~'APP'
    class Example
      def decorate(text)
        text
      end
      def call(env)
        if env["PATH_INFO"] == "/"
          @label = "one"
          body = decorate("a")
        else
          @label = "two"
          body = decorate("b")
        end
        [200, {}, [body, @label]]
      end
    end
    Chiburu.run Example.new
  APP

  def decorate_with_effect
    @source.sub("  text\n", "  @label = @label + text; text.upcase\n")
  end

  def test_shared_method_edit_keeps_both_callers_and_their_effects
    source = SHARED_METHOD.gsub(/decorate\("[ab]"\)/, 'decorate(env["PATH_INFO"])')
    build(source) do
      check(200, '/one')
      check(200, '/othertwo', '/other')
      edit(decorate_with_effect, 'resumed')
      check(200, '/one/')
      check(200, '/OTHERtwo/other', '/other')
      edit(@source, 'resumed')
      check(200, '/one')
      check(200, '/othertwo', '/other')
    end
  end

  def test_constant_callers_without_complete_checkpoints_reanalyze
    # A folded constant result must not hide a newly added write.
    build(SHARED_METHOD) do
      check(200, 'aone')
      check(200, 'btwo', '/other')
      edit(decorate_with_effect, 'reanalyze')
      check(200, 'Aonea')
      check(200, 'Btwob', '/other')
      edit(@source, 'reanalyze')
      check(200, 'aone')
      check(200, 'btwo', '/other')
    end
  end

  def test_generated_method_and_later_edits
    source = <<~'APP'
      module Formats
      end
      class Formatter
        def initialize(source)
          @source = source
        end
        def apply(target, fields)
          Formats.module_eval("def format(values); #{@source}; end")
          body = Formats.instance_method(:format)
          Formats.module_eval { remove_method(:format) }
          body.bind_call(target, fields)
        end
      end
      class Site
        def formatter(name)
          Formatter.new(File.read(File.join(__dir__, name)))
        end
        def render(fields)
          writer = formatter("label.txt")
          writer.apply(self, fields)
        end
        def call(env)
          [200, {}, [dup.render({name: env["PATH_INFO"]})]]
        end
      end
      Chiburu.run Site.new
    APP
    build(source, 'label.txt'=>'"before"') do
      check(200, 'before')
      label = File.join(File.dirname(@entry), 'label.txt')
      File.write(label, '"変更"')
      edit(source, 'relinked')
      check(200, '変更')
      File.write(label, 'values[:name] + "edited"')
      edit(source, 'reanalyze')
      check(200, '/edited')
      File.write(label, '"before"')
      edit(source, 'reanalyze')
      check(200, 'before')
    end
  end

  def test_revisions_copy_only_changed_records_and_use_the_current_literal_pools
    Dir.mktmpdir do |dir|
      file = File.join(dir, 'prepared.json')
      session = ChiburuBuild::EditCheckpoints.new(file)
      literal = ->(sql) { {'bytes' => sql.unpack1('H*')} }
      query = literal.call('SELECT title FROM posts')
      changed = literal.call('SELECT body FROM posts')
      original = [{'id'=>0, 'pool'=>[query]}, {'id'=>1, 'line'=>7, 'pool'=>[]}]
      image = ->(rows) { JSON.generate('snapshot'=>{'ireps'=>rows, 'path'=>'日本語.rb'}, 'version'=>1)+"\n" }
      File.write(file, image.call(original))
      session.store
      session.complete!
      child = {'id'=>2, 'pool'=>[literal.call('SELECT slug FROM posts')]}
      location = ChiburuBuild::EditCheckpoints::Location.new({'line'=>8})
      replacement = original.first.merge('pool'=>[changed])
      [replacement, [['pool', 0, query, changed]]].each do |edit|
        delta = session.start({0=>edit, 1=>location}, resume: true, added: [child])
        expected = [replacement, original.last.merge('line'=>8), child]
        assert_equal image.call(expected), File.read(file)
        assert_equal expected.map { |row| row['pool'] }, session.literal_pools
        assert_equal [1], delta.fetch(:locations)
        session.complete!
        session.start({}, resume: true)
        assert_equal image.call(original), File.read(file)
        assert_equal [[query], []], session.literal_pools
        session.complete!
      end
    end
  end

  def test_d1_column_contracts_use_all_current_queries_in_record_order
    require_relative '../build/native_static_pipeline'
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, '01.sql'), 'CREATE TABLE posts (id INTEGER PRIMARY KEY, name TEXT) STRICT;')
      file = File.join(dir, 'prepared.json')
      pools = ['SELECT name FROM posts', 'SELECT id FROM posts', 'SELECT name FROM posts'].map do |sql|
        [{'bytes'=>sql.unpack1('H*')}]
      end
      args = [{'DB'=>dir}, file, dir]
      analyzer = ChiburuBuild::NativeStaticPipeline
      File.write(file, JSON.generate(snapshot: {ireps: pools.map { |pool| {pool: pool} }}))
      expected = analyzer.row_contracts(*args)
      assert_equal %w[name id], JSON.parse(expected).map { |row| row.dig('columns', 0, 'key') }
      assert_equal expected, analyzer.row_contracts(*args, pools: pools)
      refute_equal expected, analyzer.row_contracts(*args, pools: pools.drop(1))
      assert_nil analyzer.row_contracts(*args, pools: [])
    end
  end

  def test_two_edits_resume_inside_independent_branches
    build(<<~'APP') do
      class Example
        def left(path)
          @left = path
          size = path.bytesize
          [200, {}, [path, @left]]
        end
        def right(path)
          @right = path
          size = path.bytesize
          [201, {}, [path, @right]]
        end
        def call(env)
          path = env["PATH_INFO"]
          path == "/" ? left(path) : right(path)
        end
      end
      Chiburu.run Example.new
    APP
      both = @source.sub('path, @left', 'path, @left + "!"').sub('path, @right', 'path, @right.upcase')
      edit(both, 'resumed')
      check(200, '//!')
      check(201, '/other/OTHER', '/other')
      log = File.read(File.join(@release, '..', 'compile.log'))
      assert_equal 2, log.scan(/^edit prefix (\d+)/).uniq.size
      edit(@source, 'resumed')
      check(200, '//')
      check(201, '/other/other', '/other')
    end
  end

  def test_line_shift_across_independent_calls_preserves_backtrace
    build(<<~'APP') do
      class Example
        def left(path)
          url = path.strip
          [200, {}, [url]]
        end
        def right(path)
          raise "gone" if path == "/missing"
          [200, {}, [path]]
        rescue => error
          [404, {}, [error.backtrace[0]]]
        end
        def call(env)
          path = env["PATH_INFO"].to_s
          path == "/" ? left(path) : right(path)
        end
      end
      Chiburu.run Example.new
    APP
      check(404, "#{@entry}:7:in 'right'", '/missing')
      edit(@source.sub('[url]', "[url,\n      url]"), 'reanalyze')
      check(200, '//')
      check(404, "#{@entry}:8:in 'right'", '/missing')
      edit(@source, 'reanalyze')
      check(404, "#{@entry}:7:in 'right'", '/missing')
    end
  end

  def test_changed_autoload_demand_discards_checkpoints
    Dir.mktmpdir do |dir|
      file = File.join(dir, 'prepared.json')
      session = ChiburuBuild::EditCheckpoints.new(file)
      2.times do |i|
        File.write(file, JSON.generate(snapshot: {ireps: []}, revision: i))
        session.store
      end
      session.query('early') { 'original' }
      session.request('load', {'calls'=>[[1,2]]}) { {'reuse'=>true} }
      refute session.independent?(2=>{})
      assert session.independent?(3=>{})
      session.start({})
      assert_equal 'original', session.query('early') { flunk }
      assert_raises(ChiburuBuild::EditCheckpoints::Invalid) { session.query('unknown') { flunk } }
      assert_raises(ChiburuBuild::EditCheckpoints::Invalid) { session.request('other', []) { flunk } }
      assert_raises(ChiburuBuild::EditCheckpoints::Invalid) { session.complete! }
      assert_empty session.request('load', ['changed']) { flunk }
      assert_equal 1, JSON.parse(File.read(file))['revision']
      assert_equal 'live', session.query('early') { 'live' }
      session.complete!
    end
  end

  def test_condition_before_a_regexp_literal
    build(<<~'APP') do
      class Example
        def fits?(value)
          value.bytesize <= 2 && /\A\/\z/.match?(value)
        end
        def call(env)
          [fits?(env["PATH_INFO"]) ? 200 : 400, {}, ["ok"]]
        end
      end
      Chiburu.run Example.new
    APP
      check(200, 'ok')
      edit(@source.sub('<= 2', '+ 2 <= 2'), 'recompiled')
      check(400, 'ok')
      edit(@source, 'recompiled')
      check(200, 'ok')
      edit(@source.sub('\\/', 'x'), 'rebuild')
      expect_event('ready')
      check(400, 'ok')
    end
  end

  def test_removing_arithmetic_from_a_preexisting_comparison
    build(<<~'APP') do
      class Example
        def fits?(value, limit)
          value.bytesize * 2 + 3 <= limit
        end
        def call(env)
          [fits?(env["PATH_INFO"], 4) ? 200 : 400, {}, ["ok"]]
        end
      end
      Chiburu.run Example.new
    APP
      check(400, 'ok')
      edit(@source.sub(' * 2 + 3', ''), 'recompiled')
      check(200, 'ok')
      edit(@source.sub('* 2 + 3', '* 2 + 2'), 'recompiled')
      check(200, 'ok')
      edit(@source, 'recompiled')
      check(400, 'ok')
      # A second method call needs the recording of the enclosing frame.
      edit(@source.sub('* 2 + 3', '+ value.bytesize'), 'resumed')
      check(200, 'ok')
    end
  end

  def test_two_comparisons_in_the_same_body
    build(<<~'APP') do
      class Example
        def fits?(value, limit)
          value.bytesize <= limit && limit >= 5
        end
        def call(env)
          [fits?(env["PATH_INFO"], 200) ? 200 : 400, {}, ["ok"]]
        end
      end
      Chiburu.run Example.new
    APP
      check(200, 'ok')
      edit(@source.sub('>= 5', '> 200'), 'recompiled')
      check(400, 'ok')
      edit(@source.sub('<= limit', '+ 199 <= limit').sub('>= 5', '>= 200'), 'recompiled')
      check(200, 'ok')
      edit(@source.sub('<= limit', '+ 200 <= limit'), 'recompiled')
      check(400, 'ok')
      edit(@source, 'recompiled')
      check(200, 'ok')
    end
  end

  def test_non_integer_dispatch_uses_original_call
    build(<<~'APP') do
      class Example
        def call(env)
          path = env["PATH_INFO"]
          [path == 0 ? 400 : 200, {}, ["ok"]]
        end
      end
      Chiburu.run Example.new
    APP
      check(200, 'ok')
      edit(@source.sub('== 0', '== 1'), 'resumed')
      check(200, 'ok')
    end
  end

  def test_intermediate_overflow_requires_ordinary_analysis
    input = ChiburuBuild::EditPredicates::LEFT
    plus = ['+', input, [:literal, 1]]
    predicate = ChiburuBuild::EditPredicates::Function.new(['<', plus, [:literal, 3]])
    wide = [-(1 << 60), (1 << 60) - 1]
    narrow = [0, (1 << 32) - 1]
    assert_raises(ChiburuBuild::EditPredicates::OutsideDomain) { predicate.emit([wide]) }
    refute_empty predicate.emit([narrow])
    product = ['*', input, input]
    predicate = ChiburuBuild::EditPredicates::Function.new(['<', product, [:literal, 3]])
    assert_raises(ChiburuBuild::EditPredicates::OutsideDomain) { predicate.emit([narrow]) }
    # An optimized-away call has no code slot, but must still be checked.
    bytes = "\0asm\1\0\0\0".b
    linker = ChiburuBuild::EditLinker.new(bytes, {'sha256'=>Digest::SHA256.hexdigest(bytes)}, {'0'=>[wide]})
    assert_raises(ChiburuBuild::EditPredicates::OutsideDomain) { linker.link({}, {0=>predicate}) }
  end

  def test_refresh_and_restore
    build do
      check(200, 'initialhello')
      edit(@source, 'unchanged')
      edit(@source + "def broken(\n", 'invalid')
      check(200, 'initialhello')
      long = '沖縄' * 30
      change = @source.sub('hello', long)
      edit(change, 'relinked')
      check(200, 'initial' + long)
      edit(change.sub('text, 200', 'text, 179'), 'relinked')
      check(400, 'initial' + long)
      boundary = @source.sub('hello', 'x' * 200).sub('<=', '<')
      edit(boundary, 'recompiled')
      check(400, 'initial' + 'x' * 200)
      edit(boundary.sub('x' * 200, 'equal'), 'relinked')
      check(200, 'initialequal')
      edit(@source.sub('<= limit', '+ 195 <= limit'), 'recompiled')
      check(200, 'initialhello')
      edit(@source.sub('<= limit', '+ 196 <= limit'), 'recompiled')
      check(400, 'initialhello')
      edit(@source.sub('<= limit', '< limit && limit > 200'), 'recompiled')
      check(400, 'initialhello')
      edit(@source.sub('<= limit', '> limit || limit == 200'), 'recompiled')
      check(200, 'initialhello')
      edit(@source.sub('== "/"', '== "/other"'), 'resumed')
      check(400, 'initialhello')
      edit(@source.sub('? 200', '? 201'), 'resumed')
      check(201, 'initialhello')
      edit(@source, 'resumed')
      check(200, 'initialhello')
      edit(@source.sub('initial', 'changed'), 'rebuild')
      expect_event('ready')
      check(200, 'changedhello')
    end
  end
end
