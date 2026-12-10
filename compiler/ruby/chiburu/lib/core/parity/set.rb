# Ported from the previous Rust Chiburu runtime/core/set-extra.rb.
# Membership uses the shared Hash hash/eql? and insertion-order contracts.
class Set
  include Enumerable
   def initialize(enum=nil, &block)
    @__set_hash = {}
    return self if enum.__core_nil
    raise ArgumentError, :'value must be enumerable'.to_s unless enum.respond_to?(:each)
    if block
      enum.each { |o| add(block.call(o)) }
    else
      merge(enum)
    end
    self
  end
  def self.[](*args)
    new(args)
  end
  def initialize_copy(other)
    raise TypeError, :'initialize_copy should take same class object'.to_s unless other.__core_type(Set) && other.class == self.class
    # Preserve the backing Hash's stored key hashes. Re-inserting elements
    # would silently repair keys whose hash changed after insertion.
    @__set_hash = other.instance_variable_get(:@__set_hash).dup
    self
  end
  def size
    @__set_hash.size
  end
  alias length size
  def empty?
    @__set_hash.empty?
  end
  def __set_modify
    raise FrozenError, :'can\'t modify frozen Set'.to_s if __core_frozen
  end
  def clear
    __set_modify
    @__set_hash.clear
    self
  end
  def to_a
    @__set_hash.keys
  end
  alias entries to_a
  def include?(o)
    @__set_hash.key?(o)
  end
  alias member? include?
  alias === include?
  def add(o)
    __set_modify
    @__set_hash[o] = true
    self
  end
  alias << add
  def add?(o)
    __set_modify
    return nil if include?(o)
    add(o)
  end
  def delete(o)
    __set_modify
    @__set_hash.delete(o)
    self
  end
  def delete?(o)
    __set_modify
    return nil unless include?(o)
    delete(o)
  end
  def merge(enum)
    __set_modify
    raise ArgumentError, :'value must be enumerable'.to_s unless enum.respond_to?(:each)
    enum.each { |o| add(o) }
    self
  end
  def replace(enum)
    clear
    merge(enum)
  end
  def subtract(enum)
    __set_modify
    raise ArgumentError, :'value must be enumerable'.to_s unless enum.respond_to?(:each)
    enum.each { |o| delete(o) }
    self
  end
  def union(enum)
    dup.merge(enum)
  end
  alias | union
  alias + union
  def difference(enum)
    dup.subtract(enum)
  end
  alias - difference
  def intersection(enum)
    raise ArgumentError, :'value must be enumerable'.to_s unless enum.respond_to?(:each)
    result = Set.new
    enum.each { |o| result.add(o) if include?(o) }
    result
  end
  alias & intersection
  def ^(enum)
    other = Set.new(enum)
    (self | other) - (self & other)
  end
  def each(&block)
    return to_enum(:each) unless block
    to_a.each(&block)
    self
  end
  def ==(other)
    return true if __core_identity(other)
    return false unless other.__core_type(Set) && size == other.size
    to_a.each { |o| return false unless other.include?(o) }
    true
  end
  alias eql? ==
  def hash
    $__chiburu_set_hash_stack ||= []
    $__chiburu_set_hash_stack.each { |s| return 0 if __core_identity(s) }
    $__chiburu_set_hash_stack.push(self)
    begin
      h = size
      to_a.each { |o| h = h ^ o.hash }
      h
    ensure
      $__chiburu_set_hash_stack.pop
    end
  end
  def __set_check(other)
    raise ArgumentError, :'value must be a set'.to_s unless other.__core_type(Set)
  end
  def superset?(other)
    __set_check(other)
    return false if size < other.size
    other.each { |o| return false unless include?(o) }
    true
  end
  alias >= superset?
  def proper_superset?(other)
    __set_check(other)
    size > other.size && superset?(other)
  end
  alias > proper_superset?
  def subset?(other)
    __set_check(other)
    other.superset?(self)
  end
  alias <= subset?
  def proper_subset?(other)
    __set_check(other)
    other.proper_superset?(self)
  end
  alias < proper_subset?
  def intersect?(other)
    raise ArgumentError, :'value must be enumerable'.to_s unless other.respond_to?(:each)
    other.each { |o| return true if include?(o) }
    false
  end
  def disjoint?(other)
    raise ArgumentError, :'value must be enumerable'.to_s unless other.respond_to?(:each)
    other.each { |o| return false if include?(o) }
    true
  end
  def <=>(other)
    return nil unless other.__core_type(Set)
    return 0 if self == other
    return -1 if proper_subset?(other)
    return 1 if proper_superset?(other)
    nil
  end
  def __set_flatten_into(result, path)
    path.each { |s| raise ArgumentError, :'tried to flatten recursive Set'.to_s if __core_identity(s) }
    path.push(self)
    begin
      to_a.each do |o|
        if o.__core_type(Set)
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
  def flatten
    __set_flatten_into(self.class.new, [])
  end
  def flatten!
    __set_modify
    to_a.each { |o| return replace(flatten) if o.__core_type(Set) }
    nil
  end
  def delete_if
    return to_enum(:delete_if) unless __core_block_given
    __set_modify
    to_a.each { |o| delete(o) if yield(o) }
    self
  end
  def keep_if
    return to_enum(:keep_if) unless __core_block_given
    __set_modify
    to_a.each { |o| delete(o) unless yield(o) }
    self
  end
  def collect!
    return to_enum(:collect!) unless __core_block_given
    result = self.class.new
    each { |o| result.add(yield(o)) }
    replace(result)
  end
  alias map! collect!
  def reject!(&block)
    return to_enum(:reject!) unless block
    n = size
    delete_if(&block)
    size == n ? nil : self
  end
  def select!(&block)
    return to_enum(:select!) unless block
    n = size
    keep_if(&block)
    size == n ? nil : self
  end
  alias filter! select!
  def classify
    return to_enum(:classify) unless __core_block_given
    h = {}
    each { |o| key = yield(o); (h[key] ||= self.class.new).add(o) }
    h
  end
  def divide(&block)
    return to_enum(:divide) unless block
    return Set.new(classify(&block).values) unless block.arity==2
    values=to_a; n=values.size; edges=[]; i=0
    while i<n
      row=[];j=0
      while j<n
        row << j if block.call(values[i],values[j]);j+=1
      end
      edges << row;i+=1
    end
    reachable=[];i=0
    while i<n
      seen={i=>true};todo=[i];at=0
      while at<todo.size
        edges[todo[at]].each{|target|unless seen.key?(target);seen[target]=true;todo<<target;end}
        at+=1
      end
      reachable<<seen;i+=1
    end
    assigned={};groups=Set.new;i=0
    while i<n
      unless assigned.key?(i)
        group=self.class.new;j=0
        while j<n
          if reachable[i].key?(j) && reachable[j].key?(i)
            group.add(values[j]);assigned[j]=true
          end
          j+=1
        end
        groups.add(group)
      end
      i+=1
    end
    groups
  end
  def inspect
    $__chiburu_set_inspect_stack ||= []
    $__chiburu_set_inspect_stack.each { |s| return self.class.to_s + :'[...]'.to_s if __core_identity(s) }
    $__chiburu_set_inspect_stack.push(self)
    begin
      self.class.to_s + :'['.to_s + to_a.map { |o| o.inspect }.join(:', '.to_s) + :']'.to_s
    ensure
      $__chiburu_set_inspect_stack.pop
    end
  end
  alias to_s inspect
  def join(separator=:''.to_s)
    raise TypeError unless String === separator
    to_a.map { |o| o.to_s }.join(separator)
  end
  def reset
    __set_modify
    @__set_hash.rehash
    self
  end
  def add_all(*args)
    merge(args)
  end
  def delete_all(*args)
    subtract(args)
  end
  def include_all?(*args)
    args.each { |o| return false unless include?(o) }
    true
  end
  def include_any?(*args)
    args.each { |o| return true if include?(o) }
    false
  end
  # The method-backed Enumerator needed by Set. External iteration is separate.
  def sort(&block)
    to_a.sort(&block)
  end
  def !=(other)
    !(self == other)
  end
end
