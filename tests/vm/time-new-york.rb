# Preserve the mruby 4.0 local utc_offset sign convention.
winter = Time.local(2024, 1, 1)
summer = Time.local(2024, 7, 1)
raise 'NY winter' unless winter.utc_offset == 18000 && !winter.dst?
raise 'NY summer' unless summer.utc_offset == 14400 && summer.dst?
spring = Time.local(2024, 3, 10, 1, 30) + 3600
raise 'NY spring' unless spring.hour == 3 && spring.min == 30 && spring.utc_offset == 14400
fall = Time.local(2024, 11, 3, 0, 30) + 7200
raise 'NY fall' unless fall.hour == 1 && fall.min == 30 && fall.utc_offset == 18000
raise 'NY gap' unless Time.local(2024, 3, 10, 2, 30).hour == 3
puts 'CHIBURU_PROBE_PASS'
