raise 'ceil' unless (-3.2).ceil == -3
raise 'round' unless 12345.67.round(-1) == 12350
raise 'precision' unless 3.423.round(1) == 3.4
raise 'large' unless 1e307.round(2) == 1e307
begin
  Float::INFINITY.to_i
  raise 'missing FloatDomainError'
rescue FloatDomainError => e
  raise 'ancestry' unless e.kind_of?(RangeError)
end
raise 'infinity sign' unless (-Float::INFINITY).infinite? == -1
raise 'finite' unless 1.0.infinite?.nil?
puts 'CHIBURU_PROBE_PASS'
