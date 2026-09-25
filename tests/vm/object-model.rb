def check(value)
  raise 'object model regression' unless value
end
check(Object.superclass == BasicObject)
# Captured state survives a method definition and a Proc subclass wrapper.
events = []
worker = Class.new(Proc) do
  define_method(:initialize) { events << :created }
end
captured = 7
callback = worker.new { |n| captured + n }
check(callback.class == worker)
check(callback.call(5) == 12)
check(events == [:created])
# Include callbacks run right-to-left for multiple arguments.
$included = []
module FirstMixin
  VALUE = 11
  def self.included(base); $included << :first; end
  def answer; 11; end
end
module SecondMixin
  def self.included(base); $included << :second; end
end
klass = Class.new { include FirstMixin, SecondMixin }
check($included == [:second, :first])
check(klass.const_get(:VALUE) == 11)
check(klass.include?(FirstMixin))
check(klass.new.answer == 11)
klass.const_set(:LOCAL, 3)
check(klass.__send__(:remove_const, :LOCAL) == 3)
check(!klass.const_defined?(:LOCAL))
# Visibility belongs to the definition context, including a captured lambda.
definer = nil
private_class = Class.new do
  private
  definer = -> { def hidden; :hidden; end }
end
definer.call
object = private_class.new
# mruby reports private methods through respond_to? as well.
check(object.respond_to?(:hidden))
check(object.respond_to?(:hidden, true))
check(object.__send__(:hidden) == :hidden)
caught = false
begin
  object.hidden
rescue NoMethodError
  caught = true
end
check(caught)
private_class.class_eval { def exposed; :exposed; end }
check(object.exposed == :exposed)
# Entering a singleton body must preserve live outer locals and freezing.
plain = Object.new
singleton = class << plain; self; end
plain.freeze
check(singleton.frozen?)
check(plain.frozen?)
puts 'CHIBURU_PROBE_PASS'
