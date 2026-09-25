def check(value)
  raise 'native class copy regression' unless value
end
array_class = Array.dup
string_class = String.dup
range_class = Range.dup
check(array_class != Array)
check(string_class != String)
check(range_class != Range)
check(array_class.superclass == Object)
check(string_class.superclass == Object)
check(range_class.superclass == Object)
check(array_class.name.nil?)
array = array_class.new(3, 7)
string = string_class.new('hello')
range = range_class.new(2, 5, true)
check(array == [7, 7, 7])
check(string == 'hello')
check(range.begin == 2 && range.end == 5 && range.exclude_end?)
check(array.class == array_class)
check(string.class == string_class)
check(range.class == range_class)
string << '!'
check(string == 'hello!' && string.class == string_class)
check(Array.new(1) == [nil])
check(String.new('original') == 'original')
puts 'CHIBURU_PROBE_PASS'
