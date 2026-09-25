# mruby 4.0 local utc_offset has the opposite sign to its zone string.
t = Time.local(2024, 1, 1, 0, 30)
raise 'Tokyo offset' unless t.utc_offset == -32400 && t.zone == '+0900'
raise 'Tokyo UTC' unless t.getutc.to_s == '2023-12-31 15:30:00 UTC'
raise 'Tokyo DST' if t.dst?
raise 'Tokyo summer' unless Time.local(2024, 7, 1).utc_offset == -32400
puts 'CHIBURU_PROBE_PASS'
