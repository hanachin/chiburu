def check(value)
  raise 'inherited control flow regression' unless value
end
$events = []
class Parent
  def self.inherited(child)
    $events << :inherited
    child.new.answer
  end
end
klass = Class.new(Parent) do
  def answer; 42; end
  begin
    $events << :body
  ensure
    $events << :ensure
  end
end
check($events == [:body, :ensure, :inherited])
check(klass.new.answer == 42)
$events = []
begin
  Class.new(Parent) { raise 'body failure' }
rescue RuntimeError
  $events << :rescued
end
check($events == [:rescued])
class Reject
  def self.inherited(child)
    raise 'rejected'
  end
end
$events = []
begin
  class Rejected < Reject
    $events << :body
  end
rescue RuntimeError
  $events << :rescued
end
check($events == [:rescued])
$events = []
begin
  Class.new(Reject) { $events << :body }
rescue RuntimeError
  $events << :rescued
end
check($events == [:body, :rescued])
def escaped_class
  Class.new(Parent) do
    begin
      return :returned
    ensure
      $events << :ensure
    end
  end
end
$events = []
check(escaped_class == :returned)
check($events == [:ensure])
$events = []
check(Class.new(Parent) { begin; break :escaped; ensure; $events << :ensure; end } == :escaped)
check($events == [:ensure])
$events = []
klass = Class.new(Parent) do
  def answer; 42; end
  begin
    next :ignored
  ensure
    $events << :ensure
  end
end
check($events == [:ensure, :inherited])
check(klass.new.answer == 42)
puts 'CHIBURU_PROBE_PASS'
