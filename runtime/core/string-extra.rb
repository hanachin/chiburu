# String extension methods; append only. Internal method indices start at 133.
def __string_chars
  out=[]
  i=0
  while i<bytesize
    width=__vm_string_width(i)
    value=__vm_string_piece(i,width)
    if block_given?
      yield value
    else
      out << value
    end
    i+=width
  end
  block_given? ? self : out
end

def __string_each_char
  i=0
  while i<bytesize
    width=__vm_string_width(i)
    yield __vm_string_piece(i,width)
    i+=width
  end
  self
end

def __string_codepoints
  out=[]
  i=0
  while i<length
    value=self[i].ord
    if block_given?
      yield value
    else
      out << value
    end
    i+=1
  end
  block_given? ? self : out
end

def __string_each_codepoint
  i=0
  while i<length
    yield self[i].ord
    i+=1
  end
  self
end

def __string_chr
  self[0,1]
end

def __string_lines(separator=10.chr)
  raise TypeError unless separator.nil? || String===separator
  return [dup] if separator.nil?
  out=[]
  pos=0
  while pos<length
    last=index(separator,pos)
    last=last.nil? ? length : last+separator.length
    last=pos+1 if last<=pos
    line=self[pos,last-pos]
    if block_given?
      yield line
    else
      out << line
    end
    pos=last
  end
  block_given? ? self : out
end

def __string_start_with(*parts)
  i=0
  while i<parts.length
    part=parts[i]
    raise TypeError unless String===part
    return true if self[0,part.length]==part
    i+=1
  end
  false
end

def __string_end_with(*parts)
  i=0
  while i<parts.length
    part=parts[i]
    raise TypeError unless String===part
    return true if part.length<=length && self[length-part.length,part.length]==part
    i+=1
  end
  false
end

def __string_slice_bang(index,*rest)
  raise FrozenError if frozen?
  raise ArgumentError if rest.length>1
  if String===index
    raise ArgumentError unless rest.empty?
    pos=self.index(index)
    return nil if pos.nil?
    count=index.length
  elsif Range===index
    raise ArgumentError unless rest.empty?
    pos=index.begin || 0
    pos+=length if pos<0
    last=index.end || length-1
    last+=length if last<0
    last-=1 if index.exclude_end?
    count=last-pos+1
    count=0 if count<0
  else
    raise TypeError unless Integer===index
    pos=index
    pos+=length if pos<0
    return nil if pos==length && rest.empty?
    count=rest.empty? ? 1 : rest[0]
    raise TypeError unless Integer===count
  end
  return nil if pos<0 || pos>length || count<0
  count=length-pos if count>length-pos
  value=self[pos,count]
  replace(self[0,pos]+self[pos+count,length-pos-count])
  value
end

def __string_insert(index,value)
  raise FrozenError if frozen?
  raise TypeError unless Integer===index && String===value
  index+=length+1 if index<0
  raise IndexError if index<0 || index>length
  replace(self[0,index]+value+self[index,length-index])
end

def __string_prepend(*parts)
  raise FrozenError if frozen?
  out=self[0,0]
  i=0
  while i<parts.length
    raise TypeError unless String===parts[i]
    out+=parts[i]
    i+=1
  end
  replace(out+self)
end

def __string_justify(width,padding,mode)
  raise TypeError unless Integer===width && String===padding
  raise ArgumentError if padding.empty?
  return dup if width<=length
  count=width-length
  left=mode==0 ? 0 : mode==1 ? count : count/2
  right=count-left
  prefix=padding*(left/padding.length)+padding[0,left%padding.length]
  suffix=padding*(right/padding.length)+padding[0,right%padding.length]
  prefix+self+suffix
end

def __string_ljust(width,padding=32.chr)
  __vm_string_justify(width,padding,0)
end

def __string_rjust(width,padding=32.chr)
  __vm_string_justify(width,padding,1)
end

def __string_center(width,padding=32.chr)
  __vm_string_justify(width,padding,2)
end

def __string_partition(separator)
  raise TypeError unless String===separator
  pos=index(separator)
  empty=self[0,0]
  return [dup,empty,empty] if pos.nil?
  [self[0,pos],self[pos,separator.length],self[pos+separator.length,length-pos-separator.length]]
end

def __string_rpartition(separator)
  raise TypeError unless String===separator
  pos=rindex(separator)
  empty=self[0,0]
  return [empty,empty,dup] if pos.nil?
  [self[0,pos],self[pos,separator.length],self[pos+separator.length,length-pos-separator.length]]
end

def __string_hex
  to_i(16)
end

def __string_oct
  to_i(8)
end

def __string_delete_prefix(prefix)
  raise TypeError unless String===prefix
  start_with?(prefix) ? self[prefix.length,length-prefix.length] : dup
end

def __string_delete_prefix_bang(prefix)
  raise FrozenError if frozen?
  raise TypeError unless String===prefix
  return nil if prefix.empty? || !start_with?(prefix)
  replace(self[prefix.length,length-prefix.length])
end

def __string_delete_suffix(suffix)
  raise TypeError unless String===suffix
  end_with?(suffix) ? self[0,length-suffix.length] : dup
end

def __string_delete_suffix_bang(suffix)
  raise FrozenError if frozen?
  raise TypeError unless String===suffix
  return nil if suffix.empty? || !end_with?(suffix)
  replace(self[0,length-suffix.length])
end

def __string_positive
  frozen? ? dup : self
end

def __string_negative
  frozen? ? self : dup.freeze
end

def __string_upto(last,exclusive=false)
  raise TypeError unless String===last
  if length==1 && last.length==1
    current=dup
    while current<=last
      break if exclusive && current==last
      yield current
      current=current.__vm_string_nextchar
    end
  elsif __vm_string_decimal && last.__vm_string_decimal
    first=to_i
    finish=last.to_i
    while first<=finish
      break if exclusive && first==finish
      yield first.to_s.rjust(length,48.chr)
      first+=1
    end
  else
    current=dup
    while current.length<=last.length && current<=last
      break if exclusive && current==last
      yield current
      break if current==last || current.empty?
      current=current.succ
    end
  end
  self
end

def __string_range_min
  first=self.begin
  last=self.end
  return nil if first>last || (exclude_end? && first==last)
  return first unless block_given?
  best=first
  value=first.succ
  while value<=last && !(exclude_end? && value==last)
    best=value if (yield value,best)<0
    value=value.succ
  end
  best
end

def __string_range_max
  value=self.begin
  last=self.end
  return nil if value>last || (exclude_end? && value==last)
  best=value
  while value<=last && !(exclude_end? && value==last)
    best=value if !block_given? || (yield value,best)>0
    break if value==last
    value=value.succ
  end
  best
end

def __string_clone
  out=dup
  frozen? ? out.freeze : out
end
