def check(value)
  raise 'native class reopen regression' unless value
end
class Array
  def size; 99; end
  def native_class_label; :array; end
end
class String
  def size; 88; end
end
class Hash
  def size; 77; end
end
class Integer
  def native_class_label; :integer; end
end
check([].size == 99)
check([1].native_class_label == :array)
check(''.size == 88)
check({}.size == 77)
check(1.native_class_label == :integer)
check([1,2].length == 2)
check('abc'.length == 3)
puts 'CHIBURU_PROBE_PASS'
