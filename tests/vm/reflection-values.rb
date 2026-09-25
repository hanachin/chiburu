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
module ListBase
  FIRST = 1
  class Nested; end
end
module ListMixin
  include ListBase
end
class ListParent
  include ListMixin
  OWN = 2
end
class ListChild < ListParent
  LAST = 3
end
raise unless ListChild.constants(false) == [:LAST]
raise unless ListChild.constants.include?(:Nested)
raise unless ListChild.constants.include?(:FIRST)
raise unless ListChild.constants.include?(:OWN)
raise unless ListChild.included_modules.include?(ListMixin)
raise unless ListChild.included_modules.include?(ListBase)
raise if ListChild.included_modules.include?(ListParent)
expect_error(ArgumentError) { ListChild.included_modules(true) }
raise unless [:z, :a, :aa].sort == [:a, :aa, :z]
raise unless (:a <=> 'a') == nil
raise unless (:a <=> :a) == 0
before = global_variables
$metaprog_added = nil
raise unless global_variables.include?(:$metaprog_added)
raise unless global_variables.size == before.size + 1
sc = o.singleton_class
raise unless sc.equal?(class << o; self end)
o.freeze
raise unless sc.frozen?
expect_error(TypeError) { 1.singleton_class }
expect_error(TypeError) { :a.singleton_class }
raise unless nil.singleton_class == NilClass
puts 'CHIBURU_PROBE_PASS'  
