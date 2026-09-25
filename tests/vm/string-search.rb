def check(value)
  raise "search mismatch" unless value
end
x="猫犬猫"
check(x.index("猫",1)==2)
check(x.index("猫",-2)==2)
check(x.index("",3)==3)
check(x.index("",4).nil?)
check(x.rindex("猫")==2)
check(x.rindex("猫",1)==0)
check(x.rindex("猫",-2)==0)
check(x.rindex("猫",99)==2)
check(x.rindex("猫",-4).nil?)
check(x.rindex("\x8c").nil?)
check("\x80猫".index("猫")==1)
check("\x80猫".index("\xe7")==1)
check(x.bytesize!=x.size)
puts "CHIBURU_PROBE_PASS"
