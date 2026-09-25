# frozen_string_literal: true
require 'open3'
require 'tmpdir'
require 'timeout'
require_relative '../../lib/chiburu/tasks'
require_relative '../../lib/chiburu/cli_build'

root = File.expand_path('../..', __dir__)
echo = ENV.fetch('CHIBURU_CLI_BINARY', File.join(root, 'dist/cli/app'))
raise 'Build examples/cli/echo.rb first' unless File.executable?(echo)
cases = 0
check = lambda do |bin, args, input, expected, success = true|
  out, err, status = Timeout.timeout(15) { Open3.capture3(bin, *args, stdin_data: input, binmode: true) }
  raise "status #{args.inspect}: #{err}" unless status.success? == success
  raise "stdout #{args.inspect}: #{out.inspect[0,100]}" unless out == expected.b
  raise "missing diagnostic #{args.inspect}" if !success && err.empty?
  raise "unexpected stderr #{err}" if success && !err.empty?
  cases += 1
end
check.call(echo, [], '', '')
check.call(echo, [], "hello\n猫\nlast", "hello\n猫\nlast\n")
check.call(echo, ['ignored', ''], "\n\r\n", "\n\r\n")
check.call(echo, [], '猫' * 12_000, '猫' * 12_000 + "\n")
check.call(echo, [], "a\n" * 200, "a\n" * 200)
check.call(echo, [], "\xff\n".b, '', false)
check.call(echo, [], 'x' * (33_554_432 + 1), '', false)

# Output must arrive while stdin remains open, not only after EOF.
Open3.popen3(echo) do |input, output, error, wait|
  input.write("interactive\n"); input.flush
  raise 'CLI buffers input until EOF' unless Timeout.timeout(5) { output.gets } == "interactive\n"
  input.close
  raise error.read unless wait.value.success?
  cases += 1
end

Dir.mktmpdir('chiburu-cli-test') do |dir|
  # Proves that the executable needs no app.mrb, JS, or working-directory files.
  copy = File.join(dir, 'echo')
  FileUtils.cp(echo, copy)
  Dir.chdir(dir) { check.call(copy, [], "standalone\n", "standalone\n") }
  previous = ENV['CHIBURU_APP']
  ENV['CHIBURU_APP'] = File.join(root, 'tests/cli-probe.rb')
  probe = File.join(dir, 'probe')
  report = Chiburu::CLIBuild.new(root, work: File.join(dir, 'work'), output: probe, report: File.join(dir, 'build.json')).build
  check.call(probe, ['argv', '', 'a b', '猫', '--flag', '-n'], '', "argv\n\na b\n猫\n--flag\n-n\n")
  check.call(probe, ['puts'], '', "\n\n\none\n42\ntwo\nthree\n")
  check.call(probe, ['raw'], "raw\nlast\0tail", "raw\nlast\0tail")
  check.call(probe, ['bad-url'], '', '', false)
  check.call(probe, ['bad-write'], '', '', false)
  check.call(probe, ['raise'], '', '', false)
  check.call(probe, ['rescue'], '', "rescued\n")
  if File.exist?('/dev/full')
    Tempfile.create('cli-stderr') do |diagnostic|
      pid = Process.spawn(probe, 'puts', in: File::NULL, out: '/dev/full', err: diagnostic)
      _, status = Timeout.timeout(10) { Process.wait2(pid) }
      diagnostic.rewind
      raise 'write failure not reported' if status.success? || diagnostic.read.empty?
    end
    cases += 1
  end
ensure
  ENV['CHIBURU_APP'] = previous
end
puts JSON.generate(passed: true, cases: cases)
