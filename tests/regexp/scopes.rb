module Host; end
def check(value)
  raise 'backref scope assertion' unless value
end
def inner
  check($~.nil?)
  /(in)/.match('inner')
  check($1 == 'in')
end
def escaped
  /old/.match('old')
  [-> { $& }, -> { /new/.match('new') }]
end
/(ou)t/.match('out')
check(Regexp.last_match[0] == 'out')
check(Regexp.last_match(1) == 'ou')
inner
check($& == 'out')
[1].each { /(bl)ock/.match('block') }
check($1 == 'bl')
pair = escaped
check(pair[0].call == 'old')
pair[1].call
check(pair[0].call == 'new')
check($& == 'block')
check(/no/.match?('no'))
check($& == 'block')
/no/.match('absent')
check($~.nil? && Regexp.last_match.nil?)
check(('前あ後' =~ /(あ)/) == 1)
check($1 == 'あ' && $` == '前' && $' == '後' && $+ == 'あ')
saved = $~
$~ = nil
check(Regexp.last_match.nil?)
$~ = saved
check($1 == 'あ')
begin
  $~ = Object.new
  raise 'invalid backref accepted'
rescue TypeError
end
check($1 == 'あ')
Host.write('test://scope', 'passed')
