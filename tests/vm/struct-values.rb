# Independent behavior checks, also run under the reference mruby.
record = Struct.new(:value, :next)
a = record.new(3)
raise 'members copy' unless (record.members << :extra).size == 3 && record.members.size == 2
raise 'reader reflection' unless a.respond_to?(:value) && a.respond_to?(:value=)
raise 'dig reflection' unless a.respond_to?(:dig)
raise 'values' unless a.values == [3, nil] && a[0] == 3
b = a.dup
b.value = 4
raise 'copy isolation' unless a.value == 3 && b.value == 4
raise 'equality' unless a == record.new(3)
raise 'different classes' if a == Struct.new(:value, :next).new(3)
raise 'enumeration' unless a.select { |v| v } == [3]
a.next = record.new(7)
raise 'nested dig' unless a.dig(:next, :value) == 7
raise 'nil dig' unless a.dig(:next, :next, :value).nil?
a.next = a
raise 'recursive inspect' unless a.inspect == '#<struct value=3, next=#<struct ...>>'
a.freeze
begin
  a.value = 8
  raise 'frozen writer accepted'
rescue FrozenError
end
raise 'frozen inspect' unless a.inspect == '#<struct value=3, next=#<struct ...>>'
c = Struct.new(:value) do
  def value
    9
  end
end
raise 'override' unless c.new(1).value == 9
puts 'CHIBURU_PROBE_PASS'
