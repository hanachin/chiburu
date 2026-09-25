def check(value)
  raise 'enumerator regression' unless value
end
# Suspended locals and shared variables must advance once, including nested next.
events=[]
e=Enumerator.new do |y|
  events << :start
  x=y.yield(1,2)
  events << x
  y << [3]
  events << :end
  :finished
ensure
  events << :ensure
end
check(e.peek_values == [1,2])
a=e.peek_values; a << 99
check(e.peek_values == [1,2] && events == [:start])
check(e.next == [1,2])
e.feed(:fed)
check(e.next == [3] && events == [:start,:fed])
begin
  e.next
  raise 'missing stop'
rescue StopIteration => error
  check(error.result == :finished)
end
check(events == [:start,:fed,:end,:ensure])
begin; e.next; rescue StopIteration => error; check(error.result == :finished); end
check(e.rewind.equal?(e))
check(e.next == [1,2])

x=0
outer=Enumerator.new do |y|
  3.times do |i|
    inner=[i,i+10].each
    y << inner.next
    x += 1
    y << inner.next
  end
end
values=[]
6.times do |i|
  values << outer.next
  check(values.length == i+1)
end
check(values == [0,10,1,11,2,12] && x == 3)

# Lazy construction, appended arguments and method redefinition.
object=Object.new
def object.each(first,last)
  yield first
  yield last
  :returned
end
base=object.to_enum(:each,:a)
check(base.each.equal?(base))
check(base.each(:b).to_a == [:a,:b])
# mruby 4.0.0 ignores appended arguments when a block is supplied.
begin
  base.each(:b) { |v| v }
  raise 'expected argument error'
rescue ArgumentError
end
def object.each(first,last)
  yield [first,last]
  :changed
end
check(base.each(:b).to_a == [[:a,:b]])

# Method-backed enumeration must retain mutating return values.
a=[1,2,3]
check(a.map!.with_index { |v,i| v+i }.equal?(a))
check(a == [1,3,5])
check([1,2,3].zip(10..) == [[1,10],[2,11],[3,12]])
check(Enumerator.produce(2) { |v| v*2 }.take(4) == [2,4,8,16])

# Generator and Yielder; zero values versus a single nil or Array.
g=Enumerator::Generator.new { |y,mark| y.yield; y.yield(nil); y.yield([1,2]); mark }
all=[]
check(g.each(:done) { |*vs| all << vs } == :done)
check(all == [[],[nil],[[1,2]]])

# Receiver overrides still win over automatic Enumerator creation.
class EachOverride < Array
  def each
    :overridden
  end
end
check(EachOverride.new.each == :overridden)
puts 'CHIBURU_PROBE_PASS'
