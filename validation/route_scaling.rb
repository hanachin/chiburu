# frozen_string_literal: true

require 'fileutils'
require_relative 'native_release'

# Add alternative URLs for the same operation, leaving the application and
# database unchanged. Report work on all attempts, including discarded ones.
module RouteScaling
  ROOT = NativeReleaseCheck::ROOT
  EXAMPLE = File.join(ROOT, 'examples/articles-api')

  def self.source(count)
    app = File.read(File.join(EXAMPLE, 'app.rb'))
    route = app[%r{^  get "/api/articles/:slug" do\n.*?^  end\n}m]
    raise 'Missing article detail route' unless route

    copies = (1..count).map { |i| route.sub('/api/articles', "/api/v#{i}/articles") }
    app.sub(route) { [route, *copies].join("\n") }
  end

  def self.measure(count)
    Dir.mktmpdir('route-scaling') do |dir|
      FileUtils.cp(File.join(EXAMPLE, 'config.ru'), dir)
      File.write(File.join(dir, 'app.rb'), source(count))
      env = NativeReleaseCheck.environment('articles-api', File.join(dir, 'out'))
      env['APP'] = File.join(dir, 'config.ru')
      env['CHIBURU_REQUEST_GC'] = '1'
      start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      system(env, 'rake', 'static:release', chdir: ROOT, out: $stderr, exception: true)
      seconds = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
      static = File.join(env.fetch('BUILD_DIR'), 'static')
      release = File.join(static, 'release')
      manifest = JSON.parse(File.read(File.join(static, 'compiled/manifest.json')))
      raise 'Expected static AOT' unless manifest.fetch('execution_backend') == 'static-aot'
      out, status = Open3.capture2(ENV.fetch('NODE', 'node'), File.join(__dir__, 'route_scaling.mjs'),
                                  release, count.to_s, chdir: ROOT)
      raise 'Route validation failed' unless status.success?

      {extra_routes: count, build_seconds: seconds,
       work: manifest.fetch('native_admission').fetch('work'),
       attempts: manifest.fetch('native_admission').fetch('work_attempts'),
       accepted_visits: manifest.fetch('analysis_instruction_visits'),
       control_nodes: manifest.fetch('control_nodes'),
       joins: manifest.fetch('continuation_boundary_diagnostics').fetch('counts'),
       specializations: manifest.fetch('native_recursive_functions').length,
       wasm_bytes: File.size(File.join(release, 'app.wasm')),
       js_bytes: File.size(File.join(release, 'app.mjs')),
       runtime: JSON.parse(out)}
    end
  end

  # Compare responses including raw body, status and headers, while keeping
  # performance deltas descriptive. A pass discarded by admission still costs
  # time, so report its visits separately from the selected pass.
  def self.responses(runtime)
    common, extra = %w[common extra].map do |set|
      runtime.fetch(set).map { |request| request.except('instructions') }
    end
    extra.each do |response|
      original = response.fetch('url').sub(%r{^/api/v\d+/}, '/api/')
      raise "Different response for #{response['url']}" unless common.include?(response.merge('url' => original))
    end
    [common, extra]
  end

  def self.metrics(row)
    work = row.fetch('work')
    replay = row.fetch('attempts').sum do |attempt|
      attempt.fetch('phase') == 'graph_partition_replay' ? attempt.fetch('instruction_visits') : 0
    end
    row.slice('accepted_visits', 'control_nodes', 'specializations', 'wasm_bytes', 'js_bytes')
       .merge('total_visits' => work.fetch('instruction_visits'), 'partition_replay_visits' => replay,
              'branch_forks' => work.fetch('branch_forks'), 'instructions' => row.dig('runtime', 'instructions'))
  end

  def self.compare(before, after)
    runs = [before, after].map do |file|
      rows = File.readlines(file).map { |line| JSON.parse(line) }
      by_count = rows.to_h { |row| [row.fetch('extra_routes'), row] }
      raise "Missing or duplicate measurements in #{file}" if rows.empty? || by_count.size != rows.size

      by_count
    end
    counts = runs.first.keys.sort
    raise 'Different route counts' unless counts == runs.last.keys.sort

    reference = nil
    previous = nil
    counts.each do |n|
      rows = runs.map { |run| run.fetch(n) }
      baseline, candidate = rows.map { |row| responses(row.fetch('runtime')) }
      reference ||= baseline.first
      unless baseline == candidate && baseline.first == reference && baseline.last.size == 2 * n
        raise "Different workloads or responses with #{n} extra routes"
      end
      pair = rows.map { |row| metrics(row) }
      deltas = pair.last.merge(pair.first) { |_, value, old| value - old }
      growth = previous && pair.zip(previous).map do |current, prior|
        current.merge(prior) { |_, value, old| value - old }
      end
      common = rows.map { |row| row.fetch('runtime').fetch('common') }
      requests = common.first.zip(common.last).map do |old, current|
        current.slice('method', 'url', 'status').merge('delta' => current.fetch('instructions') - old.fetch('instructions'))
      end
      puts JSON.generate(extra_routes: n, baseline: pair.first, candidate: pair.last, delta: deltas,
                         request_instruction_deltas: requests,
                         baseline_growth: growth&.first, candidate_growth: growth&.last)
      previous = pair
    end
  end

  def self.run(counts)
    reference = nil
    counts.each do |count|
      result = measure(count)
      common, extra = responses(result.fetch(:runtime))
      reference ||= common
      raise "Response changed with #{count} extra routes" unless common == reference && extra.size == 2 * count

      puts JSON.generate(result)
      $stdout.flush
    end
  end
end

if $PROGRAM_NAME == __FILE__
  if ARGV.first == '--compare'
    RouteScaling.compare(*ARGV.drop(1))
    exit
  end
  counts = ARGV.empty? ? [0, 1, 2] : ARGV.map { |arg| Integer(arg) }
  raise 'Expected nonnegative route counts' if counts.any?(&:negative?)
  RouteScaling.run(counts)
end
