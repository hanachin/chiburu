def check(value)
  raise 'set regression' unless value
end
class SetKey
  attr_reader :value
  def initialize(value); @value = value; end
  def hash; 7; end
  def eql?(other); other.is_a?(SetKey) && value == other.value; end
end
set = Set[SetKey.new(1), SetKey.new(1), SetKey.new(2)]
check(set.size == 2)
check(set.include?(SetKey.new(1)))
check(!set.include?(SetKey.new(3)))
check((set & [SetKey.new(2)]).size == 1)
check(Set[1, 1.0].size == 2)
check(Set[[1, 2], [1, 2]].size == 1)
original = Set[1, 2]
copy = original.dup
copy.add(3)
check(original == Set[1, 2] && copy == Set[1, 2, 3])
cloned = original.clone
cloned.delete(1)
check(original.include?(1) && !cloned.include?(1))
check(Set[Set[1, 2], Set[2, 3]].flatten == Set[1, 2, 3])
recursive = Set.new
recursive.add(recursive)
begin
  recursive.flatten
  raise 'recursive flatten accepted'
rescue ArgumentError
end
check(Set[1, 2, 3].hash == Set[3, 2, 1].hash)
check(Set[1].inspect == 'Set[1]')
check(Set[].inspect == 'Set[]')
check(Set[1, 2].join == '12')
check(Set[[1, 2]].join == '[1, 2]')
begin
  Set[1].join(nil)
  raise 'nil separator accepted'
rescue TypeError
end
enum = original.each
check(enum.instance_of?(Enumerator))
check(enum.to_a.sort == [1, 2])
check(enum.map { |v| v * 2 }.sort == [2, 4])
check(enum.each { |v| check(original.include?(v)) }.equal?(original))
check(original.delete_if.each { |v| v == 1 }.equal?(original))
check(original == Set[2])
class SpecialSet < Set
  def add(value)
    super(value * 2)
  end
end
special = SpecialSet.new([2, 3])
check(special.to_a.sort == [4, 6])
check(special.inspect.start_with?('SpecialSet['))
check(special.is_a?(Set) && special.is_a?(Enumerable))
class Set
  alias original_size size
  def size; original_size + 10; end
end
check(Set[1, 2].size == 12)
puts 'CHIBURU_PROBE_PASS'
