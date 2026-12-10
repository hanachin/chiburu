# Public mruby-array-ext operations run as guest Ruby, using native storage.
class Array
  # Native Enumerator keeps this state between next/peek calls. No complete
  # permutation/combination collection is materialized.
  def __array_enum_step(method, arguments, state)
    if method == :each || method == :each_index || method == :reverse_each
      index = state.__core_nil ? (method == :reverse_each ? __core_array_length - 1 : 0) : state[0]
      raise StopIteration, 'iteration reached an end' if index < 0 || index >= __core_array_length
      value = method == :each_index ? index : self.__core_array_get(index)
      return [value, [method == :reverse_each ? index - 1 : index + 1]]
    end
    if state.__core_nil
      source = self + []
      count = arguments.__core_nil || arguments.empty? ? __core_array_length : arguments[0].__to_int
      n = source.length
      raise StopIteration, 'iteration reached an end' if count < 0 || (n == 0 && count > 0)
      raise StopIteration, 'iteration reached an end' if (method == :combination || method == :permutation) && count > n
      indices = []
      i = 0
      while i < count
        indices.<<(method == :combination ? i : 0)
        i += 1
      end
      state = [source, count, indices, false, [], [], 0, 0]
    end
    source = state[0]
    count = state[1]
    indices = state[2]
    n = source.length
    if count == 0
      raise StopIteration, 'iteration reached an end' if state[3]
      state[3] = true
      return [[], state]
    end
    if method == :permutation
      used = state[4]
      choices = state[5]
      depth = state[6]
      i = state[7]
      while depth >= 0
        if i >= n
          used[indices[depth-1]] = false if depth > 0
          depth -= 1
          i = depth >= 0 ? choices[depth] : 0
        elsif used[i]
          i += 1
        else
          indices[depth] = i
          choices[depth] = i + 1
          if depth + 1 == count
            tuple = []
            j = 0
            while j < count
              tuple.<<(source[indices[j]])
              j += 1
            end
            state[6] = depth
            state[7] = i + 1
            return [tuple, state]
          else
            used[i] = true
            depth += 1
            i = 0
          end
        end
      end
      raise StopIteration, 'iteration reached an end'
    end
    if state[3]
      i = count - 1
      while i >= 0 && indices[i] == (method == :combination ? n - count + i : n - 1)
        i -= 1
      end
      raise StopIteration, 'iteration reached an end' if i < 0
      indices[i] += 1
      j = i + 1
      while j < count
        indices[j] = method == :combination ? indices[j-1] + 1 : method == :repeated_permutation ? 0 : indices[i]
        j += 1
      end
    end
    state[3] = true
    tuple = []
    i = 0
    while i < count
      tuple.<<(source[indices[i]])
      i += 1
    end
    [tuple, state]
  end
  def fetch(index, *defaults)
    raise ArgumentError if defaults.length > 1
    original = index
    index = index.__to_int
    normalized = index < 0 ? index + __core_array_length : index
    return self.__core_array_get(normalized) if normalized >= 0 && normalized < __core_array_length
    return yield original if __core_block_given
    return defaults[0] unless defaults.empty?
    raise IndexError, 'index '+index.to_s+' outside of array bounds: '+(0-__core_array_length).to_s+'...'+__core_array_length.to_s
  end

  def fetch_values(*indices)
    with_block = __core_block_given
    result = []
    indices.each do |index|
      result.<<(with_block ? fetch(index) { |i| yield i } : fetch(index))
    end
    result
  end

  def select
    return to_enum(:select) unless __core_block_given
    result = []
    each { |value| result.<<(value) if yield value }
    result
  end

  def filter
    return to_enum(:filter) unless __core_block_given
    result = []
    each { |value| result.<<(value) if yield value }
    result
  end

  def reject
    return to_enum(:reject) unless __core_block_given
    result = []
    each { |value| result.<<(value) unless yield value }
    result
  end

  def uniq
    with_block = __core_block_given
    seen = {}
    result = []
    each do |value|
      key = with_block ? (yield value) : value
      unless seen.key?(key)
        seen[key] = true
        result.<<(value)
      end
    end
    result
  end

  def uniq!
    raise FrozenError if __core_frozen
    with_block = __core_block_given
    seen = {}
    result = []
    each do |value|
      key = with_block ? (yield value) : value
      unless seen.key?(key)
        seen[key] = true
        result.<<(value)
      end
    end
    return nil if result.length == __core_array_length
    __core_array_replace(result)
  end

  def rotate(count = 1)
    count = count.__to_int
    return [] if empty?
    count = count % __core_array_length
    result = []
    i = 0
    while i < __core_array_length
      result.<<(self.__core_array_get((i + count) % __core_array_length))
      i += 1
    end
    result
  end

  def rotate!(count = 1)
    raise FrozenError if __core_frozen
    count = count.__to_int
    result = []
    unless empty?
      count = count % __core_array_length
      i = 0
      while i < __core_array_length
        result.<<(self.__core_array_get((i + count) % __core_array_length))
        i += 1
      end
    end
    __core_array_replace(result)
  end

  def reverse_each
    return to_enum(:reverse_each) unless __core_block_given
    i = __core_array_length - 1
    while i >= 0
      yield self.__core_array_get(i)
      i -= 1
    end
    self
  end

  def delete_if
    return to_enum(:delete_if) unless __core_block_given
    raise FrozenError if __core_frozen
    result = []
    i = 0
    n = __core_ruby_array_empty ? 0 : __core_array_length
    while i < n
      value = self.__core_array_get(i)
      result.<<(value) unless yield value
      i += 1
    end
    __core_array_replace(result)
  end

  def reject!
    return to_enum(:reject!) unless __core_block_given
    raise FrozenError if __core_frozen
    result = []
    n = __core_array_length
    i = 0
    while i < n
      value = self.__core_array_get(i)
      result.<<(value) unless yield value
      i += 1
    end
    return nil if result.length == n
    __core_array_replace(result)
  end

  def keep_if
    return to_enum(:keep_if) unless __core_block_given
    raise FrozenError if __core_frozen
    result = []
    i = 0
    n = __core_ruby_array_empty ? 0 : __core_array_length
    while i < n
      value = self.__core_array_get(i)
      result.<<(value) if yield value
      i += 1
    end
    __core_array_replace(result)
  end

  def select!
    return to_enum(:select!) unless __core_block_given
    raise FrozenError if __core_frozen
    result = []
    n = __core_array_length
    i = 0
    while i < n
      value = self.__core_array_get(i)
      result.<<(value) if yield value
      i += 1
    end
    return nil if result.length == n
    __core_array_replace(result)
  end

  def filter!
    return to_enum(:filter!) unless __core_block_given
    raise FrozenError if __core_frozen
    result = []
    n = __core_array_length
    i = 0
    while i < n
      value = self.__core_array_get(i)
      result.<<(value) if yield value
      i += 1
    end
    return nil if result.length == n
    __core_array_replace(result)
  end

  def bsearch_index
    return to_enum(:bsearch_index) unless __core_block_given
    low = 0
    high = __core_array_length
    satisfied = false
    while low < high
      mid = (low + high) / 2
      result = yield self.__core_array_get(mid)
      if result.__core_type(Numeric)
        return mid if result == 0
        lower = result < 0
      elsif result == true
        lower = true
        satisfied = true
      elsif result == false || result.__core_nil
        lower = false
      else
        raise TypeError
      end
      if lower
        high = mid
      else
        low = mid + 1
      end
    end
    satisfied ? low : nil
  end

  def bsearch
    return to_enum(:bsearch) unless __core_block_given
    index = bsearch_index { |v| yield v }
    index.__core_nil ? nil : self.__core_array_get(index)
  end

  def find(ifnone = nil)
    return to_enum(:find, ifnone) unless __core_block_given
    i = 0
    n = __core_ruby_array_empty ? 0 : __core_array_length
    while i < n
      value = self.__core_array_get(i)
      return value if yield value
      i += 1
    end
    ifnone.__core_nil ? nil : ifnone.call
  end

  def rfind(ifnone = nil)
    return to_enum(:rfind, ifnone) unless __core_block_given
    i = __core_array_length - 1
    while i >= 0
      value = self.__core_array_get(i)
      return value if yield value
      i -= 1
    end
    ifnone.__core_nil ? nil : ifnone.call
  end

  def to_h
    with_block = __core_block_given
    result = {}
    each do |value|
      value = yield value if with_block
      raise TypeError unless value.__core_type(Array)
      raise ArgumentError unless value.length == 2
      result[value[0]] = value[1]
    end
    result
  end

  def transpose
    return [] if empty?
    columns = self.__core_array_get(0)
    raise TypeError unless columns.__core_type(Array)
    n = columns.length
    result = []
    i = 0
    while i < n
      result.<<([])
      i += 1
    end
    each do |row|
      raise TypeError unless row.__core_type(Array)
      raise IndexError unless row.length == n
      i = 0
      while i < n
        result[i].<<(row[i])
        i += 1
      end
    end
    result
  end

  def combination(count)
    count = count.__to_int
    return to_enum(:combination, count) unless __core_block_given
    source = self + []
    return self if count < 0 || count > source.length
    indices = []
    i = 0
    while i < count
      indices.<<(i)
      i += 1
    end
    while true
      result = []
      i = 0
      while i < count
        result.<<(source[indices[i]])
        i += 1
      end
      yield result
      i = count - 1
      while i >= 0 && indices[i] == source.length - count + i
        i -= 1
      end
      break if i < 0
      indices[i] += 1
      j = i + 1
      while j < count
        indices[j] = indices[j-1] + 1
        j += 1
      end
    end
    self
  end

  def repeated_combination(count)
    count = count.__to_int
    return to_enum(:repeated_combination, count) unless __core_block_given
    __array_repeated(count, false) { |v| yield v }
  end

  def repeated_permutation(count)
    count = count.__to_int
    return to_enum(:repeated_permutation, count) unless __core_block_given
    __array_repeated(count, true) { |v| yield v }
  end

  def __array_repeated(count, permutation)
    source = self + []
    return self if count < 0 || (source.empty? && count > 0)
    indices = []
    i = 0
    while i < count
      indices.<<(0)
      i += 1
    end
    while true
      result = []
      i = 0
      while i < count
        result.<<(source[indices[i]])
        i += 1
      end
      yield result
      i = count - 1
      while i >= 0 && indices[i] == source.length - 1
        i -= 1
      end
      break if i < 0
      indices[i] += 1
      j = i + 1
      while j < count
        indices[j] = permutation ? 0 : indices[i]
        j += 1
      end
    end
    self
  end

  def product(*others)
    arrays = [self]
    others.each do |other|
      other = other.__array_try_to_ary unless other.__core_type(Array)
      raise TypeError unless other.__core_type(Array)
      arrays.<<(other)
    end
    result = []
    indices = []
    arrays.each do |array|
      return __core_block_given ? self : [] if array.empty?
      indices.<<(0)
    end
    while true
      tuple = []
      i = 0
      while i < arrays.length
        tuple.<<(arrays[i][indices[i]])
        i += 1
      end
      __core_block_given ? (yield tuple) : result.<<(tuple)
      i = arrays.length - 1
      while i >= 0 && indices[i] == arrays[i].length - 1
        indices[i] = 0
        i -= 1
      end
      break if i < 0
      indices[i] += 1
    end
    __core_block_given ? self : result
  end

  def permutation(count = __core_array_length)
    count = count.__to_int
    return to_enum(:permutation, count) unless __core_block_given
    source = self + []
    return self if count < 0 || count > source.length
    if count == 0
      yield []
      return self
    end
    used = []
    indices = []
    choices = []
    depth = 0
    i = 0
    while depth >= 0
      if i >= source.length
        used[indices[depth-1]] = false if depth > 0
        depth -= 1
        i = depth >= 0 ? choices[depth] : 0
      elsif used[i]
        i += 1
      else
        indices[depth] = i
        choices[depth] = i + 1
        if depth + 1 == count
          tuple = []
          j = 0
          while j < count
            tuple.<<(source[indices[j]])
            j += 1
          end
          yield tuple
          i += 1
        else
          used[i] = true
          depth += 1
          i = 0
        end
      end
    end
    self
  end

  def fill(*args)
    with_block = __core_block_given
    raise ArgumentError if args.length > (with_block ? 2 : 3) || (!with_block && args.empty?)
    value = with_block ? nil : args.shift
    start = args.empty? || args[0].__core_nil ? 0 : args[0]
    if start.__core_type(Range)
      raise TypeError if args.length > 1
      range = start
      start = range.begin.__core_nil ? 0 : range.begin.__to_int
      start += __core_array_length if start < 0
      raise RangeError if start < 0
      last = range.end.__core_nil ? __core_array_length - 1 : range.end.__to_int
      last += __core_array_length if last < 0
      last -= 1 if range.exclude_end? && !range.end.__core_nil
      count = last - start + 1
    else
      start = start.__to_int
      start += __core_array_length if start < 0
      start = 0 if start < 0
      count = args.length < 2 || args[1].__core_nil ? __core_array_length - start : args[1].__to_int
    end
    raise FrozenError if __core_frozen
    i = start
    while i < start + count
      self.__core_array_set(i, with_block ? (yield i) : value)
      i += 1
    end
    self
  end

  def compact
    result = []
    each { |v| result.<<(v) unless v.__core_nil }
    result
  end

  def compact!
    raise FrozenError if __core_frozen
    result = compact
    return nil if result.length == __core_array_length
    __core_array_replace(result)
  end

  def flatten(level = -1)
    level = level.__to_int
    result = []
    __array_flatten_into(result, level, [self])
    result
  end

  def flatten!(level = -1)
    raise FrozenError if __core_frozen
    level = level.__to_int
    return nil if level == 0
    result = []
    changed = __array_flatten_into(result, level, [self])
    return nil unless changed
    __core_array_replace(result)
  end

  def __array_flatten_into(result, level, path)
    changed = false
    each do |value|
      if level == 0
        result.<<(value)
      else
        child = value.__core_type(Array) ? value : value.__array_try_to_ary
        if child.__core_nil
          result.<<(value)
        else
          if level < 0
            path.each { |v| raise ArgumentError if child.__core_identity(v) }
          end
          child.__array_flatten_into(result, level < 0 ? -1 : level - 1, path + [child])
          changed = true
        end
      end
    end
    changed
  end

  def __array_set(other, mode)
    other = other.__array_try_to_ary unless other.__core_type(Array)
    raise TypeError unless other.__core_type(Array)
    keys = {}
    other.each { |v| keys[v] = true }
    seen = {}
    result = []
    each do |v|
      keep = mode == 0 ? keys.key?(v) : !keys.key?(v)
      if keep && (mode == 1 || !seen.key?(v))
        result.<<(v)
        seen[v] = true
      end
    end
    result
  end

  def &(other)
    __array_set(other, 0)
  end
  def -(other)
    __array_set(other, 1)
  end
  def |(other)
    other = other.__array_try_to_ary unless other.__core_type(Array)
    raise TypeError unless other.__core_type(Array)
    (self + other).uniq
  end
  def intersection(*others)
    result = uniq
    others.each { |v| result = result & v }
    result
  end
  def difference(*others)
    result = self + []
    others.each { |v| result = result - v }
    result
  end
  def union(*others)
    result = uniq
    others.each { |v| result = result | v }
    result
  end
  def intersect?(other)
    !(self & other).empty?
  end

  def sort_by
    return to_enum(:sort_by) unless __core_block_given
    pairs = []
    each { |v| pairs.<<([yield(v), v]) }
    pairs.sort! { |a,b| a[0] <=> b[0] }
    result = []
    pairs.each { |p| result.<<(p[1]) }
    result
  end
  def sort_by!
    return to_enum(:sort_by!) unless __core_block_given
    raise FrozenError if __core_frozen
    __core_array_replace(sort_by { |v| yield v })
  end

  def deconstruct
    self
  end

  def to_a
    self
  end

  def entries
    self
  end

  def values_at(*indices)
    result = []
    indices.each do |index|
      if index.__core_type(Range)
        first = index.begin.__core_nil ? 0 : index.begin.__to_int
        first += __core_array_length if first < 0
        raise RangeError if first < 0
        last = index.end.__core_nil ? __core_array_length - 1 : index.end.__to_int
        last += __core_array_length if last < 0
        last -= 1 if index.exclude_end? && !index.end.__core_nil
        while first <= last
          result.<<(self.__core_array_get(first))
          first += 1
        end
      else
        result.<<(self.__core_array_get(index.__to_int))
      end
    end
    result
  end

  def insert(index, *values)
    index = index.__to_int
    raise FrozenError if __core_frozen
    return self if values.empty?
    index += __core_array_length + 1 if index < 0
    raise IndexError if index < 0
    result = []
    i = 0
    while i < index
      result.<<(self.__core_array_get(i))
      i += 1
    end
    values.each { |v| result.<<(v) }
    while i < __core_array_length
      result.<<(self.__core_array_get(i))
      i += 1
    end
    __core_array_replace(result)
  end

  def assoc(key)
    each { |v| return v if v.__core_type(Array) && !v.empty? && v[0] == key }
    nil
  end
  def rassoc(value)
    each { |v| return v if v.__core_type(Array) && v.length > 1 && v[1] == value }
    nil
  end
end
