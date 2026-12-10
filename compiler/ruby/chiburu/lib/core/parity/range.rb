class Range
  def initialize(first,last,exclude=false)
    unless first.__core_nil || last.__core_nil
      raise ArgumentError, 'bad value for range' if (first <=> last).__core_nil
    end
    __core_range_initialize(first,last,exclude)
  end
  def to_s
    __core_range_begin.to_s+(__core_range_exclude ? '...' : '..')+__core_range_end.to_s
  end
  def inspect
    (__core_range_begin.__core_nil ? '' : __core_range_begin.inspect)+(__core_range_exclude ? '...' : '..')+(__core_range_end.__core_nil ? '' : __core_range_end.inspect)
  end
  def ==(other)
    other.__core_type(Range) && __core_range_begin==other.__core_range_begin && __core_range_end==other.__core_range_end && __core_range_exclude == other.__core_range_exclude
  end
  def eql?(other)
    other.__core_type(Range) && __core_range_begin.eql?(other.__core_range_begin) && __core_range_end.eql?(other.__core_range_end) && __core_range_exclude == other.__core_range_exclude
  end
  def hash
    __core_range_begin.hash ^ __core_range_end.hash ^ (__core_range_exclude ? 13 : 7)
  end
  def each
    return to_enum(:each) unless __core_block_given
    value=__core_range_begin;last=__core_range_end
    raise TypeError if value.__core_nil || !value.respond_to?(:succ)
    while last.__core_nil || (__core_range_exclude ? value<last : value<=last)
      yield value
      break if value==last
      value=value.succ
    end
    self
  end
  def to_a
    raise RangeError if __core_range_end.__core_nil
    result=[];each{|value|result<<value};result
  end
  alias entries to_a
  def first(*args)
    raise ArgumentError if args.size>1
    raise RangeError if __core_range_begin.__core_nil
    return __core_range_begin if args.empty?
    take(args[0])
  end
  def last(*args)
    raise ArgumentError if args.size>1
    raise RangeError if __core_range_end.__core_nil
    return __core_range_end if args.empty?
    to_a.last(args[0])
  end
  def cover?(value)
    first=__core_range_begin;last=__core_range_end
    if value.__core_type(Range)
      low=value.__core_range_begin;high=value.__core_range_end
      if low && high
        order=low<=>high
        return false if order.__core_nil || order>0 || (order==0 && value.__core_range_exclude)
      end
      if first
        return false if low.__core_nil
        order=first<=>low
        return false if order.__core_nil || order>0
      end
      return true if last.__core_nil
      return false if high.__core_nil
      comparison=last<=>high
      return false if comparison.__core_nil || comparison<0
      return comparison>0 || !__core_range_exclude || value.__core_range_exclude
    end
    unless first.__core_nil
      cmp=first<=>value;return false if cmp.__core_nil || cmp>0
    end
    return true if last.__core_nil
    cmp=last<=>value
    !cmp.__core_nil && (__core_range_exclude ? cmp>0 : cmp>=0)
  end
  def include?(value)
    return cover?(value) if __core_range_begin.__core_nil || __core_range_begin.__core_type(Numeric)
    each{|entry|return true if entry==value}
    false
  end
  alias member? include?
  alias === cover?
  def size
    first=__core_range_begin;last=__core_range_end
    if first.__core_nil || last.__core_nil
      return Float::INFINITY if (!first.__core_nil && first.__core_type(Numeric)) || (!last.__core_nil && last.__core_type(Numeric))
      return nil
    end
    return nil unless first.__core_type(Numeric) && last.__core_type(Numeric)
    diff=last-first
    return 0 if diff<0
    return Float::INFINITY unless diff.finite?
    __core_range_exclude ? diff.ceil : diff.floor+1
  end
  def min(&block)
    if block
      raise RangeError if __core_range_end.__core_nil
      return super(&block)
    end
    raise RangeError if __core_range_begin.__core_nil
    return nil if __core_range_end && (__core_range_begin>__core_range_end || (__core_range_exclude && __core_range_begin==__core_range_end))
    __core_range_begin
  end
  def max(&block)
    return super(&block) if block
    raise RangeError if __core_range_end.__core_nil
    return nil if __core_range_begin && (__core_range_begin>__core_range_end || (__core_range_exclude && __core_range_begin==__core_range_end))
    return __core_range_end unless __core_range_exclude
    return __core_range_end-1 if __core_range_end.__core_type(Integer)
    to_a.last
  end
  def minmax(&block);[min(&block),max(&block)];end
  def step(amount=1)
    return to_enum(:step,amount) unless __core_block_given
    raise ArgumentError if amount<=0
    if __core_range_begin.__core_type(Numeric)
      value=__core_range_begin;last=__core_range_end
      while last.__core_nil || (__core_range_exclude ? value<last : value<=last)
        yield value;value+=amount
      end
    else
      amount=amount.to_int;index=0
      each{|value|yield value if index%amount==0;index+=1}
    end
    self
  end
  def overlap?(other)
    raise TypeError unless other.__core_type(Range)
    a=__core_range_begin;b=__core_range_end;c=other.__core_range_begin;d=other.__core_range_end
    return false if a && b && (a>b || (a==b && __core_range_exclude))
    return false if c && d && (c>d || (c==d && other.__core_range_exclude))
    return false if b && c && (b<c || (b==c && __core_range_exclude))
    return false if d && a && (d<a || (d==a && other.__core_range_exclude))
    true
  end
end
