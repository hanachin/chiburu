# frozen_string_literal: true

require 'rake'
require 'digest'
require 'etc'
require 'fileutils'
require 'json'
require 'open3'
require 'rbconfig'
require 'tmpdir'

module ChiburuBuild
  module NativeStaticPipeline
    extend Rake::DSL

    ROOT = File.expand_path('..', __dir__)
    OPT_FEATURES = %w[--enable-bulk-memory --enable-multivalue --enable-sign-ext
                      --enable-mutable-globals].freeze
    OPT_PROFILES = {
      'default' => ['-Oz', '--one-caller-inline-max-function-size=256', *OPT_FEATURES,
                    '--flatten', '--rereloop', '-Oz', '-Oz', '--converge'].freeze,
      'share_functions' => ['-Oz', '--one-caller-inline-max-function-size=2048', *OPT_FEATURES,
                            '--flatten', '--rereloop', '--merge-similar-functions',
                            '-Oz', '-Oz', '--converge'].freeze,
      'share_functions_compact' => ['-Oz', '--one-caller-inline-max-function-size=640', *OPT_FEATURES,
                                    '--flatten', '--rereloop', '--merge-similar-functions',
                                    '-Oz', '-Oz', '--converge'].freeze,
      'share_functions_small_inline' => ['-Oz', '--always-inline-max-function-size=3',
                                         '--one-caller-inline-max-function-size=48', *OPT_FEATURES,
                                         '--flatten', '--rereloop', '--merge-similar-functions',
                                         '-Oz', '-Oz', '--converge'].freeze,
    }.freeze
    STATIC_SMALL_INLINE = '--always-inline-max-function-size=6'
    LATE_INLINE_FLAGS = [*OPT_FEATURES, '--shrink-level=2', '--inlining-optimizing',
                         '--always-inline-max-function-size=4', '--flexible-inline-max-function-size=20',
                         '--one-caller-inline-max-function-size=60', '--inline-max-combined-binary-size=10000'].freeze
    LATE_INLINE_ROUNDS = 2
    LATE_FUNCTION_SHARING_FLAGS = [*OPT_FEATURES, '--shrink-level=2', '--inlining-optimizing',
                                   '--always-inline-max-function-size=3', '--flexible-inline-max-function-size=12',
                                   '--one-caller-inline-max-function-size=30', '--inline-max-combined-binary-size=10000',
                                   '--merge-similar-functions'].freeze
    LATE_SINGLE_CALLER_FLAGS = [*OPT_FEATURES, '--shrink-level=2', '--inlining-optimizing',
                                '--always-inline-max-function-size=2', '--flexible-inline-max-function-size=12',
                                '--one-caller-inline-max-function-size=256', '--inline-max-combined-binary-size=10000',
                                '--merge-similar-functions'].freeze
    LATE_FUNCTION_SHARING_ROUNDS = 6
    COMPACTION_STOP = 'no_size_reduction'
    MODULE_SHARING_WASM = 'application.module-sharing.wasm'
    ENTRY_VM_REQUIRED_REASON = 'unverified effects of open String dispatch on captured class bindings'
    COMPILER_SETTINGS = %w[CHIBURU_COMPACT_SUBSTITUTION CHIBURU_DATE_TRIAL CHIBURU_DATE_TRIAL_DIR
                           CHIBURU_REGEXP_BULK CHIBURU_REGEXP_NODE CHIBURU_URI_HOST CHIBURU_RETURNING_STRING
                           CHIBURU_VM_TIME_FORMAT CHIBURU_VM_EXPERIMENTS CHIBURU_STATIC_DIAGNOSTICS
                           CHIBURU_STATIC_PURE_SUMMARIES CHIBURU_STATIC_VERBOSE CHIBURU_STATIC_LOG_INTERVAL
                           CHIBURU_STATIC_SHARE_EXCEPTION_ARGUMENTS CHIBURU_STATIC_SHARE_FRAME_FILES CHIBURU_JS_STRINGS
                           CHIBURU_STATIC_INLINE_INITIAL_ARRAYS CHIBURU_STATIC_ARGUMENT_REPLAY
                           CHIBURU_STATIC_NATIVE_REUSE CHIBURU_PROJECTED_ARRAY_RESULTS
                           CHIBURU_TRIAL_ARRAY_DOMAIN_DEPENDENCIES CHIBURU_STATIC_METHOD_RESUME CHIBURU_TRIAL_METHOD_RESUME
                           CHIBURU_NATIVE_CALL_SPECIALIZATION
                           CHIBURU_STATIC_HASH_DIRECT_PAIRS
                           CHIBURU_STATIC_HASH_LITERAL_READS
                           CHIBURU_GENERAL_KNOWN_BRANCH CHIBURU_COMBINE_REGISTER_MOVES
                           CHIBURU_CONTINUE_SOURCE_RETURNS CHIBURU_COMBINE_REGISTER_LITERALS
                           CHIBURU_COMBINE_REGISTER_CONSTANTS CHIBURU_COMBINE_REGISTER_REFERENCES
                           CHIBURU_CONTINUE_FORWARD_JUMPS CHIBURU_COMBINE_ARRAY_READS CHIBURU_CONTINUE_YIELD_BLOCKS
                           CHIBURU_CONTINUE_IVAR_WRITES CHIBURU_CONTINUE_ARRAY_LITERALS CHIBURU_CONTINUE_HASH_LITERALS
                           CHIBURU_CONTINUE_INTEGER_OPS CHIBURU_CONTINUE_CLOSURE_LITERALS
                           CHIBURU_CONTINUE_RESCUE_MATCHES
                           CHIBURU_SOURCE_FOLLOWUPS
                           CHIBURU_ADDITIONAL_SOURCE_FOLLOWUPS
                           CHIBURU_CHAINED_SOURCE_FOLLOWUPS
                           CHIBURU_SOURCE_PAIR_SWEEP CHIBURU_SOURCE_LEAF_RESULTS
                           CHIBURU_GUARDED_ARGUMENT_ENTRY CHIBURU_GUARDED_ARGUMENT_RESULT
                           CHIBURU_SUMMARIZE_HASH_CALLBACK_GUARDS CHIBURU_HASH_CALLBACK_DELETE_PREFIX
                           CHIBURU_NATIVE_ANALYSIS_BUDGET
                           CHIBURU_NATIVE_ANALYSIS_TOTAL_BUDGET
                           CHIBURU_NATIVE_ANALYSIS_WINDOW CHIBURU_NATIVE_BRANCH_BUDGET CHIBURU_BLOCK_VERSION_LIMIT
                           CHIBURU_BLOCK_VERSION_POLICY LANG LC_ALL].freeze

    class CommandFailed < RuntimeError
      attr_reader :status

      def initialize(log, status)
        super("build command failed; see #{log}")
        @status = status
      end
    end

    class EntryVmRequired < CommandFailed; end

    def self.digest(path)
      Digest::SHA256.file(path).hexdigest
    end

    def self.run(command, log, root:, environment: {})
      if command.first.is_a?(Hash)
        environment = environment.merge(command.first)
        command = command.drop(1)
      end
      status = File.open(log, 'w') do |file|
        Open3.popen2e(environment, *command, chdir: root) do |input, output, wait|
          input.close
          output.each_line do |line|
            file.puts(line)
            warn(line) if line.start_with?('[chiburu.static] ')
          end
          wait.value
        end
      end
      raise CommandFailed.new(log, status) unless status.success?
    end

    def self.publish(source, destination)
      # The lock protects the two renames and their rollback across Rake processes.
      previous = source + '.previous'
      File.rename(destination, previous) if File.exist?(destination)
      begin
        File.rename(source, destination)
      rescue SystemCallError
        File.rename(previous, destination) if File.exist?(previous)
        raise
      ensure
        FileUtils.rm_rf(previous) if File.directory?(destination)
      end
    end

    def self.tool_identity(command, root)
      result, status = Open3.capture2e(command, '--version', chdir: root)
      raise "cannot identify build tool #{command}" unless status.success?
      {'command' => command, 'version' => result.strip}
    end

    # An empty WASM_OPT (or "0") explicitly disables Binaryen.
    def self.optimizer_identity(root, environment = ENV)
      bundled = File.join(root, 'toolchain/binaryen-108/wasm-opt')
      requested = environment.key?('WASM_OPT') ? environment['WASM_OPT'] : bundled
      return nil if requested.nil? || requested.empty? || requested == '0'
      return nil if !environment.key?('WASM_OPT') && !(File.file?(bundled) && File.executable?(bundled))

      candidates = requested.include?(File::SEPARATOR) ? [File.expand_path(requested, root)] :
        environment.fetch('PATH', '').split(File::PATH_SEPARATOR).map { |dir| File.expand_path(requested, dir) }
      executable = candidates.find { |path| File.file?(path) && File.executable?(path) }
      raise "wasm-opt missing: #{requested}" unless executable
      executable = File.realpath(executable)
      bundled_selected = File.file?(bundled) && executable == File.realpath(bundled)
      libraries = bundled_selected ? [File.join(File.dirname(bundled), 'libbinaryen.so')] : []
      loader = environment['LD_LIBRARY_PATH']
      loader = [File.dirname(bundled), loader].compact.reject(&:empty?).join(File::PATH_SEPARATOR) if bundled_selected
      env = bundled_selected ? {'LD_LIBRARY_PATH' => loader} : {}
      version, status = Open3.capture2e(env, executable, '--version', chdir: root)
      raise "cannot identify wasm-opt: #{version}" unless status.success? && !version.strip.empty?
      identity = {'executable' => executable, 'version' => version.strip,
                  'sha256' => [executable, *libraries].to_h { |path| [path, digest(path)] },
                  'loader_path' => loader}
      [identity, env]
    end

    def self.read_json(path)
      JSON.parse(File.binread(path), max_nesting: false)
    end

    def self.valid_module_candidate?(directory, manifest)
      expected = manifest['module_sharing_wasm_sha256']
      return true unless expected

      path = File.join(directory, MODULE_SHARING_WASM)
      File.file?(path) && digest(path) == expected
    end

    def self.run_optimizer_trials(trials, workers, &evaluate)
      return trials.map(&evaluate) if workers == 1

      trials.each_slice(workers).flat_map do |batch|
        threads = batch.map do |trial|
          Thread.new do
            [evaluate.call(trial), nil]
          rescue StandardError => error
            [nil, error]
          end
        end
        # Join every worker before propagating an error and removing the
        # temporary build directory.
        threads.map(&:value).map do |value, error|
          raise error if error
          value
        end
      end
    end

    def self.compact(compiler, input, output, log, root:)
      current = input
      candidate = "#{output}.next"
      rounds = []
      loop do
        run([compiler, '--compact-wasm', current, candidate], log, root: root)
        rounds << read_json(log)
        break if File.size(candidate) >= File.size(current)

        File.rename(candidate, output)
        current = output
      end
      FileUtils.cp(input, output) if current == input
      report = rounds.first.merge(
        'output_bytes' => File.size(output),
        'stages' => rounds.flat_map { |round| round.fetch('stages') },
        'rounds' => rounds.map { |round| round.slice('input_bytes', 'output_bytes') },
        'termination' => COMPACTION_STOP,
      )
      File.write(log, JSON.generate(report))
    end

    def self.compact_after_inlining(compiler, optimizer, input, directory, node:, root:, environment:,
                                    flags: LATE_INLINE_FLAGS, rounds: LATE_INLINE_ROUNDS, fallback_flags: nil)
      validator = File.join(__dir__, 'native_static_optimizer_validation.mjs')
      reports = []
      rounds.times do |index|
        round = index + 1
        inlined = File.join(directory, "late-#{round}-inlined.wasm")
        candidate = File.join(directory, "late-#{round}.wasm")
        log = File.join(directory, "late-#{round}.json")
        begin
          run([optimizer, input, *flags, '-o', inlined],
              File.join(directory, "late-#{round}-inline.log"), root: root, environment: environment)
          # Inlining can grow the intermediate Wasm while exposing code that Chiburu can share.
          compact(compiler, inlined, candidate, log, root: root)
          accepted = File.size(candidate) < File.size(input)
          if accepted
            run([node, validator, input, candidate], File.join(directory, "late-#{round}-validation.log"), root: root)
          end
          reports << read_json(log).merge('accepted' => accepted, 'previous_bytes' => File.size(input), 'flags' => flags)
          if accepted
            input = candidate
          elsif fallback_flags
            flags = fallback_flags
            fallback_flags = nil
          else
            break
          end
        rescue CommandFailed
          reports << {'accepted' => false, 'error' => 'late inlining, compaction, or validation failed'}
          break
        end
      end
      [input, reports]
    end

    def self.install(root:, directory:, prepared:, core:, provider_sources: [])
      prepared = File.expand_path(prepared)
      core = File.expand_path(core) if core
      baseline = File.join(root, 'build/native-core-baseline.json')
      compiler = File.expand_path(ENV.fetch('CHIBURU_ANALYSIS', File.join(ROOT, 'target/release/chiburu-analysis')))
      node = ENV.fetch('NODE', 'node')
      static = File.join(directory, 'static')
      compiled = File.join(static, 'compiled')
      provider = File.join(compiled, 'provider')
      release = File.join(static, 'release')
      manifest = File.join(compiled, 'manifest.json')
      measure = File.join(root, 'build/wasm_measure.mjs')
      if provider_sources.empty?
        provider_sources = Dir[File.join(ROOT, '{lib,runtime}/**/*.{rb,rbs,json,wit,wat}'),
                               File.join(root, '{chiburu,capture,emission,host}/**/*.{rb,rbs,json,wit,wat}')].reject do |path|
          path.split('/').any? { |part| %w[fixtures tests node_modules results].include?(part) }
        end
      end
      FileUtils.mkdir_p(static)
      lock = File.open(File.join(static, '.lock'), 'a')
      lock.flock(File::LOCK_EX)
      at_exit { lock.close }

      vm_experiments = ENV['CHIBURU_VM_EXPERIMENTS'] == '1'
      check_vm_policy = lambda do |proof|
        next if vm_experiments
        if proof['returning_string'] || proof['vm_time_format'] ||
           (proof.fetch('runtime_dynamic_imports').positive? && proof['request_dependent_dispatch'] != true)
          raise 'VM operations require a request-dependent method selector'
        end
      end

      desc 'Select a Rust compiler backend for the initialized program'
      task 'static:compile' => [prepared, baseline, compiler] do
        settings = COMPILER_SETTINGS.to_h { |key| [key, ENV[key]] }
        unless vm_experiments
          settings['CHIBURU_RETURNING_STRING'] = nil
          settings['CHIBURU_VM_TIME_FORMAT'] = nil
        end
        settings['CHIBURU_STATIC_SHARE_EXCEPTION_ARGUMENTS'] ||= '1'
        settings['CHIBURU_STATIC_SHARE_FRAME_FILES'] ||= '1'
        settings['CHIBURU_JS_STRINGS'] ||= '1'
        settings['CHIBURU_STATIC_VERBOSE'] ||= ENV['STATIC_VERBOSE']
        # Resolve the Node binary just as the compiler does for source Regexp queries.
        settings['CHIBURU_REGEXP_NODE'] ||= ENV['NODE'] || ENV.fetch('PATH', '').split(File::PATH_SEPARATOR)
          .map { |dir| File.expand_path('node', dir) }.find { |path| File.executable?(path) }
        identity = {'prepared' => digest(prepared), 'baseline' => digest(baseline), 'compiler' => digest(compiler),
                    'settings' => settings, 'release_global_markers' => true}
        stamp = File.join(compiled, 'identity.json')
        files = %w[application.wat application.wasm manifest.json]
        recipe = ENV['CHIBURU_ASSEMBLY_RECIPE'] == '1'
        if recipe
          identity['assembly_recipe'] = true
          files += %w[assembly-recipe.json assembly-recipe.wat]
        end
        if !ENV['CHIBURU_NATIVE_ANALYSIS_PROFILE'] && File.file?(stamp) && read_json(stamp) == identity && files.all? { |name| File.file?(File.join(compiled, name)) }
          cached = read_json(manifest)
          recipe_valid = !recipe || begin
            sidecar = read_json(File.join(compiled, 'assembly-recipe.json'))
            sidecar.is_a?(Hash) && sidecar['schema'] == 'native-assembly-recipe-v2' &&
              sidecar['stage'] == 'post-text-optimization' &&
              %w[assembly assembly-and-generated assembly-and-generated-unpacked].include?(sidecar['compaction']) &&
              sidecar['wasm_sha256'] == cached['wasm_sha256'] &&
              sidecar['wat_sha256'] == digest(File.join(compiled, 'assembly-recipe.wat'))
          rescue JSON::ParserError
            false
          end
          if cached['wasm_sha256'] == digest(File.join(compiled, 'application.wasm')) &&
             valid_module_candidate?(compiled, cached) &&
             recipe_valid &&
             ((cached['execution_backend'] == 'static-aot' && cached['schema'] != 'returning-operation-aot-v1') ||
              File.file?(File.join(compiled, 'app.mjs')))
            check_vm_policy.call(cached)
            next
          end
        end
        Dir.mktmpdir('.compile-', static) do |temp|
          output = File.join(temp, 'compiled')
          command = [settings, compiler, '--auto', '--release-global-markers']
          command << '--assembly-recipe' if recipe
          log = File.join(static, 'compile.log')
          begin
            run(command + [prepared, baseline, output], log, root: root)
          rescue CommandFailed => error
            # Exit 3 from --auto signals that a split would have unverified effects.
            raise EntryVmRequired.new(log, error.status) if error.status.exitstatus == 3
            raise
          end
          proof = read_json(File.join(output, 'manifest.json'))
          check_vm_policy.call(proof)
          raise 'compiler inputs changed during compilation' unless proof.fetch('prepared_sha256') == identity.fetch('prepared') &&
            digest(prepared) == identity.fetch('prepared') && digest(compiler) == identity.fetch('compiler') &&
            digest(baseline) == identity.fetch('baseline') &&
            proof['wasm_sha256'] == digest(File.join(output, 'application.wasm')) &&
            valid_module_candidate?(output, proof)
          File.write(File.join(output, 'identity.json'), JSON.generate(identity))
          publish(output, compiled)
        end
      end

      desc 'Build the operation provider when an admitted Wasm imports it'
      task 'static:provider' => 'static:compile' do
        proof = read_json(manifest)
        next if proof.fetch('runtime_dynamic_imports').zero?
        raise 'returning operation provider requires an initialized core artifact (CHIBURU_CORE)' unless core
        builder = File.join(root, 'build/full_vm_provider.rb')
        assembler = ENV.fetch('WAT2WASM')
        identity = {'prepared' => proof.fetch('prepared_sha256'), 'core' => digest(core),
                    'dynamic_sites' => proof.fetch('dynamic_sites'), 'array_sites' => proof.fetch('array_sites', {}),
                    'array_origins' => proof.fetch('array_origins', {}), 'rescue_site' => proof['rescue_site'], 'encoding_abi' => proof['returning_encoding_abi'],
                    'aot_string_methods' => proof.fetch('aot_string_methods', []),
                    'aot_string_method_abi' => proof['aot_string_method_abi'],
                    'sources' => ([builder, File.join(root, 'build/relative_vm_image.rb')] + provider_sources).uniq.sort.to_h { |path| [path, digest(path)] },
                    'assembler' => tool_identity(assembler, root), 'mrbc' => ENV['MRBC'] && tool_identity(ENV['MRBC'], root)}
        stamp = File.join(provider, 'identity.json')
        if File.file?(stamp) && File.file?(File.join(provider, 'full.manifest.json')) &&
            File.file?(File.join(provider, 'full.wasm')) && read_json(stamp) == identity
          next
        end
        Dir.mktmpdir('.provider-', static) do |temp|
          bundle = File.join(temp, 'compiled.json')
          output = File.join(temp, 'provider')
          File.write(bundle, JSON.generate('proof' => proof))
          run([RbConfig.ruby, builder, prepared, core, bundle, output, 'request-relative'], File.join(static, 'provider.log'), root: root)
          run([assembler, File.join(output, 'full.wat'), '-o', File.join(output, 'full.wasm')],
              File.join(static, 'provider-assemble.log'), root: root)
          File.write(File.join(output, 'identity.json'), JSON.generate(identity))
          publish(output, provider)
        end
      end

      build_reference = lambda do |name, source_mode, package_mode, entry, fallback_reason = nil|
        raise 'VM requires an initialized core artifact (CHIBURU_CORE)' unless core
        builder = File.join(root, 'build/full_vm_provider.rb')
        assembler = ENV.fetch('WAT2WASM')
        Dir.mktmpdir(".#{name}-", static) do |temp|
          built = File.join(temp, 'compiled')
          output = File.join(temp, name)
          prepared_sha256 = digest(prepared)
          run([RbConfig.ruby, builder, prepared, core, '-', built, source_mode],
              File.join(static, "#{name}-compile.log"), root: root)
          reference = read_json(File.join(built, 'full.manifest.json')).fetch('reference')
          raise 'reference VM input changed during build' unless reference.fetch('prepared_sha256') == prepared_sha256 && reference.fetch('entry') == entry
          wasm = File.join(built, 'application.wasm')
          run([assembler, File.join(built, 'full.wat'), '-o', wasm], File.join(static, "#{name}-assemble.log"), root: root)
          proof = {'schema' => 'standalone-full-rack-v1', 'execution_backend' => 'full-vm',
                   'prepared_sha256' => prepared_sha256, 'request_execution_used' => false,
                   'request_replay' => false, 'entry_fallback' => false,
                   'runtime_dynamic_imports' => 0, 'dynamic_sites' => [], 'wasm_sha256' => digest(wasm)}
          File.write(File.join(built, 'manifest.json'), JSON.generate(proof))
          run([node, File.join(__dir__, 'native_static_release.mjs'), root, built, wasm, output, '', package_mode],
              File.join(static, "#{name}-release.log"), root: root)
          raise 'packager changed verified Wasm' unless digest(File.join(output, 'app.wasm')) == proof.fetch('wasm_sha256')
          if fallback_reason
            release_manifest = File.join(output, 'release.json')
            report = read_json(release_manifest)
            report['entry_fallback'] = true
            report['entry_fallback_reason'] = fallback_reason
            File.write(release_manifest, JSON.pretty_generate(report) + "\n")
          end
          FileUtils.cp(File.join(built, 'full.manifest.json'), File.join(output, 'full.manifest.json'))
          publish(output, File.join(static, name))
        end
      end

      desc 'Package the standalone Rack VM from the same prepared input for comparison'
      task 'static:reference' => [prepared, *Array(core)] do
        build_reference.call('reference', 'standalone-rack', '--full-rack-reference', 'wit_call')
      end

      desc 'Package the URI VM operation from the same prepared input'
      task 'static:uri-operation' => [prepared, *Array(core)] do
        build_reference.call('uri-operation', 'uri-operation', '--uri-operation-reference', 'returning_uri_decode')
      end

      desc 'Package the String VM operation from the same prepared input'
      task 'static:string-operation' => [prepared, *Array(core)] do
        build_reference.call('string-operation', 'string-operation', '--string-operation-reference', 'returning_string_swapcase')
      end

      desc 'Package the Time VM operation from the same prepared input'
      task 'static:time-operation' => [prepared, *Array(core)] do
        build_reference.call('time-operation', 'time-operation', '--time-operation-reference', 'vm_time_strftime')
      end

      selected_wasm = nil
      global_layout = File.join(compiled, 'app.global-layout.json')
      desc 'Inspect the Wasm bytes without executing the application'
      task 'static:measure' => 'static:compile' do
        wasm = File.join(compiled, 'application.wasm')
        optimized = File.join(compiled, 'app.optimized.wasm')
        validator = File.join(__dir__, 'native_static_optimizer_validation.mjs')
        proof = read_json(manifest)
        static_aot = proof['execution_backend'] == 'static-aot' && proof['schema'] != 'returning-operation-aot-v1'
        optimizer, optimizer_env = optimizer_identity(root)
        if static_aot || optimizer
          optimizer_env ||= {}
          optimizer_stamp = File.join(compiled, 'optimizer.json')
          compaction_report = File.join(compiled, 'app.compaction.json')
          module_sha = proof['module_sharing_wasm_sha256']
          profiles = if !optimizer
                       {}
                     elsif static_aot
                       OPT_PROFILES.transform_values do |flags|
                         flags.reject { |flag| flag.start_with?('--always-inline-max-function-size=') } + [STATIC_SMALL_INLINE]
                       end
                     else
                       OPT_PROFILES
                     end
          workers = !optimizer || ENV.key?('BINARYEN_CORES') ? 1 : [Etc.nprocessors / 2, 1].max
          if workers > 1
            optimizer_env = optimizer_env.merge('BINARYEN_CORES' => '2')
          end
          identity = {'input_sha256' => digest(wasm), 'optimizer' => optimizer,
                      'module_sharing_sha256' => module_sha,
                      'share_frame_files' => ENV.fetch('CHIBURU_STATIC_SHARE_FRAME_FILES', '1'),
                      'binaryen_cores' => optimizer_env.fetch('BINARYEN_CORES', ENV['BINARYEN_CORES']),
                      'profiles' => profiles, 'compactor_sha256' => digest(compiler),
                      'native_candidate' => static_aot,
                      'final_inline_calls' => static_aot ? 'size_nonincreasing' : false,
                      'late_inlining' => static_aot && optimizer ? [LATE_INLINE_FLAGS, LATE_INLINE_ROUNDS] : nil,
                      'late_function_sharing' => static_aot && optimizer ?
                        [LATE_FUNCTION_SHARING_FLAGS, LATE_SINGLE_CALLER_FLAGS, LATE_FUNCTION_SHARING_ROUNDS] : nil,
                      'compaction_stop' => COMPACTION_STOP,
                      'validator' => digest(validator)}
          stamp = File.file?(optimizer_stamp) ? read_json(optimizer_stamp) : {}
          valid = File.file?(optimized) && File.file?(compaction_report) && stamp['identity'] == identity &&
            stamp['wasm_sha256'] == digest(optimized) && stamp['report_sha256'] == digest(compaction_report)
          unless valid
            Dir.mktmpdir('.optimize-', static) do |temp|
              candidates = profiles.to_a
              candidates.unshift(['native', nil]) if static_aot
              trials = candidates.map { |name, flags| [name, flags, wasm] }
              if module_sha
                input = File.join(compiled, MODULE_SHARING_WASM)
                trials.concat(candidates.map { |name, flags| ["module_sharing-#{name}", flags, input] })
              end
              outcomes = run_optimizer_trials(trials, workers) do |name, flags, input|
                path = File.join(temp, name)
                Dir.mkdir(path)
                binaryen = File.join(path, 'binaryen.wasm')
                candidate = File.join(path, 'app.wasm')
                report = File.join(path, 'compaction.json')
                begin
                  if flags
                    run([optimizer.fetch('executable'), input, *flags, '-o', binaryen],
                        File.join(static, "optimize-#{name}.log"), root: root, environment: optimizer_env)
                  end
                  compact(compiler, flags ? binaryen : input, candidate, report, root: root)
                  run([node, validator, wasm, candidate],
                      File.join(static, "optimize-validation-#{name}.log"), root: root)
                rescue CommandFailed => error
                  raise unless flags && (static_aot || name != 'default')
                  next [name, {'error' => error.message}, nil, nil]
                end
                outcome = {'compacted_bytes' => File.size(candidate)}
                outcome['binaryen_bytes'] = File.size(binaryen) if flags
                [name, outcome, candidate, report]
              end
              results = outcomes.to_h { |name, outcome, _, _| [name, outcome] }
              name, _, candidate, report = outcomes.select { |_, _, path, _| path }
                                                  .min_by { |_, outcome, _, _| outcome.fetch('compacted_bytes') }
              details = read_json(report)
              if static_aot
                # The size passes can create new helpers after Binaryen runs.
                # Inline private calls once outlining is complete.
                final = File.join(temp, 'inlined.wasm')
                log = File.join(static, 'inline-calls.log')
                run([compiler, '--inline-wasm-calls', candidate, final], log, root: root)
                run([node, validator, candidate, final], File.join(static, 'inline-validation.log'), root: root)
                accepted = File.size(final) <= File.size(candidate)
                candidate = final if accepted
                details['final_inlining'] = read_json(log).merge('accepted' => accepted)
                if optimizer
                  candidate, details['late_inlining'] = compact_after_inlining(
                    compiler, optimizer.fetch('executable'), candidate, temp,
                    node: node, root: root, environment: optimizer_env,
                  )
                  sharing = File.join(temp, 'similar-functions')
                  Dir.mkdir(sharing)
                  candidate, details['late_function_sharing'] = compact_after_inlining(
                    compiler, optimizer.fetch('executable'), candidate, sharing,
                    node: node, root: root, environment: optimizer_env,
                    flags: LATE_FUNCTION_SHARING_FLAGS, rounds: LATE_FUNCTION_SHARING_ROUNDS,
                    fallback_flags: LATE_SINGLE_CALLER_FLAGS,
                  )
                end
                details['output_bytes'] = File.size(candidate)
              end
              File.write(report, JSON.generate(details.merge(
                'selected_profile' => name, 'optimizer_profiles' => results,
              )))
              next_stamp = File.join(temp, 'optimizer.json')
              File.write(next_stamp, JSON.generate('identity' => identity, 'wasm_sha256' => digest(candidate),
                                                  'report_sha256' => digest(report)))
              %w[optimize optimize-validation].each do |prefix|
                log = File.join(static, "#{prefix}-#{name}.log")
                FileUtils.cp(log, File.join(static, "#{prefix}.log")) if File.file?(log)
              end
              File.rename(candidate, optimized)
              File.rename(report, compaction_report)
              File.rename(next_stamp, optimizer_stamp)
            end
          end
          wasm = optimized
        end
        Dir.mktmpdir('.measure-', static) do |temp|
          coalesced = File.join(temp, 'coalesced.wasm')
          run([compiler, '--coalesce-wasm-locals', wasm, coalesced],
              File.join(static, 'local-coalescing.log'), root: root)
          if static_aot
            %w[dispatch joins].each do |stage|
              candidate = File.join(temp, "#{stage}.wasm")
              run([compiler, "--compact-wasm-#{stage}", coalesced, candidate],
                  File.join(static, "compact-#{stage}.log"), root: root)
              next unless File.size(candidate) < File.size(coalesced)
              run([node, validator, coalesced, candidate], File.join(static, "#{stage}-validation.log"), root: root)
              coalesced = candidate
            end
          end
          checked = File.join(temp, 'checked.wasm')
          layout = File.join(temp, 'global-layout.json')
          layout_log = File.join(static, 'global-layout.log')
          run([compiler, '--seal-release-globals', coalesced, checked], layout_log, root: root)
          FileUtils.cp(layout_log, layout)
          report = File.join(temp, 'app.size.json')
          run([node, measure, checked, report], File.join(static, 'size.log'), root: root)
          sealed = File.join(compiled, 'app.checked.wasm')
          File.rename(checked, sealed)
          File.rename(layout, global_layout)
          File.rename(report, File.join(compiled, 'app.size.json'))
          selected_wasm = sealed
        end
      end

      task 'static:check-size' => 'static:measure'
      desc 'Build the Rust application and any required operation provider'
      task 'static:build' => ['static:measure', 'static:provider']
      package_release = lambda do |name, *options|
        Dir.mktmpdir(".#{name}-", static) do |temp|
          output = File.join(temp, name)
          input = selected_wasm || raise('static:measure did not select a Wasm output')
          run([node, File.join(__dir__, 'native_static_release.mjs'), root, compiled, input, output, global_layout, *options],
              File.join(static, "#{name}.log"), root: root)
          raise 'packager changed verified Wasm' unless digest(File.join(output, 'app.wasm')) == digest(input)
          publish(output, File.join(static, name))
        end
      end

      desc 'Package the selected Rack release'
      task 'static:release' do
        begin
          Rake::Task['static:compile'].invoke
        rescue EntryVmRequired
          build_reference.call('release', 'standalone-rack', '--full-rack-reference', 'wit_call',
                               ENTRY_VM_REQUIRED_REASON)
          next
        end
        Rake::Task['static:build'].invoke
        proof = read_json(manifest)
        providers = []
        providers << 'static:uri-operation' if vm_experiments && proof['uri_host_sources']
        providers << 'static:string-operation' if proof['returning_string']
        providers << 'static:time-operation' if proof['vm_time_format']
        providers.each { |task| Rake::Task[task].invoke }
        options = providers.empty? ? [] : ['--vm-operations', static]
        package_release.call('release', *options)
      end

      desc 'Build the standalone VM and selected Rack releases from one prepared input'
      task 'static:comparison' => ['static:reference', 'static:release'] do
        reference = read_json(File.join(static, 'reference', 'release.json'))
        selected = read_json(File.join(release, 'release.json'))
        raise 'Rack comparison inputs differ' unless reference.fetch('prepared_sha256') == selected.fetch('prepared_sha256')
      end

      desc 'Package AOT and a lazy VM with dispatch before the Rack entry'
      task 'static:entry-dispatch' do
        begin
          Rake::Task['static:compile'].invoke
        rescue EntryVmRequired
          build_reference.call('entry-dispatch', 'standalone-rack', '--full-rack-reference', 'wit_call',
                               ENTRY_VM_REQUIRED_REASON)
          next
        end
        Rake::Task['static:reference'].invoke
        Rake::Task['static:build'].invoke
        package_release.call('entry-dispatch', '--entry-dispatch', File.join(static, 'reference'))
      end

      desc 'Package an AOT Rack release that calls the URI VM operation on demand'
      task 'static:returning-uri' => ['static:build', 'static:uri-operation'] do
        package_release.call('returning-uri', '--returning-uri', File.join(static, 'uri-operation'))
      end

      desc 'Package the selected Rack release and copy it to the former output directory'
      task 'static:returning' => 'static:release' do
        Dir.mktmpdir('.returning-', static) do |temp|
          output = File.join(temp, 'returning')
          FileUtils.cp_r(release, output)
          publish(output, File.join(static, 'returning'))
        end
      end
    end
  end
end
