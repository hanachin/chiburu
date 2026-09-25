raise 'first scalar' unless (10..20).first == 10
raise 'first finite' unless (10..20).first(3) == [10,11,12]
raise 'first endless scalar' unless (10..).first == 10
raise 'first endless count' unless (10..).first(3) == [10,11,12]
begin
  (..1).first
  raise 'beginless did not raise'
rescue RangeError
end
raise 'first infinite' unless (0..Float::INFINITY).first(3) == [0,1,2]
raise 'empty first' unless (1..3).first(0) == []
raise 'first truncated' unless (1...3).first(9) == [1,2]
raise 'last finite' unless (1...5).last(2) == [3,4]
raise 'size fractional' unless (1...6.3).size == 6
raise 'min block' unless (1..3).min { |a,b| b <=> a } == 3
raise 'max block' unless (1..3).max { |a,b| b <=> a } == 1
raise 'empty overlap' if (3...3).overlap?(1..5)
raise 'cover nil' unless (nil..nil).cover?(nil)
raise 'string minimum' unless ('a'..'c').min == 'a'
raise 'string maximum' unless ('a'...'c').max == 'b'
puts 'CHIBURU_PROBE_PASS'
