raise 'inclusive' unless [*(2..5)] == [2, 3, 4, 5]
raise 'exclusive' unless [*(-2...1)] == [-2, -1, 0]
raise 'empty' unless [*(4..2)] == [] && [*(3...3)] == []
raise 'append' unless [0, *(1..3), 4] == [0, 1, 2, 3, 4]
raise 'nil' unless [*nil] == []
raise 'scalar' unless [*7] == [7] && [*false] == [false] && [*'a'] == ['a']
source = [2, 4]
copy = [*source]
copy << 6
raise 'source changed' unless source == [2, 4]
source[0] = 9
raise 'copy changed' unless copy == [2, 4, 6]
raise 'direct range' unless (2...5).to_a == [2, 3, 4]
begin
  result = [*(1.0..3.0)]
  raise result.size.to_s
rescue TypeError
end
begin
  result = [*(1..nil)]
  raise result.size.to_s
rescue RangeError
end
puts 'CHIBURU_PROBE_PASS'
