# frozen_string_literal: true
require 'open3'
require 'tmpdir'
require_relative '../../lib/chiburu/tasks'
require_relative '../../lib/chiburu/cli_build'

root = File.expand_path('../..', __dir__)
capture = File.join(root, '.build/cli/focus/capture/capture-native')
raise 'Build focused echo first' unless File.executable?(capture)
original = ENV.to_h.slice('CHIBURU_APP', 'CHIBURU_FOCUS')
cases = []
begin
Dir.mktmpdir('chiburu-native-focus-test') do |dir|
  runner = Chiburu::NativeFocusBuild.new(root)
  prefix = File.binread(File.join(root, 'runtime/cli.rb'))
  fixtures = {
    'output' => ['puts "do not print at build time"', 'host call before focus'],
    'stdin' => ['gets', 'host call before focus'],
    'argv' => ['Host.read("argv://")', 'host call before focus'],
    'rescued_io' => ['begin; gets; rescue; end', 'host call before focus'],
    'globals' => ['$saved=1', 'unsupported state'],
    'hash' => ['saved={1=>2}', 'unsupported state'],
    'timeout' => ['while true; end', 'initialization exceeded capture time limit']
  }
  fixtures.each do |name, (body, reason)|
    input = File.join(dir, name + '.mrb')
    _, err, status = Open3.capture3(ENV.fetch('MRBC', 'mrbc'), '-o', input, '-', stdin_data: prefix + "\n" + body + "\nChiburu.focus\n")
    raise err unless status.success?
    begin
      runner.run_native_capture(capture, input, File.join(dir, name + '.json'))
      raise "#{name}: capture unexpectedly accepted"
    rescue Chiburu::FocusBuild::Unsupported => error
      raise "#{name}: #{error.message}" unless error.message.include?(reason)
    end
    cases << name
  end

  # A real specialized executable restores instance state, arrays and strings.
  ENV['CHIBURU_APP'] = File.join(root, 'tests/cli-focus-state.rb')
  ENV['CHIBURU_FOCUS'] = 'required'
  output = File.join(dir, 'state-app')
  builder = Chiburu::CLIBuild.new(root, work: File.join(dir, 'state-build'), output: output, report: File.join(dir, 'state-report.json'))
  report = builder.build
  raise 'state was not specialized' unless report.dig(:focus, :status) == 'specialized'
  reachability = report.fetch(:focus).fetch(:reachability)
  raise 'method pruning disabled' unless reachability[:status] == 'pruned' && reachability[:methods_after] < reachability[:methods_before]
  calls = Chiburu::Rite.new(File.binread(report.fetch(:focus).fetch(:rite_path))).calls.map { |c| c[:method] }
  raise 'constructor remains in residual bytecode' if calls.include?('new') || calls.include?('initialize')
  expected = "saved\n猫\n7\n50\n\na b\n"
  2.times do
    out, err, status = Open3.capture3(output, '', 'a b')
    raise "restored state mismatch: #{out.inspect}, #{err}" unless status.success? && out == expected && err.empty?
  end
  cases << 'restored_state_without_constructor'
  ENV['CHIBURU_FOCUS'] = 'off'
  ordinary = builder.build
  out, err, status = Open3.capture3(output, '', 'a b')
  raise 'ordinary mismatch' unless ordinary.dig(:focus, :status) == 'ordinary' && status.success? && out == expected && err.empty?
  cases << 'off_equivalence'

  # Auto keeps observable initialization; required must preserve published output.
  app = File.join(dir, 'observable.rb')
  File.binwrite(app, "puts 'before'\n" + File.binread(File.join(root, 'examples/cli/echo.rb')))
  ENV['CHIBURU_APP'] = app
  ENV['CHIBURU_FOCUS'] = 'auto'
  fallback = builder.build
  raise 'missing fallback' unless fallback.dig(:focus, :status) == 'fallback'
  out, err, status = Open3.capture3(output, stdin_data: "after\n")
  raise 'observable output lost or duplicated' unless status.success? && out == "before\nafter\n" && err.empty?
  cases << 'auto_observable_output'
  previous = Digest::SHA256.file(output).hexdigest
  ENV['CHIBURU_FOCUS'] = 'required'
  begin
    builder.build
    raise 'required accepted observable initialization'
  rescue Chiburu::FocusBuild::Unsupported
    raise 'failed build changed executable' unless Digest::SHA256.file(output).hexdigest == previous
  end
  cases << 'required_preserves_output'
end
puts JSON.generate(passed: true, cases: cases)
ensure
  %w[CHIBURU_APP CHIBURU_FOCUS].each { |key| ENV[key] = original[key] }
end
