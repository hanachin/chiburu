def check(value)
  raise "array search mismatch" unless value
end
x=[nil,1,2,1]
check(x.index(nil)==0)
check(x.index(1)==1)
check(x.rindex(1)==3)
check(x.index{|n| n==2}==2)
check(x.rindex{|n| n==1}==3)
check(x.index(9).nil?)
check(x.delete(9){|n| n+1}==10)
check(x.delete(nil){99}.nil?)
check(x==[1,2,1])
check(x.delete(1)==1)
check(x==[2])
puts "CHIBURU_PROBE_PASS"
