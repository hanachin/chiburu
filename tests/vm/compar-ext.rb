raise 'integer with float bound' unless 1.clamp(1.5,3) == 1.5
raise 'bound identity type' unless (-3.0).clamp(0,10).class == Integer
raise 'one bound' unless 5.clamp(10) == 10
raise 'no bounds' unless 5.clamp(nil,nil) == 5
raise 'exclusive endless' unless 5.clamp(10...) == 10
raise 'string bounds' unless 'z'.clamp('a'..'f') == 'f'
raise 'symbol bounds' unless :z.clamp(:a,:f) == :f
class Score
  include Comparable
  attr_reader :value
  def initialize(value)
    @value=value
  end
  def <=>(other)
    @value <=> other.value
  end
end
low=Score.new(1)
high=Score.new(3)
x=Score.new(2)
raise 'custom middle' unless x.clamp(low,high).equal?(x)
raise 'custom lower' unless Score.new(0).clamp(low,high).equal?(low)
raise 'custom upper' unless Score.new(5).clamp(low,high).equal?(high)
begin
  1.clamp(2,0)
  raise 'bound order'
rescue ArgumentError => e
  raise 'bound message' unless e.message == 'min argument must be smaller than max argument'
end
begin
  1.clamp(0...2)
  raise 'exclusive finite'
rescue ArgumentError => e
  raise 'exclusive message' unless e.message == 'cannot clamp with an exclusive range'
end
begin
  1.clamp(0,'a')
  raise 'incomparable bounds'
rescue ArgumentError => e
  raise 'comparison message' unless e.message == 'comparison of Integer with String failed'
end
begin
  Object.new.clamp(0,1)
  raise 'non comparable receiver'
rescue NoMethodError
end
fake = Object.new
def fake.kind_of?(klass)
  klass == Range
end
def fake.begin
  1
end
def fake.end
  7
end
def fake.exclude_end?
  false
end
raise 'range conversion dispatch' unless 9.clamp(fake) == 7
class Integer
  def clamp(*args)
    :custom
  end
end
raise 'override' unless 4.clamp(0,1) == :custom
puts 'CHIBURU_PROBE_PASS'
