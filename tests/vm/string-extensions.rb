raise 'binary chr' unless 171.chr.bytes==[171]
raise 'utf8 chr' unless 171.chr('UTF-8')=='«'
raise 'concat aliases' unless 'H'.concat(12399)=='Hは'
s='abc'; copy=s.dup
raise 'slice' unless s.slice!(1..-1)=='bc' && s=='a' && copy=='abc'
raise 'multibyte padding' unless '猫'.center(4,'あ')=='あ猫ああ'
raise 'char break' unless '猫犬'.each_char { |c| break c }=='猫'
raise 'upto break' unless 'a'.upto('z') { |c| break c if c=='c' }=='c'
raise 'negative carry' unless '-z-'.succ=='-aa-'
a='test'.freeze
raise 'clone freeze' unless a.clone.frozen?
raise 'unary plus' if (+a).frozen?
begin
  a.tr!('t','T')
  raise 'frozen tr'
rescue FrozenError
end
raise 'strip NUL' unless "\0a\0".strip=="\0a"
raise 'translation' unless 'hello'.tr_s('el','hx')=='hhxo'
puts 'CHIBURU_PROBE_PASS'
