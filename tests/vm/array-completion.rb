raise 'repeat' unless [1, 2] * 3 == [1, 2, 1, 2, 1, 2]
raise 'zero' unless [1] * 0 == [] && [] * 999999999 == []
raise 'float count' unless [1] * 2.9 == [1, 1]
begin
  result = [1] * -1
  raise result.size.to_s
rescue ArgumentError
end
begin
  result = [1] * nil
  raise result.size.to_s
rescue TypeError
end
source = [[1]]
copy = source * 2
raise 'shallow copy' unless copy[0].equal?(source[0]) && copy[1].equal?(source[0])
raise 'fresh array' if copy.equal?(source)
raise 'frozen copy' if ([1].freeze * 2).frozen?
raise 'separator' unless [0, [0, 1], {foo: 0}] * ', ' == '0, 0, 1, {foo: 0}'
raise 'join' unless [[], 1, []].join(',') == ',1,'
a = [1, 2]
a << a
raise 'cycle' unless a.inspect == '[1, 2, [...]]' && a.to_s == a.inspect
begin
  result = a.join
  raise result
rescue ArgumentError
end
shared = [3]
raise 'shared child' unless [shared, shared].inspect == '[[3], [3]]'
raise 'leaf values' unless [nil, true, false, :foo, "a\n"].inspect == '[nil, true, false, :foo, "a\n"]'
h = {}
h[:self] = h
raise 'hash cycle' unless [h].inspect == '[{self: {...}}]'
# Array ids beyond one machine word must remain distinct during traversal.
i = 0
while i < 70
  unused = []
  i += 1
end
late = [4]
late << late
raise 'late cycle' unless late.inspect == '[4, [...]]'
raise 'dynamic multiply' unless [2].public_send(:*, 3) == [2, 2, 2]
raise 'dynamic join' unless [1, 2].public_send(:*, ':') == '1:2'
class RepeatedArray < Array
  def *(count)
    count + 20
  end
  def inspect
    'custom array'
  end
end
raise 'override multiply' unless RepeatedArray[1] * 2 == 22
raise 'override inspect' unless RepeatedArray[1].inspect == 'custom array'
puts 'CHIBURU_PROBE_PASS' 
