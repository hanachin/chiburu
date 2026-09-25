def check(value)
  raise "string copy mismatch" unless value
end
x="猫\x80犬"
y=x.reverse
check(y.bytes==[231,138,172,128,231,140,171])
check(x.bytes==[231,140,171,128,231,138,172])
check(x.reverse!.equal?(x))
check(x==y)
x="old"
y=x.dup
check(x.replace("new").equal?(x))
check(x=="new")
check(y=="old")
x.replace(x)
check(x=="new")
x.__send__(:initialize,"init")
check(x=="init")
x.__send__(:initialize_copy,y)
check(x=="old")
check("same".eql?("same"))
check(!"same".eql?(:same))
check("a"!="b")
puts "CHIBURU_PROBE_PASS"
