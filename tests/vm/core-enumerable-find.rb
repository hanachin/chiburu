class FindSequence
  include Enumerable
  def each
    yield 1
    yield 2
    raise 'find did not stop'
  end
end
raise unless FindSequence.new.find { |v| v == 2 } == 2
raise unless FindSequence.new.detect { |v| v == 1 } == 1
class FindPairs
  include Enumerable
  def each
    yield :a, 1
    yield :b, 2
  end
end
raise unless FindPairs.new.find { |key, value| value == 2 } == [:b, 2]
raise unless FindPairs.new.find(proc { :none }) { false } == :none
raise unless FindPairs.new.find { false }.nil?
class FindOverride
  include Enumerable
  def find; :own; end
end
raise unless FindOverride.new.find == :own
# Repeated native Array searches must not allocate one rest array per element.
items = Array.new(1500) { |i| i }
raise unless items.find { |v| v == 1499 } == 1499
raise unless [1, 2, 3].detect { |v| v == 2 } == 2
begin
  [].find(false) { true }
  raise 'false fallback was ignored'
rescue NoMethodError
end
class FindArray < Array
  def each
    yield :custom
  end
end
raise unless FindArray.new.find { true }.nil?
raise unless FindArray.new.detect { true } == :custom
class FindArrayAccess < Array
  def size; 0; end
  def [](i); :wrong; end
end
a = FindArrayAccess.new
a << :actual
raise unless a.find { true }.nil?

puts 'CHIBURU_PROBE_PASS'
