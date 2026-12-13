# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'optparse'
require 'rbconfig'
require_relative 'regression_suites'

root = File.expand_path('..', __dir__)
workers = 6
list = false
OptionParser.new do |options|
  options.on('--workers N', Integer) { |n| workers = n }
  options.on('--list') { list = true }
end.parse!
abort '--workers must be positive' unless workers.positive?
models = JSON.parse(File.read(File.join(__dir__, 'tlc-models.json')))
cargo = ENV.fetch('CARGO', 'cargo')
rake = [ENV.fetch('RUBY', RbConfig.ruby), '-rrake', '-e', 'Rake.application.run', '--']
jobs = RegressionSuites::TASKS.map(&:to_s).to_h do |name|
  [name, [[name, [*rake, "check:#{name}"]]]]
end
jobs['check'] = [['check', [cargo, 'check', '--locked', '--all-targets']]]
models.each_key { |name| jobs[name] = [[name, [*rake, "check:tlc[#{name}]", "TLC_OUTPUT=evidence/tlc/#{name}"]]] }
if list
  puts JSON.pretty_generate(jobs)
  exit
end
out = File.join(root, 'evidence/regression-run')
FileUtils.mkdir_p(out)
queue = Queue.new
jobs.each { |entry| queue << entry }
queue.close
progress = { started: Time.now.to_f, completed: [], running: {}, failed: [] }
lock = Mutex.new
save = lambda do |&update|
  lock.synchronize do
    update.call
    temp = File.join(out, 'progress.tmp')
    File.write(temp, JSON.pretty_generate(progress) + "\n")
    File.rename(temp, File.join(out, 'progress.json'))
  end
end
# A group runs in order and stops at its first failure.
run = lambda do |argv, log|
  File.open(File.join(out, log), 'w') do |stream|
    # The static pipeline holds an exclusive build directory lock until exit.
    env = { 'BUILD_DIR' => File.join(out, 'build', File.basename(log, '.log')) }
    pid = Process.spawn(env, *argv, chdir: root, out: stream, err: [:child, :out])
    status = Process.wait2(pid).last
    status.exitstatus || -status.termsig
  end
end
exit 1 unless run.call([cargo, 'build', '--locked', '--release', '--bins'], 'build.log').zero?
Array.new([workers, jobs.size].min) do
  Thread.new do
    while (group = queue.pop)
      name, checks = group
      checks.each do |label, argv|
        save.call { progress[:running][name] = label }
        code = run.call(argv, label + '.log')
        row = { group: name, suite: label, exit_code: code }
        save.call do
          progress[:completed] << row
          progress[:failed] << row unless code.zero?
        end
        puts "#{label} #{code.zero? ? 'passed' : 'FAILED'}"
        break unless code.zero?
      end
      save.call { progress[:running].delete(name) }
    end
  end
end.each(&:value)
save.call { progress[:finished] = Time.now.to_f }
exit 1 unless progress[:failed].empty?
