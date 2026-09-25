# frozen_string_literal: true
require "minitest/autorun"
require_relative "vm_config_test"
require_relative "host_backends_test"
require_relative "rite_test"
require_relative "irep_graph_test"
require_relative "rack_entry_test"
require_relative "routes_test"
require_relative "focus_entry_test"
require_relative "focus_build_test"
require_relative "core_bytes_test"
require_relative "opcode_selection_test"
require_relative "minimal_configuration_test"
require_relative "enumerator_selection_test"
require_relative "constant_selection_test"
require_relative "string_selection_test"
require_relative "hash_selection_test"
require "tmpdir"
require_relative "../lib/chiburu/tasks"

class BuildTest < Minitest::Test
  ROOT = File.expand_path("..", __dir__)

  def with_tasks(root, force: false)
    original = Rake.application
    Rake.application = Rake::Application.new
    Rake.application.options.build_all = force
    Chiburu::Tasks.new(root: root)
    Rake::Task["chiburu:configure:mrbc"].invoke if ENV["MRBC"]
    yield
  ensure
    Rake.application = original
  end

  def fixture
    Dir.mktmpdir do |root|
      FileUtils.mkdir_p(File.join(root, "app"))
      FileUtils.mkdir_p(File.join(root, "runtime"))
      FileUtils.mkdir_p(File.join(root, "sig"))
      File.write(File.join(root, "sig/chiburu.rbs"), "")
      File.write(File.join(root, "app/template.rb"), "template\n")
      File.write(File.join(root, "runtime/rack.rb"), "rack runtime\n")
      FileUtils.cp(File.join(ROOT, "runtime/routes.rb"), File.join(root, "runtime/routes.rb"))
      yield root
    end
  end

  def fake_compiler(root, name = "mrbc")
    executable = File.join(root, name)
    File.write(executable, <<~RUBY)
      #!#{RbConfig.ruby}
      File.open(#{File.join(root, 'calls').inspect}, 'a') { |f| f.puts('compile') }
      File.binwrite(ARGV.fetch(1), File.binread(ARGV.fetch(2)))
      exit 1 if File.exist?(#{File.join(root, 'fail').inspect})
    RUBY
    File.chmod(0o755, executable)
    executable
  end

  def with_compiler(executable)
    previous = ENV["MRBC"]
    ENV["MRBC"] = executable
    yield
  ensure
    ENV["MRBC"] = previous
  end

  def test_app_template_is_copied_only_when_missing_even_with_force
    fixture do |root|
      app = File.join(root, "app.rb")
      with_tasks(root) { Rake::Task[app].invoke }
      assert_equal "template\n", File.read(app)
      ["my application", ""].each do |content|
        File.write(app, content)
        with_tasks(root, force: true) { Rake::Task[app].invoke }
        assert_equal content, File.read(app)
      end
    end
  end

  def test_rake_skips_unchanged_inputs_and_rebuilds_changed_source_and_tool
    fixture do |root|
      output = File.join(root, ".build/app-input.mrb")
      with_compiler(fake_compiler(root)) do
        2.times { with_tasks(root) { Rake::Task[output].invoke } }
        assert_equal 1, File.readlines(File.join(root, "calls")).size
        File.write(File.join(root, "app.rb"), "updated application\n")
        File.utime(Time.at(1), Time.at(1), output)
        with_tasks(root) { Rake::Task[output].invoke }
        assert_includes File.read(output), "updated application"
        assert_equal 2, File.readlines(File.join(root, "calls")).size
      end
      with_compiler(fake_compiler(root, "other-mrbc")) do
        with_tasks(root) { Rake::Task[output].invoke }
        assert_equal 3, File.readlines(File.join(root, "calls")).size
        with_tasks(root) { Rake::Task[output].invoke }
        assert_equal 3, File.readlines(File.join(root, "calls")).size
        File.delete(output)
        with_tasks(root) { Rake::Task[output].invoke }
        assert_equal 4, File.readlines(File.join(root, "calls")).size
      end
    end
  end

  def test_failed_compiler_preserves_previous_artifact_and_can_retry
    fixture do |root|
      output = File.join(root, ".build/app-input.mrb")
      with_compiler(fake_compiler(root)) do
        with_tasks(root) { Rake::Task[output].invoke }
        previous = File.binread(output)
        File.write(File.join(root, "app.rb"), "new application\n")
        File.write(File.join(root, "fail"), "")
        File.utime(Time.at(1), Time.at(1), output)
        assert_raises(RuntimeError) { with_tasks(root) { Rake::Task[output].invoke } }
        assert_equal previous, File.binread(output)
        assert_empty Dir[File.join(root, "app/.chiburu-*.tmp")]
        File.delete(File.join(root, "fail"))
        with_tasks(root) { Rake::Task[output].invoke }
        assert_includes File.read(output), "new application"
      end
    end
  end

  def test_force_rebuild_uses_rake_without_overwriting_application
    fixture do |root|
      output = File.join(root, ".build/app-input.mrb")
      with_compiler(fake_compiler(root)) do
        with_tasks(root) { Rake::Task[output].invoke }
        File.write(File.join(root, "app.rb"), "user application")
        with_tasks(root, force: true) { Rake::Task[output].invoke }
        assert_equal "user application", File.read(File.join(root, "app.rb"))
        assert_equal 2, File.readlines(File.join(root, "calls")).size
      end
    end
  end

  def test_rite_rejects_other_versions_and_truncated_records
    assert_raises(ArgumentError) { Chiburu::Rite.new("RITE0300") }
    assert_raises(ArgumentError) { Chiburu::Rite.new(File.binread(File.join(ROOT, "app/app.mrb"))[0, 80]) }
  end

  def test_object_assert_raise_accepts_each_declared_exception_and_rejects_mismatch
    require_relative "../lib/chiburu/mruby_probe"
    probe = Object.new
    probe.singleton_class.class_eval(Chiburu::MrubyProbe::HARNESS + Chiburu::MrubyProbe::OBJECT_HARNESS)
    assert_instance_of ArgumentError, probe.assert_raise(FrozenError, ArgumentError) { raise ArgumentError }
    assert_instance_of FrozenError, probe.assert_raise(FrozenError, ArgumentError, "label") { raise FrozenError }
    assert_raises(RuntimeError) { probe.assert_raise(NameError) { raise ArgumentError } }
    assert_raises(RuntimeError) { probe.assert_raise(NameError) { nil } }
  end

  def with_irep_fixture
    Dir.mktmpdir do |dir|
      source = File.join(dir, "fixture.rb")
      bytecode = File.join(dir, "fixture.mrb")
      File.write(source, "def f; 1; end; f
")
      assert system(ENV.fetch("MRBC", "mrbc"), "-o", bytecode, source)
      yield bytecode
    end
  end

  def test_required_irep_capacity_tracks_selected_internal_ireps
    with_irep_fixture do |bytecode|
      records = Chiburu::Rite.new(File.binread(bytecode)).records.size
      assert_equal records + 3, Chiburu::Tasks.required_irep_capacity(bytecode, %w[op_iteration op_enumerable chiburu_core_1 chiburu_core_2 op_micro_array])
      assert_equal records + 2, Chiburu::Tasks.required_irep_capacity(bytecode, %w[op_iteration chiburu_core_50 chiburu_core_51])
      assert_equal records, Chiburu::Tasks.required_irep_capacity(bytecode, %w[op_iteration op_count op_find])
    end
  end

  def test_irep_id_width_tracks_required_or_configured_capacity
    with_irep_fixture do |bytecode|
      previous = ENV['CHIBURU_MAX_IREPS']
      { '250' => 8, '251' => 16, '65530' => 16, '65531' => 32 }.each do |capacity, width|
        ENV['CHIBURU_MAX_IREPS'] = capacity
        assert_equal width, Chiburu::Tasks.irep_id_width(bytecode, [])
        assert_equal ['--cfg', "chiburu_irep_id_u#{width}"], Chiburu::Tasks.irep_id_rust_flags(bytecode, [])
      end
      ENV['CHIBURU_MAX_IREPS'] = '10'
      assert_equal 16, Chiburu::Tasks.irep_id_width(bytecode, [], minimum_width: 16)
      assert_equal ['--cfg', 'chiburu_irep_id_u16'], Chiburu::Tasks.irep_id_rust_flags(bytecode, [], minimum_width: 16)
      ENV['CHIBURU_MAX_IREPS'] = '65531'
      error = assert_raises(RuntimeError) { Chiburu::Tasks.irep_id_rust_flags(bytecode, ['op_closure']) }
      assert_includes error.message, 'boxed Proc'
    ensure
      ENV['CHIBURU_MAX_IREPS'] = previous
    end
  end

  def test_automatic_irep_capacity_respects_explicit_limit
    with_irep_fixture do |bytecode|
      previous = ENV.delete("CHIBURU_MAX_IREPS")
      Chiburu::Tasks.with_irep_capacity(bytecode, %w[op_iteration op_enumerable chiburu_core_1]) do
        refute_nil ENV["CHIBURU_MAX_IREPS"]
      end
      assert_nil ENV["CHIBURU_MAX_IREPS"]
      ENV["CHIBURU_MAX_IREPS"] = "77"
      Chiburu::Tasks.with_irep_capacity(bytecode, %w[op_iteration op_enumerable chiburu_core_1]) do
        assert_equal "77", ENV["CHIBURU_MAX_IREPS"]
      end
    ensure
      ENV["CHIBURU_MAX_IREPS"] = previous
    end
  end

  def test_real_host_never_selects_legacy_stubs
    scan = Chiburu::Features.new(File.binread(File.join(ROOT, "app/app.mrb")), real_host: true)
    flags = scan.configuration(File.join(ROOT, "runtime"), real_host: true, host_bridge: true, error_details: true)
    assert_includes flags, "op_host_bridge"
    assert_includes flags, "op_real_host"
    refute_includes flags, "op_uzumibi"
  end

  def test_core_renders_the_same_rust_tables
    output = Chiburu::Core.render(File.join(ROOT, "runtime/core/iteration-enumerable.mrb"))
    assert_equal File.read(File.join(ROOT, "runtime/core/iteration-enumerable.rs")), output.fetch(:rust)
    assert_equal JSON.parse(File.read(File.join(ROOT, "runtime/core/iteration-enumerable-opcodes.json"))), JSON.parse(output.fetch(:opcodes))
  end

  def test_package_contains_tasks_and_excludes_binaries_and_live_data
    files = Chiburu::Package.new(ROOT).files
    refute files.any? { |file| file.match?(%r{/(\.build|dist)/}) }
    refute files.any? { |file| file.end_with?(".py", ".sqlite", ".key") }
    refute files.any? { |file| file.match?(%r{/bin/|\.(mrb|wasm|rlib|o|so|dylib|a)\z}) }
    refute files.any? { |file| file.include?("/vendor/") || file.include?("upstream-sample") || file.include?("compiler2") }
    assert_includes files, File.join(ROOT, "flake.nix")
    assert_includes files, File.join(ROOT, "LICENSE")
    assert_includes files, File.join(ROOT, "THIRD_PARTY_LICENSES")
    assert_includes files, File.join(ROOT, "lib/chiburu/tasks.rake")
    assert_includes files, File.join(ROOT, "Rakefile")
    assert_includes files, File.join(ROOT, "tests/rack-app.rb")
    assert_includes files, File.join(ROOT, "tests/focus-app.rb")
    refute files.any? { |file| file.include?("/docs/archive/") || file.include?("/notices/") }
    %w[consumer.mjs identity-service.mjs queue-status.mjs verify.mjs docs/services.md docs/services.ja.md].each do |relative|
      refute_includes files, File.join(ROOT, relative)
    end
  end
end
