# Internal helpers used by case splats and ARYCAT; caller keeps original opcode.
def __case_eqq(value)
  return false if equal?(nil)
  if is_a?(Array)
    values = self
  elsif respond_to?(:to_a)
    values = to_a
    return self === value if values.nil?
    raise TypeError unless values.is_a?(Array)
  else
    return !!(self === value)
  end
  i = 0
  size = values.length
  while i < size
    return true if values[i] === value
    i += 1
  end
  false
end

def __vm_splat
  values = respond_to?(:to_a) ? to_a : nil
  return [self] if values.nil?
  raise TypeError unless values.is_a?(Array)
  values
end

# Pattern helpers read entries directly: Hash#[] and defaults are not consulted.
def __core_hash_pat_values(keys)
  raise TypeError unless Array === keys
  values = []
  i = 0
  while i < keys.__vm_iter_size
    slot = __vm_hash_find(keys.__vm_iter_get(i))
    return false if slot.nil?
    values << __vm_iter_get(slot)
    i += 1
  end
  values
end

def __core_hash_except(keys)
  raise TypeError unless Array === keys
  result = {}
  i = 0
  while i < __vm_iter_size
    key = __vm_iter_key(i)
    j = 0
    found = false
    while j < keys.__vm_iter_size
      if key == keys.__vm_iter_get(j)
        found = true
        break
      end
      j += 1
    end
    result[key] = __vm_iter_get(i) unless found
    i += 1
  end
  result
end

# This target has no process execution facility (mruby MRB_NO_IO_POPEN).
def __core_backtick(command)
  raise NotImplementedError
end

# HASHADD must use hash/eql? callbacks but bypass a Hash subclass's []=.
def __core_hash_add(entries)
  i = 0
  while i < entries.__vm_iter_size
    __vm_hash_store(entries.__vm_iter_get(i), entries.__vm_iter_get(i + 1))
    i += 2
  end
  self
end

# throw recognizes this retained frame, using identity of the tag in R1.
def __core_catch(tag = Object.new, &block)
  block.call(tag)
end

def __core_uncaught_throw(tag, value)
  __vm_throw_error(tag, value, tag.inspect)
end

def __core_method(name)
  found = __vm_method_lookup(name)
  return found unless found.nil?
  if respond_to?(:respond_to_missing?, true) && respond_to_missing?(name, true)
    return __vm_missing_method(name)
  end
  raise NameError
end

def __core_method_to_proc
  m = self
  lambda { |*args, **opts, &block| m.call(*args, **opts, &block) }
end

def __core_method_left(other)
  ->(*args, **opts, &block) { call(other.call(*args, **opts, &block)) }
end

def __core_method_right(other)
  ->(*args, **opts, &block) { other.call(call(*args, **opts, &block)) }
end

def __core_uncaught_throw_new(tag, value)
  __vm_throw_new(tag, value, tag.inspect)
end

# mruby-toplevel-ext: main delegates inclusion to Object.
def __core_toplevel_include(*modules)
  Object.include(*modules)
end

# mruby-range-ext. Kept separate from the core Range endpoint accessors.
def __range_ext_first(*args)
  raise RangeError if self.begin.nil?
  return self.begin if args.empty?
  raise ArgumentError unless args.length == 1
  n = args[0]
  unless Integer === n
    raise TypeError unless n.respond_to?(:to_int)
    n = n.to_int
    raise TypeError unless Integer === n
  end
  raise ArgumentError if n < 0
  out = []
  each do |v|
    break if n <= 0
    out.push(v)
    n -= 1
  end
  out
end

def __range_ext_last(*args)
  raise RangeError if self.end.nil?
  return self.end if args.empty?
  raise ArgumentError unless args.length == 1
  n = args[0]
  unless Integer === n
    raise TypeError unless n.respond_to?(:to_int)
    n = n.to_int
    raise TypeError unless Integer === n
  end
  raise ArgumentError if n < 0
  to_a.last(n)
end

def __range_ext_min
  given = block_given?
  first = self.begin
  last = self.end
  raise RangeError if given && last.nil?
  return first if last.nil?
  if !given && Numeric === first && Numeric === last
    return nil if first > last || (first == last && exclude_end?)
    return first
  end
  seen = false
  best = nil
  each do |v|
    if !seen
      best = v
      seen = true
    elsif (given ? (yield v, best) : (v <=> best)) < 0
      best = v
    end
  end
  best
end

def __range_ext_max
  given = block_given?
  first = self.begin
  last = self.end
  unless given
    raise RangeError if last.nil?
    if Numeric === first && Numeric === last
      raise TypeError if exclude_end? && !(Integer === last)
      return nil if first > last || (first == last && exclude_end?)
      return exclude_end? ? last - 1 : last
    end
  end
  seen = false
  best = nil
  each do |v|
    if !seen
      best = v
      seen = true
    elsif (given ? (yield v, best) : (v <=> best)) > 0
      best = v
    end
  end
  best
end

# Mirrors mruby 4.0.0's range_cover, including its range-argument behavior.
def __range_ext_cover(other)
  b = self.begin
  e = self.end
  return true if b.nil? && e.nil?
  if Range === other
    ob = other.begin
    oe = other.end
    return true if ob.nil? && oe.nil?
    if e.nil?
      return !(b <=> ob).nil? if oe.nil?
      c = oe <=> b
      return false if !c.nil? && (c < 0 || (c == 0 && !other.exclude_end?))
    elsif b.nil?
      return !(e <=> oe).nil? if ob.nil?
      c = e <=> ob
      return false if !c.nil? && (c < 0 || (c == 0 && !exclude_end?))
    else
      if oe.nil?
        c = ob <=> e
        return !c.nil? && (c < 0 || (c == 0 && !exclude_end?))
      end
      if ob.nil?
        c = b <=> oe
        return !c.nil? && (c < 0 || (c == 0 && !other.exclude_end?))
      end
      c = e <=> ob
      return false if !c.nil? && (c < 0 || (c == 0 && !exclude_end?))
      c = oe <=> b
      return false if !c.nil? && (c < 0 || (c == 0 && !other.exclude_end?))
    end
    return true
  end
  unless b.nil?
    c = b <=> other
    return false if c.nil? || c > 0
  end
  return true if e.nil?
  c = other <=> e
  !c.nil? && (c < 0 || (c == 0 && !exclude_end?))
end

def __range_ext_overlap(other)
  raise TypeError unless Range === other
  b = self.begin
  e = self.end
  ob = other.begin
  oe = other.end
  return false if __empty_range?(b, oe, other.exclude_end?)
  return false if __empty_range?(ob, e, exclude_end?)
  return true if b == ob
  return false if __empty_range?(b, e, exclude_end?)
  return false if __empty_range?(ob, oe, other.exclude_end?)
  true
end

def __range_ext_empty(b, e, excluded)
  return false if b.nil? || e.nil?
  c = b <=> e
  c.nil? || c > 0 || (c == 0 && excluded)
end

def __range_ext_size
  b = self.begin
  e = self.end
  raise TypeError if b.nil? || Float === b
  return Float::INFINITY if Integer === b && e.nil?
  return nil unless Numeric === b && Numeric === e
  n = e.to_f - b.to_f
  err = (b.to_f.abs + e.to_f.abs + n.abs) * Float::EPSILON
  half = 1.to_f / 2
  err = half if err > half
  if exclude_end?
    return 0 if n <= 0
    n = n < 1 ? 0 : n - err
  else
    return 0 if n < 0
    n += err
  end
  return Float::INFINITY if n.infinite?
  n.floor + 1
end

def __symbol_ext_capitalize
  to_s.capitalize.to_sym
end

def __symbol_ext_downcase
  to_s.downcase.to_sym
end

def __symbol_ext_upcase
  to_s.upcase.to_sym
end

def __symbol_ext_casecmp(other)
  return nil unless Symbol === other
  to_s.upcase <=> other.to_s.upcase
end

def __symbol_ext_casecmp_q(other)
  result = casecmp(other)
  result.nil? ? nil : result == 0
end

# Comparable#clamp follows mruby-compar-ext, including a Range bound.
def __comparable_clamp(min, max=nil)
  if max.nil? && min.kind_of?(Range)
    max = min.end
    raise ArgumentError, :"cannot clamp with an exclusive range".to_s if !max.nil? && min.exclude_end?
    min = min.begin
  end
  if !min.nil? && !max.nil?
    cmp = min <=> max
    raise ArgumentError, :"comparison of ".to_s + min.class.to_s + :" with ".to_s + max.class.to_s + :" failed".to_s if cmp.nil?
    raise ArgumentError, :"min argument must be smaller than max argument".to_s if cmp > 0
  end
  unless min.nil?
    cmp = self <=> min
    return self if cmp == 0
    return min if cmp < 0
  end
  unless max.nil?
    cmp = self <=> max
    return max if cmp > 0
  end
  self
end

# Data has separate immutable storage semantics from Struct.
def __data_initialize(values)
  __vm_data_initialize(values)
end

def __data_copy(other)
  __vm_data_copy(other)
end

def __data_equal(other)
  return true if equal?(other)
  return false unless self.class == other.class
  left = __vm_data_values
  right = other.__vm_data_values
  return false unless left.size == right.size
  i = 0
  while i < left.size
    return false unless left[i] == right[i]
    i += 1
  end
  true
end

def __data_eql(other)
  return true if equal?(other)
  return false unless self.class == other.class
  left = __vm_data_values
  right = other.__vm_data_values
  return false unless left.size == right.size
  i = 0
  while i < left.size
    return false unless left[i].eql?(right[i])
    i += 1
  end
  true
end

def __data_inspect
  text = :'#<data '.to_s
  name = self.class.name
  text += name + :' '.to_s unless name.nil?
  values = __vm_data_values
  names = __vm_data_members
  raise TypeError, :'corrupted data'.to_s if values.empty?
  i = 0
  while i < names.size
    text += :', '.to_s if i > 0
    text += names[i].to_s + :'='.to_s + values[i].inspect
    i += 1
  end
  text + :'>'.to_s
end

def __data_not_equal(other)
  !(self == other)
end
