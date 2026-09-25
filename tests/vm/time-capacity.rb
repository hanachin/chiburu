a = Time.at(1)
b = Time.at(2)
c = Time.at(3)
caught = false
begin
  Time.at(4)
rescue RuntimeError
  caught = true
end
raise 'time capacity did not raise' unless caught
raise 'time capacity corrupted earlier values' unless a.to_i == 1 && b.to_i == 2 && c.to_i == 3
puts 'CHIBURU_PROBE_PASS'
