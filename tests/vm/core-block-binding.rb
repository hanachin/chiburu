def check(value)
  raise 'binding mismatch' unless value
end
p = proc { |a,b,c=:c,d,e| [a,b,c,d,e] }
check(p.call(1,2,3,4,5,6) == [1,2,3,4,5])
check(p.call(1,2,3,4) == [1,2,:c,3,4])
check(p.call(1) == [1,nil,:c,nil,nil])
r = proc { |a,b=9,*middle,z| [a,b,middle,z] }
check(r.call(1,2,3,4,5) == [1,2,[3,4],5])
check(r.call(1) == [1,9,[],nil])
check(proc { |a,b| [a,b] }.call([1,2,3]) == [1,2])
begin
  lambda { |a,b=9,z| [a,b,z] }.call(1,2,3,4)
  raise 'missing arity error'
rescue ArgumentError
end
puts 'CHIBURU_PROBE_PASS'
