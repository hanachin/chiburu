class AddKey
  def initialize(id); @id = id; end
  def id; @id; end
  def hash; 7; end
  def eql?(other); other.is_a?(AddKey) && @id == other.id; end
end
k = AddKey.new(1)
h = {**{k => :old}, AddKey.new(1) => :new, AddKey.new(2) => :second}
raise unless h.size == 2
raise unless h[k] == :new
raise unless h[AddKey.new(2)] == :second
source = {a: 1}
h = {**source, b: 2, a: 3}
raise unless h == {a: 3, b: 2}
raise unless source == {a: 1}
raise unless {}.merge(a: 1) == {a: 1}
h = {}
h.merge!(a: 2)
h.update(b: 3)
raise unless h == {a: 2, b: 3}
puts 'CHIBURU_PROBE_PASS'
