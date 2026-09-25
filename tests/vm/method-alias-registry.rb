def check(value)
  raise "method alias mismatch" unless value
end

a=[1]
check(a.append(2).equal?(a))
check(a.prepend(0).equal?(a))
check(a==[0,1,2])
check(a.slice(1)==1)

h={}
check(h.store(:a,1)==1)
check(h[:a]==1)
check(h.key?(:a))
check(h.has_key?(:a))
check(h.include?(:a))
check(h.member?(:a))
check(h.value?(1))
check(h.has_value?(1))

filtered=[1,2,3]
check(filtered.filter!{|x| x>1}.equal?(filtered))
check(filtered==[2,3])

check("a".next=="a".succ)
s="a"
check(s.concat("b").equal?(s))
check(s=="ab")
check("ab".slice(1)=="b")
check("ab".each_codepoint==[97,98])
check("alias".to_sym=="alias".intern)
t="alias"
check(t.to_str.equal?(t))

puts "CHIBURU_PROBE_PASS"
