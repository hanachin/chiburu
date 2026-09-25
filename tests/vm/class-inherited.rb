def check(value)
  raise 'inherited regression' unless value
end
$events = []
class Parent
  def self.inherited(child)
    $events << [self, child]
    :ignored
  end
end
class Named < Parent
  $events << :body
end
check($events == [[Parent, Named], :body])
class Named; end
check($events.size == 2)
$events = []
class Grandchild < Named; end
check($events == [[Named, Grandchild]])
$events = []
anonymous = Class.new(Parent) { $events << :body }
check($events == [:body, [Parent, anonymous]])
check(anonymous.superclass == Parent)
check(Named.superclass == Parent)
check(Parent.superclass == Object)
check(Class.new(Hash).superclass == Hash)
check(Class.new(Array).superclass == Array)
$events = []
plain = Class.new(Parent)
check($events == [[Parent, plain]])
$events = []
klass = Class.new(Parent, &->(c) { return :ignored })
check($events == [[Parent, klass]])
$events = []
check(Class.new(Parent) { break :escaped } == :escaped)
check($events == [])
class WithSuper < Parent
  def self.inherited(child)
    super
    $events << :after_super
  end
end
$events = []
Class.new(WithSuper)
check($events.size == 2)
check($events[1] == :after_super)
class NoopParent
  def self.inherited(child)
    super
    $events << :after_noop
  end
end
$events = []
Class.new(NoopParent)
check($events == [:after_noop])
puts 'CHIBURU_PROBE_PASS'
