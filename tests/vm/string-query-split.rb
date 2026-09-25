def check(value)
  raise 'string query mismatch' unless value
end
check('abc'.start_with?('a'))
check('abc'.end_with?('c'))
check('abc'.include?('b'))
check(!'abc'.include?('z'))
puts 'CHIBURU_PROBE_PASS'
