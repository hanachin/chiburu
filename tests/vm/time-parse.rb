$time_check = 0
def check(value)
  $time_check += 1
  raise "time parse regression #{$time_check}" unless value
end
def raises(klass)
  begin
    yield
  rescue klass
    return
  end
  raise 'expected exception'
end
a = Time.iso8601('2024-02-29T23:59:59.123456+09:00')
check(a.to_i == 1709218799 && a.usec == 123456)
check(a.utc_offset == 32400 && a.hour == 23 && !a.utc?)
check(a.iso8601(6) == '2024-02-29T23:59:59.123456+09:00')
check(a.getutc.iso8601(6) == '2024-02-29T14:59:59.123456Z')
b = Time.parse('2024-02-29T09:29:59.123456-05:30')
check(a == b && a.utc_offset != b.utc_offset)
check(a.getlocal('-05:30').hour == 9)
check(a.getlocal(32400).iso8601 == '2024-02-29T23:59:59+09:00')
check(Time.iso8601('1970-01-01T00:00:00Z').to_i == 0)
check(Time.iso8601('1969-12-31T23:59:59.5Z').to_i == -1)
check(Time.iso8601('2000-02-29T00:00:00Z').yday == 60)
raises(ArgumentError) { Time.iso8601('not a date') }
raises(ArgumentError) { Time.iso8601('2024-01-01T00:00:00+24:00') }
puts 'CHIBURU_PROBE_PASS'
