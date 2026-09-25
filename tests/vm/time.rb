$time_check = 0
def check(value)
  $time_check += 1
  raise "time regression #{$time_check}" unless value
end
def raises(klass)
  begin
    yield
  rescue klass
    return
  end
  raise 'expected exception'
end
a = Time.utc(2000, 2, 29, 23, 59, 59, 123456)
check(a.to_s == '2000-02-29 23:59:59 UTC')
check(a.yday == 60 && a.wday == 2 && a.tuesday?)
check(a.nsec == 123456000 && a.tv_nsec == a.nsec)
b = a + 1
check(b.to_s == '2000-03-01 00:00:00 UTC')
check(a.to_i + 1 == b.to_i && b.usec == a.usec)
check(b - a == 1.0 && a - b == -1.0)
check(a < b && b > a && a <= b && b >= a && a != b)
check(a.eql?(a.clone) && !a.equal?(a.clone))
check(a.getutc.utc? && a.getutc == a && !a.getutc.equal?(a))
check(Time.at(-0.5).to_i == -1 && Time.at(-0.5).usec == 500000)
check(Time.at(0, -1).to_i == -1 && Time.at(0, -1).usec == 999999)
check(Time.at(0, 1000001).to_i == 1 && Time.at(0, 1000001).usec == 1)
check(Time.utc(1900, 2, 28) + 86400 == Time.utc(1900, 3, 1))
check(Time.utc(2000, 2, 28) + 86400 == Time.utc(2000, 2, 29))
check(Time.utc(2024, 1, 1, 24) == Time.utc(2024, 1, 2))
check(Time.utc(1969, 12, 31, 23, 59, 59).to_i == -1)
check(Time.utc(2023, 2, 30) == Time.utc(2023, 3, 2))
check(Time.at(0).getutc.respond_to?(:year))
check(Time.at(0).is_a?(Time) && Time.now.class == Time)
check(Time.now.to_i > 1700000000)
raises(ArgumentError) { Time.utc(2024, 13) }
raises(ArgumentError) { Time.utc(2024, 1, 0) }
raises(ArgumentError) { Time.utc(2024, 1, 1, 24, 1) }
raises(ArgumentError) { Time.at }
raises(TypeError) { Time.at('0') }
raises(TypeError) { Time.at(0) + Time.at(0) }
raises(FloatDomainError) { Time.at(Float::NAN) }
raises(FloatDomainError) { Time.at(0) - Float::INFINITY }
check((Time.at(0) <=> nil) == nil)
puts 'CHIBURU_PROBE_PASS'
