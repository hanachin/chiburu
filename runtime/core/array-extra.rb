# Array extension methods. Keep order stable: IREP indices start at 74.
def __array_assoc(key)
  i=0
  while i<length
    pair=self[i]
    return pair if Array===pair && pair.length>0 && pair[0]==key
    i+=1
  end
  nil
end

def __array_rassoc(key)
  i=0
  while i<length
    pair=self[i]
    return pair if Array===pair && pair.length>1 && pair[1]==key
    i+=1
  end
  nil
end

def __array_uniq
  out=[]
  seen={}
  i=0
  while i<length
    value=self[i]
    key=block_given? ? (yield value) : value
    unless seen.key?(key)
      seen[key]=true
      out << value
    end
    i+=1
  end
  out
end

def __array_uniq_bang(&block)
  raise FrozenError if frozen?
  out=block ? uniq(&block) : uniq
  return nil if out.length==length
  replace(out)
end

def __array_difference_one(other)
  raise TypeError unless Array===other
  out=[]
  seen={}
  i=0
  while i<other.length
    seen[other[i]]=true
    i+=1
  end
  i=0
  while i<length
    out << self[i] unless seen.key?(self[i])
    i+=1
  end
  out
end

def __array_union_one(other)
  raise TypeError unless Array===other
  (self+other).uniq
end

def __array_intersection_one(other)
  raise TypeError unless Array===other
  out=[]
  seen={}
  i=0
  while i<other.length
    seen[other[i]]=true
    i+=1
  end
  i=0
  while i<length
    value=self[i]
    if seen.key?(value)
      out << value
      seen.delete(value)
    end
    i+=1
  end
  out
end

def __array_union(*others)
  out=uniq
  i=0
  while i<others.length
    out=out | others[i]
    i+=1
  end
  out
end

def __array_difference(*others)
  out=dup
  i=0
  while i<others.length
    out=out - others[i]
    i+=1
  end
  out
end

def __array_intersection(*others)
  out=dup
  i=0
  while i<others.length
    out=out & others[i]
    i+=1
  end
  out
end

def __array_intersect(other)
  raise TypeError unless Array===other
  !(self & other).empty?
end

def __array_flatten(level=-1)
  raise TypeError unless Integer===level
  out=[]
  i=0
  while i<length
    value=self[i]
    if level!=0 && Array===value
      out.concat(value.flatten(level<0 ? -1 : level-1))
    else
      out << value
    end
    i+=1
  end
  out
end

def __array_compact_bang
  raise FrozenError if frozen?
  out=compact
  return nil if out.length==length
  replace(out)
end

def __array_fetch(index,*defaults)
  raise TypeError unless Integer===index
  raise ArgumentError if defaults.length>1
  pos=index<0 ? index+length : index
  return self[pos] if pos>=0 && pos<length
  return yield(index) if block_given?
  return defaults[0] if defaults.length==1
  __vm_array_fetch_error(index)
end

def __array_fetch_values(*indices)
  out=[]
  i=0
  while i<indices.length
    index=indices[i]
    raise TypeError unless Integer===index
    pos=index<0 ? index+length : index
    out << (pos>=0 && pos<length ? self[pos] : block_given? ? (yield index) : fetch(index))
    i+=1
  end
  out
end

def __array_fill(*args)
  raise FrozenError if frozen?
  with_block=block_given?
  raise ArgumentError if args.length>(with_block ? 2 : 3) || (!with_block && args.length==0)
  value=with_block ? nil : args.shift
  first=args.length==0 ? 0 : args[0]
  if Range===first
    raise ArgumentError if args.length>1
    finish=first.end
    finish=length-1 if finish.nil?
    finish+=length if finish<0
    finish-=1 if first.exclude_end?
    start=first.begin || 0
    start+=length if start<0
    raise RangeError if start<0
  else
    raise TypeError unless Integer===first
    start=first
    start+=length if start<0
    start=0 if start<0
    count=args.length<2 ? length-start : args[1]
    raise TypeError unless Integer===count
    finish=start+count-1
  end
  i=start
  while i<=finish
    self[i]=with_block ? (yield i) : value
    i+=1
  end
  self
end

def __array_reverse_each
  i=length-1
  while i>=0
    yield self[i]
    i-=1
    i=length-1 if i>=length
  end
  self
end

def __array_rotate(count=1)
  raise TypeError unless Integer===count
  return dup if length==0
  count%=length
  self[count,length-count]+self[0,count]
end

def __array_rotate_bang(count=1)
  raise FrozenError if frozen?
  replace(rotate(count))
end

def __array_reject_bang
  raise FrozenError if frozen?
  changed=false
  i=0
  while i<length
    if yield self[i]
      delete_at(i)
      changed=true
    else
      i+=1
    end
  end
  changed ? self : nil
end

def __array_keep_if
  raise FrozenError if frozen?
  i=0
  while i<length
    if yield self[i]
      i+=1
    else
      delete_at(i)
    end
  end
  self
end

def __array_select_bang
  raise FrozenError if frozen?
  changed=false
  i=0
  while i<length
    if yield self[i]
      i+=1
    else
      delete_at(i)
      changed=true
    end
  end
  changed ? self : nil
end

def __array_insert(index,*items)
  raise FrozenError if frozen?
  raise TypeError unless Integer===index
  return self if items.length==0
  index+=length+1 if index<0
  raise IndexError if index<0
  i=length-1
  while i>=index
    self[i+items.length]=self[i]
    i-=1
  end
  i=0
  while i<items.length
    self[index+i]=items[i]
    i+=1
  end
  self
end

def __array_bsearch
  low=0
  high=length
  found=nil
  while low<high
    mid=(low+high)/2
    result=yield self[mid]
    if result==true
      found=self[mid]
      high=mid
    elsif result==false || result.nil?
      low=mid+1
    elsif Integer===result || Float===result
      return self[mid] if result==0
      if result<0
        high=mid
      else
        low=mid+1
      end
    else
      raise TypeError
    end
  end
  found
end

def __array_values_at(*indices)
  out=[]
  i=0
  while i<indices.length
    index=indices[i]
    if Range===index
      first=index.begin || 0
      last=index.end || length-1
      first+=length if first<0
      last+=length if last<0
      last-=1 if index.exclude_end?
      raise RangeError if first<0
      while first<=last
        out << self[first]
        first+=1
      end
    else
      raise TypeError unless Integer===index
      out << self[index]
    end
    i+=1
  end
  out
end

def __array_to_h
  out={}
  i=0
  while i<length
    pair=block_given? ? (yield self[i]) : self[i]
    raise TypeError unless Array===pair
    raise ArgumentError unless pair.length==2
    out[pair[0]]=pair[1]
    i+=1
  end
  out
end

def __array_dig(index,*rest)
  raise TypeError unless Integer===index
  value=self[index]
  return value if rest.length==0 || value.nil?
  raise TypeError unless value.respond_to?(:dig)
  value.dig(*rest)
end

def __array_slice_bang(index,*rest)
  raise FrozenError if frozen?
  raise ArgumentError if rest.length>1
  if Range===index
    raise ArgumentError if rest.length!=0
    start=index.begin || 0
    start+=length if start<0
    finish=index.end || length-1
    finish+=length if finish<0
    finish-=1 if index.exclude_end?
    count=finish-start+1
    count=0 if count<0
  else
    raise TypeError unless Integer===index
    start=index
    start+=length if start<0
    return delete_at(start) if rest.length==0 && start>=0
    return nil if rest.length==0
    count=rest[0]
    raise TypeError unless Integer===count
  end
  return nil if start<0 || start>length || count<0
  count=length-start if count>length-start
  out=self[start,count]
  i=0
  while i<count
    delete_at(start)
    i+=1
  end
  out
end

def __array_transpose
  return [] if length==0
  raise TypeError unless Array===self[0]
  width=self[0].length
  i=0
  while i<length
    raise TypeError unless Array===self[i]
    raise IndexError unless self[i].length==width
    i+=1
  end
  out=[]
  col=0
  while col<width
    row=[]
    i=0
    while i<length
      row << self[i][col]
      i+=1
    end
    out << row
    col+=1
  end
  out
end

def __array_product(*others)
  sources=[self]+others
  i=0
  while i<sources.length
    raise TypeError unless Array===sources[i]
    return block_given? ? self : [] if sources[i].length==0
    i+=1
  end
  indices=[]
  i=0
  while i<sources.length
    indices << 0
    i+=1
  end
  out=[]
  while true
    tuple=[]
    i=0
    while i<sources.length
      tuple << sources[i][indices[i]]
      i+=1
    end
    if block_given?
      yield tuple
    else
      out << tuple
    end
    i=indices.length-1
    while i>=0
      indices[i]+=1
      break if indices[i]<sources[i].length
      indices[i]=0
      i-=1
    end
    break if i<0
  end
  block_given? ? self : out
end

def __array_deconstruct
  self
end

def __array_rfind(ifnone=nil)
  i=length-1
  while i>=0
    value=self[i]
    return value if yield value
    i-=1
  end
  ifnone ? ifnone.call : nil
end

def __array_compare(other)
  return nil unless Array===other
  return 0 if equal?(other)
  i=0
  while i<length && i<other.length
    cmp=self[i]<=>other[i]
    return cmp unless cmp==0
    i+=1
  end
  length<=>other.length
end

def __array_tuples(count,mode)
  raise TypeError unless Integer===count
  return self if count<0 || (mode<2 && count>length)
  if count==0
    yield []
    return self
  end
  return self if length==0
  indices=[]
  i=0
  while i<count
    indices << 0
    i+=1
  end
  while true
    valid=true
    i=0
    while i<count && valid
      j=0
      while j<i
        if (mode==0 && indices[j]==indices[i]) || (mode==1 && indices[j]>=indices[i]) || (mode==3 && indices[j]>indices[i])
          valid=false
          break
        end
        j+=1
      end
      i+=1
    end
    if valid
      tuple=[]
      i=0
      while i<count
        tuple << self[indices[i]]
        i+=1
      end
      yield tuple
    end
    i=count-1
    while i>=0
      indices[i]+=1
      break if indices[i]<length
      indices[i]=0
      i-=1
    end
    break if i<0
  end
  self
end

def __array_permutation(count=length,&block)
  __vm_array_tuples(count,0,&block)
end

def __array_combination(count,&block)
  __vm_array_tuples(count,1,&block)
end

def __array_repeated_permutation(count,&block)
  __vm_array_tuples(count,2,&block)
end

def __array_repeated_combination(count,&block)
  __vm_array_tuples(count,3,&block)
end
