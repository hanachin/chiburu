raise 'join' unless [1, [2], {foo: 3}].join('|') == '1|2|{foo: 3}'
array = [1, "a\n", :foo]
raise 'array inspect' unless array.inspect == '[1, "a\\n", :foo]'
raise 'array to_s' unless array.to_s == array.inspect
hash = {foo: [1, 2]}
raise 'hash inspect' unless hash.inspect == '{foo: [1, 2]}'
raise 'hash to_s' unless hash.to_s == hash.inspect
cycle = []
cycle << cycle
raise 'array cycle' unless cycle.inspect == '[[...]]'
raise 'repeat join' unless [1, 2] * ':' == '1:2'
puts 'CHIBURU_PROBE_PASS'
