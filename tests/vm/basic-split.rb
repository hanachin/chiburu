def check(value)
  raise 'basic split regression' unless value
end

check((-3).abs == 3)
check((-3.5).abs == 3.5)
check((-3).abs.-@ == -3)
check((-3).abs.+@ == 3)
check((-3.5).abs.-@ == -3.5)
check((-3.5).abs.+@ == 3.5)
check(3.to_i == 3)
check(3.75.to_i == 3)
check(3.to_f == 3.0)
check(3.5.to_f == 3.5)
check([].empty?)
check(''.empty?)
check({}.empty?)

class BasicSplitSample
  def initialize
    @value = 7
  end

  def value
    @value
  end
end

original = BasicSplitSample.new
copy = original.clone
check(copy.value == 7)
check(!copy.equal?(original))

puts 'CHIBURU_PROBE_PASS'
