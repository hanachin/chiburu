number = 2
symbol = :"tiny#{number}"
if symbol == :tiny2 && symbol.to_s == 'tiny2'
  puts 'CHIBURU_PROBE_PASS'
end
