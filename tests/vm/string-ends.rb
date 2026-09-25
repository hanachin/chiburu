def check(value)
  raise "string end mismatch" unless value
end
x="a\r\n\r\n"
check(x.chomp("")=="a")
check(x=="a\r\n\r\n")
check(x.chomp!("").equal?(x))
check(x.chomp!.nil?)
check("a\r".chomp("")=="a\r")
check("wordXYZ".chomp("XYZ")=="word")
check("猫\r\n".chop=="猫")
check("猫犬".chop=="猫")
check("\x80猫".chop.bytes==[128])
check("".chop!.nil?)
x="猫"
check(x.slice!(1,0)=="")
check(x=="猫")
check(x.slice!(1).nil?)
x="ÄBC"
check(x.capitalize=="Äbc")
check(x=="ÄBC")
check(x.capitalize!.equal?(x))
check(x.capitalize!.nil?)
puts "CHIBURU_PROBE_PASS"
