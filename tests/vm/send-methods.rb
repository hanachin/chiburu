module QueryMixin
  MIXED = nil
  def mixed_method; 1; end
end
class QueryParent
  VALUE = nil
  def inherited_method; 2; end
end
class QueryChild < QueryParent
  include QueryMixin
  OWN = 3
end
class SendExample
  def call_value(x); yield x + 1; end
  def missing_constant; AbsentProbeConstant; end
  def named(value:); value; end
end
obj = SendExample.new
missing = false
begin
  obj.__send__(:missing_constant)
rescue NameError
  missing = true
end
values = [obj.__send__(:call_value, 3) { |x| x * 2 }, obj.send("named", value: 7), "word".intern == :word, missing]
raise "unexpected result" unless values == [8,7,true,true]
puts "CHIBURU_PROBE_PASS"
