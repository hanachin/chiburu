def check(value)
  raise 'hash shift mismatch' unless value
end
h = Hash.new(19)
h[:first] = nil
h.store(*[:second, 8])
check(h.shift == [:first, nil])
check(h.shift == [:second, 8])
check(h.empty?)
check(h.shift.nil?)
check(h.default == 19)
called = 0
callback = Hash.new do |map, key|
  called += 1
  check(map.empty?)
  check(key.nil?)
  7
end
callback[:stored] = 6
check(callback.shift == [:stored, 6])
check(called == 0)
check(callback.shift.nil?)
check(called == 0)
h.freeze
caught = false
begin
  h.shift
rescue FrozenError
  caught = true
end
check(caught)
check("#{true}/#{false}/#{nil}" == 'true/false/')
name = ('shift_' + 'label').to_sym
check("Hash##{name}" == 'Hash#shift_label')
%i[alpha beta].each { |symbol| check("#{symbol}" == symbol.to_s) }
puts 'CHIBURU_PROBE_PASS' 
