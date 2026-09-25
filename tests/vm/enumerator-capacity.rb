# Chiburu-specific bounded-context check; not an upstream compatibility assertion.
enums=[]
9.times { |i| enums << Enumerator.new { |y| y << i; y << i+100 } }
8.times { |i| raise 'wrong value' unless enums[i].next == i }
begin
  enums[8].next
  raise 'missing capacity error'
rescue RuntimeError => error
  raise unless error.message == 'Enumerator context capacity exceeded'
end
enums[0].rewind
raise 'slot not reusable' unless enums[8].next == 8
raise 'state corrupted' unless enums[7].next == 107
puts 'CHIBURU_PROBE_PASS'
