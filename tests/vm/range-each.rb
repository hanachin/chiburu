a = []
r = (3..)
result = r.each { |i| a << i; break :done if a.size == 4 }
raise 'endless each' unless a == [3, 4, 5, 6] && result == :done
a = []
r = (1...4)
raise 'return receiver' unless r.each { |i| a << i }.equal?(r)
raise 'exclude' unless a == [1, 2, 3]
raise 'array' unless (1...4).to_a == a
begin
  (1..).to_a
  raise 'endless array'
rescue RangeError
end
puts 'CHIBURU_PROBE_PASS'
