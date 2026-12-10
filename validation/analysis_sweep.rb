# frozen_string_literal: true

require 'digest'
require 'fileutils'
require 'json'
require 'optparse'
require_relative 'analysis_ngrams'
require_relative 'method_reanalysis'

module AnalysisSweep
  ROOT = File.expand_path('..', __dir__)
  NAME = /\A[a-z][a-z0-9_-]*\z/
  PASS_KEYS = %w[phase outcome reason analysis_error graph_nodes branch_forks].freeze
  BASELINE = 'baseline'
  COMBINED = 'combined'

  module_function

  def load_matrix(path, workload: nil)
    matrix = JSON.parse(File.read(path))
    setting = matrix.fetch('setting')
    candidates = matrix.fetch('candidates')
    workloads = matrix.fetch('workloads')
    environment = matrix.fetch('env', {})
    unless setting.is_a?(String) && setting.match?(/\ACHIBURU_[A-Z0-9_]+\z/) &&
           setting != 'CHIBURU_NATIVE_ANALYSIS_PROFILE' &&
           matrix.fetch('baseline', '0').is_a?(String) &&
           environment.is_a?(Hash) && !environment.key?(setting) &&
           environment.values.all? { |value| value.nil? || value.is_a?(String) }
      raise ArgumentError, 'Use one CHIBURU setting for candidates and string or null values for env'
    end
    unless candidates.is_a?(Array) && !candidates.empty? && candidates.uniq == candidates &&
           candidates.all? { |name| name.is_a?(String) && name.match?(NAME) && ![BASELINE, COMBINED].include?(name) } &&
           workloads.is_a?(Hash) && !workloads.empty? && workloads.keys.all? { |name| name.match?(NAME) }
      raise ArgumentError, 'Use unique lowercase candidate and workload names'
    end

    matrix['workloads'] = {workload => workloads.fetch(workload)} if workload
    matrix.fetch('workloads').each_value do |spec|
      spec['prepared'] = File.realpath(File.expand_path(spec.fetch('prepared'), File.dirname(path)))
      spec['sha256'] = digest(spec.fetch('prepared'))
      spec.fetch('checks', []).each do |command|
        unless command.is_a?(Array) && !command.empty? && command.all? { |argument| argument.is_a?(String) }
          raise ArgumentError, 'Each workload check must be an argument array'
        end
      end
      spec.fetch('evidence', []).each { |name| evidence_path('/case', name) }
    end
    matrix
  end

  def digest(path)
    Digest::SHA256.file(path).hexdigest
  end

  def evidence_path(directory, name)
    path = File.expand_path(name, directory)
    raise ArgumentError, "Evidence must be relative to the trial directory: #{name}" unless path.start_with?("#{directory}/")

    path
  end

  def command(log, environment, argv, output: log)
    executable, *arguments = argv
    File.open(log, 'a') do |errors|
      errors.puts(JSON.generate(argv))
      if output == log
        system(environment, [executable, executable], *arguments, out: errors, err: errors, chdir: ROOT)
      else
        File.open(output, 'w') do |stdout|
          system(environment, [executable, executable], *arguments, out: stdout, err: errors, chdir: ROOT)
        end
      end
    end
  end

  def run_trial(directory, options, matrix, workload, value)
    FileUtils.mkdir_p(directory)
    log = File.join(directory, 'run.log')
    profile_path = File.join(directory, 'profile.json')
    environment = matrix.fetch('env', {}).merge(matrix.fetch('setting') => value, 'CHIBURU_NATIVE_ANALYSIS_PROFILE' => profile_path)
    environment['CHIBURU_METHOD_REANALYSIS'] = '1' if options[:method_reanalysis]
    compiler = options.fetch(:compiler)
    source = File.join(ROOT, 'compiler/ruby')
    baseline = File.join(source, 'build/native-core-baseline.json')
    released = options.fetch(:mode) == 'release'
    compiled = File.join(directory, 'compiled')
    release = File.join(directory, 'release')
    mode = released ? %w[--auto --release-global-markers] : ['--lower-only']
    args = [compiler, *mode, workload.fetch('prepared'), baseline, compiled]
    return {error: 'compile'} unless command(log, environment, args)

    profile = JSON.parse(File.read(profile_path))
    passes = profile.fetch('passes')
    raise ArgumentError, 'Expected a completed analysis profile' if passes.empty?

    checks = 0
    if released
      raw = File.join(compiled, 'application.wasm')
      manifest = JSON.parse(File.read(File.join(compiled, 'manifest.json')))
      return {error: 'static AOT required'} unless manifest.fetch('execution_backend') == 'static-aot' &&
        manifest.fetch('prepared_sha256') == workload.fetch('sha256')

      wasm = File.join(directory, 'sealed.wasm')
      layout = File.join(directory, 'layout.json')
      return {error: 'seal globals'} unless command(log, environment, [compiler, '--seal-release-globals', raw, wasm], output: layout)
      node = ENV.fetch('NODE', 'node')
      packager = File.join(ROOT, 'build/native_static_release.mjs')
      return {error: 'package'} unless command(log, environment, [node, packager, source, compiled, wasm, release, layout])

      artifacts = {wasm: digest(raw), release_wasm: digest(File.join(release, 'app.wasm')), js: digest(File.join(release, 'app.mjs'))}
      sharing = File.join(compiled, 'application.module-sharing.wasm')
      artifacts[:module_sharing] = digest(sharing) if File.file?(sharing)
      workload.fetch('checks', []).each do |argv|
        arguments = argv.map { |arg| arg.gsub('{release}') { release }.gsub('{run}') { directory } }
        return {error: "check #{checks + 1}"} unless command(log, environment, arguments)

        checks += 1
      end
      artifacts[:evidence] = workload.fetch('evidence', []).to_h { |name| [name, digest(evidence_path(directory, name))] }
    else
      lowered = JSON.parse(File.read(File.join(compiled, 'lowered.json')))
      return {error: 'lowered WAT required'} unless lowered.fetch('schema') == 'native-lowered-wat-v1' &&
        lowered.fetch('input_sha256') == workload.fetch('sha256')

      artifacts = {lowered_wat: lowered.fetch('wat_sha256')}
    end
    {visits: passes.sum { |pass| pass.fetch('visits') }, passes: passes.map { |pass| pass.slice(*PASS_KEYS) },
     artifacts: artifacts, checks: checks}
  rescue SystemCallError, JSON::ParserError, KeyError, ArgumentError => error
    {error: error.message}
  end

  def batch(options, matrix, variants)
    workloads = matrix.fetch('workloads')
    pending = Queue.new
    variants.each do |name, value|
      workloads.each { |workload, spec| pending << [name, value, workload, spec] }
    end
    pending.close
    results = Queue.new
    workers = [options.fetch(:jobs), pending.size].min.times.map do
      Thread.new do
        while (task = pending.pop)
          name, value, workload, spec = task
          directory = File.join(options.fetch(:output), name, workload)
          result = run_trial(directory, options, matrix, spec, value)
          warn "#{name}/#{workload}: #{result[:error] || "#{result.fetch(:visits)} visits"}"
          results << [name, workload, result.merge(directory: directory)]
        end
      end
    end
    workers.each(&:value)
    data = {}
    until results.empty?
      variant, workload, result = results.pop
      (data[variant] ||= {})[workload] = result
    end
    variants.keys.to_h { |variant| [variant, workloads.keys.to_h { |name| [name, data.fetch(variant).fetch(name)] }] }
  end

  def compare(results, reference)
    results.to_h do |workload, trial|
      baseline = reference.fetch(workload)
      if baseline[:error] || trial[:error]
        [workload, {error: baseline[:error] || trial[:error]}]
      else
        [workload, {
          saved_visits: baseline.fetch(:visits) - trial.fetch(:visits),
          same_passes: baseline.fetch(:passes) == trial.fetch(:passes),
          same_artifacts: baseline.fetch(:artifacts) == trial.fetch(:artifacts)
        }]
      end
    end
  end

  def eligible?(comparison)
    rows = comparison.values
    rows.all? { |row| row[:same_passes] && row[:same_artifacts] && row.fetch(:saved_visits) >= 0 } &&
      rows.any? { |row| row.fetch(:saved_visits) > 0 }
  end

  def write_rank(path, trials, workloads, limit)
    ranks = trials.reject { |_, row| row[:error] }.to_h do |name, row|
      profile = JSON.parse(File.read(File.join(row.fetch(:directory), 'profile.json')))
      prepared = JSON.parse(File.read(workloads.fetch(name).fetch('prepared')))
      snapshot = prepared.fetch('snapshot', prepared)
      [name, AnalysisNgrams.report(snapshot, profile, limit)]
    end
    File.write(path, JSON.pretty_generate(ranks) + "\n")
  end

  def trials_with_method_counts(results, baseline)
    references = baseline.transform_values do |trial|
      MethodReanalysis.summarize(File.join(trial.fetch(:directory), 'profile.json')) unless trial[:error]
    end
    results.to_h do |name, workloads|
      rows = workloads.to_h do |workload, trial|
        if trial[:error]
          [workload, trial.slice(:error)]
        elsif name == BASELINE
          [workload, references.fetch(workload)]
        else
          report = MethodReanalysis.summarize(File.join(trial.fetch(:directory), 'profile.json'))
          before = references.fetch(workload)
          report[:comparison] = MethodReanalysis.compare(before, report) if before
          [workload, report]
        end
      end
      [name, rows]
    end
  end

  def run(options, matrix)
    output = options.fetch(:output)
    raise ArgumentError, "Output already exists: #{output}" if File.exist?(output)

    compiler_hash = digest(options.fetch(:compiler))
    candidates = matrix.fetch('candidates')
    selected = options.fetch(:select, candidates)
    combination = options[:combine]
    unknown = (selected + Array(combination)) - candidates
    raise ArgumentError, "Unknown candidates: #{unknown.join(', ')}" unless unknown.empty?

    variants = {BASELINE => matrix.fetch('baseline', '0')}.merge(selected.to_h { |name| [name, name] })
    variants[COMBINED] = combination.join(',') if combination
    results = batch(options, matrix, variants)
    baseline = results.fetch(BASELINE)
    comparisons = results.except(BASELINE).transform_values { |rows| compare(rows, baseline) }
    winners = selected.select { |name| eligible?(comparisons.fetch(name)) }
    if !combination && !winners.empty?
      combination = winners
      variants[COMBINED] = combination.join(',')
      results.merge!(batch(options, matrix, {COMBINED => variants.fetch(COMBINED)}))
      comparisons[COMBINED] = compare(results.fetch(COMBINED), baseline)
    end
    raise ArgumentError, 'Compiler changed during the comparison' unless digest(options.fetch(:compiler)) == compiler_hash

    workloads = matrix.fetch('workloads')
    combined_eligible = combination && eligible?(comparisons.fetch(COMBINED))
    report = {mode: options.fetch(:mode), compiler_sha256: compiler_hash,
              workloads: workloads.transform_values { |spec| spec.slice('prepared', 'sha256') },
              env: matrix.fetch('env', {}),
              setting: matrix.fetch('setting'), configurations: variants, combination: combination,
              eligible_candidates: winners, combination_eligible: combined_eligible, comparisons: comparisons, trials: results}
    File.write(File.join(output, 'summary.json'), JSON.pretty_generate(report) + "\n")
    write_rank(File.join(output, 'candidates.json'), baseline, workloads, options.fetch(:limit))
    if combined_eligible
      write_rank(File.join(output, 'remaining_candidates.json'), results.fetch(COMBINED), workloads, options.fetch(:limit))
    end
    if options[:method_reanalysis]
      methods = trials_with_method_counts(results, baseline)
      File.write(File.join(output, 'method_reanalysis.json'), JSON.pretty_generate(methods) + "\n")
    end
    puts "#{options.fetch(:mode)} comparison in #{output}"
    comparisons.each do |name, rows|
      entries = rows.map do |workload, row|
        value = row[:error] || "visits saved #{row.fetch(:saved_visits)}, artifacts #{row[:same_artifacts] ? 'match' : 'differ'}, passes #{row[:same_passes] ? 'match' : 'differ'}"
        "#{workload}: #{value}"
      end
      puts "#{name}\t#{entries.join(' | ')}"
    end
    return false if options.key?(:combine) && !combined_eligible

    results.values.none? { |rows| rows.values.any? { |row| row[:error] } }
  end
end

if $PROGRAM_NAME == __FILE__
  options = {mode: 'lower', jobs: 1, limit: 20, compiler: File.join(AnalysisSweep::ROOT, 'target/release/chiburu-analysis')}
  parser = OptionParser.new do |flags|
    flags.banner = 'Usage: ruby validation/analysis_sweep.rb --output DIRECTORY [options] MATRIX.json'
    flags.on('--method-reanalysis', 'Rank and compare entries into Ruby method bodies for each trial') { options[:method_reanalysis] = true }
    flags.on('--output DIRECTORY') { |value| options[:output] = File.expand_path(value) }
    flags.on('--compiler FILE') { |value| options[:compiler] = File.expand_path(value) }
    flags.on('--mode MODE', %w[lower release]) { |value| options[:mode] = value }
    flags.on('--jobs N', Integer) { |value| options[:jobs] = value }
    flags.on('--limit N', Integer) { |value| options[:limit] = value }
    flags.on('--only NAMES', Array) { |value| options[:select] = value }
    flags.on('--combined-only NAMES', Array) { |value| options[:select] = []; options[:combine] = value }
  end
  begin
    parser.parse!
    unless ARGV.length == 1 && options[:output] && options[:jobs].positive? && options[:limit].positive?
      abort parser.to_s
    end
    abort "Compiler is unavailable: #{options[:compiler]}" unless File.executable?(options[:compiler])
    exit(AnalysisSweep.run(options, AnalysisSweep.load_matrix(File.expand_path(ARGV.first))) ? 0 : 1)
  rescue SystemCallError, ArgumentError, JSON::ParserError, KeyError, OptionParser::ParseError => error
    abort error.message
  end
end
