# frozen_string_literal: true

require_relative 'analysis_sweep'

module BranchReanalysis
  SITE = /\A[0-9]+:[0-9]+\z/
  METRICS = {
    trace: 'sites',
    typed: 'typed_inputs_with_trace',
    observed: 'same_observations',
    predicates: 'with_path_predicates'
  }.freeze

  module_function

  def read(path)
    JSON.parse(File.read(path))
  end

  def select_sites(profile, limit)
    rows = profile.fetch('source_condition_sites') do
      profile.fetch('fork_sites').select { |row| row['kind'] == 'condition' }
    end
    rows.sort_by { |row| [-row.fetch('count'), row.fetch('irep'), row.fetch('index')] }
        .first(limit).map { |row| "#{row.fetch('irep')}:#{row.fetch('index')}" }
  end

  def summarize(profile, all_passes:, sites: nil)
    passes = profile.fetch('passes')
    measured = all_passes ? passes : passes.last(1)
    branches = measured.flat_map do |pass|
      censuses = pass.fetch('branch_censuses') { [pass['branch_census']].compact }
      censuses.filter_map do |census|
        site = census.fetch('site')
        next if sites && !sites.include?(site.join(':'))

        edges = census.fetch('edges')
        repeat_visits = METRICS.transform_values do |key|
          # Older profiles do not include the typed-input comparison.
          next if edges.any? { |row| !row.key?(key) }

          edges.sum { |row| row.fetch(key).fetch('repeat_visits_after_largest') }
        end
        {pass: pass.fetch('pass'), phase: pass.fetch('phase'), outcome: pass['outcome'],
         site: site, method: census['method'],
         arrivals: edges.sum { |row| row.fetch('arrivals') },
         slices: edges.sum { |row| row.fetch('resumed') },
         visits: edges.sum { |row| row.fetch('visits') },
         repeat_visits: repeat_visits, edges: edges}
      end
    end
    raise ArgumentError, 'No branch observations in the selected passes. Record CHIBURU_BRANCH_CENSUS or run with --workload.' if branches.empty?

    {total_visits: passes.sum { |pass| pass.fetch('visits') },
     branches: branches.sort_by { |row| [-row[:repeat_visits][:typed].to_i, -row[:repeat_visits][:trace], row[:pass], row[:site]] }}
  end

  def measure(matrix_path, options)
    matrix = AnalysisSweep.load_matrix(File.expand_path(matrix_path), workload: options.fetch(:workload))
    workload = matrix.fetch('workloads').fetch(options.fetch(:workload))
    settings = {'setting' => 'CHIBURU_BRANCH_CENSUS', 'env' => matrix.fetch('env', {})}
    output = options.fetch(:output)
    baseline = nil
    sites = options[:sites]
    unless sites
      seed = options[:seed]
      unless seed
        baseline = trial(File.join(output, 'baseline'), options, settings, workload, nil)
        seed = File.join(output, 'baseline', 'profile.json')
      end
      sites = select_sites(read(seed), options.fetch(:limit))
    end
    raise ArgumentError, 'No conditional branch sites found in the seed profile' if sites.empty?

    warn "Measuring #{sites.join(', ')} in one compilation"
    directory = File.join(output, 'branches')
    measured = trial(directory, options, settings, workload, sites.join(','))
    if baseline && (measured[:artifacts] != baseline[:artifacts] || measured[:visits] != baseline[:visits] || measured[:passes] != baseline[:passes])
      raise ArgumentError, "Observation changed analysis or output. See #{directory}"
    end
    profile_path = File.join(directory, 'profile.json')
    warn "Profile saved to #{profile_path}"
    read(profile_path)
  end

  def trial(directory, options, settings, workload, value)
    result = AnalysisSweep.run_trial(directory, options, settings, workload, value)
    raise ArgumentError, "#{result[:error]}. See #{File.join(directory, 'run.log')}" if result[:error]

    result
  end

  def print_report(report)
    puts "All-pass visits: #{report[:total_visits]}"
    puts 'Pass / site / method | slices / arrivals | visits | repeat by trace / typed inputs / observed inputs / path predicates'
    report[:branches].each do |row|
      repeats = row[:repeat_visits].values.map { |count| count.nil? ? '-' : count }.join(' / ')
      puts "#{row[:phase]} #{row[:pass]} #{row[:site].join(':')} #{row[:method]} | #{row[:slices]} / #{row[:arrivals]} | #{row[:visits]} | #{repeats}"
    end
  end
end

if $PROGRAM_NAME == __FILE__
  options = {mode: 'lower', compiler: File.join(AnalysisSweep::ROOT, 'target/release/chiburu-analysis'), limit: 5}
  parser = OptionParser.new do |flags|
    flags.banner = "Usage: ruby validation/branch_reanalysis.rb [--json | --select] PROFILE.json\n" \
                   '       ruby validation/branch_reanalysis.rb --workload NAME --output DIRECTORY [--seed PROFILE | --sites IREP:INDEX,...] MATRIX.json'
    flags.on('--workload NAME', 'Measure a workload from an analysis sweep matrix') { |name| options[:workload] = name }
    flags.on('--output DIRECTORY') { |path| options[:output] = File.expand_path(path) }
    flags.on('--compiler FILE') { |path| options[:compiler] = File.expand_path(path) }
    flags.on('--seed PROFILE', 'Select conditional branches from an existing profile of this input') { |path| options[:seed] = File.expand_path(path) }
    flags.on('--sites SITES', Array, 'Measure or display only these IREP:index pairs') { |sites| options[:sites] = sites.uniq }
    flags.on('--limit N', Integer, 'Number of conditional branches to select') { |n| options[:limit] = n }
    flags.on('--select', 'Print a CHIBURU_BRANCH_CENSUS value from a profile') { options[:select] = true }
    flags.on('--all-passes', 'Include completed slices from earlier passes') { options[:all_passes] = true }
    flags.on('--json', 'Include each edge and comparison metric in JSON') { options[:json] = true }
  end
  begin
    parser.parse!
    abort parser.to_s unless ARGV.size == 1 && options[:limit].positive?
    if options[:sites] && (options[:sites].empty? || !options[:sites].all? { |site| site.match?(BranchReanalysis::SITE) })
      abort 'Use IREP:index for each site'
    end
    if options[:workload]
      abort parser.to_s unless options[:output] && !options[:select] && !(options[:seed] && options[:sites])
      abort "Compiler is unavailable: #{options[:compiler]}" unless File.executable?(options[:compiler])
      profile = BranchReanalysis.measure(ARGV.first, options)
    else
      abort parser.to_s if options.values_at(:output, :seed).any?
      profile = BranchReanalysis.read(ARGV.first)
    end
    if options[:select]
      sites = BranchReanalysis.select_sites(profile, options[:limit])
      abort 'No conditional branch sites found in the profile' if sites.empty?
      puts sites.join(',')
    else
      report = BranchReanalysis.summarize(profile, all_passes: options[:all_passes], sites: options[:sites])
      options[:json] ? puts(JSON.pretty_generate(report)) : BranchReanalysis.print_report(report)
    end
  rescue OptionParser::ParseError, ArgumentError, KeyError, JSON::ParserError, SystemCallError => error
    abort error.message
  end
end
