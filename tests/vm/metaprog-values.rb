def expect_error(klass)
  caught = false
  begin
    yield
  rescue Exception => e
    raise unless e.kind_of?(klass)
    caught = true
  end
  raise unless caught
end

o = Object.new
outer = 10
raise unless o.instance_eval { |value| raise unless value.equal?(self); @a = outer; 12 } == 12
raise unless o.instance_variable_get(:@a) == 10
raise unless o.instance_variables == [:@a]
raise unless o.instance_eval { break 23 } == 23
raise unless 1.instance_eval { |x| self + x } == 2
expect_error(ArgumentError) { o.instance_eval }
expect_error(ArgumentError) { o.instance_eval(1, 2) {} }
o.instance_eval { def answer; 42; end }
raise unless o.answer == 42
raise if Object.new.respond_to?(:answer)
k = Class.new
k.instance_eval { def answer; 43; end }
raise unless k.answer == 43
raise if k.new.respond_to?(:answer)
class EvalOverride
  def instance_eval; 44; end
end
raise unless EvalOverride.new.instance_eval { 0 } == 44

def eval_return(object)
  object.instance_eval { return 45 }
  0
end
raise unless eval_return(o) == 45

module CVMixin
  @@mixed = 1
end
class CVParent
  @@parent = 2
  def parent_value; @@parent; end
end
class CVChild < CVParent
  include CVMixin
end
raise unless CVChild.class_variable_get(:@@mixed) == 1
raise unless CVChild.class_variable_set(:@@parent, 3) == 3
raise unless CVParent.new.parent_value == 3
raise unless CVChild.class_variables.include?(:@@mixed)
raise unless CVChild.class_variables.include?(:@@parent)
CVChild.class_variable_set(*[:@@nil_value, nil])
raise unless CVChild.class_variable_defined?(:@@nil_value)
raise unless CVChild.class_variable_get(:@@nil_value) == nil
raise unless CVChild.remove_class_variable(:@@nil_value) == nil
raise if CVChild.class_variable_defined?(:@@nil_value)
expect_error(NameError) { CVChild.remove_class_variable(:@@parent) }
expect_error(NameError) { CVChild.class_variable_get(:@@missing) }
['@@', '@@0', '@@x=', '@a', 'a'].each do |name|
  expect_error(NameError) { CVChild.class_variable_get(name) }
end
expect_error(TypeError) { CVChild.class_variable_set(true, 1) }
expect_error(TypeError) { CVChild.class_variable_get(1) }
expect_error(ArgumentError) { CVChild.class_variables(true, false) }
raise unless CVChild.class_variables(false) == []
name = '@@generated_' + 'name'
CVChild.class_variable_set(name, 4)
name.replace('@@changed')
raise unless CVChild.class_variables.map { |n| n.to_s }.include?('@@generated_name')
CVParent.freeze
expect_error(FrozenError) { CVChild.class_variable_set(:@@parent, 5) }
raise unless CVChild.class_variable_get(:@@parent) == 3
CVChild.freeze
expect_error(FrozenError) { CVChild.remove_class_variable(:@@missing) }
expect_error(TypeError) { 1.instance_eval { def invalid_method; end } }
o.freeze
expect_error(FrozenError) { o.instance_eval { def invalid_method; end } }
class RemoveExample
  def removed; 1; end
end
RemoveExample.remove_method('removed')
expect_error(NoMethodError) { RemoveExample.new.removed }
expect_error(NameError) { RemoveExample.remove_method('missing') }
expect_error(TypeError) { RemoveExample.remove_method(true) }
puts 'CHIBURU_PROBE_PASS'  
