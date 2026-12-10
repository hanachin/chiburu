# frozen_string_literal: true

require_relative 'method_reanalysis'
require 'tmpdir'

def entry(digest, reasons, first, shortcuts = {})
  {'irep' => 4, 'record_sha256' => digest, 'method' => 'Example#call', 'first' => first,
   'entries' => reasons.values.sum, 'reasons' => reasons, 'shortcuts' => shortcuts, 'lookups' => {}, 'callers' => []}
end

Dir.mktmpdir do |dir|
  path = File.join(dir, 'profile.json')
  rows = [
    [entry('one', {}, nil, {'reuse' => 3}), entry('two', {'constructor' => 1}, 'constructor')],
    [entry('one', {'cold' => 1, 'argument' => 2}, 'cold'), entry('two', {'probe' => 1}, 'probe')],
    [entry('one', {'argument' => 3}, 'argument')]
  ]
  passes = rows.map.with_index { |b, index| {'method_reanalysis' => b, 'pass' => index, 'visits' => 10} }
  File.write(path, JSON.generate('method_profile_input' => 'app1', 'passes' => passes))
  result = MethodReanalysis.summarize(path)
  raise 'first entry or pass counted twice' unless result.values_at(:entries, :repeats, :later_pass_first_entries) == [8, 6, 2]
  raise 'repeat reason mismatch' unless result[:reasons] == {'argument' => 5, 'probe' => 1}
  raise 'record replacement or shortcut conflated' unless result[:methods].size == 2 && result[:methods][0][:shortcuts] == {'reuse' => 3}
  raise 'spurious difference' unless MethodReanalysis.compare(result, result)[:methods].empty?

  changed = result.merge(reasons: {'argument' => 4, 'probe' => 1, 'missing type' => 1},
                         methods: [result[:methods].first.merge(shortcuts: {'guard' => 4}), result[:methods].last])
  delta = MethodReanalysis.compare(result, changed)
  raise 'reason changes lost' unless delta[:reasons] == [['argument', 5, 4, -1], ['missing type', 0, 1, 1]]
  raise 'shortcut changes lost' unless delta[:shortcuts] == [['guard', 0, 4, 4], ['reuse', 3, 0, -3]]
  begin
    MethodReanalysis.compare(result, result.merge(input: 'app2'))
    raise 'different snapshots accepted'
  rescue ArgumentError
  end

  group = {'irep' => 4, 'method' => 'Example#call', 'outcome' => 'unfinished solve', 'count' => 3, 'visits' => 700}
  passes.each { |pass| pass['restart_native_groups'] = [] }
  passes[0]['restart_native_groups'] = [group.merge('visits' => 100, 'irep' => 5, 'method' => nil), group]
  passes[1]['restart_native_groups'] = [group.merge('outcome' => 'restored', 'count' => 1)]
  File.write(path, JSON.generate('passes' => passes))
  restart = MethodReanalysis.restart_groups(path)
  raise 'group costs were not ranked within each pass' unless restart[0].fetch('groups').map { |r| r.fetch('irep') } == [4, 5]
  raise 'named group filter failed' unless MethodReanalysis.restart_groups(path, 'Example#call').map { |p| p.fetch('groups').size } == [1, 1, 0]
  raise 'IREP filter failed' unless MethodReanalysis.restart_groups(path, '5').map { |p| p.fetch('groups').size } == [1, 0, 0]
end
puts 'Method entry, repeat, reason and comparison counts passed'
