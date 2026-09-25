source = [3,1,2]
values = [source.all?, [nil,false].any?, source.sort { |a,b| b <=> a }, source.reject { |x| x == 1 }, source.partition { |x| x > 1 }, source.grep(2..3) { |x| x * 10 }]
raise "unexpected result" unless values == [true,false,[3,2,1],[3,2],[[3,2],[1]],[30,20]]
puts "CHIBURU_PROBE_PASS"
