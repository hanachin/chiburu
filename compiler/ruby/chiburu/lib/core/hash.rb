# Derived from mruby 4.0.0 mrblib/hash.rb and mruby-hash-ext/mrblib/hash.rb.
# MIT license: references/mruby-LICENSE.
class Hash
  # Hash patterns check every required key before fetching any values.
  # A subclass can implement its own key conversion in key? and [].
  def self.__pattern_values(hash, keys)
    i = 0
    while i < keys.length
      return false unless hash.key?(keys[i])
      i += 1
    end
    values = []
    i = 0
    while i < keys.length
      values << hash[keys[i]]
      i += 1
    end
    values
  end

  # mruby's Enumerable implementation, installed here until mixin lookup is shared.
  def all?(&block)
    if block
      self.each {|*val| return false unless block.call(*val)}
    else
      self.each {|*val| return false unless val.__svalue}
    end
    true
  end

  def <(hash)
    raise TypeError, "can't convert #{hash.class} to Hash" unless Hash === hash
    return false unless __core_hash_size < hash.__core_hash_size
    __core_hash_subset?(self, hash)
  end
  def <=(hash)
    raise TypeError, "can't convert #{hash.class} to Hash" unless Hash === hash
    return false unless __core_hash_size <= hash.__core_hash_size
    __core_hash_subset?(self, hash)
  end
  def >(hash)
    raise TypeError, "can't convert #{hash.class} to Hash" unless Hash === hash
    return false unless __core_hash_size > hash.__core_hash_size
    __core_hash_subset?(hash, self)
  end
  def >=(hash)
    raise TypeError, "can't convert #{hash.class} to Hash" unless Hash === hash
    return false unless __core_hash_size >= hash.__core_hash_size
    __core_hash_subset?(hash, self)
  end

  def __core_hash_subset?(left, other)
    keys = left.__core_hash_keys
    i = 0
    while i < keys.size
      key = keys[i]
      return false unless other.__core_hash_has_key(key) && other.__core_hash_get(key) == left.__core_hash_get(key)
      i += 1
    end
    true
  end
  private :__core_hash_subset?

  def dig(idx, *args)
    n = self.__core_hash_get(idx)
    if args.size > 0
      n&.dig(*args)
    else
      n
    end
  end

  def delete(key, &block)
    if block && !self.__core_hash_has_key(key)
      return block.call(key)
    end
    self.__core_hash_delete(key)
  end

  def reject!(&block)
    return to_enum(:reject!) unless block
    raise FrozenError if __core_frozen

    keys = []
    self.each {|k,v|
      if yield(k, v)
        keys.push(k)
      end
    }
    return nil if keys.size == 0
    keys.each {|k|
      self.delete(k)
    }
    self
  end

  def reject(&block)
    return to_enum(:reject) unless block

    h = {}
    self.each {|k,v|
      unless yield(k, v)
        h[k] = v
      end
    }
    h
  end

  def select!(&block)
    return to_enum(:select!) unless block
    raise FrozenError if __core_frozen

    keys = []
    self.each {|k,v|
      unless yield(k, v)
        keys.push(k)
      end
    }
    return nil if keys.size == 0
    keys.each {|k|
      self.delete(k)
    }
    self
  end

  def select(&block)
    return to_enum(:select) unless block

    h = {}
    self.each {|k,v|
      if yield(k, v)
        h[k] = v
      end
    }
    h
  end

  def delete_if(&block)
    return to_enum(:delete_if) unless block

    self.each do |k, v|
      self.delete(k) if yield(k, v)
    end
    self
  end

  def keep_if(&block)
    return to_enum(:keep_if) unless block

    self.each do |k, v|
      unless yield(k, v)
        self.delete(k)
      end
    end
    self
  end

  def transform_keys(&block)
    return to_enum(:transform_keys) unless block
    hash = {}
    self.__core_hash_keys.each do |k|
      new_key = block.call(k)
      hash[new_key] = self[k]
    end
    hash
  end

  def transform_keys!(&block)
    return to_enum(:transform_keys!) unless block
    hash = self.transform_keys(&block)
    self.replace(hash)
    self
  end

  def transform_values(&b)
    return to_enum(:transform_values) unless __core_block_given
    hash = {}
    self.__core_hash_keys.each do |k|
      hash[k] = yield(self[k])
    end
    hash
  end

  def transform_values!(&b)
    return to_enum(:transform_values!) unless __core_block_given
    self.__core_hash_keys.each do |k|
      self[k] = yield(self[k])
    end
    self
  end

end

class Hash
  def merge(*others, &block)
    h = self.dup
    return h.__merge(*others) unless block
    i=0; len=others.size
    while i<len
      other = others[i]
      i += 1
      raise TypeError, "Hash required (#{other.class} given)" unless Hash === other
      other.each_key {|k|
        h[k] = (h.__core_hash_has_key(k))? block.call(k, h[k], other[k]): other[k]
      }
    end
    h
  end

  def deconstruct_keys(_keys)
    self
  end

  def merge!(*others, &block)
    return self if others.empty?
    i = 0; len=others.size
    return self.__merge(*others) unless block
    while i<len
      other = others[i]
      i += 1
      raise TypeError, "Hash required (#{other.class} given)" unless Hash === other
      other.each_key {|k|
        self[k] = (self.__core_hash_has_key(k))? block.call(k, self[k], other[k]): other[k]
      }
    end
    self
  end

  def compact!
    self.__compact
  end

  def compact
    h=self.dup
    h.__compact
    h
  end

  def invert
    h = Hash.new
    self.each {|k, v| h[v] = k }
    h
  end

  def value?(value)
    self.each {|_key, stored| return true if stored == value}
    false
  end
  alias has_value? value?

  def to_h
    self
  end

  def each_pair(&block)
    return to_enum(:each_pair) unless block
    each(&block)
  end
  alias filter select
  alias filter! select!

  def flatten(level=1)
    to_a.flatten(level)
  end

  def to_proc
    ->x { self[x] }
  end

  def fetch_values(*keys, &block)
    keys.map do |k|
      self.fetch(k, &block)
    end
  end

  # Rest arguments represent the optional-default sentinel without importing
  # mruby's private NONE object into the application heap.
  def fetch(key, *defaults, &block)
    raise ArgumentError if defaults.size > 1
    if __core_hash_has_key(key)
      self[key]
    elsif block
      block.call(key)
    elsif defaults.size == 1
      defaults[0]
    else
      raise KeyError, "Key not found: #{key.inspect}"
    end
  end
end
