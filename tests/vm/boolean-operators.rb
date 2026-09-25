values = [nil & true, nil | 0, nil ^ false, false & 1, false | "", false ^ true, true & nil, true | false, true ^ 0]
raise "unexpected result" unless values == [false,true,false,false,true,true,false,true,false]
puts "CHIBURU_PROBE_PASS"
