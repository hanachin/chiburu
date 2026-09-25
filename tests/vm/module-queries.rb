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
values = [QueryChild.const_defined?(:VALUE), QueryChild.const_defined?(:VALUE,false), QueryChild.const_defined?("OWN",false), QueryChild.const_defined?(:MIXED), QueryMixin.const_defined?(:String), QueryParent.const_defined?(:String), QueryChild.method_defined?(:mixed_method), QueryChild.method_defined?("inherited_method"), QueryChild.method_defined?(:absent_method), NilClass.method_defined?(:new)]
raise "unexpected result" unless values == [true,false,true,true,false,true,true,true,false,false]
puts "CHIBURU_PROBE_PASS"
