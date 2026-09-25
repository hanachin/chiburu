def check(value)
  raise 'array freeze or comparison mismatch' unless value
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
a=[1,2]
check(a.freeze.equal?(a))
check(a.frozen?)
frozen_error{a[0]=3}
frozen_error{a.push(4)}
frozen_error{a.clear}
frozen_error{a.reverse!}
frozen_error{a.map!{|x|x+1}}
check(a==[1,2])
count=0
a.each_index{|i|count+=i}
check(count==1)
frozen_error{a.uniq!}
b=a.dup
check(!b.frozen?)
b[0]=5
check(a==[1,2])
check([1,2].eql?([1,2]))
check(![1,2].eql?([1.0,2.0]))
check(([1,2]<=>[1,3])==-1)
check(([1,2]<=>[1])==1)
check(([1]<=>nil).nil?)
check([1,2].hash==[1,2].hash)
x=[]
x<<x
y=[]
y<<y
check(!x.eql?(y))
check(x.eql?(x))
check(x.hash==y.hash)
c=[1]
d=[1]
check([c,c].eql?([d,d]))
puts 'CHIBURU_PROBE_PASS'
