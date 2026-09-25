s = Struct.new(:name, :age).new(name: 'Ruby', age: 30)
raise 'member' unless s.name == 'Ruby' && s[1] == 30
s.age = 31
raise 'update' unless s.age == 31
puts 'CHIBURU_PROBE_PASS'
