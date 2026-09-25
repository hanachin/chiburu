a = []
2.step(4) { |i| a << i }
raise 'integer step' unless a == [2, 3, 4]
a = []
7.step(-4, -3.0) { |i| a << i }
raise 'float counter' unless a == [7.0, 4.0, 1.0, -2.0] && a[0].kind_of?(Float)
a = []
3.upto(5) { |i| a << i }
raise 'upto' unless a == [3, 4, 5]
a = []
10.step { |i| a << i; break if a.size == 3 }
raise 'nonlocal break' unless a == [10, 11, 12]
puts 'CHIBURU_PROBE_PASS'
