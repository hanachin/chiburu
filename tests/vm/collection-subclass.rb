def check(value)
  raise 'collection subclass mismatch' unless value
end
class Numbers < Array
  def initialize(value)
    self << value
  end
  def total
    self[0] + self[1]
  end
end
a = Numbers[4, 5]
check(a.class == Numbers)
check(a.total == 9)
check(a.dup.class == Numbers)
check(Numbers.new(8)[0] == 8)
class Labels < Hash
  def initialize
    self[:label] = 9
  end
  def answer
    self[:label]
  end
end
h = Labels.new
check(h.class == Labels)
check(h.answer == 9)
check(h.dup.class == Labels)
class IndexBase
  def [](index)
    index + 10
  end
end
class IndexChild < IndexBase
  def [](index)
    super + 1
  end
end
check(IndexChild.new[0] == 11)
puts 'CHIBURU_PROBE_PASS'
