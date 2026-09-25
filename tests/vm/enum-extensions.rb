class Stream
  include Enumerable
  def each
    yield 1
    yield 2
    yield 3
    raise 'read too far'
  end
end
raise 'reflection' unless Stream.new.respond_to?(:take) && (1..3).respond_to?(:take)
raise 'take stop' unless Stream.new.take(2)==[1,2]
raise 'first stop' unless Stream.new.first==1
raise 'find stop' unless Stream.new.find_index(2)==1
raise 'predicate stop' unless Stream.new.any? { |v| v==2 }
raise 'take zero' unless Stream.new.take(0)==[]
raise 'break' unless (1..8).each_slice(2) { |v| break v }==[1,2]
raise 'cycle break' unless [1,2].cycle { |v| break 9 if v==2 }==9
raise 'none pattern' unless [1,2].none?(String)
raise 'numeric pattern' unless [1,2.5].all?(Numeric)
raise 'count block' unless (1..6).count { |v| v.odd? }==3
raise 'hash pairs' unless {a:1,b:2}.take(1)==[[:a,1]]
class Plain
  def each
    yield 1
  end
end
begin
  Plain.new.take(1)
  raise 'missing mixin accepted'
rescue NoMethodError
end
begin
  [1].take(-1)
  raise 'negative count'
rescue ArgumentError
end
raise 'method override' unless Class.new { include Enumerable; def take(n); 42; end }.new.take(1)==42
puts 'CHIBURU_PROBE_PASS'
