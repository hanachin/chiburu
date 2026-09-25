# Check that a real focused Regexp application keeps its reachable methods,
# while unsupported owner and alias shapes retain the entire captured table.
require 'json'
require_relative '../../lib/chiburu/focus/reachability'
root = File.expand_path('../..', __dir__)
work = ENV.fetch('CHIBURU_REGEXP_FOCUS_WORK', File.join(root, '.build/regexp-build-app'))
bytes = File.binread(File.join(work, '.build/app-original.mrb'))
state = JSON.parse(File.read(File.join(work, '.build/focus-build/capture-state.json'))).fetch('fields')
width = JSON.parse(File.read(File.join(work, '.build/focus-build/capture-manifest.json'))).fetch('irep_id_width')
analyze = ->(fields) { FocusReachability.run(bytes, fields, File.join(root, 'runtime'), irep_id_width: width).fetch(:report) }
report = analyze.call(state)
raise report.inspect unless report.fetch(:status) == 'pruned' && report.fetch(:methods_after) < report.fetch(:methods_before)
rows = report.fetch(:rows)
raise 'Chiburu.run was removed' unless rows.any? { |row| row[:name] == 'run' && row[:retained] }
raise 'unused Regexp.source was retained' unless rows.any? { |row| row[:name] == 'source' && !row[:retained] }
raise 'Regexp.compile was removed' unless rows.any? { |row| row[:name] == 'compile' && row[:retained] }
owner = state.map(&:dup)
owner.find { |kind, index, field, _| kind == 1 && index == 4 && field == 3 }[3] = 0x4003
fallback = analyze.call(owner)
raise 'unreviewed native owner was pruned' unless fallback[:status] == 'retained' && fallback[:blockers].include?('native class/owner lookup needs a separate proof')
alias_state = state.map(&:dup)
alias_state.find { |kind, index, field, _| kind == 1 && index == 17 && field == 6 }[3] = 1
fallback = analyze.call(alias_state)
raise 'cross-owner alias was pruned' unless fallback[:status] == 'retained' && fallback[:blockers].include?('captured aliases need origin/lookup proof')
puts "Regexp focus: #{report[:methods_before]} -> #{report[:methods_after]} methods; unsupported variants retain all"
