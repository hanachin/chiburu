# Set stores membership in Hash so user-defined hash/eql? follow Hash semantics.
# @set initialize
 def __set_initialize(enum=nil, &block)
  @__set_hash = {}
  return self if enum.nil?
  raise ArgumentError, :'value must be enumerable'.to_s unless enum.respond_to?(:each)
  if block
    enum.each { |o| add(block.call(o)) }
  else
    merge(enum)
  end
  self
end
# @set_class []
def __set_create(*args)
  new(args)
end
# @set initialize_copy
def __set_copy(other)
  raise TypeError, :'initialize_copy should take same class object'.to_s unless other.is_a?(Set) && other.class == self.class
  @__set_hash = {}
  other.to_a.each { |o| @__set_hash[o] = true }
  self
end
# @set size length
def __set_size
  @__set_hash.size
end
# @set empty?
def __set_empty
  @__set_hash.empty?
end
# @set __set_modify
def __set_modify
  raise FrozenError, :'can\'t modify frozen Set'.to_s if frozen?
end
# @set clear
def __set_clear
  __set_modify
  @__set_hash.clear
  self
end
# @set to_a entries
def __set_to_a
  @__set_hash.keys
end
# @set include? member? ===
def __set_include(o)
  @__set_hash.key?(o)
end
# @set add <<
def __set_add(o)
  __set_modify
  @__set_hash[o] = true
  self
end
# @set add?
def __set_add_q(o)
  __set_modify
  return nil if include?(o)
  add(o)
end
# @set delete
def __set_delete(o)
  __set_modify
  @__set_hash.delete(o)
  self
end
# @set delete?
def __set_delete_q(o)
  __set_modify
  return nil unless include?(o)
  delete(o)
end
# @set merge
def __set_merge(enum)
  __set_modify
  raise ArgumentError, :'value must be enumerable'.to_s unless enum.respond_to?(:each)
  enum.each { |o| add(o) }
  self
end
# @set replace
def __set_replace(enum)
  clear
  merge(enum)
end
# @set subtract
def __set_subtract(enum)
  __set_modify
  raise ArgumentError, :'value must be enumerable'.to_s unless enum.respond_to?(:each)
  enum.each { |o| delete(o) }
  self
end
# @set union | +
def __set_union(enum)
  dup.merge(enum)
end
# @set difference -
def __set_difference(enum)
  dup.subtract(enum)
end
# @set intersection &
def __set_intersection(enum)
  raise ArgumentError, :'value must be enumerable'.to_s unless enum.respond_to?(:each)
  result = Set.new
  enum.each { |o| result.add(o) if include?(o) }
  result
end
# @set ^
def __set_xor(enum)
  other = Set.new(enum)
  (self | other) - (self & other)
end
# @set each
def __set_each(&block)
  return Enumerator.new(self, :each) unless block
  to_a.each(&block)
  self
end
# @set == eql?
def __set_equal(other)
  return true if equal?(other)
  return false unless other.is_a?(Set) && size == other.size
  to_a.each { |o| return false unless other.include?(o) }
  true
end
# @set hash
def __set_hash
  $__chiburu_set_hash_stack ||= []
  $__chiburu_set_hash_stack.each { |s| return 0 if equal?(s) }
  $__chiburu_set_hash_stack.push(self)
  begin
    h = size
    to_a.each { |o| h = h ^ o.hash }
    h
  ensure
    $__chiburu_set_hash_stack.pop
  end
end
# @set __set_check
def __set_check(other)
  raise ArgumentError, :'value must be a set'.to_s unless other.is_a?(Set)
end
# @set superset? >=
def __set_superset(other)
  __set_check(other)
  return false if size < other.size
  other.each { |o| return false unless include?(o) }
  true
end
# @set proper_superset? >
def __set_proper_superset(other)
  __set_check(other)
  size > other.size && superset?(other)
end
# @set subset? <=
def __set_subset(other)
  __set_check(other)
  other.superset?(self)
end
# @set proper_subset? <
def __set_proper_subset(other)
  __set_check(other)
  other.proper_superset?(self)
end
# @set intersect?
def __set_intersect(other)
  __set_check(other)
  to_a.each { |o| return true if other.include?(o) }
  false
end
# @set disjoint?
def __set_disjoint(other)
  !intersect?(other)
end
# @set <=>
def __set_cmp(other)
  return nil unless other.is_a?(Set)
  return 0 if self == other
  return -1 if proper_subset?(other)
  return 1 if proper_superset?(other)
  nil
end
# @set __set_flatten_into
def __set_flatten_into(result, path)
  path.each { |s| raise ArgumentError, :'tried to flatten recursive Set'.to_s if equal?(s) }
  path.push(self)
  begin
    to_a.each do |o|
      if o.is_a?(Set)
        o.__set_flatten_into(result, path)
      else
        result.add(o)
      end
    end
  ensure
    path.pop
  end
  result
end
# @set flatten
def __set_flatten
  __set_flatten_into(self.class.new, [])
end
# @set flatten!
def __set_flatten_bang
  __set_modify
  to_a.each { |o| return replace(flatten) if o.is_a?(Set) }
  nil
end
# @set delete_if
def __set_delete_if
  return Enumerator.new(self, :delete_if) unless block_given?
  __set_modify
  to_a.each { |o| delete(o) if yield(o) }
  self
end
# @set keep_if
def __set_keep_if
  return Enumerator.new(self, :keep_if) unless block_given?
  __set_modify
  to_a.each { |o| delete(o) unless yield(o) }
  self
end
# @set collect! map!
def __set_collect
  return Enumerator.new(self, :collect!) unless block_given?
  result = self.class.new
  each { |o| result.add(yield(o)) }
  replace(result)
end
# @set reject!
def __set_reject(&block)
  return Enumerator.new(self, :reject!) unless block
  n = size
  delete_if(&block)
  size == n ? nil : self
end
# @set select! filter!
def __set_select(&block)
  return Enumerator.new(self, :select!) unless block
  n = size
  keep_if(&block)
  size == n ? nil : self
end
# @set classify
def __set_classify
  return Enumerator.new(self, :classify) unless block_given?
  h = {}
  each { |o| key = yield(o); (h[key] ||= self.class.new).add(o) }
  h
end
# @set divide
def __set_divide(&block)
  return Enumerator.new(self, :divide) unless block
  raise NotImplementedError, :'Set#divide with 2 arity block is not implemented.'.to_s if block.arity == 2
  Set.new(classify(&block).values)
end
# @set inspect to_s
def __set_inspect
  $__chiburu_set_inspect_stack ||= []
  $__chiburu_set_inspect_stack.each { |s| return self.class.to_s + :'[...]'.to_s if equal?(s) }
  $__chiburu_set_inspect_stack.push(self)
  begin
    self.class.to_s + :'['.to_s + to_a.map { |o| o.inspect }.join(:', '.to_s) + :']'.to_s
  ensure
    $__chiburu_set_inspect_stack.pop
  end
end
# @set join
def __set_join(separator=:''.to_s)
  raise TypeError unless String === separator
  to_a.map { |o| o.to_s }.join(separator)
end
# @set reset
def __set_reset
  __set_modify
  @__set_hash.rehash
  self
end
# @set add_all
def __set_add_all(*args)
  merge(args)
end
# @set delete_all
def __set_delete_all(*args)
  subtract(args)
end
# @set include_all?
def __set_include_all(*args)
  args.each { |o| return false unless include?(o) }
  true
end
# @set include_any?
def __set_include_any(*args)
  args.each { |o| return true if include?(o) }
  false
end
# The method-backed Enumerator needed by Set. External iteration is separate.
# @enumerator initialize
def __set_enum_initialize(target, method=:each, *args)
  @__enum_target = target
  @__enum_method = method
  @__enum_args = args
end
# @enumerator each
def __set_enum_each(*args, &block)
  return self unless block
  @__enum_target.__send__(@__enum_method, *(@__enum_args + args), &block)
end
# @set sort
def __set_sort(&block)
  to_a.sort(&block)
end
# @set !=
def __set_not_equal(other)
  !(self == other)
end
# @enumerator to_a entries
def __set_enum_to_a
  result = []
  each { |o| result.push(o) }
  result
end
