def check(value)
  raise 'method snapshot regression' unless value
end
class SnapshotBase
  attr_accessor :value
  def answer(x:, &block)
    block.call(x + 1)
  end
end
object = SnapshotBase.new
method = object.method(:answer)
class SnapshotBase
  def answer(x:, &block)
    :replacement
  end
end
check(method.call(x: 4) { |x| x * 2 } == 10)
check(object.answer(x: 4) == :replacement)
check(method.unbind.bind_call(object, x: 5) { |x| x } == 6)
check(SnapshotBase.instance_method(:value).parameters == [])
check(SnapshotBase.instance_method(:value=).parameters == [])
check(SnapshotBase.instance_method(:value).arity == -1)
check(1.method(:+).arity == -1)
check([].method(:size).arity == -1)
old_id = object.method(:object_id)
expected = object.object_id
def object.object_id; :replacement; end
check(old_id.call == expected)
check(object.object_id == :replacement)
old_size = [1,2].method(:size)
class Array
  def size; 99; end
end
check(old_size.call == 2)
check([].size == 99)
check(1.method(:object_id).owner == Kernel)
check(Object.instance_method(:object_id).owner == Kernel)
check(Array.instance_method(:size).owner == Array)
check(method.method(:eql?).name == :eql?)
check(method.respond_to?(:call))
check(method.unbind.respond_to?(:bind))
check(!method.unbind.respond_to?(:call))
check(method.method(:eql?).call(method))
check(Method.superclass == Object)
check(UnboundMethod.superclass == Object)
check(Method.class == Class)
puts 'CHIBURU_PROBE_PASS'
