def check(value)
  raise 'dynamic class regression' unless value
end
first = Class.new
second = Class.new
check(!first.equal?(second))
check(first.new.class == first)
check(first.class == Class)
seen = nil
klass = Class.new do |created|
  seen = created
  check(self == created)
  attr_accessor :value
  def initialize(value)
    @value = value
    :ignored
  end
  def answer
    @value + 1
  end
end
check(seen == klass)
check(klass.alias_method(:also_answer, :answer).equal?(klass))
child = Class.new(klass)
check(child.new(41).answer == 42)
check(child.new(3).class == child)
check(Class.new { :ignored }.class == Class)
hash_class = Class.new(Hash) { attr_accessor :label }
hash = hash_class.new(:missing)
hash.label = :ok
hash[:key] = 42
check(hash.label == :ok)
check(hash[:key] == 42)
check(hash[:other] == :missing)
check(hash.class == hash_class)
copy = hash.dup
check(copy.label == :ok)
copy.label = :changed
check(hash.label == :ok)
check(copy[:other] == :missing)
check(Class.new(hash_class).new(7)[:missing] == 7)
hash = hash_class.new { |h, key| h[key] = 9 }
check(hash[:other] == 9)
check(hash[:other] == 9)
array_class = Class.new(Array)
check(array_class.new.class == array_class)
check(array_class[1, 2] == [1, 2])
[1, nil, Object.new].each do |parent|
  raised = false
  begin
    Class.new(parent)
  rescue TypeError
    raised = true
  end
  check(raised)
end
raised = false
begin
  Class.new(Object, Object)
rescue ArgumentError
  raised = true
end
check(raised)
check(Class.new { break 7 } == 7)
check(Class.new(&->(created) { return :ignored }).class == Class)
check(Class.new { next :ignored }.class == Class)
module NotAClass; end
raised = false
begin
  Class.new(NotAClass)
rescue TypeError
  raised = true
end
check(raised)
def class_nonlocal_return
  Class.new { return :returned }
  :wrong
end
check(class_nonlocal_return == :returned)
puts 'CHIBURU_PROBE_PASS'  
