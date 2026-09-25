# Enumerable extension bodies. Internal IREP order is recorded in CoreSelection.
def __enum_drop(n)
  raise TypeError unless Integer===n
  raise ArgumentError if n<0
  out=[]; i=0
  each { |v| out << v if i>=n; i+=1 }
  out
end

def __enum_drop_while
  out=[]; dropping=true
  each { |v| dropping=false if dropping && !(yield v); out << v unless dropping }
  out
end

def __enum_take(n)
  raise TypeError unless Integer===n
  raise ArgumentError if n<0
  out=[]
  return out if n==0
  each { |v| out << v; break if out.length==n }
  out
end

def __enum_take_while
  out=[]
  each { |v| break unless yield v; out << v }
  out
end

def __enum_each_cons(n)
  raise TypeError unless Integer===n
  raise ArgumentError if n<=0
  buf=[]
  each { |v| buf << v; buf.shift if buf.length>n; yield buf.dup if buf.length==n }
  nil
end

def __enum_each_slice(n)
  raise TypeError unless Integer===n
  raise ArgumentError if n<=0
  buf=[]
  each { |v| buf << v; if buf.length==n; yield buf; buf=[]; end }
  yield buf unless buf.empty?
  nil
end

def __enum_group_by
  out={}
  each { |v| key=yield v; out[key]=[] unless out.key?(key); out[key] << v }
  out
end

def __enum_first(*args)
  raise ArgumentError if args.length>1
  return take(args[0]) if args.length==1
  each { |v| return v }
  nil
end

def __enum_count(*args)
  given=block_given?
  raise ArgumentError if args.length>1
  n=0
  each { |v| n+=1 if args.length==1 ? v==args[0] : (given ? (yield v) : true) }
  n
end

def __enum_flat_map
  out=[]
  each { |v| x=yield v; if Array===x; out.concat(x); else; out << x; end }
  out
end

def __enum_max_by
  found=false; best=nil; key=nil
  each { |v| k=yield v; if !found || (k<=>key)>0; found=true; best=v; key=k; end }
  best
end

def __enum_min_by
  found=false; best=nil; key=nil
  each { |v| k=yield v; if !found || (k<=>key)<0; found=true; best=v; key=k; end }
  best
end

def __enum_minmax
  given=block_given?
  found=false; lo=nil; hi=nil
  each { |v|
    if !found
      found=true; lo=v; hi=v
    else
      lo=v if (given ? (yield v,lo) : (v<=>lo))<0
      hi=v if (given ? (yield v,hi) : (v<=>hi))>0
    end
  }
  [lo,hi]
end

def __enum_minmax_by
  found=false; lo=nil; hi=nil; lk=nil; hk=nil
  each { |v| k=yield v
    if !found
      found=true; lo=v; hi=v; lk=k; hk=k
    else
      if (k<=>lk)<0; lo=v; lk=k; end
      if (k<=>hk)>0; hi=v; hk=k; end
    end
  }
  [lo,hi]
end

def __enum_none(*args)
  given=block_given?
  raise ArgumentError if args.length>1
  each { |v| return false if args.length==1 ? args[0]===v : (given ? (yield v) : v) }
  true
end

def __enum_one(*args)
  given=block_given?
  raise ArgumentError if args.length>1
  count=0
  each { |v| if args.length==1 ? args[0]===v : (given ? (yield v) : v); count+=1; return false if count>1; end }
  count==1
end

def __enum_all(*args)
  given=block_given?
  raise ArgumentError if args.length>1
  each { |v| return false unless args.length==1 ? args[0]===v : (given ? (yield v) : v) }
  true
end

def __enum_any(*args)
  given=block_given?
  raise ArgumentError if args.length>1
  each { |v| return true if args.length==1 ? args[0]===v : (given ? (yield v) : v) }
  false
end

def __enum_each_with_object(obj)
  each { |v| yield v,obj }
  obj
end

def __enum_reverse_each
  values=[]
  each { |v| values << v }
  i=values.length-1
  while i>=0; yield values[i]; i-=1; end
  self
end

def __enum_cycle(n=nil)
  raise TypeError unless n==nil || Integer===n
  return nil if !(n==nil) && n<=0
  values=[]
  each { |v| values << v; yield v }
  return nil if values.empty?
  count=1
  while n==nil || count<n
    i=0
    while i<values.length; yield values[i]; i+=1; end
    count+=1
  end
  nil
end

def __enum_find_index(*args)
  raise ArgumentError if args.length>1
  i=0
  each { |v| return i if args.length==1 ? v==args[0] : (yield v); i+=1 }
  nil
end

def __enum_zip(*others)
  given=block_given?
  j=0
  while j<others.length
    raise TypeError unless Array===others[j]
    j+=1
  end
  out=[]; i=0
  each { |v|
    row=[v]; j=0
    while j<others.length; row << others[j][i]; j+=1; end
    if given; yield row; else; out << row; end
    i+=1
  }
  given ? nil : out
end

def __enum_to_h
  given=block_given?
  out={}
  each { |v|
    pair=given ? (yield v) : v
    raise TypeError unless Array===pair
    raise ArgumentError unless pair.length==2
    out[pair[0]]=pair[1]
  }
  out
end

def __enum_filter_map
  out=[]
  each { |v| x=yield v; out << x if x }
  out
end

def __enum_tally
  out={}
  each { |v| out[v]=out.key?(v) ? out[v]+1 : 1 }
  out
end

def __enum_grep_v(pattern)
  given=block_given?
  out=[]
  each { |v| out << (given ? (yield v) : v) unless pattern===v }
  out
end

def __enum_each_entry
  each { |*v| yield(v.length==1 ? v[0] : (v.empty? ? nil : v)) }
  self
end
