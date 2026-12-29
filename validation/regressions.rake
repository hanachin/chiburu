# frozen_string_literal: true

require_relative 'regression_suites'
require_relative 'static_core_checks'
require_relative 'static_core_profile_checks'
require_relative 'static_hash_checks'
require_relative 'static_string_checks'
require_relative 'static_mruby41_checks'
require_relative 'value_joins'

namespace :check do
  task :compiler do
    next if ENV['CHIBURU_ANALYSIS']

    sh ENV.fetch('CARGO', 'cargo'), 'build', '--release', '--locked', '--bin', 'chiburu-analysis'
    target = File.expand_path(ENV.fetch('CARGO_TARGET_DIR', 'target'), RackRelease::ROOT)
    ENV['CHIBURU_ANALYSIS'] = File.join(target, 'release', 'chiburu-analysis')
  end

  desc 'Compare incremental link, reanalysis and recapture results with expected Rack responses'
  task incremental: :compiler do
    sh ENV.fetch('RUBY', RbConfig.ruby), File.join(RackRelease::ROOT, 'tests', 'incremental_build_test.rb')
  end

  desc "Compile and invoke synchronous Ruby string exports"
  task string_export: :compiler do
    sh RbConfig.ruby, File.join(RackRelease::ROOT, "tests", "string_export_test.rb")
  end

  desc 'Check reachable constant reads and selected autoloads against the Wasm release'
  task autoload: :compiler do
    sh ENV.fetch('RUBY', RbConfig.ruby), File.join(RackRelease::ROOT, 'tests', 'autoload_reachability_test.rb')
  end

  desc 'Capture linked RITE in Ruby::Box and verify the resulting IR'
  task :native_rite do
    sh({'RUBY_BOX'=>'1'}, ENV.fetch('RUBY', RbConfig.ruby), File.join(RackRelease::ROOT, 'tests', 'native_rite_test.rb'))
  end

  desc "Check initialization and request-time extension adapters"
  task extension_adapters: :compiler do
    sh ENV.fetch("RUBY", RbConfig.ruby), File.join(RackRelease::ROOT, "tests", "extension_adapters_test.rb")
  end

  desc 'Check transpiled initialization file bodies'
  task :file_bodies do
    sh({'RUBY_BOX'=>'1'}, ENV.fetch('RUBY', RbConfig.ruby), File.join(RackRelease::ROOT, 'tests', 'file_bodies_test.rb'))
  end

  desc 'Run the Rust compiler regression tests'
  task :rust do
    sh ENV.fetch('CARGO', 'cargo'), 'test', '--locked', '--all-targets'
  end

  desc 'Compare core classes, Range and collections against Ruby'
  task core: :compiler do
    StaticCoreChecks.run
    StaticCoreProfileChecks.run
  end

  desc 'Compare runtime Hash operations against mruby'
  task hash: :compiler do
    StaticHashChecks.run
  end

  desc 'Compare mruby 4.1 language and String behavior against mruby and CRuby'
  task mruby41: :compiler do
    StaticMruby41Checks.run
  end

  desc 'Check both key types of the WIT JSON decoder on static Wasm'
  task json_symbol_keys: :compiler do
    source = File.join(__dir__, 'json-symbol-keys')
    Dir.mktmpdir('chiburu-json-symbol-keys') do |directory|
      {'1' => [], '0' => ['--byte-strings'], 'gc' => ['--gc']}.each do |setting, flags|
        release = RackRelease.build(File.join(source, 'app.rb'), File.join(directory, setting),
                                    environment: {'CHIBURU_JS_STRINGS' => setting == '0' ? '0' : '1',
                                                  'CHIBURU_REQUEST_GC' => setting == 'gc' ? nil : '0'})
        sh ENV.fetch('NODE', 'node'), File.join(source, 'check.mjs'), release, *flags
      end
    end
  end

  desc 'Compare String operations and encodings against mruby'
  task string: :compiler do
    StaticStringChecks.run
  end

  desc 'Check repeated analysis reports and guarded argument reuse'
  task method_reanalysis: :compiler do
    sh RbConfig.ruby, File.join(__dir__, 'method_reanalysis_checks.rb')
    sh RbConfig.ruby, File.join(__dir__, 'branch_reanalysis_checks.rb')
    sh RbConfig.ruby, File.join(__dir__, 'guarded_argument_checks.rb')
    sh RbConfig.ruby, File.join(__dir__, 'hash_callback_guard_checks.rb')
  end

  desc 'Specialize a shared native body while preserving caller Hash aliases'
  task native_call_specialization: :compiler do
    fixture = File.join(__dir__, 'native-call-specialization')
    Dir.mktmpdir('chiburu-native-call-specialization') do |directory|
      release = RackRelease.build(File.join(fixture, 'app.rb'), directory, environment: {
        'CHIBURU_PROJECTED_ARRAY_RESULTS' => 'late',
        'CHIBURU_NATIVE_CALL_SPECIALIZATION' => '1',
        'CHIBURU_STATIC_HASH_DIRECT_PAIRS' => '1',
        'WASM_OPT' => '0'
      })
      proof = JSON.parse(File.read(File.join(directory, 'static', 'compiled', 'manifest.json')))
      report = proof.fetch('emission_optimization').fetch('native_cfg')
      raise 'Expected both call sites to specialize' unless report.fetch('specialized_call_sites') == 2

      sh ENV.fetch('NODE', 'node'), File.join(fixture, 'check.mjs'), release
    end
  end

  desc 'Compare capture spans between finite Regexp affixes with CRuby'
  task regexp_affix_capture: :compiler do
    fixture = File.join(__dir__, 'regexp-affix-capture')
    Dir.mktmpdir('chiburu-regexp-affix') do |directory|
      expected, errors, status = Open3.capture3(RbConfig.ruby, File.join(fixture, 'expected.rb'))
      raise "#{expected}#{errors}" unless status.success?

      oracle = File.join(directory, 'expected.json')
      File.write(oracle, expected)
      release = RackRelease.build(File.join(fixture, 'app.rb'), File.join(directory, 'build'))
      sh ENV.fetch('NODE', 'node'), File.join(fixture, 'check.mjs'), release, oracle
    end
  end

  task :contract_adapter do
    sh ENV.fetch('CARGO', 'cargo'), 'build', '--locked', '--bin', 'contract-adapter'
  end

  desc 'Verify compiler contracts against native regressions and Ruby block behavior'
  task contracts: :contract_adapter do
    target = File.expand_path(ENV.fetch('CARGO_TARGET_DIR', 'target'), RackRelease::ROOT)
    sh ENV.fetch('NODE', 'node'), File.join(RackRelease::ROOT, 'validation', 'check_contracts.mjs'),
       File.join(target, 'debug', 'contract-adapter')
  end

  task ruby_contracts: :contracts

  desc 'Check the current review-plan codec'
  task review_plan: :compiler do
    sh ENV.fetch('NODE', 'node'), File.join(RackRelease::ROOT, 'validation', 'check_review_plan.mjs'),
       ENV.fetch('CHIBURU_ANALYSIS')
  end

  desc 'Verify release optimization, string storage and effectful value joins'
  task optimizer: :compiler do
    sh RbConfig.ruby, File.join(RackRelease::ROOT, 'tests', 'native_static_optimizer_test.rb')
    sh ENV.fetch('CARGO', 'cargo'), 'build', '--locked', '--example', 'test-wat-assemble'
    target = File.expand_path(ENV.fetch('CARGO_TARGET_DIR', 'target'), RackRelease::ROOT)
    sh ENV.fetch('NODE', 'node'), File.join(RackRelease::ROOT, 'validation', 'check_string_storage.mjs'),
       File.join(target, 'debug', 'examples', 'test-wat-assemble')
    sh ENV.fetch('NODE', 'node'), File.join(RackRelease::ROOT, 'validation', 'check_wasm_joins.mjs'),
       File.join(target, 'debug', 'examples', 'test-wat-assemble'), ENV.fetch('CHIBURU_ANALYSIS')
    ValueJoinChecks.run
    ValueJoinChecks.run(ordered: false)
  end

  desc 'Check host string storage, ASCII substitution and joined string returns'
  task host_strings: :compiler do
    node = ENV.fetch('NODE', 'node')
    ruby = {'RUBY' => RbConfig.ruby}
    sh node, File.join(RackRelease::ROOT, 'compiler/ruby/host/tests/decoder-views.mjs')
    sh node, File.join(RackRelease::ROOT, 'compiler/ruby/host/tests/regexp-metadata.mjs')
    strings = File.join(__dir__, 'js-strings')
    joins = File.join(__dir__, 'string-return-join')
    Dir.mktmpdir('chiburu-host-strings-') do |directory|
      options = JSON.generate(request_field_names: %w[PATH_INFO QUERY_STRING],
                              required_request_fields: %w[PATH_INFO QUERY_STRING])
      {'1' => [], '0' => ['--byte-strings'], 'gc' => ['--gc']}.each do |setting, flags|
        env = {'CHIBURU_JS_STRINGS' => setting == '0' ? '0' : '1', 'WASM_OPT' => '0',
               'CHIBURU_REQUEST_GC' => setting == 'gc' ? nil : '0'}
        release = RackRelease.build(File.join(strings, 'app.rb'), File.join(directory, "strings-#{setting}"),
                                    environment: env.merge('CHIBURU_BUILD_OPTIONS' => options))
        sh ruby, node, File.join(strings, 'check.mjs'), release, *flags
        concat = RackRelease.build(File.join(strings, 'concat.rb'), File.join(directory, "concat-#{setting}"),
                                   environment: env)
        sh ruby, node, File.join(strings, 'concat.mjs'), concat
      end
      fields = %w[PATH_INFO QUERY_STRING] + Array.new(16) { |i| "HTTP_X_SLOT_#{i}" }
      field_options = JSON.generate(request_field_names: fields, required_request_fields: fields)
      # The per-instance instruction counters observe the linear-memory ABI.
      references = RackRelease.build(File.join(strings, 'references.rb'), File.join(directory, 'references'),
                                     environment: {'CHIBURU_JS_STRINGS' => '1', 'WASM_OPT' => '0', 'CHIBURU_REQUEST_GC' => '0',
                                                   'CHIBURU_BUILD_OPTIONS' => field_options})
      sh node, File.join(strings, 'references.mjs'), references
      release = RackRelease.build(File.join(joins, 'app.rb'), File.join(directory, 'joins'), environment: {
        'CHIBURU_JS_STRINGS' => '1', 'WASM_OPT' => '0',
        'CHIBURU_BLOCK_VERSION_LIMIT' => '1', 'CHIBURU_BLOCK_VERSION_POLICY' => 'selective'
      })
      sh ruby, node, File.join(joins, 'check.mjs'), release
    end
  end

  desc 'Run the diagnostic applications against CRuby and the WIT boundary'
  task diagnostics: :compiler do
    sh ENV.fetch('RUBY', RbConfig.ruby), File.join(RackRelease::ROOT, 'tests', 'analysis_diagnostics_test.rb')
    sh ENV.fetch('NODE', 'node'), File.join(RackRelease::ROOT, 'validation', 'check_diagnostics.mjs'),
       ENV.fetch('CHIBURU_ANALYSIS')
  end

  desc 'Check application entry point selection and Rack wrapper invalidation'
  task :app_prepare do
    sh RbConfig.ruby, File.join(RackRelease::ROOT, 'tests', 'app_preparation_test.rb')
  end

  desc 'Compare compiled ERB views with CRuby'
  task erb_views: %i[app_prepare compiler] do
    require_relative 'check_erb_views'
    ErbViewsChecks.run
  end

  desc 'Run the Rust, Rack, Cloudflare and optimizer regressions'
  task regressions: RegressionSuites::TASKS
end
