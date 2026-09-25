raise 'sprintf default' unless sprintf('%04d %.2f %s',12,1.25,'ok') == '0012 1.25 ok'
raise 'string format default' unless '%<name>s' % {name:'ok'} == 'ok'
puts 'CHIBURU_PROBE_PASS'
