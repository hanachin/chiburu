# frozen_string_literal: true

require 'rake'
require 'digest'
require 'etc'
require 'fileutils'
require 'json'
require 'open3'
require 'rbconfig'
require 'tmpdir'
require_relative 'external_services'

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
    ENTRY_VM_REQUIRED_REASON = 'unverified effects of open String dispatch on captured class bindings'
    COMPILER_SETTINGS = %w[CHIBURU_COMPACT_SUBSTITUTION CHIBURU_DATE_TRIAL CHIBURU_DATE_TRIAL_DIR
                           CHIBURU_REGEXP_BULK CHIBURU_REGEXP_NODE CHIBURU_URI_HOST CHIBURU_RETURNING_STRING
                           CHIBURU_VM_TIME_FORMAT CHIBURU_VM_EXPERIMENTS CHIBURU_STATIC_DIAGNOSTICS
                           CHIBURU_STATIC_PURE_SUMMARIES CHIBURU_STATIC_MEMO_SUMMARIES CHIBURU_STATIC_VERBOSE CHIBURU_STATIC_LOG_INTERVAL
                           CHIBURU_STATIC_SHARE_EXCEPTION_ARGUMENTS CHIBURU_STATIC_SHARE_FRAME_FILES CHIBURU_JS_STRINGS CHIBURU_REQUEST_GC
                           CHIBURU_STATIC_INLINE_INITIAL_ARRAYS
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
    class UnprovenPredicate < CommandFailed; end

    class LoadRequested < CommandFailed; end

    def self.digest(path)
      # Recheck the compiler and inputs even in a long-lived editor.
      # Use the accelerated implementation when the host provides it.
      @file_digest ||= if ENV['CHIBURU_EDIT_SESSION']
        begin
          require 'openssl'
          OpenSSL::Digest::SHA256
        rescue LoadError
          Digest::SHA256
        end
      else
        Digest::SHA256
      end
      @file_digest.file(path).hexdigest
    end

    def self.run(command, log, root:, environment: {}, on_load: nil, worker: nil, &stage)
      if command.first.is_a?(Hash)
        environment = environment.merge(command.first)
        command = command.drop(1)
      end
      request = nil
      status = File.open(log, 'w') do |file|
        Open3.popen2e(environment, *command, chdir: root) do |input, output, wait|
          input.close unless stage
          output.each_line do |line|
            if worker && line.start_with?('[chiburu.edit] ')
              file.flush
              worker.checkpoint(input, line)
              next
            elsif stage && line.start_with?('[chiburu.load] ')
              request = JSON.parse(line.delete_prefix('[chiburu.load] '))
              raise "unexpected load request" unless on_load
              input.puts(on_load.call(request))
              input.flush
              next
            elsif stage && line.start_with?('[chiburu.stage] ')
              query = JSON.parse(line.delete_prefix('[chiburu.stage] '))
              response = stage.call(query)
              input.puts JSON.generate(response)
              input.flush
              next
            end
            file.puts(line)
            warn(line) if line.start_with?('[chiburu.static] ')
          end
          wait.value
        end
      end
      raise LoadRequested.new(log, status) if status.exitstatus == 4 && request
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

    # Migrations belong to the trusted application source tree. Each binding
    # gets its own in-memory SQLite database, without a connection to D1.
    def self.row_contracts(bindings, prepared, root, pools: nil)
      return if bindings.nil?
      raise ArgumentError, 'd1_migrations must map binding names to directories' unless bindings.is_a?(Hash)
      files = bindings.transform_values do |path|
        raise ArgumentError, 'invalid D1 migration directory' unless path.is_a?(String) && !path.empty?
        paths = Dir.glob('*.sql', base: File.expand_path(path, root)).sort
        raise ArgumentError, "no D1 migrations in #{path}" if paths.empty?
        paths.map { |name| File.expand_path(File.join(path, name), root) }
      end
      command = [ENV.fetch('NODE', 'node'), File.join(ROOT, 'build/d1_columns.mjs'), prepared]
      # The column analyzer only reads literal pools. A resumed compilation
      # already has the complete, ordered pools for this exact revision.
      command << '--pools' if pools
      input = pools ? [files, pools] : files
      output, error, status = Open3.capture3(*command, stdin_data: JSON.generate(input), chdir: root)
      raise "D1 column analysis failed: #{error}" unless status.success?
      output unless output == '[]'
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

    # Each Binaryen output is decoded once. Keep the winning compiler
    # process alive across selection, inlining and final layout.
    class OptimizerTrial
      def initialize(compiler, input, root:, request_gc:)
        @log = "#{input}.trial.log"
        env = {'CHIBURU_REQUEST_GC' => request_gc ? '1' : '0'}
        @pipe = IO.popen(env, [compiler, '--optimizer-trial', input], 'r+', chdir: root, err: @log)
      end

      def step(operation, output)
        @pipe.puts(JSON.generate([operation, output]))
        @pipe.flush
        line = @pipe.gets
        raise CommandFailed.new(@log, nil) unless line
        JSON.parse(line, max_nesting: false)
      rescue Errno::EPIPE
        raise CommandFailed.new(@log, nil)
      end

      def close
        @pipe.close unless @pipe.closed?
      end
    end

    # Reference types suffice for the table and externref operands. The
    # optimizer trial restores the two non-null JS builtin return types.
    def self.string_features
      ENV['CHIBURU_JS_STRINGS'] == '0' ? [] : %w[--enable-reference-types]
    end

    def self.compact_after_inlining(compiler, optimizer, input, trial, directory, node:, root:, environment:, request_gc:,
                                    flags: LATE_INLINE_FLAGS, rounds: LATE_INLINE_ROUNDS, fallback_flags: nil)
      validator = File.join(__dir__, 'native_static_optimizer_validation.mjs')
      reports = []
      rounds.times do |index|
        round = index + 1
        inlined = File.join(directory, "late-#{round}-inlined.wasm")
        candidate = File.join(directory, "late-#{round}.wasm")
        attempt = nil
        begin
          run([optimizer, input, *flags, *string_features, '-o', inlined],
              File.join(directory, "late-#{round}-inline.log"), root: root, environment: environment)
          # Inlining can grow the intermediate Wasm while exposing code that Chiburu can share.
          attempt = OptimizerTrial.new(compiler, inlined, root: root, request_gc: request_gc)
          summary = attempt.step('compact', candidate)
          accepted = File.size(candidate) < File.size(input)
          if accepted
            run([node, validator, input, candidate], File.join(directory, "late-#{round}-validation.log"), root: root)
          end
          reports << summary.merge('accepted' => accepted, 'previous_bytes' => File.size(input), 'flags' => flags)
          if accepted
            trial.close
            trial = attempt
            attempt = nil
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
        ensure
          attempt&.close
        end
      end
      [input, trial, reports]
    rescue StandardError
      trial.close
      raise
    end

    def self.install(root:, directory:, prepared:, core:, provider_sources: [], upstream: nil)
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
      # VM operations can share the caller's linear memory. Native releases
      # use an isolated GC activation even when JS strings are disabled.
      vm_build = vm_experiments || Rake.application.top_level_tasks.include?('static:entry-dispatch')
      request_storage = ENV.fetch('CHIBURU_REQUEST_GC', vm_build ? '0' : '1')
      raise 'CHIBURU_REQUEST_GC must be 0 or 1' unless %w[0 1].include?(request_storage)
      check_vm_policy = lambda do |proof|
        next if vm_experiments
        if proof['returning_string'] || proof['vm_time_format'] ||
           (proof.fetch('runtime_dynamic_imports').positive? && proof['request_dependent_dispatch'] != true)
          raise 'VM operations require a request-dependent method selector'
        end
      end

      artifacts_valid = lambda do |proof|
        hashes = proof.fetch('release_artifacts', {})
        %w[app.checked.wasm app.global-layout.json app.compaction.json].all? do |file|
          path = File.join(compiled, file)
          File.file?(path) && hashes[file] == digest(path)
        end
      end

      desc 'Select a Rust compiler backend for the initialized program'
      task 'static:compile' => [prepared, baseline, compiler] do
        options = JSON.parse(ENV.fetch('CHIBURU_BUILD_OPTIONS', '{}'))
        pools = upstream&.edits&.checkpoints&.literal_pools
        contracts = row_contracts(options['d1_migrations'], prepared, ROOT, pools: pools)
        specs = options.fetch('host_services', [])
        services = ExternalServices.application(specs)
        settings = COMPILER_SETTINGS.to_h { |key| [key, ENV[key]] }
        unless vm_experiments
          settings['CHIBURU_RETURNING_STRING'] = nil
          settings['CHIBURU_VM_TIME_FORMAT'] = nil
        end
        settings['CHIBURU_STATIC_SHARE_EXCEPTION_ARGUMENTS'] ||= '1'
        settings['CHIBURU_STATIC_SHARE_FRAME_FILES'] ||= '1'
        settings['CHIBURU_JS_STRINGS'] ||= '1'
        settings['CHIBURU_REQUEST_GC'] = request_storage
        settings['CHIBURU_STATIC_VERBOSE'] ||= ENV['STATIC_VERBOSE']
        # Resolve the Node binary just as the compiler does for source Regexp queries.
        settings['CHIBURU_REGEXP_NODE'] ||= ENV['NODE'] || ENV.fetch('PATH', '').split(File::PATH_SEPARATOR)
          .map { |dir| File.expand_path('node', dir) }.find { |path| File.executable?(path) }
        generated = File.join(ROOT, 'compiler/ruby/capture/generated_source.rb')
        settings['CHIBURU_GENERATED_RUBY'] = RbConfig.ruby
        settings['CHIBURU_GENERATED_SOURCE'] = generated
        settings['CHIBURU_STAGE_CALLS'] = upstream && '1'
        settings['CHIBURU_RESUME_CAPTURE'] = upstream && '1'
        direct_release = optimizer_identity(root).nil?
        identity = {'prepared' => digest(prepared), 'baseline' => digest(baseline), 'compiler' => digest(compiler),
                    'settings' => settings, 'release_global_markers' => true, 'direct_release' => direct_release}
        helpers = %w[generated_source staged_call staged_runtime native_rite native_rite_runtime native_source load_dependencies].map do |name|
          File.join(ROOT, "compiler/ruby/capture/#{name}.rb")
        end
        identity['generated_source'] = [*helpers, *%w[rite_lite opcodes defined_constant_lowering].map { |name|
          File.join(ROOT, "compiler/ruby/chiburu/lib/#{name}.rb")
        }].map { |file| digest(file) }
        partitions = ENV.fetch('CHIBURU_GRAPH_PARTITIONS', '1')
        raise 'CHIBURU_GRAPH_PARTITIONS must be 0 or 1' unless %w[0 1].include?(partitions)
        identity['graph_partitions'] = partitions
        encoded_services = JSON.generate(services) unless services.empty?
        identity['row_contracts_sha256'] = Digest::SHA256.hexdigest(contracts) if contracts
        identity['external_operations_sha256'] = Digest::SHA256.hexdigest(encoded_services) if encoded_services
        stamp = File.join(compiled, 'identity.json')
        fingerprint = lambda do |paths|
          paths.uniq.sort.to_h { |path| [path, File.file?(path) ? digest(path) : nil] }
        end
        previous = File.file?(stamp) ? read_json(stamp) : {}
        identity['staged_files'] = fingerprint.call(previous.fetch('staged_files', {}).keys)
        # Cache the observed predicate, not file contents. In particular,
        # an absent path and an empty directory have different semantics.
        if upstream
          identity['file_predicates'] = previous.fetch('file_predicates', []).map do |op, path, _|
            [op, path, upstream.file_predicate(op, path)]
          end
        end
        files = %w[application.wasm manifest.json]
        saved = File.join(compiled, 'external-operations.json')
        catalog_matches = encoded_services ? File.file?(saved) && File.read(saved) == encoded_services : !File.exist?(saved)
        if !upstream&.edits && !ENV['CHIBURU_NATIVE_ANALYSIS_PROFILE'] && previous == identity && catalog_matches && files.all? { |name| File.file?(File.join(compiled, name)) }
          cached = read_json(manifest)
          if (!direct_release || artifacts_valid.call(cached)) && cached['wasm_sha256'] == digest(File.join(compiled, 'application.wasm')) &&
             ((cached['execution_backend'] == 'static-aot' && cached['schema'] != 'returning-operation-aot-v1') ||
              File.file?(File.join(compiled, 'app.mjs')))
            check_vm_policy.call(cached)
            next
          end
        end
        Dir.mktmpdir('.compile-', static) do |temp|
          output = File.join(temp, 'compiled')
          catalog = File.join(temp, 'external-operations.json') if encoded_services
          File.write(catalog, encoded_services) if catalog
          rows = File.join(temp, 'row-contracts.json') if contracts
          File.write(rows, contracts) if rows
          command = [settings.merge('CHIBURU_EXTERNAL_OPERATIONS' => catalog, 'CHIBURU_ROW_CONTRACTS' => rows), compiler, '--auto',
                     direct_release ? '--static-release' : '--release-global-markers']
          command << '--no-graph-partitions' if partitions == '0'
          log = File.join(static, 'compile.log')
          # A template edit invalidates generated bodies but leaves the linked
          # image intact. Its discovery inputs still use the same record IDs.
          saved_hints = File.join(compiled, 'load-hints.json')
          hints = File.join(temp, 'load-hints.json')
          if upstream && previous.except('staged_files') == identity.except('staged_files') && File.file?(saved_hints)
            FileUtils.cp(saved_hints, hints)
          end
          command.first['CHIBURU_LOAD_HINTS'] = hints if upstream
          requested = {}
          dependencies = []
          predicates = []
          on_load = lambda do |message|
            request = message.fetch('load')
            raise "autoload did not resolve #{request.inspect}" if requested[request]
            requested[request] = true
            discovery = upstream.resume_capture(request, message.fetch('discovery'))
            File.write(hints, JSON.generate(discovery))
            identity['prepared'] = digest(prepared)
            updated = row_contracts(options['d1_migrations'], prepared, ROOT)
            # Row contracts are process-wide. Never replay a body compiled
            # against different host column types.
            next 'resume' if updated == contracts
            contracts = updated
            if contracts
              rows ||= File.join(temp, 'row-contracts.json')
              File.write(rows, contracts)
              command.first['CHIBURU_ROW_CONTRACTS'] = rows
              identity['row_contracts_sha256'] = Digest::SHA256.hexdigest(contracts)
            else
              command.first['CHIBURU_ROW_CONTRACTS'] = nil
              identity.delete('row_contracts_sha256')
            end
            'restart'
          end
          begin
            edits = upstream&.edits
            stage = lambda do |query|
              result = upstream.stage_call(query)
              if query.key?('path_operation') && result.key?('value')
                predicates << [query.fetch('path_operation'), query.fetch('arguments').first, result.fetch('value')]
              end
              dependencies.concat(result.fetch('files', [])) if result
              result
            end
            if edits&.revision
              raise EditWorker::Replay unless identity.except('prepared') == previous.except('prepared')
              worker_result = edits.worker.resume(output, identity, edits.revision)
              dependencies.concat(identity.fetch('staged_files').keys)
              predicates.concat(identity.fetch('file_predicates'))
            elsif edits&.start_worker?
              command.first['CHIBURU_EDIT_WORKER'] = '1'
              edits.worker.start do
                run(command + [prepared, baseline, output], log, root: root, on_load: on_load,
                    worker: edits.worker, &stage)
              end
            else
              run(command + [prepared, baseline, output], log, root: root, on_load: on_load, &stage)
            end
            edits&.checkpoints&.complete!
            identity['staged_files'] = fingerprint.call(dependencies)
            identity['file_predicates'] = predicates.uniq if upstream
            if edits&.revision
              edits.worker.remember_revision(output, identity, edits.revision) if worker_result == :generated
            elsif edits&.start_worker?
              edits.worker.remember(output, identity)
            end
          rescue LoadRequested
            retry
          rescue CommandFailed => error
            if upstream&.edits && ENV['CHIBURU_EDIT_REGIONS'] != '0' &&
               File.foreach(log).any? { |line| line.include?('edit predicate requires ') }
              raise UnprovenPredicate.new(log, error.status)
            end
            if command.first['CHIBURU_ROW_CONTRACTS'] && File.read(log).include?('row contract requires read-only projection')
              command.first['CHIBURU_ROW_CONTRACTS'] = nil
              warn 'Using general Host rows because projection could not prove read-only access'
              retry
            end
            # Show the compiler's terminal diagnostic after any row replay.
            # Keep verbose analysis events and successful fallbacks quiet.
            unless error.status.exitstatus == 3 && request_storage == '0'
              diagnostic = File.foreach(log).drop_while { |line| !line.start_with?('static AOT: ') }
              warn diagnostic.join unless diagnostic.empty?
            end
            # Exit 3 from --auto signals that a split would have unverified effects.
            raise EntryVmRequired.new(log, error.status) if error.status.exitstatus == 3
            raise
          end
          proof = read_json(File.join(output, 'manifest.json'))
          check_vm_policy.call(proof)
          raise 'compiler inputs changed during compilation' unless proof.fetch('prepared_sha256') == identity.fetch('prepared') &&
            digest(prepared) == identity.fetch('prepared') && digest(compiler) == identity.fetch('compiler') &&
            digest(baseline) == identity.fetch('baseline') &&
            proof['wasm_sha256'] == digest(File.join(output, 'application.wasm'))
          File.rename(hints, File.join(output, 'load-hints.json')) if File.file?(hints)
          File.rename(catalog, File.join(output, 'external-operations.json')) if catalog
          File.rename(rows, File.join(output, 'row-contracts.json')) if command.first['CHIBURU_ROW_CONTRACTS']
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
          run([assembler, '--enable-annotations', '--enable-extended-const', File.join(output, 'full.wat'), '-o', File.join(output, 'full.wasm')],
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
        raise 'request GC requires static AOT' if !static_aot && ENV['CHIBURU_REQUEST_GC'] == '1'
        request_gc = static_aot && request_storage == '1'
        verification = request_gc ? '--request-gc' : '--sealed'
        optimizer, optimizer_env = optimizer_identity(root)
        unless optimizer
          raise 'invalid native release artifacts' unless artifacts_valid.call(proof)
          selected_wasm = File.join(compiled, 'app.checked.wasm')
          # static:edit always packages this exact file. The packager checks
          # both interfaces and measures the same validated module.
          next if upstream&.edits && request_gc
          run([node, validator, wasm, selected_wasm, verification], File.join(static, 'optimize-validation.log'), root: root)
          run([node, measure, selected_wasm, File.join(compiled, 'app.size.json')], File.join(static, 'size.log'), root: root)
          next
        end

        optimizer_stamp = File.join(compiled, 'optimizer.json')
        compaction_report = File.join(compiled, 'app.compaction.json')
        profiles = if static_aot
                     OPT_PROFILES.transform_values do |flags|
                       flags.reject { |flag| flag.start_with?('--always-inline-max-function-size=') } + [STATIC_SMALL_INLINE] + string_features
                     end
                   else
                     OPT_PROFILES
                   end
        workers = ENV.key?('BINARYEN_CORES') ? 1 : [Etc.nprocessors / 2, 1].max
        if workers > 1
          optimizer_env = optimizer_env.merge('BINARYEN_CORES' => '2')
        end
        identity = {'input_sha256' => digest(wasm), 'optimizer' => optimizer,
                    'share_frame_files' => ENV.fetch('CHIBURU_STATIC_SHARE_FRAME_FILES', '1'),
                    'binaryen_cores' => optimizer_env.fetch('BINARYEN_CORES', ENV['BINARYEN_CORES']),
                    'profiles' => profiles, 'compactor_sha256' => digest(compiler),
                    'native_candidate' => static_aot, 'request_gc' => request_gc,
                    'final_inline_calls' => static_aot ? 'size_nonincreasing' : false,
                    'late_inlining' => static_aot ? [LATE_INLINE_FLAGS, LATE_INLINE_ROUNDS] : nil,
                    'late_function_sharing' => static_aot ?
                      [LATE_FUNCTION_SHARING_FLAGS, LATE_SINGLE_CALLER_FLAGS, LATE_FUNCTION_SHARING_ROUNDS] : nil,
                    'compaction_stop' => COMPACTION_STOP,
                    'validator' => digest(validator)}
        stamp = File.file?(optimizer_stamp) ? read_json(optimizer_stamp) : {}
        sealed = File.join(compiled, 'app.checked.wasm')
        valid = File.file?(sealed) && File.file?(global_layout) &&
          stamp['sealed_sha256'] == digest(sealed) && stamp['layout_sha256'] == digest(global_layout) &&
          File.file?(optimized) && File.file?(compaction_report) && stamp['identity'] == identity &&
          stamp['wasm_sha256'] == digest(optimized) && stamp['report_sha256'] == digest(compaction_report)
        unless valid
          Dir.mktmpdir('.optimize-', static) do |temp|
            candidates = profiles.to_a
            candidates.unshift(['native', nil]) if static_aot
            trials = candidates.map { |name, flags| [name, flags, wasm] }
            sessions = Queue.new
            trial = nil
            outcomes = run_optimizer_trials(trials, workers) do |name, flags, input|
              path = File.join(temp, name)
              Dir.mkdir(path)
              binaryen = File.join(path, 'binaryen.wasm')
              candidate = File.join(path, 'app.wasm')
              session = nil
              begin
                if flags
                  run([optimizer.fetch('executable'), input, *flags, '-o', binaryen],
                      File.join(static, "optimize-#{name}.log"), root: root, environment: optimizer_env)
                end
                session = OptimizerTrial.new(compiler, flags ? binaryen : input, root: root, request_gc: request_gc)
                sessions << session
                summary = session.step('compact', candidate)
                run([node, validator, wasm, candidate],
                    File.join(static, "optimize-validation-#{name}.log"), root: root)
              rescue CommandFailed => error
                raise unless flags && (static_aot || name != 'default')
                next [name, {'error' => error.message}, nil, nil]
              end
              outcome = {'compacted_bytes' => File.size(candidate)}
              outcome['binaryen_bytes'] = File.size(binaryen) if flags
              outcome['rounds'] = summary.fetch('rounds').size
              [name, outcome, candidate, summary, session]
            end
            results = outcomes.to_h { |name, outcome, _, _| [name, outcome] }
            name, _, candidate, details, trial = outcomes.select { |_, _, path, _| path }
                                                .min_by { |_, outcome, _, _| outcome.fetch('compacted_bytes') }
            until sessions.empty?
              session = sessions.pop
              session.close unless session.equal?(trial)
            end
            report = File.join(temp, 'compaction.json')
            if static_aot
              # The size passes can create new helpers after Binaryen runs.
              # Inline private calls once outlining is complete.
              final = File.join(temp, 'inlined.wasm')
              details['final_inlining'] = trial.step('inline', final)
              run([node, validator, candidate, final], File.join(static, 'inline-validation.log'), root: root)
              candidate = final
              candidate, trial, details['late_inlining'] = compact_after_inlining(
                compiler, optimizer.fetch('executable'), candidate, trial, temp,
                node: node, root: root, environment: optimizer_env, request_gc: request_gc,
              )
              sharing = File.join(temp, 'similar-functions')
              Dir.mkdir(sharing)
              candidate, trial, details['late_function_sharing'] = compact_after_inlining(
                compiler, optimizer.fetch('executable'), candidate, trial, sharing,
                node: node, root: root, environment: optimizer_env, request_gc: request_gc,
                flags: LATE_FUNCTION_SHARING_FLAGS, rounds: LATE_FUNCTION_SHARING_ROUNDS,
                fallback_flags: LATE_SINGLE_CALLER_FLAGS,
              )
              details['output_bytes'] = File.size(candidate)
            end
            checked = File.join(temp, 'checked.wasm')
            layout = File.join(temp, 'global-layout.json')
            result = trial.step(static_aot ? 'finish' : 'seal', checked)
            run([node, validator, candidate, checked, verification], File.join(static, 'sealed-validation.log'), root: root)
            File.write(layout, JSON.generate(result.fetch('layout')) + "\n")
            details['finalization'] = result.fetch('report')
            File.write(report, JSON.generate(details.merge(
              'selected_profile' => name, 'optimizer_profiles' => results,
            )))
            next_stamp = File.join(temp, 'optimizer.json')
            File.write(next_stamp, JSON.generate('identity' => identity, 'wasm_sha256' => digest(candidate),
                                                'report_sha256' => digest(report),
                                                'sealed_sha256' => digest(checked), 'layout_sha256' => digest(layout)))
            %w[optimize optimize-validation].each do |prefix|
              log = File.join(static, "#{prefix}-#{name}.log")
              FileUtils.cp(log, File.join(static, "#{prefix}.log")) if File.file?(log)
            end
            File.rename(candidate, optimized)
            File.rename(report, compaction_report)
            File.rename(checked, sealed)
            File.rename(layout, global_layout)
            File.rename(next_stamp, optimizer_stamp)
          ensure
            trial&.close
            sessions.pop.close until sessions.empty?
          end
        end
        run([node, measure, sealed, File.join(compiled, 'app.size.json')], File.join(static, 'size.log'), root: root)
        selected_wasm = sealed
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
          upstream.edits.finish(output) if upstream&.edits
          publish(output, File.join(static, name))
        end
      end

      # Bundler may change RUBYOPT, PATH and BUNDLE_GEMFILE in the live
      # process. A fresh capture must start with the caller's environment.
      initial_environment = ENV.to_h if upstream&.edits
      desc 'Build an editable Rack app and refresh on each line of stdin'
      task 'static:edit' do
        raise 'static:edit requires APP and an isolated build' unless upstream&.edits
        if vm_experiments || request_storage != '1' || ENV.fetch('CHIBURU_JS_STRINGS', '1') != '1'
          raise 'static:edit requires static AOT, request GC and JS string builtins'
        end
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        restart = lambda do |env = initial_environment|
          exec(env, RbConfig.ruby, $0, 'static:edit', unsetenv_others: true)
        end
        compile = lambda do
          Rake::Task['static:release'].invoke
        rescue UnprovenPredicate, EditPredicates::OutsideDomain
          # The RITE selector alone does not establish operand types.
          warn 'Cannot isolate comparison, retrying with ordinary Ruby dispatch'
          restart.call(initial_environment.merge('CHIBURU_EDIT_REGIONS' => '0'))
        end
        begin
          compile.call
        rescue EditCheckpoints::Invalid
          warn 'chiburu.edit rebuild (inputs changed during capture)'
          restart.call
        end
        warn "chiburu.edit ready #{Process.clock_gettime(Process::CLOCK_MONOTONIC) - started}s"
        while STDIN.gets
          started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          begin
            result = upstream.edits.refresh
            if [:resumed, :reanalyze].include?(result)
              begin
                %w[compile provider measure build release].each { |t| Rake::Task["static:#{t}"].reenable }
                compile.call
              rescue EditWorker::Replay
                result = upstream.edits.replay
                retry
              end
            end
          rescue EditPredicates::OutsideDomain
            warn 'chiburu.edit rebuild (integer operation may overflow)'
            restart.call(initial_environment.merge('CHIBURU_EDIT_REGIONS' => '0'))
          rescue EditSession::SyntaxFailure => error
            warn error.message
            result = :invalid
          rescue EditCheckpoints::Invalid
            result = :rebuild
          end
          warn "chiburu.edit #{result} #{Process.clock_gettime(Process::CLOCK_MONOTONIC) - started}s"
          restart.call if result == :rebuild
        end
        upstream.edits.worker.close
      end

      desc 'Package the selected Rack release'
      task 'static:release' do
        begin
          Rake::Task['static:compile'].invoke
        rescue EntryVmRequired
          raise if ENV['CHIBURU_REQUEST_GC'] == '1'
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
