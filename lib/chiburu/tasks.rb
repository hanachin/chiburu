# frozen_string_literal: true
require "rake/tasklib"
require "rake/clean"
require "open3"
require_relative "files"
require_relative "features"
require_relative "method_aliases"
require_relative "core"
require_relative "micro_core"
require_relative "package"
require_relative "vm_config"
require_relative "rack_entry"
require_relative "focus_build"
require_relative "irep_id"
require_relative "static_regexp"
require_relative "host_backends"

module Chiburu
  class Tasks < Rake::TaskLib
    RUST_FLAGS = %w[--edition 2024 -A warnings --crate-type cdylib --target wasm32-unknown-unknown -C opt-level=z -C panic=abort -C lto=fat -C codegen-units=1 -C link-arg=--strip-all -C link-arg=-z].freeze
    LIBM_FLAGS = %w[--edition 2021 --crate-name libm --crate-type rlib --target wasm32-unknown-unknown -C opt-level=z -C panic=abort -C embed-bitcode=yes].freeze
    WASM_OPT_FLAGS = %w[-Oz --converge --enable-bulk-memory --enable-sign-ext --enable-nontrapping-float-to-int --strip-debug --strip-producers].freeze

    def self.rust_flags
      VMConfig.apply!
      maximum = VMConfig.settings.fetch(:memory_max_bytes)
      raise ArgumentError, 'CHIBURU_MEMORY_MAX_BYTES must be a multiple of 65536' unless maximum % 65536 == 0
      flags = [*RUST_FLAGS, "-C", "link-arg=stack-size=#{VMConfig.settings.fetch(:stack_bytes)}"]
      flags += ["-C", "link-arg=--max-memory=#{maximum}"] unless maximum.zero?
      flags
    end

    def self.required_irep_capacity(bytecode, flags, rite: nil)
      rite ||= Rite.new(File.binread(bytecode))
      required = rite.records.size
      if flags.include?("op_iteration")
        # Internal Ruby bodies are sparse and independent of the Enumerable API.
        required += flags.count { |flag| flag.start_with?("chiburu_core_") }
        required += 1 if flags.include?("op_micro_array")
      end
      maximum = VMConfig::LIMITS.fetch(:max_ireps).fetch(2)
      raise "required IREP capacity #{required} exceeds #{maximum}" if required > maximum
      required
    end

    def self.required_rite_capacities(bytecode, flags)
      bytes = File.binread(bytecode)
      rite = Rite.new(bytes)
      program_floor = flags.include?("op_real_host") ? 16_384 : 4_096
      class_sites = rite.instructions.count { |ins| %w[CLASS MODULE SCLASS].include?(ins.fetch(:name)) }
      internal_classes = 0
      internal_classes += 4 if flags.include?("op_enumerator")
      internal_classes += 3 if flags.include?("op_set")
      internal_classes += 1 if flags.include?("op_data")
      internal_classes += 1 if flags.include?("op_encoding_class")
      capacities = {
        max_program: [program_floor, bytes.bytesize].max,
        max_ireps: required_irep_capacity(bytecode, flags, rite: rite),
        max_regs: [32, rite.records.map { |record| record.fetch(:nregs) }.max].max
      }
      if flags.include?("op_object")
        capacities[:max_classes] = [16, class_sites + internal_classes].max
      end
      capacities.each do |key, required|
        maximum = VMConfig::LIMITS.fetch(key).fetch(2)
        next if required <= maximum
        raise "required #{key} capacity #{required} exceeds #{maximum}"
      end
      capacities
    end

    def self.irep_id_width(bytecode, flags, minimum_width: 8)
      required = required_irep_capacity(bytecode, flags)
      configured = ENV["CHIBURU_MAX_IREPS"]&.to_i
      IrepId.width_for_capacity([required, configured || 0].max, minimum_width: minimum_width)
    end

    def self.irep_id_rust_flags(bytecode, flags, minimum_width: 8)
      width = irep_id_width(bytecode, flags, minimum_width: minimum_width)
      if width == 32 && flags.include?("op_closure")
        raise "u32 IREP ids with closures require a boxed Proc representation"
      end
      ["--cfg", "chiburu_irep_id_u#{width}"]
    end

    def self.with_rite_capacities(bytecode, flags, minimum_width: 8)
      capacities = required_rite_capacities(bytecode, flags)
      previous = {}
      capacities.each do |key, required|
        variable = VMConfig::LIMITS.fetch(key).first
        previous[variable] = ENV[variable]
        current = ENV[variable]&.to_i || 0
        ENV[variable] = [current, required].max.to_s
      end
      yield irep_id_rust_flags(bytecode, flags, minimum_width: minimum_width)
    ensure
      previous&.each { |variable, value| ENV[variable] = value }
    end

    # Compatibility for callers that only care about the IREP cfg flags.
    def self.with_irep_capacity(bytecode, flags, minimum_width: 8, &block)
      with_rite_capacities(bytecode, flags, minimum_width: minimum_width, &block)
    end

    def initialize(root:)
      VMConfig.apply!
      @root = File.expand_path(root)
      @tools = {}
      @implementation = (FileList[path("lib/chiburu/**/*.{rb,rake,mjs,json}")].to_a + FileList[path("sig/**/*.rbs")].to_a).uniq
      @rbs = File.binread(path("sig/chiburu.rbs"))
      define_files
      define_commands
    end

    def path(relative) = File.join(@root, relative)
    def run(*command) = sh(*command, verbose: ENV["VERBOSE"] == "1")
    def node(*arguments) = Dir.chdir(@root) { run(ENV.fetch("NODE", "node"), *arguments) }

    # File timestamps are Rake's cache. This small input file also records changes
    # to executable selection, which cannot be expressed as a static source path.
    def tool_input(name, variable)
      output = path(".build/#{name}.json")
      refresh = proc do
        selected = ENV[variable] || name
        executable = ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).map { |dir| File.join(dir, selected) }.find { |f| File.file?(f) && File.executable?(f) } unless selected.include?(File::SEPARATOR)
        executable ||= File.expand_path(selected)
        abort "#{name} was not found. Enter the development environment with `nix develop`." unless File.file?(executable) && File.executable?(executable)
        @tools[name] = executable
        stat = File.stat(executable)
        settings = {path: executable, mtime: stat.mtime.to_r.to_s, size: stat.size}
        if name == "rustc"
          version, status = Open3.capture2(executable, "-vV")
          raise "failed to get the rustc version" unless status.success?
          settings[:version] = version
          settings[:vm_config] = VMConfig.settings
          settings[:memory_grow] = ENV.fetch("CHIBURU_MEMORY_GROW", "1")
          settings[:range_ext] = ENV.fetch("CHIBURU_RANGE_EXT", "1")
        end
        Chiburu.write(output, JSON.pretty_generate(settings) + "\n", if_changed: true)
      end
      file output, &refresh
      task "chiburu:configure:#{name}", &refresh
      output
    end

    def define_files
      mrbc = tool_input("mrbc", "MRBC")
      rustc = tool_input("rustc", "RUSTC")
      wasm_opt = tool_input("wasm-opt", "WASM_OPT")
      task "chiburu:configure" => %w[mrbc rustc wasm-opt].map { |name| "chiburu:configure:#{name}" }
      core_source = path("runtime/core/iteration-enumerable.rb")
      file core_source => [path("runtime/core/iteration-count-find-reduce-loop.rb"), path("runtime/core/enumerable-extra.rb"), path("runtime/core/array-extra.rb"), path("runtime/core/hash-extra.rb"), path("runtime/core/string-extra.rb"), path("runtime/core/enum-ext.rb"), path("runtime/core/object-extra.rb"), path("runtime/core/kernel-extra.rb"), path("runtime/core/proc-extra.rb"), path("runtime/core/sprintf-extra.rb"), path("runtime/core/struct-extra.rb"), path("runtime/core/metaprog-extra.rb"), path("runtime/core/enumerable-find.rb"), path("runtime/core/language-helpers.rb"), path("runtime/core/set-extra.rb"), path("runtime/core/enumerator-extra.rb")] do |t|
        Chiburu.write(t.name, t.prerequisites.map { |f| File.binread(f) }.join)
      end
      @core_outputs = []
      alias_rust = path("runtime/src/method_aliases.rs")
      file alias_rust => [path("lib/chiburu/method_aliases.rb")] do |t|
        Chiburu.write(t.name, MethodAliases.render_rust)
      end
      @core_outputs << alias_rust
      (FileList[path("runtime/core/iteration*.rb")].to_a | [core_source]).sort.each do |source|
        bytecode = source.sub(/\.rb\z/, ".mrb")
        file bytecode => [source, mrbc, *@implementation] do |t|
          Chiburu.atomic(t.name) { |out| run(@tools.fetch("mrbc"), "-o", out, source) }
        end
        {rust: source.sub(/\.rb\z/, ".rs"), opcodes: source.sub(/\.rb\z/, "-opcodes.json"), calls: source.sub(/\.rb\z/, "-calls.json")}.each do |kind, output|
          file output => [bytecode, *@implementation] do |t|
            Chiburu.write(t.name, Core.render(bytecode).fetch(kind))
          end
          @core_outputs << output
        end
      end
      micro_source = path("runtime/core/micro-array-write.rb")
      micro_abi = path("runtime/core/micro-array-write-abi.json")
      micro_bytecode = micro_source.sub(/\.rb\z/, ".mrb")
      file micro_bytecode => [micro_source, mrbc, *@implementation] do |t|
        Chiburu.atomic(t.name) { |out| run(@tools.fetch("mrbc"), "-o", out, micro_source) }
      end
      {rust: "runtime/core/micro-array-write.rs", opcodes: "runtime/core/micro-array-write-opcodes.json"}.each do |kind, relative|
        output = path(relative)
        file output => [micro_bytecode, micro_abi, *@implementation] do |t|
          Chiburu.write(t.name, MicroCore.render(micro_bytecode, micro_abi).fetch(kind))
        end
        @core_outputs << output
      end
      {names: "runtime/core/set-method-names.json", init: "runtime/src/set_init.rs", methods: "runtime/src/set_methods.rs"}.each do |kind, relative|
        output = path(relative)
        file output => [path("runtime/core/set-extra.rb"), path("runtime/core/iteration-enumerable-calls.json"), *@implementation] do |t|
          Chiburu.write(t.name, Core.render_set(t.prerequisites[0], t.prerequisites[1]).fetch(kind))
        end
        @core_outputs << output
      end
      {names: "runtime/core/enumerator-method-names.json", init: "runtime/src/enumerator_init.rs", methods: "runtime/src/enumerator_methods.rs"}.each do |kind, relative|
        output = path(relative)
        file output => [path("runtime/core/enumerator-extra.rb"), path("runtime/core/iteration-enumerable-calls.json"), *@implementation] do |t|
          Chiburu.write(t.name, Core.render_enumerator(t.prerequisites[0], t.prerequisites[1]).fetch(kind))
        end
        @core_outputs << output
      end
      app = path("app.rb")
      file app do
        # Even rake -B must not overwrite an existing application.
        unless File.exist?(app) || File.symlink?(app)
          begin
            File.open(app, File::WRONLY | File::CREAT | File::EXCL, 0o644) { |f| f.write(File.binread(path("app/template.rb"))) }
          rescue Errno::EEXIST
            # Another process created the application first.
          end
        end
      end
      combined = path("app/combined.rb")
      route_manifest = path('app/routes.json')
      file route_manifest => [app, path('runtime/routes.rb'), path('routes-host.mjs'), *@implementation] do |t|
        manifest = Routes.manifest(File.read(app), runtime: path('runtime/routes.rb'), directory: @root)
        # Use the same implementation to validate URLPattern syntax at build time.
        Chiburu.atomic(t.name) do |out|
          File.write(out, JSON.generate(manifest) + "\n")
          node('--input-type=module', '-e', "import fs from 'node:fs'; import {routeHost} from './routes-host.mjs'; routeHost(JSON.parse(fs.readFileSync(process.argv[1])));", out)
        end
      end
      route_module = path('app/routes.mjs')
      file route_module => [route_manifest, *@implementation] do |t|
        manifest = JSON.parse(File.read(route_manifest))
        source = if manifest.fetch('routes').empty?
          "export default undefined;\n"
        else
          "import {routeHost} from '../routes-host.mjs';\nexport default routeHost(#{JSON.generate(manifest)});\n"
        end
        Chiburu.write(t.name, source)
      end
      file combined => [path("runtime/rack.rb"), path('runtime/routes.rb'), app, *@implementation] do |t|
        source = RackEntry.combine(File.binread(path("runtime/rack.rb")), File.binread(app))
        Chiburu.write(t.name, source, if_changed: true)
      end
      {combined => path(".build/app-input.mrb")}.each do |source, output|
        file output => [source, mrbc, *@implementation] do |t|
          Chiburu.atomic(t.name) { |out| run(@tools.fetch("mrbc"), "-o", out, source) }
        end
      end
      regexp_plan = path('.build/regexp-plan.json')
      regexp_inputs = [path('runtime/regexp.rb'), path('runtime/regexp-dynamic.rb'), path('tools/regexp-compile.cjs'), path('tools/regexp-compile-cli.cjs'), path('package.json'), path('pnpm-lock.yaml')]
      file regexp_plan => [path('.build/app-input.mrb'), *regexp_inputs, *@implementation] do |t|
        entries = StaticRegexp.compile(File.binread(path('.build/app-input.mrb')), dynamic: true)
        Chiburu.write(t.name, JSON.generate(entries) + "\n")
      end
      file path('.build/app-original.mrb') => [regexp_plan, combined, mrbc, *regexp_inputs, *@implementation] do |t|
        entries = JSON.parse(File.read(regexp_plan))
        if entries.empty? && !StaticRegexp.required?(File.binread(path('.build/app-input.mrb')))
          Chiburu.write(t.name, File.binread(path('.build/app-input.mrb')))
        else
          source = path('.build/regexp-combined.rb')
          dynamic = StaticRegexp.dynamic?(File.binread(path('.build/app-input.mrb')))
          Chiburu.write(source, StaticRegexp.ruby_source(entries, runtime: path('runtime/regexp.rb'), required: true, dynamic: dynamic) + File.binread(combined))
          Chiburu.atomic(t.name) { |out| run(@tools.fetch('mrbc'), '-o', out, source) }
        end
      end
      regexp_outputs = %w[app/regexp.mjs app/regexp.json app/regexp-runtime.json].map { |name| path(name) }
      regexp_outputs.each do |output|
        file output => [regexp_plan, path('.build/focus-build.json'), *@implementation] do |t|
          entries = JSON.parse(File.read(regexp_plan))
          focus = JSON.parse(File.read(path('.build/focus-build.json')))
          if focus['status'] == 'specialized'
            entries = JSON.parse(File.read(path('.build/focus-build/capture-state.json'))).fetch('regexp', entries)
          end
          dynamic = StaticRegexp.runtime_compiler?(File.binread(focus.fetch('rite_path')))
          content = if output.end_with?('.mjs')
            StaticRegexp.worker_source(entries, dynamic: dynamic)
          elsif output.end_with?('regexp-runtime.json')
            JSON.generate(dynamic: dynamic) + "\n"
          else
            JSON.generate(entries) + "\n"
          end
          Chiburu.write(t.name, content)
        end
      end
      features = path(".build/features.json")
      file features => [path(".build/app-original.mrb"), *@core_outputs.grep(/\.json\z/), *@implementation] do |t|
        flags = Features.new(File.binread(path(".build/app-original.mrb")), real_host: true, rbs: @rbs).configuration(path("runtime"), host_bridge: true, real_host: true, error_details: true)
        Chiburu.write(t.name, JSON.pretty_generate(flags) + "\n")
      end
      libm_source = File.expand_path(ENV.fetch("LIBM_SOURCE", ".build/missing-libm"), @root)
      libm_input = path(".build/libm-source.json")
      refresh_libm = proc do
        raise "LIBM_SOURCE must point to libm 0.2.16 sources; enter nix develop" unless File.file?(File.join(libm_source, "src/lib.rs"))
        Chiburu.write(libm_input, JSON.generate({path: libm_source}) + "\n", if_changed: true)
      end
      file libm_input, &refresh_libm
      task "chiburu:configure:libm", &refresh_libm
      task "chiburu:configure" => ["chiburu:configure:libm"]
      libm = path(".build/libm.rlib")
      file libm => [rustc, libm_input, *FileList[File.join(libm_source, "**/*.rs")], *@implementation] do |t|
        Chiburu.atomic(t.name) { |out| run(@tools.fetch("rustc"), *LIBM_FLAGS, File.join(libm_source, "src/lib.rs"), "-o", out) }
      end
      wasm = path(".build/app-original.wasm")
      file wasm => [features, rustc, libm, *@core_outputs, *FileList[path("runtime/src/**/*.rs")], *@implementation] do |t|
        flags = JSON.parse(File.read(features))
        command = [@tools.fetch("rustc"), *self.class.rust_flags]
        command.concat(["--extern", "libm=#{libm}"]) if flags.any? { |flag| %w[op_integer_pow op_numeric_ceil op_numeric_floor op_numeric_round op_numeric_truncate op_numeric_divmod op_numeric_mod op_numeric_div op_numeric_ceildiv op_numeric_pow].include?(flag) }
        flags.each { |flag| command.concat(["--cfg", flag]) }
        Chiburu.atomic(t.name) do |out|
          self.class.with_irep_capacity(path(".build/app-original.mrb"), flags) { |irep_flags| run(*command, *irep_flags, path("runtime/src/lib.rs"), "-o", out) }
        end
      end
      focus_settings = path(".build/focus-settings.json")
      refresh_focus = proc { Chiburu.write(focus_settings, JSON.generate(FocusBuild.settings), if_changed: true) }
      file focus_settings, &refresh_focus
      task "chiburu:configure:focus", &refresh_focus
      task "chiburu:configure" => ["chiburu:configure:focus"]
      focus_report = path(".build/focus-build.json")
      file focus_report => [wasm, path(".build/app-original.mrb"), focus_settings, *@implementation] do |t|
        result = FocusBuild.new(@root).run(source: File.binread(app), bytecode: path(".build/app-original.mrb"), wasm: wasm)
        result[:rite_sha256] = Digest::SHA256.file(result.fetch(:rite_path)).hexdigest
        result[:wasm_sha256] = Digest::SHA256.file(result.fetch(:wasm_path)).hexdigest
        Chiburu.write(t.name, JSON.pretty_generate(result) + "\n")
      end
      final_wasm = path(".build/app-final.wasm")
      {"rite" => path("app/app.mrb"), "wasm" => final_wasm}.each do |kind, output|
        file output => [focus_report] do |t|
          result = JSON.parse(File.read(focus_report))
          input = result.fetch("#{kind}_path")
          raise "focus artifact changed: #{input}" unless Digest::SHA256.file(input).hexdigest == result.fetch("#{kind}_sha256")
          Chiburu.write(t.name, File.binread(input))
        end
      end
      optimized_wasm = path("app/app.wasm")
      file optimized_wasm => [final_wasm, wasm_opt] do |t|
        Chiburu.atomic(t.name) do |out|
          run(@tools.fetch("wasm-opt"), *WASM_OPT_FLAGS, final_wasm, "-o", out)
        end
      end
      %w[rack].each do |kind|
      rack_combined = path("tests/#{kind}-combined.rb")
      file rack_combined => [path("runtime/rack.rb"), path("tests/#{kind}-app.rb"), *@implementation] do |t|
        runtime = File.read(path("runtime/rack.rb"))
        Chiburu.write(t.name, RackEntry.combine(runtime, File.read(path("tests/#{kind}-app.rb"))))
      end
      rack_mrb = path("tests/#{kind}-app.mrb")
      file rack_mrb => [rack_combined, mrbc, *@implementation] do |t|
        Chiburu.atomic(t.name) { |out| run(@tools.fetch("mrbc"), "-o", out, rack_combined) }
      end
      rack_wasm = path("tests/#{kind}-app.wasm")
      file rack_wasm => [rack_mrb, rustc, libm, *@core_outputs, *FileList[path("runtime/src/**/*.rs")], *@implementation] do |t|
        flags = Features.new(File.binread(rack_mrb), real_host: true, rbs: @rbs).configuration(path("runtime"), host_bridge: true, real_host: true, error_details: true)
        command = [@tools.fetch("rustc"), *self.class.rust_flags]
        command.concat(["--extern", "libm=#{libm}"]) if flags.any? { |flag| %w[op_integer_pow op_numeric_ceil op_numeric_floor op_numeric_round op_numeric_truncate op_numeric_divmod op_numeric_mod op_numeric_div op_numeric_ceildiv op_numeric_pow].include?(flag) }
        flags.each { |flag| command.concat(["--cfg", flag]) }
        Chiburu.atomic(t.name) do |out|
          self.class.with_irep_capacity(rack_mrb, flags) { |irep_flags| run(*command, *irep_flags, path("runtime/src/lib.rs"), "-o", out) }
        end
      end
      task "test:integration" => ["chiburu:configure", rack_wasm]
      end
      vm_rows = []
      FileList[path("tests/vm/*.rb")].sort.each do |source|
        stem = File.basename(source, ".rb")
        bytecode = path(".build/vm/#{stem}.mrb")
        file bytecode => [source, mrbc, *@implementation] do |t|
          Chiburu.atomic(t.name) { |out| run(@tools.fetch("mrbc"), "-o", out, source) }
        end
        vm = path(".build/vm/#{stem}.wasm")
        file vm => [bytecode, rustc, libm, *@core_outputs, *FileList[path("runtime/src/**/*.rs")], *@implementation] do |t|
          flags = Features.new(File.binread(bytecode)).configuration(path("runtime"), error_details: true)
          command = [@tools.fetch("rustc"), *self.class.rust_flags]
          command.concat(["--extern", "libm=#{libm}"]) if flags.any? { |flag| %w[op_integer_pow op_numeric_ceil op_numeric_floor op_numeric_round op_numeric_truncate op_numeric_divmod op_numeric_mod op_numeric_div op_numeric_ceildiv op_numeric_pow].include?(flag) }
          flags.each { |flag| command.concat(["--cfg", flag]) }
          Chiburu.atomic(t.name) do |out|
            self.class.with_irep_capacity(bytecode, flags) { |irep_flags| run(*command, *irep_flags, path("runtime/src/lib.rs"), "-o", out) }
          end
        end
        vm_rows << {file: File.basename(source), bytecode: bytecode, wasm: vm}
      end
      desc "Validate the shared VM API with a separate WASM build for each case"
      task "test:vm" => ["chiburu:configure", *vm_rows.map { |row| row[:wasm] }] do
        measured = vm_rows.map do |row|
          manifest = path(".build/vm/manifest.json")
          File.write(manifest, JSON.generate([row]))
          node("lib/chiburu/probe-runner.mjs", row[:wasm], manifest)
          JSON.parse(File.read(manifest)).first
        end
        Chiburu.write(path("results/vm.json"), JSON.pretty_generate(measured) + "\n")
        failed = measured.reject { |row| row["status"] == "passed" }
        raise "VM regressions: #{failed.inspect}" unless failed.empty?
        puts JSON.generate(vm_tests: measured.size, all_pass: true)
      end
      report = path("results/build.json")
      file report => [path("app/app.wasm"), path("app/app.mrb"), focus_report, app, path("app/template.rb"), *regexp_outputs, route_module] do |t|
        Chiburu.write(t.name, JSON.pretty_generate({app_sha256: Digest::SHA256.file(app).hexdigest,
          rite: File.size(path("app/app.mrb")), wasm: File.size(path("app/app.wasm")),
          wasm_before_opt: File.size(final_wasm), wasm_opt_flags: WASM_OPT_FLAGS,
          focus_build: JSON.parse(File.read(focus_report)),
          focus_entry: FocusEntry.analyze(File.binread(app)),
          rack_entry: RackEntry.analyze(File.binread(app))}) + "\n")
      end
      desc "Build RITE and WASM according to Rake dependencies and timestamps"
      task build: ["chiburu:configure", route_module, report] do
        HostBackends.new(@root).build
      end
      desc "Copy Host URL JavaScript and built WASM/RITE files to dist"
      task :dist => :build
      desc "Generate RITE, Rust arrays, and opcode lists from internal Ruby"
      task "core:build" => ["chiburu:configure:mrbc", *@core_outputs]
      desc "Refresh generated internal code artifacts"
      task "core:generate" => ["chiburu:configure:mrbc", *@core_outputs]
      CLEAN.include(path(".build"), path("dist"))
      CLOBBER.include(path("app/combined.rb"), path("app/*.mrb"), path("app/*.wasm"), path("tests/*.mrb"), path("tests/*.wasm"), path("tests/*-combined.rb"), path("runtime/core/*.mrb"), *@core_outputs)
    end

    def define_commands
      desc "Build a standalone CLI for the host OS (set CHIBURU_APP for input)"
      task 'build:cli' => 'core:build' do
        require_relative 'cli_build'
        CLIBuild.new(@root).build
      end
      desc "Build for Cloudflare Workers (alias of build)"
      task 'build:cloudflare' => :build
      desc "Rebuild all files (same as rake -B build; preserves app.rb)"
      task :rebuild do
        previous = Rake.application.options.build_all
        Rake.application.options.build_all = true
        Rake::Task.tasks.each(&:reenable)
        Rake::Task[:build].invoke
      ensure
        Rake.application.options.build_all = previous
      end
      desc "Detect WASM size and unused-feature regressions with default inputs"
      task "test:wasm_size" => ["chiburu:configure", "core:build", path(".build/libm.rlib")] do
        require_relative "wasm_size"
        WasmSize.new(@root).run
      end
      desc "Compare Float formatting with mruby using the same RITE"
      task "test:float_text" => ["chiburu:configure", path(".build/vm/float-text.wasm")] do
        require_relative "float_text_check"
        FloatTextCheck.new(@root).run
      end
      desc "Validate the register capacity limit with the same RITE"
      task "test:register_capacity" => :build do
        require_relative "register_capacity"
        RegisterCapacity.new(@root).run
      end
      desc "Validate the IREP capacity limit with the same RITE"
      task "test:irep_capacity" => :build do
        require_relative "irep_capacity"
        IrepCapacity.new(@root).run
      end
      desc "Validate the class build limit and failure condition"
      task "test:class_capacity" => "core:build" do
        require_relative "class_capacity"
        ClassCapacity.new(@root).run
      end
      desc "Measure one mruby case across increasing array limits"
      task "test:array_capacity" do
        Rake::Task[:build].invoke
        require_relative "array_capacity"
        ArrayCapacity.new(@root).run
      end
      desc "Measure isolated cases from the official mruby 4.0.0 tests"
      task "test:mruby" do
        Rake::Task[:build].invoke
        require_relative "mruby_probe"
        MrubyProbe.new(@root).run
      end
      desc "Measure selected official assertions (MRUBY_CASES=file.rb:line,...)"
      task "test:mruby_cases" do
        Rake::Task[:build].invoke
        require_relative "mruby_probe"
        MrubyProbe.new(@root, cases: ENV.fetch('MRUBY_CASES')).run
      end
      desc "Measure tests for a bundled mrbgem (MRUBY_GEM=mruby-array-ext)"
      task "test:mruby_gem" do
        Rake::Task[:build].invoke
        require_relative "mruby_probe"
        MrubyProbe.new(@root, cases: ENV['MRUBY_CASES'], gem: ENV.fetch('MRUBY_GEM')).run
      end
      desc "Show development environment versions and executables"
      task doctor: "chiburu:configure" do
        puts "Ruby: #{RUBY_DESCRIPTION}\nRake: #{Rake::VERSION}"
        node("--version")
        @tools.each { |name, executable| puts "#{name}: #{executable}" }
      end
      desc "Validate the two-phase focus build and fallback"
      task("test:focus") { run(RbConfig.ruby, path("test/focus_integration.rb")) }
      desc "Validate the Ruby build pipeline"
      task("test:build") { run(RbConfig.ruby, path("test/build_test.rb")) }
      task("test:probe") { run(RbConfig.ruby, path("test/mruby_probe_test.rb")) }
      desc "Run HTTP integration tests against the built application"
      task("test:integration") { node("verify-rack.mjs"); node("--test", "test/rack.test.mjs", "test/services.test.mjs", "test/json-host.test.mjs", "test/routes.test.mjs", "test/params.test.mjs", "test/worker-config.test.mjs") }
      desc "Validate built artifacts and the build pipeline"
      task test: [:build, "test:build", "test:probe", "test:integration", "test:vm"]
      task default: :test
      {dev: ["Start the development server", "dev.mjs"], serve: ["Start the application server", "server.mjs"]}.each do |name, (description, script)|
        desc description
        task(name) { node(script) }
      end
      desc "Build, validate, and create a source-only tar.gz"
      task package: [:build, :test] do
        Package.new(@root).create
      end
    end
  end
end
