h = {a: 1, 'b' => nil}
raise 'aliases' unless h.include?(:a) && h.member?('b') && !h.include?(:missing)
raise 'no default invocation' if Hash.new { raise 'default called' }.member?(:x)
raise 'inspect' unless h.inspect == '{a: 1, "b" => nil}' && h.to_s == h.inspect
h[:self] = h
raise 'cycle' unless h.inspect == '{a: 1, "b" => nil, self: {...}}'
x = {1 => 2}
x[x] = :cycle
raise 'key cycle' unless x.inspect == '{1 => 2, {...} => :cycle}'
source = Hash.new(7)
source[:a] = [1]
dest = {old: 2}
raise 'identity' unless dest.replace(source).equal?(dest)
raise 'default' unless dest[:missing] == 7
raise 'shallow' unless dest[:a].equal?(source[:a])
dest[:b] = 2
raise 'independence' if source.key?(:b)
source = Hash.new { |h, key| key.to_s }
dest.replace(source)
raise 'proc' unless dest[:missing] == 'missing'
dest.replace(Hash.new(9))
raise 'clear proc' unless dest[:missing] == 9 && dest.default_proc == nil
raise 'self' unless dest.replace(dest).equal?(dest)
begin
  dest.replace([])
  raise 'type accepted'
rescue TypeError
end
dest.freeze
begin
  dest.replace(dest)
  raise 'frozen accepted'
rescue FrozenError
end
small = {a: 1}
expected = '{a: 1}'
i = 0
while i < 150
  raise 'repeated inspection' unless small.inspect == expected
  i += 1
end
puts 'CHIBURU_PROBE_PASS' 
