# frozen_string_literal: true
# Stand-in optimizer tests pipeline selection and caching, not Binaryen parity.
require 'minitest/autorun'
require 'tmpdir'
require 'fileutils'
require 'json'
require_relative '../build/native_static_pipeline'

class NativeStaticOptimizerTest < Minitest::Test
  PIPELINE = ChiburuBuild::NativeStaticPipeline

  def test_parallel_trials_finish_before_propagating_an_error
    completed = Queue.new
    error = assert_raises(RuntimeError) do
      PIPELINE.run_optimizer_trials(%w[first second], 2) do |trial|
        raise 'default failed' if trial == 'first'
        completed << trial
      end
    end
    assert_equal 'default failed', error.message
    assert_equal 'second', completed.pop(true)
    assert_equal %w[first second], PIPELINE.run_optimizer_trials(%w[first second], 2, &:to_s)
  end

  def test_compaction_keeps_shrinking_until_a_round_stalls
    Dir.mktmpdir do |root|
      input, output, log = %w[input.wasm output.wasm report.json].map { |name| File.join(root, name) }
      File.binwrite(input, '1234567')
      original_run = PIPELINE.method(:run)
      PIPELINE.define_singleton_method(:run) do |command, report, root:|
        source, target = command.last(2)
        bytes = File.binread(source)
        compacted = bytes.size > 3 ? bytes[0...-1] : 'xxx'
        File.binwrite(target, compacted)
        File.write(report, JSON.generate('input_bytes' => bytes.size, 'output_bytes' => compacted.size, 'stages' => []))
      end
      begin
        PIPELINE.compact('compiler', input, output, log, root: root)
        assert_equal '123', File.binread(output)
        report = JSON.parse(File.read(log))
        assert_equal [6, 5, 4, 3, 3], report.fetch('rounds').map { |round| round.fetch('output_bytes') }
        assert_equal 'no_size_reduction', report.fetch('termination')
      ensure
        PIPELINE.define_singleton_method(:run, original_run)
      end
    end
  end

  def test_rake_selection_identity_and_replacement
    Dir.mktmpdir do |root|
      old_env = ENV.to_h
      old_app = Rake.application
      begin
        Rake.application = Rake::Application.new
        ENV.delete('WASM_OPT')
        ENV.delete('CHIBURU_STATIC_SHARE_FRAME_FILES')
        %w[build toolchain/binaryen-108].each { |p| FileUtils.mkdir_p(File.join(root, p)) }
        prepared = File.join(root, 'prepared.json')
        compiler = File.join(root, 'compiler')
        [prepared, compiler, File.join(root, 'build/native-core-baseline.json')].each { |p| File.write(p, 'fixture') }
        ENV['CHIBURU_ANALYSIS'] = compiler
        directory = File.join(root, 'out')
        bundled = File.join(root, 'toolchain/binaryen-108/wasm-opt')
        library = File.join(File.dirname(bundled), 'libbinaryen.so')
        compiled = File.join(directory, 'static/compiled')
        FileUtils.mkdir_p(compiled)
        File.write(File.join(compiled, 'application.wasm'), 'native')
        File.write(File.join(compiled, 'manifest.json'), JSON.generate('runtime_dynamic_imports' => 0))
        PIPELINE.install(root: root, directory: directory, prepared: prepared, core: nil)
        Rake::Task['static:compile'].clear_actions
        calls = []
        reject_sharing = false
        reject_default = false
        reject_globals = false
        native_result = nil
        join_result = nil
        inline_result = nil
        late_result = nil
        shared_late_result = nil
        single_caller_result = nil
        reject_late = false
        fake_run = lambda do |command, _log, root:, environment: {}|
          calls << [command, environment]
          if command[0] == bundled
            suffix = '-stand-in'
            if command.include?('--inlining-optimizing')
              optimized = if command.include?('--one-caller-inline-max-function-size=256')
                            single_caller_result
                          elsif command.include?('--merge-similar-functions')
                            shared_late_result
                          else
                            late_result
                          end
              File.binwrite(command.last, optimized || File.binread(command[1]))
              next
            elsif command.include?('--merge-similar-functions')
              raise PIPELINE::CommandFailed.new(_log, nil) if reject_sharing
              suffix = '-merge-before-compaction'
            elsif reject_default
              raise PIPELINE::CommandFailed.new(_log, nil)
            end
            File.write(command.last, File.read(command[1]) + suffix)
          elsif command[1] == '--compact-wasm'
            input = File.binread(command[2])
            output = input == 'native' && native_result ? native_result : input.sub(/-merge-before-compaction\z/, '-shared')
            File.binwrite(command[3], output)
            File.write(_log, JSON.generate('input_bytes' => input.size, 'output_bytes' => output.size, 'stages' => []))
          elsif command[1] == '--inline-wasm-calls'
            File.binwrite(command[3], inline_result)
            File.write(_log, JSON.generate('output_bytes' => inline_result.bytesize))
          elsif %w[--coalesce-wasm-locals --compact-wasm-dispatch].include?(command[1])
            FileUtils.cp(command[2], command[3])
          elsif command[1] == '--compact-wasm-joins'
            File.binwrite(command[3], join_result || File.binread(command[2]))
          elsif command[1] == '--seal-release-globals'
            raise PIPELINE::CommandFailed.new(_log, nil) if reject_globals
            FileUtils.cp(command[2], command[3])
            File.write(_log, JSON.generate('mutable_globals' => %w[heap used],
                                           'wasm_sha256' => PIPELINE.digest(command[3])))
          elsif command[1].end_with?('native_static_release.mjs')
            FileUtils.mkdir_p(command[5])
            FileUtils.cp(command[4], File.join(command[5], 'app.wasm'))
          elsif command[1].end_with?('wasm_measure.mjs')
            File.write(command[3], File.read(command[2]))
          elsif command[1].end_with?('native_static_optimizer_validation.mjs') &&
                File.basename(command[3]).start_with?('late-') && reject_late
            raise PIPELINE::CommandFailed.new(_log, nil)
          end
        end
        invoke = lambda do
          %w[static:compile static:provider static:measure static:build static:release].each { |t| Rake::Task[t].reenable }
          Rake::Task['static:release'].invoke
          File.read(File.join(directory, 'static/release/app.wasm'))
        end
        original_run = PIPELINE.method(:run)
        PIPELINE.define_singleton_method(:run, &fake_run)
        begin
          assert_equal 'native', invoke.call
          File.write(bundled, "#!/bin/sh\necho stand-in-optimizer\n")
          File.chmod(0o755, bundled)
          File.write(library, 'library one')
          assert_equal 'native-shared', invoke.call
          report = JSON.parse(File.read(File.join(compiled, 'app.compaction.json')))
          assert_equal 'share_functions', report['selected_profile']
          profiles = report.fetch('optimizer_profiles')
          assert_operator profiles['share_functions']['binaryen_bytes'], :>, profiles['default']['binaryen_bytes']
          assert_operator profiles['share_functions']['compacted_bytes'], :<, profiles['default']['compacted_bytes']
          stamp = JSON.parse(File.read(File.join(compiled, 'optimizer.json')))['identity']['optimizer']
          assert_equal Digest::SHA256.file(bundled).hexdigest, stamp['sha256'][bundled]
          assert_equal Digest::SHA256.file(library).hexdigest, stamp['sha256'][library]
          assert_equal File.dirname(bundled), calls.find { |c, _| c[0] == bundled }[1]['LD_LIBRARY_PATH'].split(File::PATH_SEPARATOR).first
          count = calls.count { |c, _| c[0] == bundled }
          assert_equal PIPELINE::OPT_PROFILES.size, count
          invoke.call
          assert_equal count, calls.count { |c, _| c[0] == bundled }
          File.write(bundled, "#!/bin/sh\necho stand-in-optimizer\n# replacement\n")
          invoke.call
          assert_equal count * 2, calls.count { |c, _| c[0] == bundled }
          reject_sharing = true
          File.write(library, 'library two')
          assert_equal 'native-stand-in', invoke.call
          assert_equal count * 3, calls.count { |c, _| c[0] == bundled }
          report = JSON.parse(File.read(File.join(compiled, 'app.compaction.json')))
          assert_equal 'default', report['selected_profile']
          assert_match(/optimize-share_functions\.log\z/, report.dig('optimizer_profiles', 'share_functions', 'error'))
          ENV['WASM_OPT'] = ''
          assert_equal 'native', invoke.call
          coalesce = calls.reverse.find { |command, _| command[1] == '--coalesce-wasm-locals' }.first
          seal = calls.reverse.find { |command, _| command[1] == '--seal-release-globals' }.first
          assert_equal File.join(compiled, 'application.wasm'), coalesce[2]
          assert_equal coalesce[3], seal[2]
          ENV['WASM_OPT'] = bundled
          assert_equal 'native-stand-in', invoke.call
          assert_equal 'native-stand-in', File.read(File.join(compiled, 'app.size.json'))
          coalesce = calls.reverse.find { |command, _| command[1] == '--coalesce-wasm-locals' }.first
          seal = calls.reverse.find { |command, _| command[1] == '--seal-release-globals' }.first
          assert_equal File.join(compiled, 'app.optimized.wasm'), coalesce[2]
          assert_equal coalesce[3], seal[2]
          refute calls.any? { |command, _| command[1] == '--localize-release-globals' }

          reject_globals = true
          ENV['WASM_OPT'] = ''
          assert_raises(PIPELINE::CommandFailed) { invoke.call }
          assert_equal 'native-stand-in', File.read(File.join(directory, 'static/release/app.wasm'))
          reject_globals = false
          ENV['WASM_OPT'] = bundled

          module_candidate = File.join(compiled, PIPELINE::MODULE_SHARING_WASM)
          File.write(module_candidate, 'module')
          manifest = {'runtime_dynamic_imports' => 0, 'module_sharing_wasm_sha256' => PIPELINE.digest(module_candidate)}
          File.write(File.join(compiled, 'manifest.json'), JSON.generate(manifest))
          assert PIPELINE.valid_module_candidate?(compiled, manifest)
          File.write(module_candidate, 'm')
          refute PIPELINE.valid_module_candidate?(compiled, manifest)
          manifest['module_sharing_wasm_sha256'] = PIPELINE.digest(module_candidate)
          File.write(File.join(compiled, 'manifest.json'), JSON.generate(manifest))
          assert_equal 'm-stand-in', invoke.call
          report = JSON.parse(File.read(File.join(compiled, 'app.compaction.json')))
          assert_equal 'module_sharing-default', report['selected_profile']

          count = calls.count { |command, _| command[0] == bundled }
          ENV['CHIBURU_STATIC_SHARE_FRAME_FILES'] = '0'
          assert_equal 'm-stand-in', invoke.call
          assert_operator calls.count { |command, _| command[0] == bundled }, :>, count
          identity = JSON.parse(File.read(File.join(compiled, 'optimizer.json'))).fetch('identity')
          assert_equal '0', identity['share_frame_files']

          manifest['execution_backend'] = 'static-aot'
          File.write(module_candidate, 'module-native')
          manifest['module_sharing_wasm_sha256'] = PIPELINE.digest(module_candidate)
          File.write(File.join(compiled, 'manifest.json'), JSON.generate(manifest))
          inline_result = 'larger than the selected candidate'
          native_result = 'aot'
          ENV['WASM_OPT'] = ''
          assert_equal 'aot', invoke.call
          report = JSON.parse(File.read(File.join(compiled, 'app.compaction.json')))
          assert_equal 'native', report['selected_profile']
          assert_equal %w[native module_sharing-native], report.fetch('optimizer_profiles').keys
          assert calls.any? { |command, _| command[1] == '--compact-wasm' && command[2] == File.join(compiled, 'application.wasm') }
          assert_equal false, report.dig('final_inlining', 'accepted')
          join_result = 'j'
          assert_equal 'j', invoke.call
          join = calls.reverse.find { |command, _| command[1] == '--compact-wasm-joins' }.first
          assert calls.any? { |command, _| command[1].end_with?('native_static_optimizer_validation.mjs') &&
                              command[2..3] == join[2..3] }
          seal = calls.reverse.find { |command, _| command[1] == '--seal-release-globals' }.first
          assert_equal join[3], seal[2]
          join_result = 'oversized'
          assert_equal 'aot', invoke.call
          join_result = nil
          ENV['WASM_OPT'] = bundled
          reject_default = true
          File.write(library, 'library three')
          inline_result = 'ab'
          assert_equal 'ab', invoke.call
          report = JSON.parse(File.read(File.join(compiled, 'app.compaction.json')))
          assert_equal true, report.dig('final_inlining', 'accepted')
          assert_match(/optimize-default\.log\z/, report.dig('optimizer_profiles', 'default', 'error'))
          late_result = 'a'
          reject_late = true
          File.write(library, 'library four')
          assert_equal 'ab', invoke.call
          report = JSON.parse(File.read(File.join(compiled, 'app.compaction.json')))
          assert_equal false, report.dig('late_inlining', 0, 'accepted')
          reject_late = false
          File.write(library, 'library five')
          assert_equal 'a', invoke.call
          report = JSON.parse(File.read(File.join(compiled, 'app.compaction.json')))
          assert_equal [true, false], report.fetch('late_inlining').map { |round| round.fetch('accepted') }
          assert_equal [false, false], report.fetch('late_function_sharing').map { |round| round.fetch('accepted') }
          late_result = nil
          shared_late_result = 'a'
          File.write(library, 'library six')
          assert_equal 'a', invoke.call
          report = JSON.parse(File.read(File.join(compiled, 'app.compaction.json')))
          assert_equal [false], report.fetch('late_inlining').map { |round| round.fetch('accepted') }
          assert_equal [true, false, false], report.fetch('late_function_sharing').map { |round| round.fetch('accepted') }
          shared_late_result = nil
          single_caller_result = 'a'
          File.write(library, 'library seven')
          assert_equal 'a', invoke.call
          report = JSON.parse(File.read(File.join(compiled, 'app.compaction.json')))
          assert_equal [false, true, false], report.fetch('late_function_sharing').map { |round| round.fetch('accepted') }
          assert calls.any? { |command, _| command[1] == '--compact-wasm-dispatch' }
        end
      ensure
        PIPELINE.define_singleton_method(:run, original_run) if original_run
        ENV.replace(old_env)
        Rake.application = old_app
      end
    end
  end
end
