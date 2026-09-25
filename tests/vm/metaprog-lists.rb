def check(value, line)
  raise line.to_s unless value
end
module ListModule
  def from_module; end
end
class ListParent
  def inherited; end
  def hidden; end
  private :hidden
end
class ListChild < ListParent
  include ListModule
  def own; end
  def guarded; end
  protected :guarded
  def hidden_here; end
  private :hidden_here
end
check(ListChild.instance_methods(false).sort == [:guarded, :own].sort, 20)
check(ListChild.private_instance_methods(false) == [:hidden_here], 21)
check(ListChild.protected_instance_methods(false) == [:guarded], 22)
check(ListChild.public_instance_methods(false) == [:own], 23)
check(ListChild.instance_methods.include?(:inherited), 24)
check(ListChild.instance_methods.include?(:from_module), 25)
check(!ListChild.instance_methods.include?(:hidden), 26)
check(ListChild.new.private_methods.include?(:hidden), 27)
check(ListChild.new.public_methods(false) == [:own], 28)
check(ListModule.instance_methods == [:from_module], 29)
check(Object.instance_methods.include?(:to_s), 30)
check(Object.instance_methods(false) == [], 31)
check([].methods.include?(:push), 32)
check('x'.methods.include?(:length), 33)
check(1.methods.include?(:to_s), 34)
# Native names must be usable even when not mentioned by the application.
check(1.methods.all? { |name| name.to_s.size > 0 }, 36)
class ListChild
  undef inherited
end
check(!ListChild.instance_methods.include?(:inherited), 40)
o = ListChild.new
def o.only_here; end
check(o.singleton_methods == [:only_here], 43)
check(o.methods(false) == [:only_here], 44)
check(!ListChild.new.singleton_methods.include?(:only_here), 45)
puts 'CHIBURU_PROBE_PASS'
