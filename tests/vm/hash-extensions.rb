original='key'
h={original=>7}
key=h.keys[0]
raise 'key copy' if key.equal?(original)
raise 'key freeze' unless key.frozen? && key.freeze.equal?(key)
original.replace('changed')
raise 'key retained' unless h['key']==7 && key=='key'
begin
  key.replace('bad')
  raise 'mutable key'
rescue FrozenError
end
copy=key.dup
copy.replace('copy')
raise 'dup isolation' unless copy=='copy' && key=='key'
raise 'interpolation' unless "a#{12}z"=='a12z' && "#{-42}"=='-42'
raise 'exact class' unless 1.instance_of?(Integer) && !1.instance_of?(Numeric)
raise 'reflect exact class' unless 1.respond_to?(:instance_of?)
class ExtendedHash < Hash; end
raise 'constructor class' unless ExtendedHash[:a,1].class==ExtendedHash
h=Hash['a'=>1]
h.default=9
raise 'merge return' unless h.merge!({'a'=>2},{'b'=>3}) { |k,a,b| a+b }.equal?(h)
raise 'merge values' unless h=={'a'=>3,'b'=>3} && h['none']==9
h={a:1,b:2}
raise 'delete break' unless h.delete_if { |k,v| break v }==1 && h=={a:1,b:2}
keys=(0...70).to_a
h=Hash.new { |hash,k| hash[k]=k }
raise 'large splat' unless h.values_at(*keys)==keys && h.size==70
puts 'CHIBURU_PROBE_PASS'
