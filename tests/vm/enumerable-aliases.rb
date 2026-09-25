source = [1,2,3]
values = [source.collect { |x| x * 2 }, source.detect { |x| x > 1 }, source.detect(-> { 9 }) { false }, source.entries, source.find_all { |x| x > 1 }, source.inject(4) { |a,x| a+x }, source.member?(2)]
raise "unexpected result" unless values == [[2,4,6],2,9,[1,2,3],[2,3],10,true]
puts "CHIBURU_PROBE_PASS"
