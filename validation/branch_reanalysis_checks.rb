# frozen_string_literal: true

require_relative 'branch_reanalysis'

def census(site, repeated, typed: true)
  edge = {'arrivals' => 3, 'resumed' => 2, 'visits' => 40}
  BranchReanalysis::METRICS.each_value { |name| edge[name] = {'repeat_visits_after_largest' => repeated} }
  edge.delete('typed_inputs_with_trace') unless typed
  {'site' => site, 'edges' => [edge]}
end

profile = {
  'fork_sites' => [
    {'kind' => 'array_each', 'count' => 90, 'irep' => 4, 'index' => 2},
    {'kind' => 'condition', 'count' => 50, 'irep' => 3, 'index' => 3},
    {'kind' => 'condition', 'count' => 80, 'irep' => 2, 'index' => 4}
  ],
  'passes' => [
    {'pass' => 1, 'phase' => 'admission', 'visits' => 50, 'branch_census' => census([2, 4], 20, typed: false)},
    {'pass' => 2, 'phase' => 'admission', 'visits' => 100,
     'branch_censuses' => [census([2, 4], 5), census([3, 3], 30)]}
  ]
}
raise 'did not select source conditional branches' unless BranchReanalysis.select_sites(profile, 1) == ['2:4']
raise 'wrong ranking' unless BranchReanalysis.select_sites(profile, 5) == ['2:4', '3:3']
modern = profile.merge('source_condition_sites' => [{'count' => 50, 'irep' => 3, 'index' => 3}])
raise 'selected a branch outside the observation scope' unless BranchReanalysis.select_sites(modern, 5) == ['3:3']
latest = BranchReanalysis.summarize(profile, all_passes: false)
raise 'ranking lost the largest candidate' unless latest[:branches].map { |row| row[:site] } == [[3, 3], [2, 4]]
raise 'arrivals and slices mixed' unless latest[:branches].first.values_at(:arrivals, :slices) == [3, 2]
raise 'visit total omitted the earlier pass' unless latest[:total_visits] == 150
filtered = BranchReanalysis.summarize(profile, all_passes: false, sites: ['2:4'])
raise 'site filter included another branch' unless filtered[:branches].map { |row| row[:site] } == [[2, 4]]
all = BranchReanalysis.summarize(profile, all_passes: true)
raise 'old census lost' unless all[:branches].size == 3 && all[:branches].last[:repeat_visits][:typed].nil?
puts 'Branch selection, slice counts, ranking and legacy profiles passed'
