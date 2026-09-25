def check(value)
  raise 'Data regression' unless value
end
def raises(klass)
  begin
    yield
  rescue klass
    return
  end
  raise 'expected exception'
end
Point = Data.define(:x, 'y') do
  def total; x + y; end
end
p = Point.new(y: 3, x: 2)
check(p.x == 2 && p.y == 3 && p.total == 5)
check(p.frozen? && p.dup.frozen? && p.clone.frozen?)
check(!p.equal?(p.dup) && p == p.dup && p.eql?(p.clone))
check(p == Point.new(2.0, 3) && !p.eql?(Point.new(2.0, 3)))
check(p != Data.define(:x, :y).new(2, 3))
check(Point.members == [:x, :y] && p.members == [:x, :y])
names = Point.members
names.clear
check(Point.members == [:x, :y])
check(p.to_h == {x: 2, y: 3})
check(p.inspect == '#<data Point x=2, y=3>')
check(!p.respond_to?(:[]=) && !p.respond_to?(:x=) && !p.respond_to?(:to_a))
check(p.respond_to?(:to_h) && p.respond_to?(:members) && Point.respond_to?(:members))
check(!Data.respond_to?(:new) && !Point.respond_to?(:define))
raises(NoMethodError) { Data.new }
raises(ArgumentError) { Point.new(1) }
raises(ArgumentError) { Point.new(x: 1) }
raises(ArgumentError) { Point.new(x: 1, z: 2) }
raises(ArgumentError) { Point.new(1, x: 1, y: 2) }
raises(ArgumentError) { Data.define(:x, 'x') }
raises(TypeError) { Data.define(nil) }
raises(ArgumentError) { p.instance_variable_set(:@extra, 3) }
array = []
box = Data.define(:value).new(array)
array << 1
check(box.value == [1] && box.value.equal?(array))
empty = Data.define
check(empty.new.frozen? && empty.new.members == [])
raises(TypeError) { empty.new.to_h }
check(empty.new.dup.frozen?)
raises(TypeError) { empty.new.inspect }
Custom = Data.define(:x) do
  def initialize(values)
    values[:x] *= 2
    $data_seen = values
    super(values)
  end
end
raises(TypeError) { Custom.new(x: 4) }
check($data_seen == {x: 8})
raises(TypeError) { Custom.new(3) }
check($data_seen == {x: 6})
NoSuper = Data.define(:x) do
  def initialize(values)
    123
  end
end
check(NoSuper.new(3).frozen? && NoSuper.new(3).x.nil?)
raises(TypeError) { NoSuper.new(3).to_h }
class ChildPoint < Point; end
check(ChildPoint.new(1, 2).total == 3)
check(ChildPoint.new(1, 2).frozen?)
shadow = Data.define(:members).new(9)
check(shadow.members == 9 && shadow.inspect == '#<data members=9>')
mutable = Struct.new(:x).new(1)
mutable.x = 2
check(mutable.x == 2 && !mutable.frozen?)
puts 'CHIBURU_PROBE_PASS'
