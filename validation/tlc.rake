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
    if selector == 'optimizations'
      bounds = %w[NativeLocalMoves NativeGraphPartition NativeRecursiveDiscovery NativeRequestDiscovery]
      return all.select { |model| model.key?('costs') || bounds.include?(model['module']) }
    end

    suites[selector] || all.select { |model| model.values_at('name', 'module').include?(selector) }
  end

  def self.check(model, output, tools)
    name, module_name, faults, scope = model.values_at('name', 'module', 'faults', 'scope')
    source = File.join(ROOT, 'spec', "#{module_name}.tla")
    directory = File.join(output, "#{name}-tlc")
    FileUtils.mkdir_p(directory)
    trace = model['trace']
    details = {}
    cases = Dir.mktmpdir("chiburu-tlc-") do |working|
      FileUtils.cp(source, working)
      model.fetch('dependencies', []).each do |dependency|
        file = File.join(ROOT, 'spec', "#{dependency}.tla")
        FileUtils.cp(file, working)
        (details[:dependencies] ||= {})[dependency] = Digest::SHA256.file(file).hexdigest
      end
      details.merge!(TlcTrace.generate(trace, ROOT, working)) if trace
      ['none', *faults].map do |fault|
        run_case(working, directory, model, fault, tools) { |costs| details[:costs] = costs }
      end
    end
    report = {
      passed: cases.all? { |test| test.fetch(:passed) },
      cases: cases,
      spec_sha256: Digest::SHA256.file(source).hexdigest,
      scope: scope
    }.merge(details)
    File.write(File.join(output, "#{name}-tlc-summary.json"), JSON.pretty_generate(report) + "\n")
    puts "#{name} #{JSON.generate(report)}"
    report.fetch(:passed)
  end

  # Keep a witness of growth for each coordinate in the unmodified model.
  # Only faults and correctness assertions determine the test outcome.
  def self.summarize_costs(log)
    rows = log.scan(/<<\s*"cost",\s*"([^"]+)",\s*"([^"]+)",\s*([\d,\s]+)>>/)
    rows.each_with_object({}) do |(rule, metric, values), result|
      before, after, *input = values.split(',').map { |n| Integer(n) }
      delta = after - before
      entry = ((result[rule] ||= {})[metric] ||= { min: delta, max: delta })
      entry[:min] = [entry[:min], delta].min
      entry[:max] = [entry[:max], delta].max
      if delta.positive? && delta == entry[:max]
        entry[:witness] = { input: input, before: before, after: after }
      end
    end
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
    if !negative && model['costs']
      results = summarize_costs(log)
      yield results
      passed &&= model.fetch('costs').all? { |rule| results.key?(rule) }
    end
    counts = log.scan(/([\d,]+) distinct states found/).last
    { fault: fault, negative: negative, passed: passed, distinct_states: counts&.first&.delete(',')&.to_i }
  end
end

namespace :check do
  desc 'Prove the unbounded optimization lemmas with TLAPS'
  task :tlaps do
    Dir.mktmpdir('chiburu-tlaps-') do |working|
      proofs = Dir[File.join(TlcChecks::ROOT, 'spec/proofs/*.tla')].sort
      abort 'Missing optimization proofs' if proofs.empty?
      FileUtils.cp(proofs, working)
      proofs.each do |source|
        name = File.basename(source)
        out, status = Open3.capture2e(ENV.fetch('TLAPM', 'tlapm'), '--threads', '2', '--nofp', name, chdir: working)
        puts out
        abort "Incomplete proof for #{name}" unless status.success? && out.match?(/All [1-9]\d* obligations proved/)
      end
    end
  end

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
