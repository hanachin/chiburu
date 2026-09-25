raise 'finite' unless 1.25.finite?
raise 'infinite sign' unless Float::INFINITY.infinite? == 1 && (-Float::INFINITY).infinite? == -1
raise 'nan' unless Float::NAN.nan?
raise 'epsilon' unless Float::EPSILON > 0.0
puts 'CHIBURU_PROBE_PASS'
