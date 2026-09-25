def check(value)
  raise 'freeze mismatch' unless value
end
def frozen_error
  caught=false
  begin
    yield
  rescue FrozenError
    caught=true
  end
  check(caught)
end
s='abc'
check(!s.frozen?)
check(s.freeze.equal?(s))
check(s.frozen?)
check(s.freeze.equal?(s))
frozen_error{s[0]='z'}
frozen_error{s.clear}
frozen_error{s.upcase!}
frozen_error{s.replace('x')}
frozen_error{s.setbyte(0,90)}
frozen_error{s.gsub!('a','z')}
check(s=='abc')
check(s.hash=='abc'.hash)
frozen_error{s.sub!('z','x')}
x=s.dup
check(!x.frozen?)
x[0]='z'
check(x=='zbc')
check(s=='abc')
check(s.upcase=='ABC')
puts 'CHIBURU_PROBE_PASS'
