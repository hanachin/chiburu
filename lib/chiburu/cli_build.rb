# frozen_string_literal: true
require 'json'
require 'digest'
require 'open3'
require 'shellwords'
require 'zlib'
require 'stringio'
require_relative 'files'
require_relative 'features'
require_relative 'rack_entry'
require_relative 'native_focus_build'

module Chiburu
  # Native builds never use Worker intermediates or overwrite its dist files.
  class CLIBuild
    SUPPORTED_TARGETS = %w[
      x86_64-unknown-linux-gnu
      x86_64-apple-darwin
      aarch64-apple-darwin
    ].freeze

    def initialize(root, work: nil, output: nil, report: nil)
      @root = File.expand_path(root)
      @rustc = ENV.fetch('NATIVE_RUSTC', ENV.fetch('RUSTC', 'rustc'))
      @host = compiler_host
      @target = ENV.fetch('CHIBURU_CLI_TARGET', @host)
      raise "Unsupported CLI target: #{@target}" unless SUPPORTED_TARGETS.include?(@target)
      suffix = ENV.key?('CHIBURU_CLI_TARGET') ? "/#{@target}" : ''
      @work = File.expand_path(work || ".build/cli#{suffix}", @root)
      @output = File.expand_path(output || ENV.fetch('CHIBURU_CLI_OUTPUT', "dist/cli#{suffix}/app"), @root)
      @report = File.expand_path(report || ENV.fetch('CHIBURU_CLI_REPORT', "results/cli-build#{suffix.tr('/', '-')}.json"), @root)
    end

    def command(*args, env: {})
      stdout, stderr, status = Open3.capture3(env, *args)
      raise "CLI build failed: #{args.first}\n#{stdout}\n#{stderr}" unless status.success?
      stdout
    end

    def compiler_host
      output = command(@rustc, '-vV')
      output[/^host:\s*(\S+)/, 1] || raise('rustc did not report its host target')
    end

    def strip_flags
      return Shellwords.split(ENV['CHIBURU_STRIP_FLAGS']) if ENV['CHIBURU_STRIP_FLAGS']
      @target.end_with?('-apple-darwin') ? %w[-x] : %w[--strip-all]
    end

    def build
      app = File.expand_path(ENV.fetch('CHIBURU_APP', 'app.rb'), @root)
      source = File.binread(app)
      entry = RackEntry.analyze(source)
      raise 'CLI requires a terminal Chiburu.run(app)' unless entry[:kind] == 'explicit_run'
      raise 'CLI does not support the HTTP route DSL' if Routes.required?(source)
      FileUtils.mkdir_p(@work)
      combined = File.join(@work, 'combined.rb')
      bytecode = File.join(@work, 'app.mrb')
      Chiburu.write(combined, File.binread(File.join(@root, 'runtime/cli.rb')) + "\n" + source)
      command(ENV.fetch('MRBC', 'mrbc'), '-o', bytecode, combined)
      flags = Features.new(File.binread(bytecode), real_host: true, rbs: File.binread(File.join(@root, 'sig/chiburu.rbs')))
        .configuration(File.join(@root, 'runtime'), host_bridge: true, real_host: true, error_details: true)
      raise 'Native CLI Time Host adapter is not implemented' if flags.include?('op_time')
      rustc = @rustc
      native = ['--edition', '2024', '--target', @target, '-A', 'warnings', '-C', 'opt-level=z', '-C', 'panic=abort', '-C', 'lto=fat', '-C', 'codegen-units=1']
      native += ['--sysroot', ENV.fetch('NATIVE_RUST_SYSROOT')] if ENV['NATIVE_RUST_SYSROOT']
      # Additional linker settings are explicit inputs, never evaluated by a shell.
      native += Shellwords.split(ENV.fetch('CHIBURU_NATIVE_RUSTFLAGS', ''))
      libm_source = ENV.fetch('LIBM_SOURCE')
      libm = File.join(@work, 'libm.rlib')
      command(rustc, *native, '--crate-name', 'libm', '--crate-type', 'rlib', File.join(libm_source, 'src/lib.rs'), '-o', libm)
      compiler = lambda do |runtime, selected, rite, out, capture: false, minimum_width: 8|
        Tasks.with_rite_capacities(rite, selected, minimum_width: minimum_width) do |irep_flags|
          # Capture is a disposable build-time runner; optimize final output only.
          capture_flags = capture ? ['--cfg', 'chiburu_focus_capture', '-C', 'opt-level=0', '-C', 'lto=off'] : []
          command(rustc, *native, *capture_flags, '--crate-type', 'bin', '--cfg', 'chiburu_cli', '--extern', "libm=#{libm}",
            *irep_flags, *selected.flat_map { |f| ['--cfg', f] }, runtime, '-o', out,
            env: {'CHIBURU_CLI_BYTECODE' => rite})
        end
      end
      focus = NativeFocusBuild.new(@root).run(source: source, bytecode: bytecode,
        work: File.join(@work, 'focus'), compiler: compiler)
      bytecode = focus.fetch(:rite_path)
      flags = focus.fetch(:phase2_flags, flags)
      executable = File.join(@work, 'app.unstripped')
      compiler.call(focus.fetch(:runtime_path), flags, bytecode, executable, minimum_width: focus.fetch(:irep_id_width, 8))
      output = @output
      Chiburu.atomic(output) do |temporary|
        command(ENV.fetch('STRIP', 'strip'), *strip_flags, '-o', temporary, executable)
        File.chmod(0o755, temporary)
      end
      gzip = StringIO.new
      writer = Zlib::GzipWriter.new(gzip, 9)
      writer.mtime = 0
      writer.write(File.binread(output)); writer.close
      report = {target: @target, host: @host, app: app, app_sha256: Digest::SHA256.file(app).hexdigest,
        rustc: command(rustc, '--version').strip, focus: focus,
        bytecode: File.size(bytecode), unstripped: File.size(executable), stripped: File.size(output), gzip: gzip.string.bytesize,
        features: flags, native_flags: native, output: output}
      Chiburu.write(@report, JSON.pretty_generate(report) + "\n")
      puts "CLI: #{output} (#{report[:stripped]} bytes; gzip #{report[:gzip]})"
      report
    end
  end
end
