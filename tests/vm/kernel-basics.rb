def check(value)
  raise 'Kernel regression' unless value
end
check(Kernel.class == Module)
check(1.kind_of?(Numeric))
check(1.5.kind_of?(Numeric))
check(!'x'.kind_of?(Numeric))
check(Object.new.kind_of?(Kernel))
check(inspect == 'main')
check(__id__ == object_id)
check(hash == hash)
[0, :x, true, false, nil, 1.5].each do |value|
  check(value.freeze.equal?(value))
  check(value.frozen?)
  check(value.__id__ == value.object_id)
end
module TopOnly
  def top_only
    42
  end
end
extend TopOnly
check(top_only == 42)
check(respond_to?(:top_only))
check(!Object.new.respond_to?(:top_only))
begin
  Object.new.freeze.extend(TopOnly)
  raise 'frozen extension accepted'
rescue FrozenError
end
begin
  :symbol.extend(TopOnly)
  raise 'symbol extension accepted'
rescue FrozenError, TypeError
end
class KernelSample
  def initialize
    @value = nil
  end
end
obj = KernelSample.new
check(obj.remove_instance_variable(:@value).nil?)
begin
  obj.remove_instance_variable(:@value)
  raise 'missing variable accepted'
rescue NameError
end
def obj.only_here
  17
end
copy = obj.clone
check(copy.only_here == 17)
check(copy.object_id != obj.object_id)
check(!obj.dup.respond_to?(:only_here))
obj.freeze
check(obj.clone.frozen?)
check(!obj.dup.frozen?)
begin
  obj.remove_instance_variable(:@absent)
  raise 'frozen object accepted'
rescue FrozenError
end
begin
  obj.respond_to?(123)
  raise 'invalid name accepted'
rescue TypeError
end
begin
  obj.respond_to?
  raise 'invalid arity accepted'
rescue ArgumentError
end
class KernelOverrides
  def object_id
    123
  end
  def inspect
    'custom'
  end
end
check(KernelOverrides.new.object_id == 123)
check(KernelOverrides.new.inspect == 'custom')
begin
  raise
rescue RuntimeError
end
puts 'CHIBURU_PROBE_PASS'
