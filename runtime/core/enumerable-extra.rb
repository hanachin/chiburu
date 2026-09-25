def __extra_uniq
  out=[]
  i=0
  while i < self.length
    x=self[i]
    out.push(x) unless out.include?(x)
    i+=1
  end
  out
end

def __extra_select
  out=[]
  i=0
  while i < self.length
    x=self[i]
    out.push(x) if yield x
    i+=1
  end
  out
end

def __extra_all
  i=0
  while i < self.length
    return false unless (block_given? ? (yield self[i]) : self[i])
    i+=1
  end
  true
end

def __extra_any
  i=0
  while i < self.length
    return true if (block_given? ? (yield self[i]) : self[i])
    i+=1
  end
  false
end

def __extra_delete_if
  i=0
  while i < self.length
    if yield self[i]
      self.delete_at(i)
    else
      i+=1
    end
  end
  self
end

def __extra_each_with_index
  i=0
  while i < self.length
    yield self[i], i
    i+=1
  end
  self
end

def __extra_sort
  out=self.dup
  i=1
  while i < out.length
    j=i
    while j > 0
      smaller = block_given? ? ((yield out[j], out[j-1]) < 0) : ((out[j] <=> out[j-1]) < 0)
      break unless smaller
      x=out[j];out[j]=out[j-1];out[j-1]=x
      j-=1
    end
    i+=1
  end
  out
end

def __extra_sort_by
  out=self.dup
  keys=[]
  i=0
  while i < out.length
    keys.push(yield out[i])
    i+=1
  end
  i=1
  while i < out.length
    j=i
    while j > 0 && keys[j] < keys[j-1]
      x=out[j];out[j]=out[j-1];out[j-1]=x
      x=keys[j];keys[j]=keys[j-1];keys[j-1]=x
      j-=1
    end
    i+=1
  end
  out
end

def __extra_compact
  out=[]
  i=0
  while i < self.length
    x=self[i]
    out.push(x) unless x.nil?
    i+=1
  end
  out
end

def __extra_to_a
  self
end

def __extra_reject
  out=[]
  i=0
  while i < self.length
    x=self[i]
    out.push(x) unless yield x
    i+=1
  end
  out
end

def __extra_partition
  yes=[]
  no=[]
  i=0
  while i < self.length
    x=self[i]
    if yield x
      yes.push(x)
    else
      no.push(x)
    end
    i+=1
  end
  [yes,no]
end

def __extra_grep(pattern)
  out=[]
  i=0
  while i < self.length
    x=self[i]
    if pattern === x
      out.push(block_given? ? (yield x) : x)
    end
    i+=1
  end
  out
end

def __extra_map_bang
  i=0
  while i < self.length
    self[i]=yield self[i]
    i+=1
  end
  self
end

def __extra_each_index
  i=0
  while i < self.length
    yield i
    i+=1
  end
  self
end

def __extra_concat(other)
  raise TypeError unless other.is_a?(Array)
  n=other.length
  i=0
  while i < n
    self.push(other[i])
    i+=1
  end
  self
end

def __extra_replace(other)
  raise TypeError unless other.is_a?(Array)
  return self if self.equal?(other)
  self.clear
  i=0
  while i < other.length
    self.push(other[i])
    i+=1
  end
  self
end

def __extra_reverse
  self.dup.reverse!
end

def __extra_reverse_bang
  i=0
  j=self.length-1
  while i < j
    value=self[i]
    self[i]=self[j]
    self[j]=value
    i+=1
    j-=1
  end
  self
end

def __extra_sort_bang(&block)
  result=block ? self.sort(&block) : self.sort
  self.replace(result)
end

def __extra_index(*args)
  i=0
  while i < self.length
    return i if (args.length==1 ? self[i]==args[0] : (yield self[i]))
    i+=1
  end
  nil
end

def __extra_rindex(*args)
  i=self.length-1
  while i >= 0
    return i if (args.length==1 ? self[i]==args[0] : (yield self[i]))
    i-=1
    i=self.length-1 if i >= self.length
  end
  nil
end

def __extra_delete(value)
  found=false
  result=nil
  i=0
  while i < self.length
    x=self[i]
    if x==value
      found=true
      result=x
      self.delete_at(i)
    else
      i+=1
    end
  end
  return result if found
  block_given? ? (yield value) : nil
end

def __extra_each_byte
  i=0
  while i < self.bytesize
    yield self.getbyte(i)
    i+=1
  end
  self
end

def __extra_each_line(*args)
  source=self.dup
  source.__vm_string_line_end(0,args)
  if args.length==1 && args[0].nil?
    yield source
    return self
  end
  i=0
  while i < source.bytesize
    last=source.__vm_string_line_end(i,args)
    yield source.__vm_string_piece(i,last-i)
    i=last
  end
  self
end

def __extra_string_substitute(pattern,*args)
  mode=self.__vm_string_sub_mode
  source=self.dup
  out=source.__vm_string_piece(0,0)
  pos=0
  start=0
  found=false
  width=pattern.bytesize
  while true
    index=source.__vm_string_find(pattern,pos)
    break if index.nil?
    found=true
    out << source.__vm_string_piece(start,index-start)
    if args.length==1
      out << source.__vm_string_expand(args[0],index,width)
    else
      out << (yield source.__vm_string_piece(index,width)).to_s
    end
    start=index+width
    break if mode < 2
    pos=start
    if width==0
      break if pos>=source.bytesize
      pos+=source.__vm_string_width(pos)
    end
  end
  out << source.__vm_string_piece(start,source.bytesize-start)
  if mode==1 || mode==3
    found ? self.replace(out) : nil
  else
    out
  end
end

def __extra_array_initialize(count=0, value=nil)
  self.clear
  i=0
  while i<count
    self.push(block_given? ? yield(i) : value)
    i+=1
  end
  self
end

def __extra_hash_get(key)
  i=self.__vm_hash_find(key)
  i.nil? ? self.default(key) : self.__vm_iter_get(i)
end

def __extra_hash_default(*args)
  callback=self.__vm_hash_default_proc
  if callback.nil?
    self.__vm_hash_default_value
  elsif args.empty?
    nil
  else
    callback.call(self,args[0])
  end
end

def __extra_hash_delete(key)
  if !self.__vm_hash_find(key).nil?
    self.__vm_hash_delete(self.__vm_iter_key(self.__vm_hash_find(key)))
  elsif block_given?
    yield key
  else
    nil
  end
end

def __extra_hash_fetch(key,*defaults)
  if !self.__vm_hash_find(key).nil?
    self.__vm_iter_get(self.__vm_hash_find(key))
  elsif block_given?
    yield key
  elsif !defaults.empty?
    defaults[0]
  else
    raise KeyError
  end
end

def __extra_hash_each_key
  i=0
  while i<self.__vm_iter_size
    yield self.__vm_iter_key(i)
    i+=1
  end
  self
end

def __extra_hash_each_value
  i=0
  while i<self.__vm_iter_size
    yield self.__vm_iter_get(i)
    i+=1
  end
  self
end

def __extra_generic_map
  out=[]
  self.each { |x| out.push(yield x) }
  out
end

def __extra_symbol_call(receiver, *args)
  receiver.public_send(self, *args)
end

def __extra_symbol_call_one(receiver)
  receiver.public_send(self)
end

def __extra_hash_select
  out={}
  i=0
  
  while i<self.__vm_iter_size
    k=self.__vm_iter_key(i)
    v=self.__vm_iter_get(i)
    choice=yield [k,v]
    out[k]=v if choice
    i+=1
  end
  out
end

def __extra_hash_reject
  out={}
  i=0
  
  while i<self.__vm_iter_size
    k=self.__vm_iter_key(i)
    v=self.__vm_iter_get(i)
    choice=yield [k,v]
    out[k]=v if !choice
    i+=1
  end
  out
end

def __extra_hash_select_bang
  out={}
  i=0
  raise FrozenError if self.frozen?
  while i<self.__vm_iter_size
    k=self.__vm_iter_key(i)
    v=self.__vm_iter_get(i)
    choice=yield [k,v]
    out[k]=v if choice
    i+=1
  end
  return nil if out.size==self.size
  self.clear
  i=0
  while i<out.__vm_iter_size
    self[out.__vm_iter_key(i)]=out.__vm_iter_get(i)
    i+=1
  end
  self
end

def __extra_hash_reject_bang
  out={}
  i=0
  raise FrozenError if self.frozen?
  while i<self.__vm_iter_size
    k=self.__vm_iter_key(i)
    v=self.__vm_iter_get(i)
    choice=yield [k,v]
    out[k]=v if !choice
    i+=1
  end
  return nil if out.size==self.size
  self.clear
  i=0
  while i<out.__vm_iter_size
    self[out.__vm_iter_key(i)]=out.__vm_iter_get(i)
    i+=1
  end
  self
end

def __extra_hash_has_value(value)
  i=0
  while i<self.__vm_iter_size
    return true if value==self.__vm_iter_get(i)
    i+=1
  end
  false
end

def __extra_hash_find(key, code=false)
  code=key.respond_to?(:hash) ? key.hash : 0 if code==false
  raise TypeError unless Integer===code
  i=0
  while i<self.__vm_iter_size
    stored=self.__vm_iter_key(i)
    cached=self.__vm_hash_code(i)
    if cached.nil?
      cached=stored.respond_to?(:hash) ? stored.hash : 0
      return nil if i>=self.__vm_iter_size
      self.__vm_hash_code_set(i,cached)
    end
    same=code==cached && (key.equal?(stored) || key.eql?(stored))
    return nil if i>=self.__vm_iter_size
    return i if same
    i+=1
  end
  nil
end

def __extra_hash_store(key,value)
  raise FrozenError if self.frozen?
  code=key.respond_to?(:hash) ? key.hash : 0
  raise TypeError unless Integer===code
  i=self.__vm_hash_find(key,code)
  if i.nil?
    self.__vm_hash_append(key,value,code)
  else
    self.__vm_hash_update(i,value)
  end
  value
end

def __extra_hash_key_p(key)
  !self.__vm_hash_find(key).nil?
end

def __extra_hash_equal(other)
  return true if self.equal?(other)
  return false unless Hash===other
  return false unless self.size==other.size
  i=0
  while i<self.__vm_iter_size
    key=self.__vm_iter_key(i)
    value=self.__vm_iter_get(i)
    j=other.__vm_hash_find(key)
    return false if j.nil?
    return false unless value==other.__vm_iter_get(j)
    i+=1
  end
  self.size==other.size
end

def __extra_hash_eql(other)
  return true if self.equal?(other)
  return false unless Hash===other
  return false unless self.size==other.size
  i=0
  while i<self.__vm_iter_size
    key=self.__vm_iter_key(i)
    value=self.__vm_iter_get(i)
    j=other.__vm_hash_find(key)
    return false if j.nil?
    return false unless value.eql?(other.__vm_iter_get(j))
    i+=1
  end
  self.size==other.size
end

def __extra_hash_merge(*others)
  out=self.dup
  n=0
  while n<others.size
    other=others[n]
    raise TypeError unless Hash===other
    i=0
    while i<other.__vm_iter_size
      key=other.__vm_iter_key(i)
      value=other.__vm_iter_get(i)
      j=out.__vm_hash_find(key)
      value=yield key,out.__vm_iter_get(j),value if !j.nil? && block_given?
      out[key]=value
      i+=1
    end
    n+=1
  end
  out
end

def __extra_hash_rehash
  raise FrozenError if self.frozen?
  out={}
  i=0
  while i<self.__vm_iter_size
    out[self.__vm_iter_key(i)]=self.__vm_iter_get(i)
    i+=1
  end
  self.__vm_hash_replace_entries(out)
  self
end

def __extra_array_equal(other)
  return true if self.equal?(other)
  return false unless Array===other
  return false unless self.size==other.size
  i=0
  while i<self.size
    return false unless self[i]==other[i]
    i+=1
  end
  true
end

def __extra_array_eql(other)
  return true if self.equal?(other)
  return false unless Array===other
  return false unless self.size==other.size
  i=0
  while i<self.size
    return false unless self[i].eql?(other[i])
    i+=1
  end
  true
end

def __extra_integer_downto(last)
  i=self
  while i>=last
    yield i
    i-=1
  end
  self
end

def __extra_proc_proxy(*args, &block)
  self.call(*args, &block)
end

def __extra_module_include(*mods)
  return self if mods.empty?
  i = mods.length - 1
  while i >= 0
    m = mods[i]
    __chiburu_include_one(m)
    m.__send__(:included, self) if m.respond_to?(:included, true)
    i -= 1
  end
  self
end

def __extra_module_prepend(*mods)
  raise ArgumentError if mods.empty?
  i = mods.length - 1
  while i >= 0
    m = mods[i]
    __chiburu_prepend_one(m)
    m.__send__(:prepended, self) if m.respond_to?(:prepended, true)
    i -= 1
  end
  self
end

def __extra_integer_upto(last)
  i = self
  while i <= last
    yield i
    i += 1
  end
  self
end

def __extra_numeric_step(limit=nil, increment=1)
  raise ArgumentError if increment == 0
  i = self
  i = to_f if increment.kind_of?(Float)
  if limit == self || increment.infinite?
    yield i if increment > 0 && i <= (limit || i) || increment < 0 && i >= (limit || -i)
  elsif limit == nil
    while true
      yield i
      i += increment
    end
  elsif increment > 0
    while i <= limit
      yield i
      i += increment
    end
  else
    while i >= limit
      yield i
      i += increment
    end
  end
  self
end

def __extra_range_each
  i = self.begin
  limit = self.end
  if limit.nil?
    while true
      yield i
      i += 1
    end
  elsif exclude_end?
    while i < limit
      yield i
      i += 1
    end
  else
    while i <= limit
      yield i
      i += 1
    end
  end
  self
end

def __extra_array_min_block
  return nil if self.length == 0
  best = self[0]
  i = 1
  while i < self.length
    candidate = self[i]
    best = candidate if (yield candidate, best) < 0
    i += 1
  end
  best
end

def __extra_array_max_block
  return nil if self.length == 0
  best = self[0]
  i = 1
  while i < self.length
    candidate = self[i]
    best = candidate if (yield candidate, best) > 0
    i += 1
  end
  best
end

def __extra_comparable_lt(other)
  cmp = self <=> other
  raise ArgumentError if cmp.nil?
  cmp < 0
end

def __extra_comparable_le(other)
  cmp = self <=> other
  raise ArgumentError if cmp.nil?
  cmp <= 0
end

def __extra_comparable_eq(other)
  cmp = self <=> other
  cmp.equal?(0)
end

def __extra_comparable_gt(other)
  cmp = self <=> other
  raise ArgumentError if cmp.nil?
  cmp > 0
end

def __extra_comparable_ge(other)
  cmp = self <=> other
  raise ArgumentError if cmp.nil?
  cmp >= 0
end

def __extra_comparable_between(min, max)
  self >= min && self <= max
end
