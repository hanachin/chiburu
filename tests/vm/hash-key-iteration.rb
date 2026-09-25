def check(value)
  raise 'hash key iteration mismatch' unless value
end
key = 'alpha'
h = {key => 7, 'beta' => 8}
stored = h.keys[0]
check(stored.frozen?)
check(!stored.equal?(key))
key.replace('changed')
check(h['alpha'] == 7)
check(h[key].nil?)
pairs = []
check(h.each { |pair| pairs << pair }.equal?(h))
check(pairs == [['alpha', 7], ['beta', 8]])
check(h.each_pair { |k, v| check(h[k] == v) }.equal?(h))
sum = 0
h.each { |k, v| sum += v }
check(sum == 15)
keys = []
check(h.each_key { |k| keys << k }.equal?(h))
check(keys == ['alpha', 'beta'])
values = []
check(h.each_value { |v| values << v }.equal?(h))
check(values == [7, 8])
puts 'CHIBURU_PROBE_PASS'
