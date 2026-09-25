pairs = [
  [0.0, '0.0'], [-0.0, '-0.0'], [1.0, '1.0'], [-2.5, '-2.5'],
  [0.0001, '0.0001'], [0.00001, '1.0e-05'],
  [1.0e14, '100000000000000.0'], [1.0e15, '1.0e+15'],
  [1.234567890123456, '1.23456789012346'],
  [1.0e100, '1.0e+100'], [1.0e-100, '1.0e-100'],
  [1.0 / 0.0, 'Infinity'], [-1.0 / 0.0, '-Infinity'], [0.0 / 0.0, 'NaN']
]
pairs.each do |pair|
  value, expected = pair
  raise 'to_s' unless value.to_s == expected
  raise 'inspect' unless value.inspect == expected
  raise 'array inspect' unless [value].inspect == '[' + expected + ']'
  raise 'array join' unless [value].join == expected
end
raise 'nested' unless [1.5, [2.25], {rate: -0.5}].inspect == '[1.5, [2.25], {rate: -0.5}]'
raise 'join nested' unless [1.5, [2.25], {rate: -0.5}].join('|') == '1.5|2.25|{rate: -0.5}'
raise 'repeat join' unless [1.5, 2.25] * ',' == '1.5,2.25'
puts 'CHIBURU_PROBE_PASS'
