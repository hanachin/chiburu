class OrderedValue
  include Comparable
  attr_reader :value
  def initialize(value)
    @value = value
  end
  def <=>(other)
    other.kind_of?(OrderedValue) ? @value <=> other.value : nil
  end
end
class OrderedChild < OrderedValue
end
lo = OrderedChild.new(2)
hi = OrderedValue.new(5)
raise 'operators' unless lo < hi && lo <= hi && hi > lo && hi >= lo
raise 'equality' unless lo == OrderedValue.new(2)
raise 'unrelated equality' if lo == nil
raise 'between' unless lo.between?(OrderedValue.new(1), hi)
raise 'reflect' unless lo.respond_to?(:<) && lo.kind_of?(Comparable)
begin
  lo < nil
  raise 'missing error'
rescue ArgumentError
end
class ReverseValue < OrderedValue
  def <(other)
    super(other) == false
  end
end
raise 'override super' unless ReverseValue.new(5) < lo
class StopBeforeUpper
  include Comparable
  def <=>(other)
    raise TypeError if other == :upper
    -1
  end
end
raise 'between short circuit' if StopBeforeUpper.new.between?(:lower, :upper)
puts 'CHIBURU_PROBE_PASS'
