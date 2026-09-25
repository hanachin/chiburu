class NativeAliasObject
  alias native_inspect inspect
  alias native_text to_s
  def inspect; 'replacement'; end
  def to_s; 'replacement text'; end
end
o = NativeAliasObject.new
raise unless o.inspect == 'replacement'
raise unless o.to_s == 'replacement text'
raise unless o.native_inspect == o.native_text
raise if o.native_inspect == 'replacement'
raise unless o.send(:native_inspect) == o.native_inspect
begin
  o.native_inspect(1)
  raise 'alias accepted an extra argument'
rescue ArgumentError
end
class << o
  undef inspect
end
raise if o.respond_to?(:inspect)
begin
  o.inspect
  raise 'undefined method called'
rescue NoMethodError
end
raise unless o.native_inspect == o.native_text
x = Object.new
raise unless x.respond_to?(:inspect)
original = x.inspect
class << x
  alias inspect2 inspect
  undef inspect
end
raise unless x.inspect2 == original
begin
  class << x
    alias missing_copy missing_original
  end
  raise 'missing alias accepted'
rescue NameError
end
puts 'CHIBURU_PROBE_PASS'
