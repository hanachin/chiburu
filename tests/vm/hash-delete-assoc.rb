def check(value)
  raise 'hash deletion mismatch' unless value
end
h={a:1,b:nil,c:3}
check(h.assoc(:a)==[:a,1])
check(h.rassoc(nil)==[:b,nil])
check(h.assoc(:x).nil?)
check(h.rassoc(9).nil?)
check(h.delete(:b).nil?)
check(!h.key?(:b))
check(h.size==2)
check(h.to_a==[[:a,1],[:c,3]])
check(h.store(:a,5)==5)
check(h[:a]==5)
check(h.delete(:a)==5)
check(h.to_a==[[:c,3]])
h.store(:d,4)
check(h.keys==[:c,:d])
check(h.values==[3,4])
check(h.delete(:x).nil?)
puts 'CHIBURU_PROBE_PASS'
