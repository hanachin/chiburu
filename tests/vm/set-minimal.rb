# No explicit hash call: nested Set membership must retain String#hash too.
raise 'nested Set membership' unless Set[Set['x']] == Set[Set['x']]
raise 'default separator' unless Set[1, 2].join == '12'
puts 'CHIBURU_PROBE_PASS'
