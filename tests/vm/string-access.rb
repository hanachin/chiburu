def check(value)
  raise 'string access mismatch' unless value
end
def raises(klass)
  caught=false
  begin
    yield
  rescue Exception => e
    check(e.class==klass)
    caught=true
  end
  check(caught)
end
x='猫犬猫'
y=x.dup
check((x[1]='鳥')=='鳥')
check(x=='猫鳥猫')
check(y=='猫犬猫')
x[-1,1]=''
check(x=='猫鳥')
x[2]='犬'
check(x=='猫鳥犬')
x['鳥']='魚'
check(x=='猫魚犬')
raises(IndexError){x[4]='a'}
raises(TypeError){x[1]=nil}
check(x=='猫魚犬')
check(x.byteslice(0,3)=='猫')
check(x.byteslice(3..5)=='魚')
check(x.byteslice(9,0)=='')
check(x.byteslice(9).nil?)
check(x.byteslice(10,0).nil?)
check(x.byteslice(0.0,3.0)=='猫')
raises(TypeError){x.byteslice('0')}
raises(ArgumentError){x.byteslice}
a='abcdef'
check(a.bytesplice(1..2,'XYZ')==a)
check(a=='aXYZdef')
a.bytesplice(1,3,'012345',2,2)
check(a=='a23def')
a.bytesplice(0,1,a.dup,1,2)
check(a=='2323def')
raises(IndexError){a.bytesplice(-100,0,'x')}
check('abcd'[1.2..2.2]=='bc')
check('abcd'[-10.2..2.2].nil?)
r='abcd'
check((r[1.2..2.2]='X')=='X')
check(r=='aXd')
check('abcd'.byteslice(1.2..2.2)=='bc')
r='abcd'
check(r.bytesplice(1.2..2.2,'X')==r)
check(r=='aXd')
check('abc'[1.9]=='b')
check('a'*2.9=='aa')
raises(ArgumentError){'a' * -1}
raises(TypeError){'a' * nil}
puts 'CHIBURU_PROBE_PASS'
