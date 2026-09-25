h={a:1,b:2}
raise 'values' unless h.values==[1,2]
raise 'key' unless h.key(2)==:b && h.key(9).nil?
copy=h.dup
raise 'dup' unless copy==h && !copy.equal?(h)
copy.clear
raise 'clear' unless copy.empty? && h.size==2
raise 'to_h' unless h.to_h.equal?(h)
merged=h.merge({b:3,c:4})
raise 'merge' unless merged=={a:1,b:3,c:4} && h=={a:1,b:2}
h.merge!({b:5})
raise 'merge!' unless h=={a:1,b:5}
raise 'flatten' unless h.flatten==[:a,1,:b,5]
raise 'object_id' unless h.object_id==h.object_id
raise 'new' unless Hash.new.empty?
puts 'CHIBURU_PROBE_PASS'
