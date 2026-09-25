raise 'radix' unless Integer('0b1010')==10 && Integer('ff',16)==255
raise 'float radix' unless Float('0x10')==16.0
raise 'float decimal' unless Float('1_2.3_4e+1')==123.4
['-0x10','+0x10','1_e2','1e_2','1__2','1.2x','1_'].each do |s|
  begin
    Float(s)
    raise 'invalid Float accepted'
  rescue ArgumentError
  end
end
begin
  Integer('08')
  raise 'invalid octal'
rescue ArgumentError
end
class Coerce
  def to_ary; [7]; end
  def to_a; [99]; end
  def to_str; 'str'; end
  def to_s; 'fallback'; end
  def to_int; 8; end
  def to_i; 99; end
  def to_f; 1.5; end
  def to_hash; {a:1}; end
end
v=Coerce.new
raise 'array protocol' unless Array(v)==[99]
raise 'string protocol' unless String(v)=='fallback'
begin
  Integer(v)
  raise 'custom Integer accepted'
rescue TypeError
end
begin
  Float(v)
  raise 'custom Float accepted'
rescue TypeError
end
begin
  Hash(v)
  raise 'custom Hash accepted'
rescue TypeError
end
raise 'keywords' unless Hash(a:2)=={a:2} && Array(a:2)==[[:a,2]]
class BadCoerce
  def to_int; '1'; end
  def to_f; 1; end
  def to_a; 1; end
end
begin
  Integer(BadCoerce.new)
  raise 'invalid to_int'
rescue TypeError
end
begin
  Float(BadCoerce.new)
  raise 'invalid to_f'
rescue TypeError
end
bad=BadCoerce.new
raise 'Array fallback' unless Array(bad)==[bad]
puts 'CHIBURU_PROBE_PASS'
raise 'range array protocol' unless Array(1..2)==[1,2]
def kernel_method_name_probe
  [__method__, __callee__]
end
raise 'method names' unless kernel_method_name_probe==[:kernel_method_name_probe,:kernel_method_name_probe]
begin
  fail 'kernel fail'
rescue RuntimeError
else
  raise 'fail alias'
end
