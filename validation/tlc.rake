# frozen_string_literal: true

require 'digest'
require 'fileutils'
require 'json'
require 'open3'
require 'tmpdir'
require_relative 'tlc_trace'

module TlcChecks
  ROOT = File.expand_path('..', __dir__).freeze
  MODELS = File.join(__dir__, 'tlc-models.json').freeze
  VERSION = '1.7.4'.freeze
  SHA256 = '936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88'.freeze
  URL = "https://github.com/tlaplus/tlaplus/releases/download/v#{VERSION}/tla2tools.jar".freeze
  CACHED_JAR = File.join(ROOT, 'build', 'output', 'tools', "tla2tools-v#{VERSION}.jar").freeze

  def self.verify_jar(path)
    return path if File.file?(path) && Digest::SHA256.file(path).hexdigest == SHA256

    raise "TLC #{VERSION} SHA-256 verification failed for #{path}"
  end

  def self.tools_jar
    local = ENV['TLA2TOOLS_JAR']
    return verify_jar(File.expand_path(local)) if local && !local.empty?

    FileUtils.mkdir_p(File.dirname(CACHED_JAR))
    File.open(CACHED_JAR + '.lock', 'w') do |lock|
      lock.flock(File::LOCK_EX)
      return verify_jar(CACHED_JAR) if File.exist?(CACHED_JAR)

      Dir.mktmpdir('tlc-download-', File.dirname(CACHED_JAR)) do |directory|
        downloaded = File.join(directory, 'tla2tools.jar')
        unless system('curl', '--fail', '--location', '--silent', '--show-error',
                      '--connect-timeout', '20', '--max-time', '180', '--output', downloaded, URL)
          raise "Could not download TLC #{VERSION} from #{URL}"
        end
        verify_jar(downloaded)
        File.rename(downloaded, CACHED_JAR)
      end
    end
    CACHED_JAR
  end

  def self.models(selector)
    suites = JSON.parse(File.read(MODELS))
    all = suites.values.flatten.uniq
    return all unless selector

    suites[selector] || all.select { |model| model.values_at('name', 'module').include?(selector) }
  end

  def self.check(model, output, tools)
    name, module_name, faults, scope = model.values_at('name', 'module', 'faults', 'scope')
    source = File.join(ROOT, 'spec', "#{module_name}.tla")
    directory = File.join(output, "#{name}-tlc")
    FileUtils.mkdir_p(directory)
    trace = model['trace']
    trace_report = {}
    cases = Dir.mktmpdir("chiburu-tlc-") do |working|
      FileUtils.cp(source, working)
      trace_report = TlcTrace.generate(trace, ROOT, working) if trace
      ['none', *faults].map { |fault| run_case(working, directory, model, fault, tools) }
    end
    report = {
      passed: cases.all? { |test| test.fetch(:passed) },
      cases: cases,
      spec_sha256: Digest::SHA256.file(source).hexdigest,
      scope: scope
    }.merge(trace_report)
    File.write(File.join(output, "#{name}-tlc-summary.json"), JSON.pretty_generate(report) + "\n")
    puts "#{name} #{JSON.generate(report)}"
    report.fetch(:passed)
  end

  def self.run_case(working, output, model, fault, tools)
    invariants = model.fetch('invariants') { [model.fetch('invariant', 'Parity')] }
    property = model.fetch('property', 'EventuallyDone')
    config = ['SPECIFICATION Spec', *invariants.map { |invariant| "INVARIANT #{invariant}" }]
    config << "PROPERTY #{property}" if property
    constants = model.fetch('constants', {}).merge(model.fetch('fault_constant', 'Fault') => JSON.generate(fault))
    constants.each { |key, value| config << "CONSTANT #{key} = #{value}" }
    config_name = "#{fault}.cfg"
    File.write(File.join(working, config_name), config.join("\n") + "\n")
    FileUtils.cp(File.join(working, config_name), File.join(output, config_name))
    deadlock_option = model.fetch('allow_terminal_deadlock', false) ? ['-deadlock'] : []
    legacy_java = model['legacy_model'] ? ['-XX:-UsePerfData', '-Xmx768m'] : []
    legacy_tlc = model['legacy_model'] ? ['-seed', '20261109', '-fp', '0'] : []
    log, status = Open3.capture2e(
      ENV.fetch('JAVA', 'java'), "-Djava.io.tmpdir=#{working}", '-XX:+UseParallelGC', *legacy_java, '-cp', tools,
      'tlc2.TLC', *deadlock_option, *legacy_tlc, '-workers', model.fetch('workers', 1).to_s, '-metadir', "states-#{fault}",
      '-config', config_name, "#{model.fetch('module')}.tla", chdir: working,
    )
    File.write(File.join(output, "#{fault}.log"), log)
    negative = fault != 'none'
    passed = if negative
      violation = invariants.any? { |invariant| log.include?("Invariant #{invariant} is violated") }
      violation ||= model.fetch('legacy_model', false) && log.include?('Temporal properties were violated')
      status.exited? && !status.success? && violation
    else
      status.success? && log.include?('No error has been found')
    end
    counts = log.scan(/([\d,]+) distinct states found/).last
    { fault: fault, negative: negative, passed: passed, distinct_states: counts&.first&.delete(',')&.to_i }
  end
end

namespace :check do
  desc 'Run bounded TLC models and their expected counterexamples'
  task :tlc, [:model] do |_, arguments|
    models = TlcChecks.models(arguments[:model])
    abort "Unknown TLC model: #{arguments[:model]}" if models.empty?

    tools = TlcChecks.tools_jar
    Rake::Task['check:compiler'].invoke if models.any? { |model| model['trace'] }
    output = File.expand_path(ENV.fetch('TLC_OUTPUT', 'build/output/tlc'), TlcChecks::ROOT)
    passed = models.map { |model| TlcChecks.check(model, output, tools) }
    abort "TLC checks failed. Results are in #{output}." unless passed.all?
  end
end
