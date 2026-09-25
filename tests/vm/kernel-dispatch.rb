def check(value)
  raise 'Kernel dispatch regression' unless value
end
def query_proc
  -> { -> { [block_given?, iterator?] }.call }
end
check(query_proc.call == [false, false])
check(query_proc {}.call == [true, true])
# A block supplied to Proc#call does not replace the defining method's block.
check(query_proc.call {} == [false, false])
def class_block_query
  result = nil
  Class.new { result = block_given? }
  result
end
check(class_block_query {})
klass = Class.new { define_method(:query) { block_given? } }
check(klass.new.query {})
check(!klass.new.query)
class DynamicKernel
  def respond_to_missing?(name, private_flag = false)
    return private_flag if name == :private_dynamic
    [1].each { return :truthy if name == :dynamic }
    false
  end
  def =~(other)
    [1].each { return :matched if other == 7 }
    nil
  end
end
obj = DynamicKernel.new
check(obj.respond_to?(:dynamic).equal?(true))
check(obj.respond_to?(:missing).equal?(false))
check(!obj.respond_to?(:private_dynamic))
check(obj.respond_to?(:private_dynamic, true))
check((obj !~ 7).equal?(false))
check((obj !~ 8).equal?(true))
x = 'one'
y = 'one'
def x.=~(value)
  value == :yes
end
check((x !~ :yes) == false)
check((x !~ :no) == true)
check(!y.respond_to?(:=~))
def x.!~(value)
  value
end
check((x !~ :custom) == :custom)
class MissingBase
  def method_missing(name, *args, **kw, &block)
    [name, args, kw, block.call]
  end
end
class MissingChild < MissingBase
  def absent(value, option:, &block)
    super
  end
end
check(MissingChild.new.absent(3, option: 4) { 5 } == [:absent, [3], {option: 4}, 5])
puts 'CHIBURU_PROBE_PASS'
