def check(value)
  raise "iteration mismatch" unless value
end
x="猫\x80"
y=[]
check(x.each_byte{|b| y.push(b)}.equal?(x))
check(y==[231,140,171,128])
x="a\r\nb\nc"
y=[]
check(x.each_line{|s| y.push(s)}.equal?(x))
check(y==["a\r\n","b\n","c"])
y=[]
"a猫b猫c".each_line("猫"){|s| y.push(s)}
check(y==["a猫","b猫","c"])
y=[]
"a\n\n\nb".each_line(""){|s| y.push(s)}
check(y==["a\n\n\n","b"])
y=[]
"".each_line(nil){|s| y.push(s)}
check(y==[""])
y=[]
"".each_line{|s| y.push(s)}
check(y==[])
wrong=false
begin
  "".each_line(1){|s|}
rescue TypeError
  wrong=true
end
check(wrong)
puts "CHIBURU_PROBE_PASS"
