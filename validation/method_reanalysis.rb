# frozen_string_literal: true

require 'json'
require 'optparse'

module MethodReanalysis
  module_function

  def summarize(path)
    profile = JSON.parse(File.read(path))
    passes = profile.fetch('passes')
    raise ArgumentError, 'No completed analysis pass in this profile' if passes.empty?

    bodies = {}
    pass_rows = passes.map do |pass|
      rows = pass.fetch('method_reanalysis') {
        raise ArgumentError, 'Record a fresh profile with CHIBURU_METHOD_REANALYSIS=1'
      }
      entries = 0
      repeats = 0
      rows.each do |row|
        rid = row.fetch('irep')
        digest = row.fetch('record_sha256')
        body = bodies[[rid, digest]] ||= {irep: rid, record_sha256: digest, method: row['method'], entries: 0, repeats: 0,
                                later_pass_first_entries: 0, reasons: Hash.new(0),
                                lookups: Hash.new(0), shortcuts: Hash.new(0), callers: Hash.new(0)}
        body[:method] ||= row['method']
        row.fetch('lookups').each { |kind, n| body[:lookups][kind] += n }
        row.fetch('shortcuts').each { |kind, n| body[:shortcuts][kind] += n }
        n = row.fetch('entries')
        next if n.zero?

        first_ever = body[:entries].zero?
        entries += n
        repeats += n - (first_ever ? 1 : 0)
        body[:entries] += n
        body[:repeats] += n - (first_ever ? 1 : 0)
        body[:later_pass_first_entries] += 1 unless first_ever
        row.fetch('reasons').each { |reason, count| body[:reasons][reason] += count }
        body[:reasons][row.fetch('first')] -= 1 if first_ever
        row.fetch('callers').each { |caller, index, count| body[:callers][[caller, index]] += count }
      end
      pass.slice('phase', 'pass', 'outcome', 'reason', 'visits').merge('entries' => entries, 'repeats' => repeats)
    end
    reasons = Hash.new(0)
    bodies.each_value do |body|
      body[:reasons].delete_if { |_, n| n.zero? }
      body[:reasons] = ranked(body[:reasons])
      body[:reasons].each { |reason, n| reasons[reason] += n }
      body[:callers] = ranked(body[:callers]).map { |(rid, index), n| [rid, index, n] }
    end
    {input: profile.fetch('method_profile_input'), entries: pass_rows.sum { |p| p.fetch('entries') }, repeats: pass_rows.sum { |p| p.fetch('repeats') },
     later_pass_first_entries: bodies.values.sum { |b| b[:later_pass_first_entries] },
     visits: pass_rows.sum { |p| p.fetch('visits') }, reasons: ranked(reasons), passes: pass_rows,
     methods: bodies.values.sort_by { |b| [-b[:repeats], b[:irep], b[:record_sha256]] }}
  end

  def ranked(counts)
    counts.sort_by { |key, n| [-n, key] }.to_h
  end

  def restart_groups(path, query = nil)
    passes = JSON.parse(File.read(path)).fetch('passes')
    raise ArgumentError, 'No completed analysis pass in this profile' if passes.empty?

    passes.map do |pass|
      groups = pass.fetch('restart_native_groups') {
        raise ArgumentError, 'Record a fresh profile with CHIBURU_NATIVE_ANALYSIS_PROFILE'
      }
      groups = groups.select { |row| row['method'] == query || row.fetch('irep').to_s == query } if query
      pass.slice('phase', 'pass', 'outcome', 'reason', 'visits').merge(
        'groups' => groups.sort_by { |row| [-row.fetch('visits'), -row.fetch('count'), row.fetch('irep'), row.fetch('outcome')] }
      )
    end
  end

  def print_restart_groups(passes, limit)
    passes.each do |pass|
      puts "\n#{pass['phase']} pass #{pass.fetch('pass')}: #{pass.fetch('visits')} visits (#{pass['reason'] || pass['outcome']})"
      groups = pass.fetch('groups')
      if groups.empty?
        puts '  No matching native group decisions'
        next
      end
      groups.first(limit).each do |row|
        unit = row.fetch('outcome').start_with?('restored') ? 'saved' : 'spent'
        puts '  %8d visits %-5s  %5d  %s [%d]  %s' % [row.fetch('visits'), unit, row.fetch('count'),
                                                    row['method'] || '<anonymous>', row.fetch('irep'), row.fetch('outcome')]
      end
    end
  end

  def compare(before, after)
    raise ArgumentError, 'The profiles use different program snapshots' unless before[:input] == after[:input]
    counts = lambda { |r| r[:methods].to_h { |b| [[b[:irep], b[:record_sha256]], b] } }
    old, current = [before, after].map(&counts)
    methods = (old.keys | current.keys).filter_map do |key|
      left = old.dig(key, :repeats) || 0
      right = current.dig(key, :repeats) || 0
      next if left == right

      (current[key] || old.fetch(key)).slice(:irep, :record_sha256, :method).merge(before: left, after: right, delta: right - left)
    end
    {before: before.slice(:entries, :repeats, :visits), after: after.slice(:entries, :repeats, :visits),
     methods: methods.sort_by { |b| [-b[:delta].abs, b[:irep], b[:record_sha256]] },
     reasons: count_changes(before[:reasons], after[:reasons]),
     shortcuts: count_changes(shortcut_counts(before), shortcut_counts(after))}
  end

  def shortcut_counts(report)
    report[:methods].each_with_object(Hash.new(0)) do |body, counts|
      body[:shortcuts].each { |label, n| counts[label] += n }
    end
  end

  def count_changes(before, after)
    (before.keys | after.keys).filter_map do |label|
      left = before.fetch(label, 0)
      right = after.fetch(label, 0)
      [label, left, right, right - left] if left != right
    end.sort_by { |label, _, _, delta| [-delta.abs, label] }
  end

  def select_methods(report, query)
    rows = report[:methods].select { |body| body[:method] == query || body[:irep].to_s == query }
    raise ArgumentError, "No body matches #{query.inspect}" if rows.empty?
    rows
  end

  def print_method(report, body, limit)
    puts "#{body[:method] || '<anonymous>'} [#{body[:irep]} / #{body[:record_sha256][0, 12]}]"
    puts "entries=#{body[:entries]}  repeats=#{body[:repeats]}  first entries in later passes=#{body[:later_pass_first_entries]}"
    difference = report.dig(:comparison, :methods)&.find { |m| m[:irep] == body[:irep] && m[:record_sha256] == body[:record_sha256] }
    puts "Before -> after: #{difference[:before]} -> #{difference[:after]} repeats" if difference
    {reasons: 'Repeated entries by reason', lookups: 'Native lookup decisions', shortcuts: 'Applied analysis shortcuts'}.each do |key, title|
      next if body[key].empty?
      puts "\n#{title}"
      ranked(body[key]).first(limit).each { |label, n| puts "%8d  %s" % [n, label] }
    end
    return if body[:callers].empty?
    puts "\nEntries by caller and instruction index"
    body[:callers].first(limit).each do |rid, index, n|
      names = report[:methods].filter_map { |m| m[:method] if m[:irep] == rid }.uniq
      puts "%8d  %s [%d] at %d" % [n, names.empty? ? '<anonymous>' : names.join(' / '), rid, index]
    end
  end

  def print_report(report, limit)
    puts "entries=#{report[:entries]}  repeats=#{report[:repeats]}  first entries in later passes=#{report[:later_pass_first_entries]}  instruction visits=#{report[:visits]}"
    if (difference = report[:comparison])
      puts "Before -> after: #{difference[:before][:repeats]} -> #{report[:repeats]} repeats"
      difference[:methods].first(limit).each do |body|
        puts "%+8d  %s [%d]  %d -> %d" % [body[:delta], body[:method] || '<anonymous>', body[:irep], body[:before], body[:after]]
      end
      {reasons: 'Changes in repeat reasons', shortcuts: 'Changes in analysis shortcuts'}.each do |key, title|
        changes = difference.fetch(key)
        next if changes.empty?
        puts "\n#{title}"
        changes.first(limit).each { |label, left, right, delta| puts "%+8d  %s  %d -> %d" % [delta, label, left, right] }
      end
    end
    puts "\nRepeated entries by reason"
    report[:reasons].first(limit).each { |reason, n| puts "%8d  %s" % [n, reason] }
    puts "\nRepeated entries by body (IREP)"
    report[:methods].take_while { |body| body[:repeats].positive? }.first(limit).each do |body|
      reason, n = body[:reasons].first
      puts "%8d  %s [%d]  %s (%d)" % [body[:repeats], body[:method] || '<anonymous>', body[:irep], reason, n]
    end
  end
end

if $PROGRAM_NAME == __FILE__
  options = {limit: 15}
  parser = OptionParser.new do |p|
    p.banner = 'Usage: ruby validation/method_reanalysis.rb [--json] [--limit N] [--method NAME_OR_IREP] [--before previous.json | --restart] profile.json'
    p.on('--method NAME_OR_IREP', 'Show reasons, calls and caller sites for one method or IREP') { |query| options[:method] = query }
    p.on('--before FILE', 'Compare repeated entries for the same program snapshot') { |file| options[:before] = file }
    p.on('--restart', 'Rank native group retention and replay decisions for each pass') { options[:restart] = true }
    p.on('--json', 'Emit all methods, reasons, caller sites, shortcuts and passes') { options[:json] = true }
    p.on('--limit N', Integer, 'Number of ranked rows to print') { |n| options[:limit] = n }
  end
  begin
    parser.parse!
    raise ArgumentError, parser.banner unless ARGV.size == 1 && options[:limit].positive?
    if options[:restart]
      raise ArgumentError, '--restart and --before are mutually exclusive' if options[:before]
      passes = MethodReanalysis.restart_groups(ARGV.first, options[:method])
      if options[:json]
        puts JSON.pretty_generate(passes)
      else
        MethodReanalysis.print_restart_groups(passes, options[:limit])
      end
      exit
    end
    report = MethodReanalysis.summarize(ARGV.first)
    report[:comparison] = MethodReanalysis.compare(MethodReanalysis.summarize(options[:before]), report) if options[:before]
    selected = MethodReanalysis.select_methods(report, options[:method]) if options[:method]
    if options[:json]
      if selected
        view = report.merge(methods: selected)
        if (diff = view[:comparison])
          view[:comparison] = diff.merge(methods: diff[:methods].select { |m| selected.any? { |b| b[:irep] == m[:irep] && b[:record_sha256] == m[:record_sha256] } })
        end
        puts JSON.pretty_generate(view)
      else
        puts JSON.pretty_generate(report)
      end
    elsif selected
      selected.each { |body| MethodReanalysis.print_method(report, body, options[:limit]) }
    else
      MethodReanalysis.print_report(report, options[:limit])
    end
  rescue OptionParser::ParseError, ArgumentError, KeyError, JSON::ParserError, SystemCallError => e
    abort e.message
  end
end
