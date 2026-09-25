# Hash extension methods. Keep order stable: IREP indices start at 112.
def __hash_construct(*args)
  out=new
  if args.length==1
    source=args[0]
    if Hash===source
      i=0
      while i<source.__vm_iter_size
        out[source.__vm_iter_key(i)]=source.__vm_iter_get(i)
        i+=1
      end
    elsif Array===source
      i=0
      while i<source.length
        pair=source[i]
        raise ArgumentError unless Array===pair && pair.length>=1 && pair.length<=2
        out[pair[0]]=pair[1]
        i+=1
      end
    else
      raise ArgumentError
    end
  else
    raise ArgumentError unless args.length%2==0
    i=0
    while i<args.length
      out[args[i]]=args[i+1]
      i+=2
    end
  end
  out
end

def __hash_merge_bang(*others)
  raise FrozenError if frozen?
  raise ArgumentError if others.empty?
  n=0
  while n<others.length
    other=others[n]
    raise TypeError unless Hash===other
    i=0
    while i<other.__vm_iter_size
      key=other.__vm_iter_key(i)
      value=other.__vm_iter_get(i)
      value=yield(key,self[key],value) if key?(key) && block_given?
      self[key]=value
      i+=1
    end
    n+=1
  end
  self
end

def __hash_values_at(keys)
  out=[]
  i=0
  while i<keys.length
    out << self[keys[i]]
    i+=1
  end
  out
end

def __hash_compact
  out={}
  i=0
  while i<__vm_iter_size
    value=__vm_iter_get(i)
    out[__vm_iter_key(i)]=value unless value.nil?
    i+=1
  end
  out
end

def __hash_compact_bang
  raise FrozenError if frozen?
  out=compact
  return nil if out.size==size
  __vm_hash_replace_entries(out)
end

def __hash_delete_if
  raise FrozenError if frozen?
  snapshot=dup
  i=0
  while i<snapshot.__vm_iter_size
    key=snapshot.__vm_iter_key(i)
    delete(key) if yield(key,snapshot.__vm_iter_get(i))
    i+=1
  end
  self
end

def __hash_flatten(level=1)
  raise TypeError unless Integer===level
  to_a.flatten(level)
end

def __hash_invert
  out=self.class.new
  i=0
  while i<__vm_iter_size
    out[__vm_iter_get(i)]=__vm_iter_key(i)
    i+=1
  end
  out
end

def __hash_keep_if
  raise FrozenError if frozen?
  snapshot=dup
  i=0
  while i<snapshot.__vm_iter_size
    key=snapshot.__vm_iter_key(i)
    delete(key) unless yield(key,snapshot.__vm_iter_get(i))
    i+=1
  end
  self
end

def __hash_subset(other)
  raise TypeError unless Hash===other
  return false if size>other.size
  i=0
  while i<__vm_iter_size
    key=__vm_iter_key(i)
    return false unless other.key?(key) && __vm_iter_get(i)==other[key]
    i+=1
  end
  true
end

def __hash_proper_subset(other)
  raise TypeError unless Hash===other
  size<other.size && self<=other
end

def __hash_superset(other)
  raise TypeError unless Hash===other
  other<=self
end

def __hash_proper_superset(other)
  raise TypeError unless Hash===other
  other<self
end

def __hash_dig(key,*rest)
  value=self[key]
  return value if rest.empty? || value.nil?
  raise TypeError unless value.respond_to?(:dig)
  value.dig(*rest)
end

def __hash_transform_keys
  out={}
  i=0
  while i<__vm_iter_size
    out[yield(__vm_iter_key(i))]=__vm_iter_get(i)
    i+=1
  end
  out
end

def __hash_transform_keys_bang(&block)
  raise FrozenError if frozen?
  __vm_hash_replace_entries(transform_keys(&block))
end

def __hash_transform_values
  out={}
  i=0
  while i<__vm_iter_size
    out[__vm_iter_key(i)]=yield(__vm_iter_get(i))
    i+=1
  end
  out
end

def __hash_transform_values_bang
  raise FrozenError if frozen?
  i=0
  while i<__vm_iter_size
    self[__vm_iter_key(i)]=yield(__vm_iter_get(i))
    i+=1
  end
  self
end

def __hash_slice(*keys)
  out={}
  i=0
  while i<keys.length
    key=keys[i]
    out[key]=self[key] if key?(key)
    i+=1
  end
  out
end

def __hash_slice_bang(*keys)
  raise FrozenError if frozen?
  out={}
  snapshot=self.keys
  i=0
  while i<snapshot.length
    key=snapshot[i]
    out[key]=delete(key) unless keys.include?(key)
    i+=1
  end
  out
end

def __hash_except(*keys)
  out=dup
  i=0
  while i<keys.length
    out.delete(keys[i])
    i+=1
  end
  out
end
