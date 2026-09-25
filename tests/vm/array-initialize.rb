def check(value)
  raise 'array initialization mismatch' unless value
end
check(Array.new==[])
check(Array.new(2)==[nil,nil])
check(Array.new(3,7)==[7,7,7])
check(Array.new(3){|i|i*2}==[0,2,4])
a=[9]
check(a.__send__(:initialize,2){|i|i}.equal?(a))
check(a==[0,1])
b=[]
check(b.__send__(:initialize_copy,a).equal?(b))
b[0]=8
check(a==[0,1])
check(b==[8,1])
check((2...5).to_a==[2,3,4])
check((5..2).to_a==[])
check((1..10).to_a.index{|i|i%4==0}==3)
check((1..10).to_a.rindex{|i|i%4==0}==7)
puts 'CHIBURU_PROBE_PASS'
