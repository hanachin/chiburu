t = Time.utc(2021, 1, 1, 13, 4, 5)
raise 'ISO week' unless t.strftime('%G-W%V-%u') == '2020-W53-5'
raise 'names' unless t.strftime('%a %A %b %B') == 'Fri Friday Jan January'
raise 'numeric date' unless t.strftime('%Y %y %C %m %d %j %w') == '2021 21 20 01 01 001 5'
raise 'time fields' unless t.strftime('%H %I %M %S %p %P') == '13 01 04 05 PM pm'
raise 'composite' unless t.strftime('%F %T %R %D') == '2021-01-01 13:04:05 13:04 01/01/21'
raise 'C locale' unless t.strftime('%c') == 'Fri Jan  1 13:04:05 2021'
raise 'pad flags' unless t.strftime('%-d|%_d|%0d|%^B') == '1| 1|01|JANUARY'
raise 'timezone' unless t.strftime('%z %Z') == '+0000 GMT'
raise 'NUL' unless t.strftime("%Y\0%m") == "2021" + "\0" + "01"
raise 'year boundaries' unless Time.utc(2018, 12, 31).strftime('%G %V') == '2019 01'
puts 'CHIBURU_PROBE_PASS'
