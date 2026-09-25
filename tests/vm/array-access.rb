def check(value)
  raise 'array access mismatch' unless value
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
check(Array[1,2,3]==[1,2,3])
a=[1,2,3]
check(a[1.9]==2)
check(a[-1]==3)
check(a[3].nil?)
check(a[3,0]==[])
check(a[4,0].nil?)
check(a[..1]==[1,2])
check(a[1...3]==[2,3])
check(a.slice(-2,1)==[2])
check((a[1,0]=a).equal?(a))
check(a==[1,1,2,3,2,3])
a[1..-2]=[7]
check(a==[1,7,3])
a[5]=9
check(a==[1,7,3,nil,nil,9])
raises(IndexError){a[-20]=1}
raises(IndexError){a[0,-1]=1}
raises(TypeError){a[nil]}
raises(ArgumentError){a.[]}
check(a==[1,7,3,nil,nil,9])
b=[1,2,3,4]
check(b[1.2..2.2]==[2,3])
check(b[-10.2..2.2].nil?)
check((b[1.2..2.2]=[8])==[8])
check(b==[1,8,4])
puts 'CHIBURU_PROBE_PASS'
