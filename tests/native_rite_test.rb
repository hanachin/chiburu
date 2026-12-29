# frozen_string_literal: true

require 'minitest/autorun'
require 'open3'
require_relative '../compiler/ruby/host/compiler_entry'

class NativeRiteTest < Minitest::Test
  def setup
    skip 'requires RUBY_BOX=1' unless defined?(Ruby::Box) && Ruby::Box.enabled?
  end

  def capture(path, **options)
    ChiburuWIT.capture_native_rack(path, **options)
  end

  def test_export_registration_enforces_one_unambiguous_entry
    Dir.mktmpdir do |dir|
      entry = File.join(dir, 'app.rb')
      [
        'Chiburu.export(:missing)',
        'Chiburu.export(:then) { |x| x }',
        'Chiburu.export("invalid-name") { |x| x }',
        'Chiburu.export(:a) { |x| x }; Chiburu.export(:b) { |x| x }',
        'Chiburu.run(nil); Chiburu.export(:a) { |x| x }',
        'Chiburu.export(:a) { |x| x }; Chiburu.run(Object.new)'
      ].each do |program|
        File.write(entry, program)
        assert_raises(ArgumentError, program) { capture(entry) }
      end
    end
  end

  def test_ivar_receiver_guard_and_indirect_method_definition
    Dir.mktmpdir do |dir|
      entry = File.join(dir, 'app.rb')
      File.write(entry, <<~'SOURCE')
        class Example
          def test
            missing = defined?(@source.nil?)
            @source = nil
            [missing, defined?(@source.nil?), defined?(@source.unknown)]
          end
          __send__("define_method", :label) { "captured" }
        end
        class Custom
          def self.define_method(name)
            name
          end
        end
        Chiburu.run([Example.new.test, Example.new.label, Custom.send(:define_method, :custom) { 0 }])
      SOURCE
      assert_equal [[nil, "method", nil], "captured", :custom], capture(entry).fetch(:app)
    end
  end

  def test_extension_can_load_the_captured_psych_syntax_error
    Dir.mktmpdir do |dir|
      entry = File.join(dir, 'app.rb')
      File.write(entry, <<~'SOURCE')
        require "psych"
        Chiburu.run(Psych::SyntaxError.name)
      SOURCE
      assert_equal "Psych::SyntaxError", capture(entry).fetch(:app)
    end
  end

  def test_application_arguments_are_local_to_each_box
    Dir.mktmpdir do |dir|
      entry = File.join(dir, 'app.rb')
      File.write(entry, <<~'SOURCE')
        initial = ARGV.dup
        ARGV << "worker"
        Chiburu.run([initial, ::ARGV, $*, Object.const_get(:ARGV), eval('ARGV')])
      SOURCE
      original = ARGV.dup
      begin
        ARGV.replace(%w[static:release])
        2.times do
          result = capture(entry).fetch(:app)
          assert_equal [[], %w[worker], %w[worker], %w[worker], %w[worker]], result
          assert_equal %w[static:release], ARGV
        end
      ensure
        ARGV.replace(original)
      end
    end
  end

  def test_callers_from_other_files_and_blocks_match_cruby
    Dir.mktmpdir do |dir|
      entry = File.join(dir, 'app.rb')
      base = File.join(dir, 'base.rb')
      File.write(base, <<~'SOURCE')
        class Framework
          def self.to_s
            raise 'unexpected call from stack formatting'
          end

          def self.inherited(child)
            [child].map do |klass|
              record(klass)
            end
          end

          def self.record(klass)
            location = caller_locations(1, 1).first
            define_method(:generated) { 1 }
            initial = new.method(:generated)
            define_method(:generated) { 2 }
            rows = caller_locations(0, 5).map do |frame|
              [frame.path, frame.absolute_path, frame.lineno, frame.label, frame.base_label, frame.to_s, frame.inspect]
            end
            Chiburu.run([rows, caller(1, 4), caller(1..3), Kernel.caller(1, 1),
                         location.is_a?(Thread::Backtrace::Location), caller_locations(100),
                         method(:inherited).source_location, __FILE__, __dir__,
                         initial.source_location, new.method(:generated).source_location])
          end
        end
      SOURCE
      File.write(entry, <<~'SOURCE')
        require_relative 'base'
        class App < Framework
        end
      SOURCE
      # Capture the same five guest frames on CRuby. Frames above the
      # required entry belong to the test process itself.
      script = <<~'RUBY'
        class Chiburu
          def self.run(value)
            puts JSON.generate(value)
          end
        end
        require ARGV.fetch(0)
      RUBY
      out, err, status = Open3.capture3(RbConfig.ruby, '-rjson', '-e', script, entry)
      assert status.success?, err
      assert_equal JSON.parse(out), capture(entry).fetch(:app)
    end
  end

  def test_source_locations_preserve_invocations_and_hide_the_capture_wrapper
    Dir.mktmpdir do |dir|
      entry = File.join(dir, 'app.rb')
      File.write(entry, <<~'SOURCE')
        module Outer
          class Example
            def again(n)
              return again(n - 1) if n > 0
              caller_locations(0).map { |frame| [frame.path, frame.lineno, frame.base_label] }
            end
            def caller(*args)
              :custom
            end
            def self.check
              begin
                caller_locations(-1)
              rescue ArgumentError
                :negative
              end
            end
            callback = proc { 1 }
            Chiburu.run([new.again(2), new.caller, check, callback.source_location, instance_method(:again).source_location])
          end
        end
      SOURCE
      frames, custom, negative, callback, method = capture(entry).fetch(:app)
      assert_equal [[5,'again'], [4,'again'], [4,'again'], [18,'<class:Example>'],
                    [2,'<module:Outer>'], [1,'<top (required)>']].map { |row| [entry,*row] }, frames
      assert_equal :custom, custom
      assert_equal :negative, negative
      assert_equal [entry, 17], callback
      assert_equal [entry, 3], method
    end
  end

  def test_forwarding_follows_the_stored_argument_and_preserves_unknown_inputs
    require_relative '../compiler/ruby/chiburu/lib/typed_call_relations'
    Dir.mktmpdir do |dir|
      entry = File.join(dir, 'relays.rb')
      File.write(entry, <<~'SOURCE')
        class Relay
          def initialize(tag, target)
            @tag = tag
            @backend = target
          end

          def method_missing(name, *args, &callback)
            @backend.public_send(name, *args, &callback)
          end
        end

        class Replaced
          def initialize(value)
            @backend = value
            @backend = nil
          end

          def method_missing(name, *args, &callback)
            @backend.__send__(name, *args, &callback)
          end
        end

        class ChangedArguments
          def initialize(value)
            @target = value
          end

          def method_missing(name, *args, &callback)
            args << :extra
            @target.__send__(name, *args, &callback)
          end
        end

        class DropsBlock
          def initialize(value)
            @target = value
          end

          def method_missing(name, *args, &callback)
            @target.send(name, *args)
          end
        end
        Chiburu.run Relay.new('test', [])
      SOURCE
      snapshot = ChiburuWIT.capture_rack(entry).fetch('program').snapshot
      ledger = ChiburuPrototype::TypedCallRelations.new(snapshot)
      %w[Replaced ChangedArguments DropsBlock].each do |owner|
        assert snapshot.fetch('methods').key?("#{owner}#method_missing")
        refute ledger.bindings.key?(owner)
      end
      relay = ledger.bindings.fetch('Relay')
      assert_equal [['@backend', 1]], relay.dig('constructor', 'stores').map { |s| s.values_at('field', 'argument_index') }
      site = relay.fetch('forwards').fetch(0).fetch('site')
      fact = ChiburuPrototype::AnalysisFact.known(['target'])
      ledger.initialize_fields(owner: 'Relay', allocation: 'a', arguments: [nil, fact])
      ledger.initialize_fields(owner: 'Relay', allocation: 'b', arguments: [fact])
      forward = ->(token) { ledger.forward(owner: 'Relay', allocation: token, site: site,
        selector: nil, arguments: nil, block: nil) }
      assert_equal fact, forward.call('a').fetch('receiver')
      assert forward.call('b').fetch('receiver').unknown?
      refute forward.call('a').fetch('selection_authorized')
      refute forward.call('a').fetch('retention_authorized')
      ledger.invalidate_all(owner: 'Relay', field: '@backend', cause: 'unknown writer')
      assert forward.call('a').fetch('receiver').unknown?
    end
  end

  def test_regexp_backrefs_share_the_lexical_method_across_blocks
    Dir.mktmpdir do |dir|
      entry = File.join(dir,'matches.rb')
      File.write(entry, <<~'SOURCE')
        class Matches
          def other
            /([A-Z])/ === "Z"
            $1
          end

          def pairs(str)
            rows = []
            str.scan(/([a-z])([0-9])/) do
              rows << [$1, other, $2, $+]
              "xy"[/x(y)/]
              rows << $1
            end
            rows << [$1, $2]
            /([A-Z])/ === str
            rows << $~
            rows
          end
        end
        Chiburu.run(Matches.new)
      SOURCE
      box = capture(entry).fetch(:box)
      assert_equal [['a', 'Z', '1', '1'], 'y', ['b', 'Z', '2', '2'], 'y', ['b', '2'], nil],
                   box.eval('NativeRiteRuntime.app.pairs("a1b2")')
    end
  end

  def test_inheritance_and_identity_after_source_disappears
    Dir.mktmpdir do |dir|
      entry = File.join(dir,'entry.rb')
      base = File.join(dir,'base.rb')
      File.write(base, <<~'SOURCE')
        class C
          def hi
            "hello"
          end
        end
      SOURCE
      File.write(entry, <<~'SOURCE')
        require_relative 'base'
        class D < C
          undef_method :instance_variable_get, :instance_variables
          def initialize
            @message = hi
            @cycle = []
            @cycle << @cycle
          end
        end
        Chiburu.run(D.new)
      SOURCE
      result = capture(entry, on_phase: ->(stage,*) { File.unlink(entry,base) if stage == 'bundle' })
      assert_equal 'hello', result[:box].eval('NativeRiteRuntime.app.hi')
      graph = result.fetch(:graph)
      nodes = graph.fetch(:nodes)
      root = nodes.fetch(graph.fetch(:root))
      type = nodes.fetch(root[:class_id])
      assert_equal 'D', type[:name]
      assert_equal 'C', nodes.fetch(type.fetch(:superclass))[:name]
      assert_kind_of Integer, nodes.fetch(type.fetch(:superclass))[:definitions].fetch(:hi)[:irep]
      cycle = root[:ivars].fetch(:@cycle)
      assert_equal [cycle], nodes.fetch(cycle)[:elements]
      call = result[:events].find { |row| row[2] == :send && row[4] == :hi }
      program = result.fetch(:program)
      assert_equal 'SSEND0', program.instruction(*call.first(2)).opcode
      assert_equal graph[:root], program.snapshot.dig('native_rite','graph','root')
      assert program.snapshot.dig('native_rite','events').frozen?
      assert_equal graph[:root], call[3]
      assert_equal root[:ivars][:@message], call.last
      assert_equal 'hello'.unpack1('H*'), nodes.fetch(call.last)[:bytes]
    end
  end

  def test_prism_initialization_and_chiburu_backreferences
    Dir.mktmpdir do |dir|
      entry = File.join(dir, 'prism.rb')
      File.write(entry, <<~'SOURCE')
        $tag = 'global'
        class App
          @@tag = 'class'
          attr_reader :result
          def initialize
            @tag = 'instance'
            values = ['first', 'middle', 'last'].map { _1 }
            case values
            in ['first', *rest, 'last']
              text = rest.each { break _1 }
            end
            /i(dd)l/ =~ text
            @result = ["#$tag/#@tag/#@@tag", $&, $1, $`, $', $+]
          end
        end
        Chiburu.run App.new
      SOURCE
      box = capture(entry).fetch(:box)
      assert_equal %w[global/instance/class iddl dd m e dd], box.eval('NativeRiteRuntime.app.result')
    end
  end

  def test_protected_caller_and_private_missing_hook_in_the_box
    Dir.mktmpdir do |dir|
      entry = File.join(dir, 'visibility.rb')
      File.write(entry, <<~'SOURCE')
        class Item
          def read(other)
            other.value
          end
          protected
          def value
            Kernel.String(42)
          end
        end
        class Reader
          def read(item)
            item.value
          rescue NoMethodError
            blocked
          end
          private
          def method_missing(name, *args)
            name.to_s
          end
        end
        Chiburu.run [Item.new.read(Item.new), Reader.new.read(Item.new)]
      SOURCE
      assert_equal %w[42 blocked], capture(entry).fetch(:box).eval('NativeRiteRuntime.app')
    end
  end

  def test_prism_rejects_nil_as_a_formal_block_parameter
    Dir.mktmpdir do |dir|
      entry = File.join(dir, 'parameters.rb')
      File.write(entry, "def plain(value, &nil); value; end\n")
      assert_raises(ArgumentError) { capture(entry) }
    end
  end

  def test_mrbc_requires_prism_even_with_the_same_rite_version
    require_relative '../compiler/ruby/chiburu/lib/mrbc'
    assert_equal ENV.fetch('MRBC'), ChiburuPrototype::Mrbc.check(ENV.fetch('MRBC'))
    Open3.stub(:capture2e, ["mrbc RITE0400 (unknown unknown unknown)\n", Struct.new(:success?).new(true)]) do
      assert_raises(ArgumentError) { ChiburuPrototype::Mrbc.check(ENV.fetch('MRBC')) }
    end
  end

  def test_prism_hash_add_and_unmatched_pattern_at_initialization
    Dir.mktmpdir do |dir|
      entry = File.join(dir, 'literals.rb')
      File.write(entry, <<~'SOURCE')
        # shareable_constant_value: literal
        SOURCE = {label: 'original'}
        copy = {**SOURCE, label: 'new', flag: true}
        different = begin
          case ['mismatch']
          in ['expected']
            false
          end
        rescue NoMatchingPatternError
          true
        end
        Chiburu.run [__FILE__, 'shareable_constant_value', SOURCE[:label], copy[:label], copy[:flag], different]
      SOURCE
      result = capture(entry).fetch(:box).eval('NativeRiteRuntime.app')
      assert_equal [entry, 'shareable_constant_value', 'original', 'new', true, true], result
    end
  end

  def test_meta_programming_and_nonlocal_break
    Dir.mktmpdir do |dir|
      entry = File.join(dir,'meta.rb')
      File.write(entry, <<~'SOURCE')
        class Base
          def message
            'base'
          end
        end
        class Derived < Base
          suffix = [1,2,3].each { |n| break n if n == 2 }
          define_method(:message) { super() + suffix.to_s }
        end
        Chiburu.run(Derived.new)
      SOURCE
      result = capture(entry)
      assert_equal 'base2', result[:box].eval('NativeRiteRuntime.app.message')
      nodes = result[:graph][:nodes]
      type = nodes.fetch(nodes.fetch(result[:graph][:root])[:class_id])
      method = type[:definitions].fetch(:message)
      assert_equal method[:irep], nodes.fetch(method[:closure])[:irep]
    end
  end

  def test_loaded_feature_respects_load_path_shadowing
    Dir.mktmpdir do |dir|
      entry = File.join(dir, 'entry.rb')
      first, last = %w[first last].map do |name|
        path = File.join(dir, name)
        Dir.mkdir(path)
        File.write(File.join(path, 'plugin.rb'), "PLUGIN = :#{name}")
        path
      end
      File.write(entry, <<~'SOURCE')
        require_relative 'last/plugin'
        Chiburu.export(:text) { |input| input }
      SOURCE
      snapshot = ChiburuWIT.capture_rack(entry, load_path: [first, last]).fetch('program').snapshot
      features = snapshot.fetch('loaded_features')
      assert features.fetch(File.realpath(File.join(last, 'plugin.rb')))
      refute features.key?('plugin')
      refute features.key?('plugin.rb')
    end
  end

  def test_require_and_load_only_run_linked_code
    Dir.mktmpdir do |dir|
      entry = File.join(dir,'entry.rb')
      dependency = File.join(dir,'counter.rb')
      File.write(dependency, '$counter = ($counter || 0) + 1')
      File.write(entry, <<~SOURCE)
        require_relative 'counter'
        require_relative 'counter'
        load #{dependency.dump}
        Chiburu.run($counter)
      SOURCE
      result = capture(entry, on_phase: ->(stage,*) { File.unlink(dependency) if stage == 'bundle' })
      assert_equal 2, result[:app]
    end
  end

  def test_implicit_super_preserves_keywords_converted_to_a_positional_hash
    Dir.mktmpdir do |dir|
      entry = File.join(dir, 'entry.rb')
      File.write(entry, <<~'SOURCE')
        class Base
          attr_reader :options
          def initialize(app, options = {})
            @options = options
          end
        end
        class Wrapper < Base
          def initialize(*)
            super
          end
        end
        Chiburu.run Wrapper.new(:app, allowed: ['localhost']).options.fetch(:allowed).first
      SOURCE
      assert_equal 'localhost', capture(entry)[:app]
    end
  end

  def test_dynamic_native_component_loads_in_the_original_box_after_capture
    Dir.mktmpdir do |dir|
      entry = File.join(dir, 'entry.rb')
      File.write(entry, "require 'digest'\nChiburu.run(Digest)\n")
      box = capture(entry).fetch(:box)
      before = $LOADED_FEATURES.dup
      assert_equal 'Digest::SHA1', box.eval('NativeRiteGuard.enable { Digest::SHA1.name }')
      assert_equal before, $LOADED_FEATURES
      assert_equal 1, box.eval('NativeRiteRuntime.result.last[:extensions].count { |e| e[:feature] == "sha1.so" }')
    end
  end

  def test_dynamic_native_component_respects_a_shadowing_ruby_source
    Dir.mktmpdir do |dir|
      entry = File.join(dir, 'entry.rb')
      FileUtils.mkdir_p(File.join(dir, 'digest'))
      File.write(File.join(dir, 'digest/sha1.rb'), "raise 'unlinked file must not run'")
      File.write(entry, "require 'digest'\nChiburu.run(Digest)\n")
      box = capture(entry, load_path: [dir]).fetch(:box)
      error = assert_raises(LoadError) { box.eval('NativeRiteGuard.enable { Digest::SHA1 }') }
      assert_includes error.message, 'digest/sha1'
    end
  end

  def test_indirect_kernel_load_cannot_bypass_the_compiler
    Dir.mktmpdir do |dir|
      entry = File.join(dir,'entry.rb')
      dependency = File.join(dir,'unlinked.rb')
      File.write(dependency, "Chiburu.run(Object.new)")
      File.write(entry, "Kernel.send(:load, #{dependency.dump})")
      error = assert_raises(LoadError) { capture(entry) }
      assert_match(/uncompiled Ruby file/, error.message)
    end
  end

  def test_snapshot_after_removing_methods_and_rebinding_a_constant
    Dir.mktmpdir do |dir|
      entry = File.join(dir,'strip.rb')
      File.write(entry, <<~'SOURCE')
        class Stripped
          VALUE = 7
          SECRET = 11
          private_constant :SECRET
          @@previous = VALUE
          def initialize
            @value = VALUE
          end
          def old
            1
          end
        end
        instance = Stripped.new
        class Stripped
          (instance_methods + private_instance_methods).each { |key| undef_method(key) }
          remove_const(:VALUE)
          const_set(:VALUE, 9)
        end
        Chiburu.run(instance)
      SOURCE
      graph = capture(entry).fetch(:graph)
      nodes = graph.fetch(:nodes)
      object = nodes.fetch(graph[:root])
      type = nodes.fetch(object[:class_id])
      assert_empty type[:definitions]
      assert_equal 9, nodes.fetch(type[:constants][:VALUE])[:value]
      assert_equal [:SECRET], type[:private_constants]
      assert_equal 11, nodes.fetch(type[:constants][:SECRET])[:value]
      assert_equal 7, nodes.fetch(type[:class_variables][:@@previous])[:value]
      assert_equal 7, nodes.fetch(object[:ivars][:@value])[:value]
    end
  end

  def test_no_source_fallback
    Dir.mktmpdir do |dir|
      entry = File.join(dir,'entry.rb')
      File.write(entry, "require 'unlinked_native_rite_feature'\nChiburu.run(Object.new)")
      assert_raises(LoadError) { capture(entry) }
    end
  end

  def canonical(value)
    case value
    when Hash then value.sort.to_h.transform_values { |v| canonical(v) }
    when Array then value.map { |v| canonical(v) }
    else value
    end
  end

  def test_core_matches_reference_ir
    require_relative '../compiler/ruby/capture/core_capture'
    snapshot = ChiburuPrototype::RubyIR::CoreCapture.current_program(ENV.fetch('MRBC')).snapshot
    # Reference captured with mrbc 4.1. The linker digest includes absolute
    # compiler paths. Check it independently of the portable IR fingerprint.
    linkage = snapshot.fetch('core_intrinsic_linkage')
    assert_equal ChiburuPrototype::CoreIntrinsicLinker.source_digest, linkage.fetch('source_sha256')
    portable = snapshot.merge('core_intrinsic_linkage'=>linkage.except('source_sha256'))
    classes = snapshot.fetch('classes')
    assert_equal classes.fetch('IndexError').fetch('id'), classes.fetch('KeyError').fetch('super')
    assert_equal 'bf87cf9a453bfdcc7fbfe833714d4c70732e27abeb54ae0b42e956417d8124d1',
                 Digest::SHA256.hexdigest(JSON.generate(canonical(portable)))
  end

  def test_unknown_core_send_is_rejected
    require_relative '../compiler/ruby/capture/core_capture'
    error = assert_raises(ChiburuPrototype::Unsupported) do
      ChiburuPrototype::RubyIR::CoreCapture.capture("Object.unsupported_declaration(1)\n", ENV.fetch('MRBC'))
    end
    assert_match(/core send unsupported_declaration/, error.message)
  end

  def test_draft_matches_incremental_publication
    require_relative '../compiler/ruby/capture/program_draft'
    require_relative '../compiler/ruby/capture/function_append'
    ir = ChiburuPrototype::RubyIR
    record = {'id'=>0, 'children'=>[], 'rlen'=>0, 'instructions'=>[{'pc'=>0,'op'=>'STOP','args'=>[]}]}
    draft = ir::ProgramDraft.new({'ireps'=>[record]})
    initial = draft.snapshot
    original = ir::Program.new(initial)
    additions = [record.merge('id'=>1)]
    source = {'source_roots'=>{'feature.rb'=>1}}
    expected = ir::FunctionAppend.new(original).publish(additions: additions, roots: [1],
      update_rlen: true, snapshot_changes: {'source_loader'=>source})
    fields = {'request_field_names'=>['PATH_INFO'], 'request_fields_utf8'=>true}
    fields.each { |key,value| expected = expected.revise(snapshot_changes: {key=>value}) }

    draft.append(additions, [1], source)
    draft.update(fields)
    source.clear
    additions.first.clear
    fields.fetch('request_field_names').clear
    assert_same draft.snapshot, draft.validated_snapshot
    actual = draft.publish
    assert_same actual, draft.publish
    assert_equal original.snapshot, initial
    assert_equal expected.snapshot, actual.snapshot
    assert_equal expected.digest, actual.digest
    assert_empty actual.changed_dependencies(expected)
    assert_raises(FrozenError) { actual.snapshot.fetch('ireps').clear }
    assert_raises(ir::Invalid) { draft.update('extra'=>true) }
  end

  def test_static_snapshot_rejects_the_same_invalid_records_as_publication
    require_relative '../compiler/ruby/capture/program_draft'
    ir = ChiburuPrototype::RubyIR
    instruction = {'pc'=>0, 'op'=>'STOP', 'args'=>[]}
    root = {'id'=>0, 'children'=>[], 'instructions'=>[instruction]}
    [
      [root, root], [root.merge('id'=>-1)], [root.merge('children'=>[1])],
      [root.merge('instructions'=>[instruction.merge('args'=>nil)])],
      [root.merge('instructions'=>[instruction, instruction])],
      [root.merge('instructions'=>[instruction.merge('pc'=>1), instruction])]
    ].each do |records|
      draft = ir::ProgramDraft.new({'ireps'=>records})
      expected = assert_raises(ir::Invalid) { draft.publish }
      actual = assert_raises(ir::Invalid) { draft.validated_snapshot }
      assert_equal expected.message, actual.message
    end
  end

  def test_draft_rejects_invalid_edits
    require_relative '../compiler/ruby/capture/program_draft'
    ir = ChiburuPrototype::RubyIR
    draft = ir::ProgramDraft.new({'ireps'=>[{'id'=>0,'children'=>[],'instructions'=>[]}]})
    initial = draft.snapshot
    assert_raises(ir::Invalid) { draft.update(ireps: []) }
    assert_raises(ir::Invalid) { draft.append([{'id'=>2}], [2], {}) }
    assert_same initial, draft.snapshot
  end

  def test_relink_preserves_box_identity_and_refreshes_struct_fields
    Dir.mktmpdir do |dir|
      entry = File.join(dir, 'app.rb')
      File.write(entry, <<~'GUEST')
        module Features
          autoload :Extra, 'extra'
        end
        Record = Struct.new(:n)
        class App
          ITEM = Record.new(1)
          def call(env)
            [200, {}, [ITEM.n.to_s]]
          end
        end
        Chiburu.run App.new
      GUEST
      File.write(File.join(dir, 'extra.rb'), <<~'GUEST')
        module Features
          class Extra
            def title; 'extra'; end
          end
        end
        App::ITEM.n = 2
      GUEST
      image = ChiburuWIT.capture_rack(entry, load_path: [dir], output: :draft)
      before = image.fetch('program').snapshot
      registration = before.dig('source_loader', 'autoloads').find { |row| row['name'] == 'Extra' }
      after = image.fetch('session').resume(registration).fetch('program').snapshot
      ids = [before, after].zip([1, 2]).map do |snapshot, expected|
        objects = snapshot.fetch('objects').to_h { |obj| [obj.fetch('id'), obj] }
        assert_equal snapshot.fetch('objects').size, objects.size
        item = snapshot.dig('classes', 'App', 'constants', 'ITEM', 'ref')
        slots = objects.fetch(item).dig('struct_values', 'ref')
        assert_equal [expected], objects.fetch(slots).fetch('elements')
        [item, slots, snapshot.dig('classes', 'App', 'id')]
      end
      assert_equal ids.first, ids.last
    end
  end

  def test_release_links_live_classes_without_replaying_the_application
    require_relative '../compiler/ruby/capture/core_build_artifact'
    artifact = ChiburuPrototype::RubyIR::CoreBuildArtifact
    mrbc = ENV.fetch('MRBC')
    Dir.mktmpdir do |dir|
      entry = File.join(dir,'app.rb')
      File.write(entry, <<~'SOURCE')
        module Prefix
          def title; 'prefix/' + super; end
        end
        module Predicates
          def enabled?; true; end
          def state; :before; end
        end
        class Parent
          class << self
            alias create new
            alias_method :original_create, :create
            private :original_create
            def new; create; end
            alias temporary create
            def temporary; :replaced; end
          end
          include Predicates
          def title; 'title'; end
          prepend Prefix
          class_eval("def dynamic(text)\n  text + '/eval'\nend", 'virtual.rb', 23)
          class_eval('def self.from_eval; 42; end', 'virtual.rb', 23)
          protected :dynamic
          private
          attr :hidden
        end
        class Parent
          def self.label; :inherited; end
          TOKEN = 42
          const_set('LATE', 17)
          instance_variable_set(:@setting, 12)
          private_constant :TOKEN
          @@token = TOKEN
          attr_reader :message
          def initialize
            @message = @@token
            $shared_items = nil
            @items = [5]
            $shared_items = @items
            $only_global = [17]
            @items << 9
          end
        end
        class Child < Parent
          class << self
            undef label
          end
          alias_method :hi, :message
          alias active? enabled?
          alias_method :heading, :title
          alias_method :initial_state, :state
          private :hi
          public :dynamic
          def call(env)
            [200, {}, [hi.to_s]]
          end
        end
        module Predicates
          def state; :after; end
        end
        Chiburu.run(Child.new)
      SOURCE
      published = []
      guard = TracePoint.new(:call) do |event|
        if event.method_id == :initialize_owned && event.self.instance_of?(ChiburuPrototype::RubyIR::Program)
          published << event.self
        end
      end
      result = guard.enable do
        store = nil
        payload = artifact.produce(mrbc: mrbc) { |built| store = built }
        assert_same payload.fetch('snapshot'), store.program.snapshot
        artifact.within(store) { ChiburuWIT.capture_rack(entry) }
      end
      assert_equal 2, published.size, 'expected one core and one application publication'
      assert_same published.last, result.fetch('program')
      assert_instance_of ChiburuPrototype::RubyIR::Program, result.fetch('program')
      snapshot = result.fetch('program').snapshot
      child = snapshot.fetch('objects').find { |obj| obj['class'] == 'Child' }
      globals = snapshot.fetch('global_variables')
      shape = snapshot.fetch('shapes').find { |row| row['id'] == child.fetch('shape_id') }
      assert_equal %w[@items @message], shape.fetch('ivars')
      assert_equal child.fetch('ivars').fetch('@items'), globals.fetch('$shared_items')
      objects = snapshot.fetch('objects').to_h { |obj| [obj['id'], obj] }
      assert_equal [5, 9], objects.fetch(globals.fetch('$shared_items').fetch('ref')).fetch('elements')
      assert_equal [17], objects.fetch(globals.fetch('$only_global').fetch('ref')).fetch('elements')
      refute_includes Array(snapshot.dig('classes', 'Class', 'undefined_methods')), 'extend_object'
      assert_equal ['label'], snapshot.dig('classes','SingletonClass:Child','undefined_methods')
      parent = snapshot.fetch('classes').fetch('Parent')
      assert_equal parent.fetch('id'), snapshot.dig('classes','Child','super')
      assert_equal ['Prefix'], parent.fetch('prepends')
      assert_empty Array(snapshot.dig('classes','Child','prepends'))
      visibility = snapshot.fetch('method_visibility')
      %w[Parent#initialize Parent#hidden Child#hi].each { |key| assert_equal 'private', visibility.fetch(key) }
      constructor = {'owner'=>'Class', 'name'=>'new'}
      %w[create original_create].each do |name|
        key = "SingletonClass:Parent##{name}"
        assert_equal constructor, snapshot.fetch('method_native_aliases').fetch(key)
        refute snapshot.fetch('methods').key?(key)
      end
      assert_equal 'private', visibility.fetch('SingletonClass:Parent#original_create')
      refute snapshot.fetch('method_native_aliases').key?('SingletonClass:Parent#temporary')
      assert snapshot.fetch('methods').key?('SingletonClass:Parent#temporary')
      assert_equal 'protected', visibility.fetch('Parent#dynamic')
      assert_equal 'public', visibility.fetch('Child#dynamic')
      assert_equal 'public', visibility.fetch('Parent#message')
      assert snapshot.fetch('methods').key?('SingletonClass:Parent#from_eval')
      assert_equal ['TOKEN'], parent.fetch('private_constants')
      assert_equal 42, parent.dig('class_variables','@@token')
      assert_equal 17, parent.dig('constants','LATE')
      assert_equal 12, parent.dig('ivars','@setting')
      methods = snapshot.fetch('methods')
      assert_equal methods.fetch('Parent#message'), methods.fetch('Child#hi')
      assert_equal methods.fetch('Predicates#enabled?'), methods.fetch('Child#active?')
      assert_equal methods.fetch('Prefix#title'), methods.fetch('Child#heading')
      assert_equal 'enabled?', snapshot.fetch('method_definition_names').fetch('Child#active?')
      refute_equal methods.fetch('Predicates#state'), methods.fetch('Child#initial_state')
      assert snapshot.fetch('objects').any? { |obj| obj['class']=='Child' && obj.dig('ivars','@message')==42 }
    end
  end

  def test_project_capture_and_regexp_upgrade
    require_relative '../compiler/ruby/capture/regexp_graft'
    ir = ChiburuPrototype::RubyIR
    Dir.mktmpdir do |dir|
      entry = File.join(dir,'entry.rb')
      File.write(entry, 'class App; def hi; 1; end; end; Chiburu.run(App.new)')
      result = ir::ProjectCapture.new.capture(entry)
      program = result.fetch('program')
      assert program.snapshot.fetch('methods').key?('App#hi')
      key = ir::RegexpGraft::METHOD_KEY
      table = program.snapshot.fetch('core_methods')
      old = program.revise(snapshot_changes: {'core_methods'=>table.except(key)})
      assert_raises(ChiburuPrototype::Unsupported) { ir::RegexpGraft.apply(old, 'invalid') }
      updated = ir::RegexpGraft.apply(old, result.fetch('rite'))
      id = updated.snapshot.fetch('core_methods').fetch(key)
      assert_operator id, :>=, old.snapshot.fetch('ireps').size
      assert_same updated, ir::RegexpGraft.apply(updated, result.fetch('rite'))
    end
  end

  def test_guest_method_parameters_and_generated_body_survive_redefinition
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'app.rb')
      File.write(path, <<~'RUBY')
        class Site
          def render(text, trim: false); end
          SIGNATURE = instance_method(:render).parameters
          SIGNATURE.first.clear
          ORIGINAL = new.method(:render).parameters
          class_eval("def render(text); 'saved ' + text; end")
          SAVED = instance_method(:render)
          remove_method(:render)
          def render; 'new'; end
          def call(env)
            [ORIGINAL, SAVED.bind_call(self, env), method(:render).parameters, render]
          end
        end
        Chiburu.run(Site.new)
      RUBY
      result = capture(path)
      assert_equal [[[:req, :text], [:key, :trim]], 'saved value', [], 'new'],
                   result[:box].eval('NativeRiteRuntime.app.call("value")')
      saved = result[:graph][:nodes].values.find { |node| node[:selector] == :render && node[:generated] }
      assert_equal "def render(text); 'saved ' + text; end", saved.fetch(:generated).fetch(:render)
    end
  end

  def test_eval_uses_the_callers_binding_and_writes_back_on_raise
    Dir.mktmpdir do |dir|
      entry = File.join(dir,'entry.rb')
      File.write(entry, <<~'SOURCE')
        module Outer
          OFFSET = 2
          class App
            def compute(x)
              @step = 1
              b = binding
              b.local_variable_set(:x, x + 1)
              1.times { |i| eval("x += i + @step") }
              b.eval("x += OFFSET")
              begin
                eval("x += 1; raise 'stop'", b)
              rescue RuntimeError
                eval("def answer; OFFSET; end")
              end
              [x, b.local_variable_get(:x), eval("[__FILE__, __LINE__]", nil, "virtual.rb", 23)]
            end
          end
        end
        result = Outer::App.new.compute(37)
        Chiburu.run([result, Outer::App.new.answer])
      SOURCE
      assert_equal [[42,42,['virtual.rb',23]],2], capture(entry)[:app]
    end
  end

  def test_string_eval_closure_shares_locals_and_respects_overrides
    Dir.mktmpdir do |dir|
      entry = File.join(dir,'entry.rb')
      File.write(entry, <<~'SOURCE')
        class App
          x = 39
          class_eval("define_method(:advance) { x += 1 }")
          x += 2
          RESULT = [new.advance, x]
          def self.eval(source); :custom; end
          OVERRIDE = eval("raise")
        end
        App.module_eval("VALUE = 2")
        Chiburu.run([App::RESULT, App::OVERRIDE, App::VALUE])
      SOURCE
      assert_equal [[42,42],:custom,2], capture(entry)[:app]
    end
  end

  def test_saved_block_keeps_its_lexical_constant_scope
    Dir.mktmpdir do |dir|
      entry = File.join(dir,'entry.rb')
      File.write(entry, <<~'SOURCE')
        module Routes
          Text = String
          class App
            HANDLER = proc { |value| value in Text }
            def call(env)
              HANDLER.call(env['PATH_INFO'])
            end
          end
        end
        Chiburu.run(Routes::App.new)
      SOURCE
      snapshot = ChiburuWIT.capture_rack(entry).fetch('program').snapshot
      ref = snapshot.fetch('classes').fetch('Routes::App').fetch('constants').fetch('HANDLER')
      handler = snapshot.fetch('objects').find { |row| row['id'] == ref.fetch('ref') }
      id = handler.fetch('irep').to_s
      assert_equal 'Routes::App', snapshot.fetch('irep_owners').fetch(id)
      assert_equal %w[Routes::App Routes], snapshot.fetch('irep_nesting').fetch(id)
    end
  end

  def test_eval_proc_as_block_synchronizes_caller_before_capture
    Dir.mktmpdir do |dir|
      entry = File.join(dir,'entry.rb')
      File.write(entry, <<~'SOURCE')
        class App
          x = 1
          inc = eval("proc { |n| x += n }")
          x = 39
          [1, 2].each(&inc)
          VALUE = x
        end
        Chiburu.run(App::VALUE)
      SOURCE
      assert_equal 42, capture(entry)[:app]
    end
  end

  def test_nested_eval_methods_keep_their_own_iteration_and_shared_outer_local
    Dir.mktmpdir do |dir|
      entry = File.join(dir,'entry.rb')
      File.write(entry, <<~'SOURCE')
        class App
          x = 1
          class_eval('2.times { |n| define_method("value#{n}") { [x, n] } }')
          x = 42
        end
        Chiburu.run(App.new)
      SOURCE
      snapshot = ChiburuWIT.capture_rack(entry).fetch('program').snapshot
      objects = snapshot.fetch('objects').to_h { |row| [row['id'],row] }
      frames = %w[value0 value1].map do |name|
        closure = objects.fetch(snapshot.fetch('method_closures').fetch("App##{name}").fetch('ref'))
        objects.fetch(closure.fetch('env').fetch('ref')).fetch('cells').map { |_,cell| cell.fetch('ref') }
      end
      shared = frames.reduce(:&)
      assert_equal [42], shared.map { |id| objects.fetch(id).fetch('value') }
      assert_equal [[0],[1]], frames.map { |ids| (ids-shared).map { |id| objects.fetch(id).fetch('value') } }
    end
  end

  def test_hello
    result = capture(File.expand_path('../examples/hello/app.rb',__dir__))
    assert_equal [200,{'content-type'=>'text/plain'},["Hello, Chiburu!\n"]],
                 result[:box].eval('NativeRiteRuntime.app.call({})')
  end

  def test_lifetime_methods_do_not_register_finalizers_with_the_compiler
    originals = [GC.method(:start), ObjectSpace.method(:define_finalizer), ObjectSpace.method(:undefine_finalizer)]
    Dir.mktmpdir do |dir|
      path = File.join(dir,'app.rb')
      File.write(path, <<~'RUBY')
        class App
          attr_reader :registration, :callback
          def initialize
            @callback = proc { warn "guest finalizer ran" }
            @registration = ObjectSpace.define_finalizer(self, @callback)
            GC.start
          end
        end
        Chiburu.run(App.new)
      RUBY
      box = capture(path).fetch(:box)
      assert box.eval(<<~'RUBY')
        app = NativeRiteRuntime.app
        app.registration.frozen? && app.registration == [0, app.callback] &&
          ObjectSpace.undefine_finalizer(app).equal?(app) &&
          GC.start(full_mark: false, immediate_mark: false, immediate_sweep: false).nil?
      RUBY
      assert_raises(ArgumentError) { box.eval('ObjectSpace.define_finalizer(Object.new)') }
      assert_raises(ArgumentError) { box.eval('ObjectSpace.define_finalizer(Object.new, nil)') }
      assert_raises(ArgumentError) { box.eval('ObjectSpace.define_finalizer(1) {}') }
      assert_raises(FrozenError) { box.eval('ObjectSpace.define_finalizer(Object.new.freeze) {}') }
      assert_raises(FrozenError) { box.eval('ObjectSpace.undefine_finalizer(Object.new.freeze)') }

      # A registration leaked to CRuby can run only at process exit.
      # Capture again in a child without calling undefine_finalizer.
      entry = File.expand_path('../compiler/ruby/host/compiler_entry',__dir__)
      log, status = Open3.capture2e(RbConfig.ruby, '-r', entry, '-e', 'ChiburuWIT.capture_native_rack(ARGV[0])', path)
      assert status.success?, log
      refute_includes log, 'guest finalizer ran'
    end
    assert_equal originals, [GC.method(:start), ObjectSpace.method(:define_finalizer), ObjectSpace.method(:undefine_finalizer)]
  end

  def test_rack_sinatra_and_mustermann
    # Bundler.setup changes the gem paths and RUBYOPT inherited by later
    # tests' child processes, including the finalizer check.
    original_env = ENV.to_h
    %w[articles-api sinatra-blog].each do |name|
      dir = File.expand_path("../examples/#{name}",__dir__)
      blog = name == 'sinatra-blog'
      result = capture(File.join(dir,'config.ru'), gemfile: File.join(dir,'Gemfile'),
                       environment: {'RACK_ENV'=>'production','APP_ENV'=>'production'})
      %w[rack/builder sinatra/base mustermann/ast/parser].each do |feature|
        assert result[:loaded].any? { |path| path.end_with?("/#{feature}.rb") }, feature
      end
      nodes = result.fetch(:graph).fetch(:nodes)
      patterns = nodes.values.select { |row| nodes.fetch(row[:class_id])[:name] == 'Mustermann::Sinatra' }
      refute_empty patterns
      patterns.each do |pattern|
        fields = pattern.fetch(:ivars)
        refute fields.key?(:@param_converters)
        cache = nodes.fetch(fields.fetch(:@ast_cache))
        map = nodes.fetch(cache.fetch(:ivars).fetch(:@map))
        assert map.fetch(:weak_entries).to_h.key?(fields.fetch(:@string))
      end
      box = result.fetch(:box)
      if blog
        assert_equal File.join(dir, 'app.rb'), box.eval('Blog.app_file')
        assert_equal dir, box.eval('Blog.root')
        assert_equal File.join(dir, 'views'), box.eval('Blog.views')
        assert_equal File.join(dir, 'public'), box.eval('Blog.public_folder')
        assert_empty result[:graph][:file_inputs].select { |path| path.end_with?('.erb') }
        %w[rack/files tilt/erb].each do |feature|
          refute result[:loaded].any? { |path| path.end_with?("/#{feature}.rb") }, feature
        end
        assert_equal 'Cloudflare::Access', box.eval('NativeRiteRuntime.app.class.name')
        response = box.eval(<<~'CODE')
          Blog.call({"REQUEST_METHOD"=>"GET", "SCRIPT_NAME"=>"", "PATH_INFO"=>"/admin/posts/new",
                          "SERVER_NAME"=>"localhost", "SERVER_PORT"=>"80", "rack.url_scheme"=>"http",
                          "QUERY_STRING"=>"", "rack.errors"=>$stderr})
        CODE
        assert_equal 403, response.first
        assert_equal ['Access required'], response.last
      else
        assert_equal 'Cloudflare::Rack', box.eval('NativeRiteRuntime.app.class.name')
        assert_equal({'slug'=>'one'}, box.eval('ArticlesAPI.routes["GET"].last.first.params("/api/articles/one")'))
      end
      assert box.eval('Rack.const_defined?(:Multipart, false)')
    end
  ensure
    ENV.replace(original_env)
  end
end
