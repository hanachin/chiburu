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

  def test_trial_reports_a_failed_compiler
    Dir.mktmpdir do |root|
      trial = PIPELINE::OptimizerTrial.new('/bin/false', File.join(root, 'input'), root: root, request_gc: true)
      assert_raises(PIPELINE::CommandFailed) { trial.step('compact', File.join(root, 'output')) }
    ensure
      trial&.close
    end
  end

  def test_rake_selection_identity_and_replacement
    Dir.mktmpdir do |root|
      old_env = ENV.to_h
      old_app = Rake.application
      begin
        Rake.application = Rake::Application.new
        ENV.delete('WASM_OPT')
        ENV.delete('CHIBURU_REQUEST_GC')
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
        steps = []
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
        native = lambda do |manifest, body|
          manifest['release_artifacts'] = {
            'app.checked.wasm' => body, 'app.global-layout.json' => '{}', 'app.compaction.json' => '{}'
          }.to_h do |name, contents|
            path = File.join(compiled, name)
            File.binwrite(path, contents)
            [name, PIPELINE.digest(path)]
          end
          File.write(File.join(compiled, 'manifest.json'), JSON.generate(manifest))
        end
        original_trial = PIPELINE::OptimizerTrial.method(:new)
        PIPELINE::OptimizerTrial.define_singleton_method(:new) do |_compiler, source, root:, request_gc:|
          bytes = File.binread(source)
          session = Object.new
          session.define_singleton_method(:close) {}
          session.define_singleton_method(:step) do |step, path|
            steps << [session, step]
            case step
            when 'compact'
              length = bytes.size
              bytes = bytes == 'native' && native_result ? native_result : bytes.sub(/-merge-before-compaction\z/, '-shared')
              File.binwrite(path, bytes)
              {'input_bytes' => length, 'output_bytes' => bytes.size, 'stages' => [], 'rounds' => []}
            when 'inline'
              accepted = inline_result.size <= bytes.size
              bytes = inline_result if accepted
              File.binwrite(path, bytes)
              {'output_bytes' => inline_result.size, 'accepted' => accepted}
            when 'seal', 'finish'
              raise 'wrong optimizer request storage' unless request_gc == (step == 'finish')
              raise PIPELINE::CommandFailed.new(path, nil) if reject_globals
              File.binwrite(path, bytes)
              {'layout' => {'mutable_globals' => %w[heap used], 'wasm_sha256' => PIPELINE.digest(path)}, 'report' => {}}
            else
              raise step
            end
          end
          session
        end
        original_run = PIPELINE.method(:run)
        PIPELINE.define_singleton_method(:run, &fake_run)
        begin
          native.call({'runtime_dynamic_imports' => 0}, 'native')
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
          native.call({'runtime_dynamic_imports' => 0}, 'native')
          assert_equal 'native', invoke.call
          ENV['WASM_OPT'] = bundled
          assert_equal 'native-stand-in', invoke.call
          assert_equal 'native-stand-in', File.read(File.join(compiled, 'app.size.json'))
          assert_equal 'seal', steps.last.last
          count = steps.size
          assert_equal 'native-stand-in', invoke.call
          assert_equal count, steps.size
          File.binwrite(File.join(compiled, 'app.checked.wasm'), 'tampered')
          reject_globals = true
          assert_raises(PIPELINE::CommandFailed) { invoke.call }
          assert_equal 'native-stand-in', File.read(File.join(directory, 'static/release/app.wasm'))
          reject_globals = false
          ENV['WASM_OPT'] = bundled

          manifest = {'runtime_dynamic_imports' => 0}
          count = calls.count { |command, _| command[0] == bundled }
          ENV['CHIBURU_STATIC_SHARE_FRAME_FILES'] = '0'
          assert_equal 'native-stand-in', invoke.call
          assert_operator calls.count { |command, _| command[0] == bundled }, :>, count
          identity = JSON.parse(File.read(File.join(compiled, 'optimizer.json'))).fetch('identity')
          assert_equal '0', identity['share_frame_files']

          manifest['execution_backend'] = 'static-aot'
          File.write(File.join(compiled, 'manifest.json'), JSON.generate(manifest))
          inline_result = 'larger than the selected candidate'
          native_result = 'aot'
          ENV['WASM_OPT'] = ''
          assert_raises(RuntimeError) { invoke.call }
          native.call(manifest, 'aot')
          count = calls.size
          assert_equal 'aot', invoke.call
          refute calls.drop(count).any? { |command, _| command[1].start_with?('--') }
          File.binwrite(File.join(compiled, 'app.checked.wasm'), 'tampered')
          assert_raises(RuntimeError) { invoke.call }
          assert_equal 'aot', File.read(File.join(directory, 'static/release/app.wasm'))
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
          assert_equal 'finish', steps.last.last
          winning = steps.last.first
          assert_equal %w[compact finish], steps.select { |session, _| session == winning }.map(&:last)
        end
      ensure
        PIPELINE.define_singleton_method(:run, original_run) if original_run
        PIPELINE::OptimizerTrial.define_singleton_method(:new, original_trial) if original_trial
        ENV.replace(old_env)
        Rake.application = old_app
      end
    end
  end
end
