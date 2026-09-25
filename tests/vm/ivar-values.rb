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

class IvarExample
  attr_accessor :value
  attr_reader :other
  def initialize
    @other = 2
  end
end
o = IvarExample.new
o.value = 1
raise unless o.instance_variable_get(:@value) == 1
raise unless o.instance_variable_set('@value', 3) == 3 && o.value == 3
raise unless o.instance_variables.include?(:@value) && o.instance_variables.include?(:@other)
o.instance_variable_set(:@nil_value, nil)
raise unless o.instance_variable_defined?(:@nil_value)
raise unless o.instance_variable_get(:@missing) == nil
raise if o.instance_variable_defined?(:@missing)
raise unless o.respond_to?(:instance_variables)

['@0', '@a@b', '@@a', '@', '', 'a'].each do |name|
  expect_error(NameError) { o.instance_variable_get(name) }
  expect_error(NameError) { o.instance_variable_set(name, 1) }
  expect_error(NameError) { o.instance_variable_defined?(name) }
end
expect_error(NameError) { o.instance_variable_set(:bad, 1) }
[123, nil, true, false, Object.new].each do |key|
  expect_error(TypeError) { o.instance_variable_get(key) }
end
expect_error(ArgumentError) { o.instance_variable_get }
expect_error(ArgumentError) { o.instance_variable_set(:@a) }
expect_error(ArgumentError) { o.instance_variables(1) }

args = [:@splat_value, 7]
o.instance_variable_set(*args)
raise unless o.instance_variable_get(*[:@splat_value]) == 7
raise unless o.instance_variable_defined?(*[:@splat_value])

name = '@dynamic_' + 'name'
o.instance_variable_set(name, 8)
name.replace('@renamed')
raise unless o.instance_variables.include?(:@dynamic_name)
raise unless o.instance_variable_get(:@dynamic_name) == 8
# A name absent from the bytecode symbol table must survive String mutation too.
name = '@generated_' + 'ivar'
o.instance_variable_set(name, 9)
name.replace('@changed')
raise unless o.instance_variables.map { |n| n.to_s }.include?('@generated_ivar')
o.instance_variable_set('@日本語', 10)
raise unless o.instance_variable_get('@日本語') == 10

class IvarNames
  attr_accessor :readout
end
n = IvarNames.new
n.readout = 1
raise unless n.instance_variables.map { |v| v.to_s } == ['@readout']

o.freeze
expect_error(FrozenError) { o.instance_variable_set(:@value, 4) }
raise unless o.instance_variable_get(:@value) == 3

class IvarOverride
  def instance_variable_get(name); 42; end
  def instance_variable_set(name, value); 43; end
  def instance_variable_defined?(name); 44; end
  def instance_variables; 45; end
end
x = IvarOverride.new
raise unless x.instance_variable_get(:@a) == 42
raise unless x.instance_variable_set(:@a, 1) == 43
raise unless x.instance_variable_defined?(:@a) == 44
raise unless x.instance_variables == 45

c = Class.new
c.instance_variable_set(:@class_value, 11)
raise unless c.instance_variable_get(:@class_value) == 11
raise unless c.instance_variables == [:@class_value]
c.freeze
expect_error(FrozenError) { c.instance_variable_set(:@class_value, 12) }
m = Module.new
m.instance_variable_set(:@module_value, 13)
raise unless m.instance_variable_get(:@module_value) == 13
raise unless nil.instance_variable_get(:@a) == nil
raise if nil.instance_variable_defined?(:@a)
raise unless nil.instance_variables == []
expect_error(ArgumentError) { nil.instance_variable_set(:@a, 1) }
puts 'CHIBURU_PROBE_PASS'
