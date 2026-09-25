a=[1,2,3]
raise 'reverse break' unless a.reverse_each { |x| break x if x==2 }==2
raise 'product break' unless a.product([4]) { |pair| break pair }==[1,4]
raise 'permutation break' unless a.permutation(2) { |pair| break pair }==[1,2]
raise 'block uniq' unless [1,3,2].uniq { |n| n%2 }==[1,2]
raise 'unchanged uniq!' unless [1,2].uniq!.nil?
a=[1,2,3]
raise 'slice result' unless a.slice!(-2,1)==[2] && a==[1,3]
begin
  [1].freeze.rotate!
  raise 'mutation accepted'
rescue FrozenError
end
begin
  [1].fetch(3)
  raise 'missing fetch accepted'
rescue IndexError => e
  raise 'fetch diagnostic' unless e.message.include?('index 3 outside of array bounds')
end
raise 'nested comparison' unless [[2],[1,3],[1,2]].sort==[[1,2],[1,3],[2]]
puts 'CHIBURU_PROBE_PASS'
