def check(value)
  raise "array mutation mismatch" unless value
end
x=[1,2,3]
check(x.map!{|n| n*2}.equal?(x))
check(x==[2,4,6])
check(x.collect!{|n| n+1}.equal?(x))
check(x==[3,5,7])
y=[]
check(x.each_index{|i| y.push(i)}.equal?(x))
check(y==[0,1,2])
check(x.reverse==[7,5,3])
check(x==[3,5,7])
check(x.reverse!.equal?(x))
check(x==[7,5,3])
check(x.sort!.equal?(x))
check(x==[3,5,7])
check(x.sort!{|a,b| b<=>a}.equal?(x))
check(x==[7,5,3])
check(x.replace(x).equal?(x))
check(x==[7,5,3])
x.replace([1])
check(x.concat(x).equal?(x))
check(x==[1,1])
puts "CHIBURU_PROBE_PASS"
