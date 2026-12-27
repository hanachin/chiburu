# frozen_string_literal: true

require 'json'
require 'minitest/autorun'
require 'open3'
require 'tmpdir'
require_relative '../validation/static_rack_checks'

class AnalysisDiagnosticsTest < Minitest::Test
  def test_separating_returns_can_resolve_a_refusal
    Dir.mktmpdir('analysis-recovery-') do |dir|
      profile = File.join(dir, 'analysis.json')
      # Joining both returns loses the exact String needed by to_sym.
      body = <<~'APP'
        def make(text)
          text.dup
        end
        def choose(flag)
          return make('set'.b) if flag
          return make('none')
        end
        def call(env)
          value = choose(env['HTTP_X_SHIFT'])
          [200, {}, [value.to_sym.to_s]]
        end
      APP
      StaticRackChecks.compare('admission-recovery', [['/', ''], ['/', '', 'set']],
                               oracle: :cruby, body: body, release_adapter: true,
                               environment: {'CHIBURU_NATIVE_ANALYSIS_PROFILE' => profile}) do |manifest|
        assert manifest.dig('native_admission', 'extended_continuation_join', 'replayed_separate_paths')
        refute manifest.key?('refusals')
      end
      report = JSON.parse(File.read(profile))
      refused, admitted = report.fetch('passes')
      assert_equal 'to_sym', report.dig('refusals', 0, 'site', 'call', 'selector')
      assert_equal true, refused.dig('policy', 'extended_continuation_join')
      assert_equal false, admitted.dig('policy', 'extended_continuation_join')
      assert_equal 'fixed_point', refused.dig('retry_result', 'outcome')
      assert_equal admitted.fetch('visits'), refused.dig('retry_result', 'instruction_visits')
    end
  end

  def test_ruby_call_and_replay_cost_survive_a_failed_build
    Dir.mktmpdir('analysis-diagnostic-') do |dir|
      source = File.join(dir, 'app.rb')
      profile = File.join(dir, 'analysis.json')
      build = File.join(dir, 'build')
      File.write(source, <<~'APP')
        require 'json'
        class Reject
          def call(env)
            value = JSON.parse(env['QUERY_STRING'])
            [200, {}, [show(value)]]
          end
          def show(value)
            value.inspect
          end
        end
        Chiburu.run(Reject.new)
      APP
      environment = {'APP' => source, 'BUILD_DIR' => build, 'PREPARED' => nil,
                     'CHIBURU_NATIVE_ANALYSIS_PROFILE' => profile, 'RUBY_BOX' => '1',
                     'CHIBURU_REQUEST_GC' => '1', 'CHIBURU_VM_EXPERIMENTS' => '0'}
      output, status = Open3.capture2e(environment, 'rake', 'static:release', chdir: File.expand_path('..', __dir__))
      refute status.success?, output
      assert_includes output, 'Integer#inspect()'
      assert_includes output, 'app.rb:8 in Reject#show'
      assert_includes output, 'app.rb:5 in Reject#call'
      refute File.exist?(File.join(build, 'static/release/app.wasm'))

      report = JSON.parse(File.read(profile))
      group = report.fetch('refusals').first
      site = group.fetch('site')
      assert_equal %w[Reject#show Reject#call], site.fetch('frames').map { |frame| frame.fetch('method') }
      assert_equal 'inspect', site.dig('call', 'selector')
      attempts = report.fetch('passes').select { |row| row['refusal_id'] == group.fetch('id') }
      assert_equal [true, false], attempts.map { |row| row.dig('policy', 'string_retags') }
      assert_equal [1, 2], attempts.map { |row| row.fetch('attempt') }
      assert_equal 'same_refusal', attempts.first.dig('retry_result', 'outcome')
      assert_equal attempts.last.fetch('visits'), attempts.first.dig('retry_result', 'instruction_visits')
      assert_equal attempts.length, group.fetch('count')
      assert_equal attempts.sum { |row| row.fetch('visits') }, group.fetch('instruction_visits')
      assert_equal attempts.last.fetch('visits'), group.fetch('repeated_instruction_visits')
    end
  end
end
