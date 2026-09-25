klass = Class.new(Numeric) { def /(other); 15.1; end }
raise 'custom division' unless klass.new / 10 == 15.1
begin
  1 + nil
  raise 'missing TypeError'
rescue TypeError
end
raise 'negative divmod' unless 25.divmod(-13) == [-2, -1]
raise 'base' unless (-12345).to_s(8) == '-30071'
raise 'quo' unless 6.quo(5) == 1.2
puts 'CHIBURU_PROBE_PASS'
