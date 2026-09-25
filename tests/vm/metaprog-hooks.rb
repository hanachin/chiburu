def expect_error(klass)
  caught = false
  begin
    yield
  rescue Exception => error
    raise unless error.kind_of?(klass)
    caught = true
  end
  raise unless caught
end
class Hooks
  @events = []
  def a; 1; end
  def b; 2; end
  def c; 3; end
  def d; 4; end
  def self.events; @events; end
  def self.method_removed(name)
    @events << name
    remove_method(:c) if name == :a
    :ignored_return
  end
  def self.method_undefined(name)
    @events << name
    :ignored_return
  end
end
raise unless Hooks.remove_method(:a, 'b').equal?(Hooks)
raise unless Hooks.events == [:a, :c, :b]
raise unless Hooks.undef_method(:d).nil?
raise unless Hooks.events == [:a, :c, :b, :d]
expect_error(NameError) { Hooks.undef_method(:missing) }
raise unless Hooks.remove_method(:d).equal?(Hooks)
raise unless Hooks.remove_method.equal?(Hooks)
raise unless Hooks.undef_method.nil?
expect_error(NoMethodError) { Hooks.new.d }
Hooks.freeze
expect_error(FrozenError) { Hooks.remove_method }
raise unless Hooks.undef_method.nil?
expect_error(FrozenError) { Hooks.remove_method(:missing) }

class HookException
  def a; end
  def b; end
  def self.method_removed(name)
    raise ArgumentError
  end
end
expect_error(ArgumentError) { HookException.remove_method(:a, :b) }
expect_error(NoMethodError) { HookException.new.a }
HookException.new.b
puts 'CHIBURU_PROBE_PASS'
