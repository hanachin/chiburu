# Primitive storage stays in Wasm; traversal uses the same guest Ruby VM.
class Array
  # Conversion is an external interface; copying and append are internal
  # storage operations. Snapshot each argument before mutation, including self.
  def concat(*others)
    raise FrozenError if __core_frozen
    arrays=[]
    argument=0
    while argument<others.__core_array_length
      value=others.__core_array_get(argument)
      value=value.__array_try_to_ary unless value.__core_type(Array)
      raise TypeError, 'Array required' unless value.__core_type(Array)
      copy=[]
      index=0
      while index<value.__core_array_length
        copy.__core_array_push(value.__core_array_get(index))
        index+=1
      end
      arrays.__core_array_push(copy)
      argument+=1
    end
    argument=0
    while argument<arrays.__core_array_length
      value=arrays.__core_array_get(argument)
      index=0
      while index<value.__core_array_length
        __core_array_push(value.__core_array_get(index))
        index+=1
      end
      argument+=1
    end
    self
  end

  # Ruby frames retain conversion progress when a conversion yields.
  def __array_initialize_convert(value, &block)
    array = value.__array_try_to_ary
    return __array_initialize_native(array) if array
    __array_initialize_native(value.__to_int, &block)
  end

  def __array_initialize_convert_fill(value, fill, &block)
    __array_initialize_native(value.__to_int, fill, &block)
  end

  def __svalue
    __core_array_length == 1 ? self.__core_array_get(0) : self
  end
  def dig(idx, *args)
    idx = idx.__to_int
    n = self.__core_array_get(idx)
    args.empty? ? n : n&.dig(*args)
  end

  # Array#* is either repetition or joining. Keep the repetition path on the
  # fixed storage primitives so Array subclasses cannot intercept copying by
  # overriding each, length, or <<. String conversion remains ordinary Ruby
  # dispatch through join/to_s as required by the public API.
  def *(count_or_separator)
    separator = count_or_separator
    unless separator.__core_type(String)
      separator = separator.respond_to?(:to_str) ? separator.to_str : nil
      raise TypeError, 'to_str must return String' unless separator.__core_nil || separator.__core_type(String)
    end
    return __core_array_join(separator) unless separator.__core_nil
    count = count_or_separator.__to_int
    raise ArgumentError, 'negative argument' if count < 0
    result = []
    length = __core_array_length
    return result if length == 0 || count == 0
    repetition = 0
    while repetition < count
      index = 0
      while index < length
        result.__core_array_push(__core_array_get(index))
        index += 1
      end
      repetition += 1
    end
    result
  end

  def initialize_copy(other)
    raise TypeError, 'Array required' unless other.__core_type(Array)
    __core_array_replace(other)
  end

  def ==(other)
    return true if __core_identity(other)
    return false unless other.__core_type(Array)
    return false unless __core_array_length == other.__core_array_length
    i = 0
    while i < __core_array_length
      return false unless self.__core_array_get(i) == other.__core_array_get(i)
      i += 1
    end
    true
  end
  def __core_ruby_array_empty
    __core_array_length == 0
  end
  alias empty? __core_ruby_array_empty
  def each
    return to_enum(:each) unless __core_block_given
    i = 0
    while i < __core_array_length
      yield self.__core_array_get(i)
      i += 1
    end
    self
  end
  def each_index
    return to_enum(:each_index) unless __core_block_given
    i = 0
    while i < __core_array_length
      yield i
      i += 1
    end
    self
  end
  def map
    return to_enum(:map) unless __core_block_given
    result = []
    i = 0
    while i < __core_array_length
      result.__core_array_push(yield self.__core_array_get(i))
      i += 1
    end
    result
  end
  def collect
    return to_enum(:collect) unless __core_block_given
    result = []
    i = 0
    while i < __core_array_length
      result.__core_array_push(yield self.__core_array_get(i))
      i += 1
    end
    result
  end
  def map!
    return to_enum(:map!) unless __core_block_given
    raise FrozenError if __core_frozen
    i = 0
    while i < __core_array_length
      self.__core_array_set(i, (yield self.__core_array_get(i)))
      i += 1
    end
    self
  end
  def collect!
    return to_enum(:collect!) unless __core_block_given
    raise FrozenError if __core_frozen
    i = 0
    while i < __core_array_length
      self.__core_array_set(i, (yield self.__core_array_get(i)))
      i += 1
    end
    self
  end
  def reverse
    result = []
    i = __core_array_length - 1
    while i >= 0
      result.__core_array_push(self.__core_array_get(i))
      i -= 1
    end
    result
  end
  def reverse!
    raise FrozenError if __core_frozen
    i = 0
    j = __core_array_length - 1
    while i < j
      value = self.__core_array_get(i)
      self.__core_array_set(i, self.__core_array_get(j))
      self.__core_array_set(j, value)
      i += 1
      j -= 1
    end
    self
  end
  def index(value = nil)
    if __core_block_given
      i = 0
      while i < __core_array_length
        return i if yield self.__core_array_get(i)
        i += 1
      end
      return nil
    end
    i = 0
    while i < __core_array_length
      return i if self.__core_array_get(i) == value
      i += 1
    end
    nil
  end
  def rindex(value = nil)
    if __core_block_given
      length = __core_array_length
      i = length - 1
      while i >= 0
        matched = yield self.__core_array_get(i)
        return i if matched
        # Continue down through a shortened array, clamping the next index to
        # its current end so elements added by a replacement can be visited.
        i -= 1
        current_length = __core_array_length
        i = current_length - 1 if i >= current_length
      end
      return nil
    end
    length = __core_array_length
    i = length - 1
    while i >= 0
      matched = self.__core_array_get(i) == value
      return i if matched
      break if __core_array_length < i
      i -= 1
    end
    nil
  end
  def delete(value)
    result = []
    found = false
    i = 0
    while i < __core_array_length
      if self.__core_array_get(i) == value
        found = true
      else
        result.__core_array_push(self.__core_array_get(i))
      end
      i += 1
    end
    if found
      __core_array_replace(result)
      value
    elsif __core_block_given
      yield value
    else
      nil
    end
  end
  def <=>(other)
    return nil unless other.__core_type(Array)
    i = 0
    while i < __core_array_length && i < other.__core_array_length
      c = self.__core_array_get(i) <=> other.__core_array_get(i)
      return c unless c == 0
      i += 1
    end
    __core_array_length <=> other.__core_array_length
  end
  def sort!
    raise FrozenError if __core_frozen
    i = 1
    while i < __core_array_length
      j = i
      while j > 0
        c = __core_block_given ? (yield self.__core_array_get(j-1), self.__core_array_get(j)) : (self.__core_array_get(j-1) <=> self.__core_array_get(j))
        raise ArgumentError if c.__core_nil
        break unless c > 0
        value = self.__core_array_get(j-1)
        self.__core_array_set(j-1, self.__core_array_get(j))
        self.__core_array_set(j, value)
        j -= 1
      end
      i += 1
    end
    self
  end
  def sort
    copy = []
    copy.__core_array_replace(self)
    if __core_block_given
      copy.sort! { |a,b| yield a,b }
    else
      copy.sort!
    end
  end
end
class Array
  def reverse_each
    i=__core_array_length-1
    while i>=0
      yield self.__core_array_get(i)
      i=__core_array_length-1 if i>__core_array_length
      i-=1
    end
    self
  end
  def rotate(count=1)
    return [] if empty?
    count=count%__core_array_length
    result=[]
    i=0
    while i<__core_array_length
      result.__core_array_push(self.__core_array_get((i+count)%__core_array_length))
      i+=1
    end
    result
  end
  def rotate!(count=1)
    raise FrozenError if __core_frozen
    __core_array_replace(rotate(count))
  end
  def uniq
    keys=[]
    result=[]
    i=0
    while i<__core_array_length
      value=self.__core_array_get(i)
      key=__core_block_given ? (yield value) : value
      j=0
      found=false
      while j<keys.length
        if keys[j].eql?(key)
          found=true
          break
        end
        j+=1
      end
      unless found
        keys.__core_array_push(key)
        result.__core_array_push(value)
      end
      i+=1
    end
    result
  end
  def uniq!
    raise FrozenError if __core_frozen
    result=__core_block_given ? uniq{|x|yield x} : uniq
    return nil if result.length==__core_array_length
    __core_array_replace(result)
  end
  def product(other)
    result=[]
    i=0
    while i<__core_array_length
      j=0
      while j<other.length
        pair=[self.__core_array_get(i),other.__core_array_get(j)]
        __core_block_given ? (yield pair) : result.__core_array_push(pair)
        j+=1
      end
      i+=1
    end
    __core_block_given ? self : result
  end
  def permutation(count=__core_array_length)
    result=[]
    return result if count<0 || count>__core_array_length
    used=[]
    indices=[]
    choices=[]
    depth=0
    i=0
    if count==0
      __core_block_given ? (yield []) : result.__core_array_push([])
      return __core_block_given ? self : result
    end
    while depth>=0
      if i>=__core_array_length
        used[indices[depth-1]]=false if depth>0
        depth-=1
        i=depth>=0 ? choices[depth] : 0
      elsif used[i]
        i+=1
      else
        indices[depth]=i
        choices[depth]=i+1
        if depth+1==count
          pair=[]
          j=0
          while j<count
            pair.__core_array_push(self.__core_array_get(indices[j]))
            j+=1
          end
          __core_block_given ? (yield pair) : result.__core_array_push(pair)
          i+=1
        else
          used[i]=true
          depth+=1
          i=0
        end
      end
    end
    __core_block_given ? self : result
  end
  def fetch(index, *defaults)
    index=index.to_int
    normalized=index<0 ? index+__core_array_length : index
    return self.__core_array_get(normalized) if normalized>=0 && normalized<__core_array_length
    return yield index if __core_block_given
    return defaults[0] unless defaults.empty?
    raise IndexError, 'index '+index.to_s+' outside of array bounds: '+(-__core_array_length).to_s+'...'+__core_array_length.to_s
  end
end
