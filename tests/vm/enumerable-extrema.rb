raise 'empty block' unless [].min { raise 'called' }.nil?
raise 'singleton block' unless [7].max { raise 'called' } == 7
seen = []
a = [3, 1, 2]
raise 'minimum' unless a.min { |x, y| seen << [x, y]; x <=> y } == 1
raise 'comparison order' unless seen == [[1, 3], [2, 1]]
compare = ->(x, y) { y <=> x }
raise 'forwarded maximum' unless a.max(&compare) == 1
raise 'break' unless a.min { break :stopped } == :stopped
begin
  a.max { raise ArgumentError }
  raise 'missing exception'
rescue ArgumentError
end
raise 'unchanged' unless a == [3, 1, 2]
puts 'CHIBURU_PROBE_PASS'
