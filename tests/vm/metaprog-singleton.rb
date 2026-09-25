def check(value)
  raise 'singleton mismatch' unless value
end
def expect(klass)
  begin
    yield
  rescue Exception => e
    raise unless e.kind_of?(klass)
    return
  end
  raise 'exception missing'
end
class SingletonBase
  def inherited; 4; end
end
n = 3
o = SingletonBase.new
check(o.define_singleton_method('answer') { |x| n + x } == :answer)
check(o.answer(2) == 5)
check(o.inherited == 4)
check(o.singleton_methods == [:answer])
check(!SingletonBase.new.respond_to?(:answer))
expect(ArgumentError) { o.answer }
p = proc { |x| x * 2 }
o.define_singleton_method(:double, &p)
check(o.double(3) == 6)
expect(ArgumentError) { o.define_singleton_method(:missing_block) }
expect(ArgumentError) { o.define_singleton_method(:two_args, p) }
expect(TypeError) { 1.define_singleton_method(:bad) {} }
expect(TypeError) { :a.define_singleton_method(:bad) {} }
expect(FrozenError) { [].freeze.define_singleton_method(:bad) {} }
expect(FrozenError) { o.freeze.define_singleton_method(:bad) {} }
puts 'CHIBURU_PROBE_PASS'
