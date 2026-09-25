def check_sprintf(value)
  raise 'sprintf mismatch' unless value
end
check_sprintf(sprintf('%d:%s',12,'ok') == '12:ok')
check_sprintf(format('%04d',12) == '0012')
check_sprintf('%2$s:%1$d' % [12,'ok'] == 'ok:12')
check_sprintf(sprintf('%*.*f',8,2,1.25) == '    1.25')
check_sprintf(sprintf('%3$*1$.*2$f',8,2,1.25) == '    1.25')
check_sprintf(sprintf('%<name>s:%{count}',name:'ok',count:2) == 'ok:2')
check_sprintf('%08b' % -5 == '..100011')
check_sprintf('%#x' % 16 == '0x10')
check_sprintf('%+05d' % 12 == '+0012')
check_sprintf('%.0d' % 0 == '')
check_sprintf('%-5.2s' % 'abcd' == 'ab   ')
check_sprintf('%c' % 65 == 'A')
check_sprintf('%e' % 1.25 == '1.250000e+00')
check_sprintf('%f' % -0.0 == '-0.000000')
check_sprintf('%%:%d' % 3 == '%:3')
begin
  sprintf('%d')
  raise 'missing argument'
rescue ArgumentError
end
begin
  sprintf('%1$d %d',1,2)
  raise 'mixed arguments'
rescue ArgumentError
end
class SprintfOverride
  def sprintf(*args)
    :custom
  end
end
check_sprintf(SprintfOverride.new.sprintf('%d',1) == :custom)
puts 'CHIBURU_PROBE_PASS'
