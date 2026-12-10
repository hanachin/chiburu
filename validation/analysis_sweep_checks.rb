# frozen_string_literal: true

require_relative 'analysis_sweep'

baseline = {
  'blog' => {visits: 100, passes: [{'graph_nodes' => 20}], artifacts: {lowered_wat: 'blog'}},
  'api' => {visits: 10, passes: [{'graph_nodes' => 5}], artifacts: {lowered_wat: 'api'}}
}
smaller = baseline.merge('blog' => baseline.fetch('blog').merge(visits: 90))
changed_wat = smaller.merge('blog' => smaller.fetch('blog').merge(artifacts: {lowered_wat: 'changed'}))
changed_graph = smaller.merge('blog' => smaller.fetch('blog').merge(passes: [{'graph_nodes' => 19}]))
increased = smaller.merge('api' => smaller.fetch('api').merge(visits: 11))
failed = smaller.merge('api' => {error: 'compile'})

raise 'expected visit reduction to be eligible' unless AnalysisSweep.eligible?(AnalysisSweep.compare(smaller, baseline))
[baseline, changed_wat, changed_graph, increased, failed].each do |result|
  raise "unexpected eligible result: #{result}" if AnalysisSweep.eligible?(AnalysisSweep.compare(result, baseline))
end

snapshot = {
  'methods' => {'Example#work' => 1},
  'ireps' => [{
    'id' => 1, 'ilen' => 4,
    'catch_handlers' => [{'begin' => 0, 'end' => 2, 'target' => 3}],
    'instructions' => [
      {'op' => 'LOADI_1', 'pc' => 0, 'args' => [1]},
      {'op' => 'MOVE', 'pc' => 1, 'args' => [2, 1]},
      {'op' => 'RETURN', 'pc' => 2, 'args' => [2]},
      {'op' => 'RETNIL', 'pc' => 3, 'args' => []}
    ]
  }]
}
profile = {'interpreted_sites' => [100, 10, 90, 80].each_with_index.map { |visits, index|
  {'irep' => 1, 'index' => index, 'visits' => visits}
}}
ranked = AnalysisNgrams.report(snapshot, profile, 10).fetch(:adjacent_opcode_candidates)
raise "unexpected opcode pairs: #{ranked}" unless ranked.size == 1 &&
  ranked.first.fetch(:opcodes) == %w[LOADI_1 MOVE] && ranked.first.fetch(:visit_upper_bound) == 10

puts 'Analysis sweep classification and opcode ranking passed'
