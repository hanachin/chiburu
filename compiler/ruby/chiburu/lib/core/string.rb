# Ruby UTF-8 String operations. Byte APIs retain byte offsets.
class String
  def __array_enum_step(method,arguments,state)
    index=state.__core_nil ? 0 : state[0]
    if method==:each_byte || method==:each_char || method==:each_codepoint
      count=method==:each_byte ? __core_string_bytesize : __core_string_length
      raise StopIteration, 'iteration reached an end' if index>=count
      value=method==:each_byte ? getbyte(index) : method==:each_char ? self[index] : __core_string_codepoint(index)
      return [value,[index+1]]
    end
    if method==:each_line
      # The line list is deferred until the first advancement and retained.
      values=state.__core_nil ? (arguments.empty? ? lines : lines(arguments[0])) : state[1]
      raise StopIteration, 'iteration reached an end' if index>=values.length
      return [values[index],[index+1,values]]
    end
    if method==:upto
      last=arguments[0].__to_str; value=state.__core_nil ? dup : state[1]
      raise StopIteration, 'iteration reached an end' if value.length>last.length || (value<=>last)>0 || (arguments[1] && value==last)
      return [value.dup,[index+1,value.succ]]
    end
    raise TypeError
  end
  def __to_str; self; end
  def to_str; self; end
  def to_s; self; end
  def b; __core_string_binary_copy; end
  def encode(target, source=nil); __core_string_encode(target,source); end
  def dup
    copy=__core_string_binary_copy
    copy.__core_string_force_encoding(__core_string_binary? ? true : (__core_string_ascii? ? 2 : false))
  end
  def clone; result=dup; result.freeze if __core_frozen; result; end
  def empty?; __core_string_empty; end
  def getbyte(index); __core_string_byte(index.__to_int); end
  def setbyte(index, value); __core_string_setbyte(index.__to_int, value.__to_int); end
  def length; __core_string_length; end
  def bytesize; __core_string_bytesize; end
  def size; __core_string_length; end
  def ascii_only?
    i=0
    while i<__core_string_bytesize
      return false if __core_string_byte(i)>127
      i+=1
    end
    true
  end
  def valid_encoding?
    return true if __core_string_binary?
    return ascii_only? if __core_string_ascii?
    at=0
    while at<__core_string_bytesize
      decoded=__core_string_decode(at)
      return false if decoded[0]<0 || decoded[1]<=0
      at+=decoded[1]
    end
    true
  end
  # An incomplete but otherwise well-formed UTF-8 prefix is one replacement.
  # A forbidden second byte starts its own subpart (Unicode 3.9).
  def scrub(replacement=nil)
    if __core_block_given
      raise ArgumentError, 'both of block and replacement given' unless replacement.__core_nil
    elsif replacement.__core_nil
      replacement = __core_string_ascii? ? '?' : "\uFFFD"
    else
      replacement = replacement.__to_str
      raise ArgumentError, 'replacement must be valid byte sequence' unless replacement.valid_encoding?
      __core_ruby_string_compatible(replacement)
    end
    return dup if __core_string_binary? || valid_encoding?
    result = byteslice(0,0)
    at = start = 0
    while at < __core_string_bytesize
      code, width = __core_string_decode(at)
      if code >= 0
        at += width
        next
      end
      result << byteslice(start,at-start)
      first = __core_string_byte(at)
      width = 1
      if !__core_string_ascii? && first >= 224 && first <= 244 && at+1 < __core_string_bytesize
        second = __core_string_byte(at+1)
        low = first == 224 ? 160 : (first == 240 ? 144 : 128)
        high = first == 237 ? 159 : (first == 244 ? 143 : 191)
        if second >= low && second <= high
          width = 2
          if first >= 240 && at+2 < __core_string_bytesize
            third = __core_string_byte(at+2)
            width = 3 if third >= 128 && third <= 191
          end
        end
      end
      result << (__core_block_given ? yield(byteslice(at,width)).__to_str : replacement)
      at += width
      start = at
    end
    result << byteslice(start, __core_string_bytesize-start)
  end
  def sum(bits=16)
    bits=bits.__to_int
    bits=0 if bits<0
    value=0; at=0
    while at<__core_string_bytesize
      value+=__core_string_byte(at); at+=1
    end
    bits==0 || bits>=61 ? value : value&((1<<bits)-1)
  end
  def __string_char_subsequence(*args)
    raise ArgumentError if args.empty? || args.length>2
    if args[0].__core_type(Range)
      raise ArgumentError unless args.length==1
      first=args[0].begin.__core_nil ? 0 : args[0].begin.__to_int
      last=args[0].end.__core_nil ? __core_string_length : args[0].end.__to_int
      first+=__core_string_length if first<0
      last+=__core_string_length if last<0
      last+=1 unless args[0].exclude_end? || args[0].end.__core_nil
      return nil if first<0 || first>__core_string_length
      return __core_string_char_slice(first, last<first ? 0 : last-first)
    end
    index=args[0].__to_int
    index+=__core_string_length if index<0
    return nil if index<0 || index>__core_string_length || (args.length==1 && index==__core_string_length)
    count=args.length==1 ? 1 : args[1].__to_int
    return nil if count<0
    __core_string_char_slice(index,count)
  end
  def byteslice(*args)
    raise ArgumentError if args.empty? || args.length>2
    if args[0].__core_type(Range)
      raise TypeError unless args.length==1
      first=args[0].begin.__core_nil ? 0 : args[0].begin.__to_int
      last=args[0].end.__core_nil ? __core_string_bytesize : args[0].end.__to_int
      first+=__core_string_bytesize if first<0
      last+=__core_string_bytesize if last<0
      last+=1 unless args[0].exclude_end? || args[0].end.__core_nil
      return nil if first<0 || first>__core_string_bytesize
      return __core_string_slice(first, last<first ? 0 : last-first)
    end
    index=args[0].__to_int
    index+=__core_string_bytesize if index<0
    return nil if index<0 || index>__core_string_bytesize || (args.length==1 && index==__core_string_bytesize)
    count=args.length==1 ? 1 : args[1].__to_int
    return nil if count<0
    __core_string_slice(index,count)
  end
  def [](*args)
    if args.length==1 && args[0].__core_type(String)
      return index(args[0]).__core_nil ? nil : args[0].dup
    end
    if !args.empty? && args[0].__core_type(Regexp)
      raise ArgumentError if args.length>2
      match=args[0].match(self)
      __chiburu_backref_set(match)
      return nil if match.__core_nil
      return args.length==1 ? match[0] : match[args[1]]
    end
    __string_char_subsequence(*args)
  end
  alias slice []
  def []=(*args)
    __core_string_mutable
    raise ArgumentError unless args.length==2 || args.length==3
    replacement=args[-1].__to_str
    if args.length==2 && args[0].__core_type(String)
      first=index(args[0]); raise IndexError if first.__core_nil
      count=args[0].length
    elsif args.length==2 && args[0].__core_type(Range)
      range=args[0]
      first=range.begin.__core_nil ? 0 : range.begin.__to_int
      first+=__core_string_length if first<0
      last=range.end.__core_nil ? __core_string_length : range.end.__to_int
      last+=__core_string_length if last<0
      last+=1 unless range.exclude_end? || range.end.__core_nil
      count=last<first ? 0 : last-first
    else
      first=args[0].__to_int; first+=__core_string_length if first<0
      count=args.length==3 ? args[1].__to_int : 1
    end
    raise IndexError if first<0 || first>__core_string_length || count<0
    count=__core_string_length-first if count>__core_string_length-first
    __core_string_replace(__core_string_char_slice(0,first)+replacement+__core_string_char_slice(first+count,__core_string_length))
    replacement
  end
  def slice!(*args)
    __core_string_mutable
    result=self[*args]
    self.[]=(*args,'') unless result.__core_nil
    result
  end
  def replace(other); __core_string_replace(other.__to_str); end
  def initialize_copy(other); replace(other); end
  def clear; __core_string_replace(__core_string_slice(0,0)); end
  def +(other); __core_string_add(other.__to_str); end
  def concat(*others)
    __core_string_mutable
    result=dup
    others.each do |other|
      if other.__core_type(Integer)
        raise RangeError if other<0 || other>1114111 || (other>=55296 && other<=57343)
        raise RangeError if __core_string_binary? && other>255
        result=result.__core_string_add(__core_string_binary? ? __core_string_chr(other).b : __core_string_utf8_chr(other))
      else
        result=result.__core_string_add(other.__to_str)
      end
    end
    __core_string_replace(result)
  end
  def <<(other); concat(other); end
  def append_as_bytes(*others)
    __core_string_mutable; result=dup
    others.each{|v| result=result.__core_string_add(v.__core_type(Integer) ? __core_string_chr(v) : v.__to_str)}
    __core_string_replace(result)
  end
  def prepend(*others)
    __core_string_mutable
    result=''
    others.each{|other| result=result.__core_string_add(other.__to_str)}
    __core_string_replace(result.__core_string_add(self))
  end
  def *(count)
    count=count.__to_int; raise ArgumentError if count<0
    return '' if __core_string_bytesize==0
    result=''; i=0
    while i<count
      result=result.__core_string_add(self); i+=1
    end
    result
  end
  def +@; __core_frozen ? dup : self; end
  def -@; __core_frozen ? self : dup.freeze; end
  def index(pattern, offset=0)
    pattern=pattern.__to_str; offset=offset.__to_int
    # CRuby does not byte-match an invalid UTF-8 search string against a
    # UTF-8 receiver (for example, a lone 0xE2 prefix in a multibyte char).
    # Binary strings remain searchable byte-for-byte.
    return nil unless pattern.valid_encoding?
    char_length=__core_string_length
    offset+=char_length if offset<0
    return nil if offset<0 || offset>char_length
    byte_offset=0;char_index=0
    while char_index<offset
      byte_offset+=__core_string_decode(byte_offset)[1];char_index+=1
    end
    needle_length=pattern.__core_string_bytesize
    return offset if needle_length==0
    while byte_offset+needle_length<=__core_string_bytesize
      matched=true;index=0
      while index<needle_length
        if __core_string_byte(byte_offset+index)!=pattern.__core_string_byte(index)
          matched=false;break
        end
        index+=1
      end
      if matched
        at=0;characters=0
        while at<byte_offset
          width=__core_string_decode(at)[1]
          return nil if width<=0 || at+width>byte_offset
          at+=width;characters+=1
        end
        return characters if at==byte_offset
      end
      byte_offset+=1
    end
    nil
  end
  def rindex(pattern, offset=__core_string_length)
    pattern=pattern.__to_str; offset=offset.__to_int
    offset+=__core_string_length if offset<0
    offset=__core_string_length-pattern.length if offset>__core_string_length-pattern.length
    while offset>=0
      return offset if __core_string_char_slice(offset,pattern.length)==pattern
      offset-=1
    end
    nil
  end
  def __core_ruby_string_byte_boundary(offset)
    return true if __core_string_binary? || offset==__core_string_bytesize
    at=0
    while at<offset
      decoded=__core_string_decode(at)
      at+=decoded[1]
    end
    at==offset
  end
  alias __string_byte_boundary __core_ruby_string_byte_boundary
  def byteindex(pattern, offset=0)
    pattern=pattern.__to_str; offset=offset.__to_int
    offset+=__core_string_bytesize if offset<0
    return nil if offset<0 || offset>__core_string_bytesize
    raise IndexError unless __core_ruby_string_byte_boundary(offset)
    while offset<=__core_string_bytesize-pattern.bytesize
      return offset if __core_ruby_string_byte_boundary(offset) && __core_string_slice(offset,pattern.bytesize)==pattern
      offset+=1
    end
    nil
  end
  def byterindex(pattern, offset=__core_string_bytesize)
    pattern=pattern.__to_str; offset=offset.__to_int
    offset+=__core_string_bytesize if offset<0
    return nil if offset<0
    offset=__core_string_bytesize if offset>__core_string_bytesize
    raise IndexError unless __core_ruby_string_byte_boundary(offset)
    while offset>=0
      return offset if offset+pattern.bytesize<=__core_string_bytesize && __core_ruby_string_byte_boundary(offset) && __core_string_slice(offset,pattern.bytesize)==pattern
      offset-=1
    end
    nil
  end
  def include?(pattern); !index(pattern).__core_nil; end
  def start_with?(*patterns)
    patterns.each{|pattern| pattern=pattern.__to_str; return true if __core_string_char_slice(0,pattern.length)==pattern}
    false
  end
  def end_with?(*patterns)
    patterns.each{|pattern| pattern=pattern.__to_str; return true if pattern.length<=__core_string_length && __core_string_char_slice(__core_string_length-pattern.length,pattern.length)==pattern}
    false
  end
  def partition(pattern)
    pattern=pattern.__to_str; at=index(pattern)
    at.__core_nil ? [dup,'',''] : [__core_string_char_slice(0,at),pattern.dup,__core_string_char_slice(at+pattern.length,__core_string_length)]
  end
  def rpartition(pattern)
    pattern=pattern.__to_str; at=rindex(pattern)
    at.__core_nil ? ['','',dup] : [__core_string_char_slice(0,at),pattern.dup,__core_string_char_slice(at+pattern.length,__core_string_length)]
  end
  def delete_prefix(prefix)
    prefix=prefix.__to_str
    start_with?(prefix) ? __core_string_char_slice(prefix.length,__core_string_length) : dup
  end
  def delete_suffix(suffix)
    suffix=suffix.__to_str
    end_with?(suffix) ? __core_string_char_slice(0,__core_string_length-suffix.length) : dup
  end
  def insert(index, other)
    __core_string_mutable
    other=other.__to_str
    index=index.__to_int
    index+=__core_string_length+1 if index<0
    raise IndexError if index<0 || index>__core_string_length
    __core_string_replace(__core_string_char_slice(0,index)+other+__core_string_char_slice(index,__core_string_length))
    self
  end
  def __core_ruby_string_byte_span(range)
    first=range.begin.__core_nil ? 0 : range.begin.__to_int
    last=range.end.__core_nil ? __core_string_bytesize : range.end.__to_int
    first+=__core_string_bytesize if first<0; last+=__core_string_bytesize if last<0
    last+=1 unless range.exclude_end? || range.end.__core_nil
    [first,last<first ? 0 : last-first]
  end
  alias __string_byte_span __core_ruby_string_byte_span
  def bytesplice(*args)
    __core_string_mutable
    if args[0].__core_type(Range)
      raise ArgumentError unless args.length==2 || args.length==3 || args.length==4
      span=__core_ruby_string_byte_span(args[0]); first=span[0]; count=span[1]
      value=args[1].__to_str; source=2
    else
      raise ArgumentError unless args.length==3 || args.length==4 || args.length==5
      first=args[0].__to_int; first+=__core_string_bytesize if first<0
      count=args[1].__to_int; value=args[2].__to_str; source=3
    end
    raise IndexError if first<0 || first>__core_string_bytesize || count<0
    count=__core_string_bytesize-first if count>__core_string_bytesize-first
    raise IndexError unless __core_ruby_string_byte_boundary(first) && __core_ruby_string_byte_boundary(first+count)
    if args.length>source
      if args[source].__core_type(Range)
        raise ArgumentError unless args.length==source+1
        span=value.__core_ruby_string_byte_span(args[source]); from=span[0]; amount=span[1]
      else
        raise ArgumentError unless args.length==source+2
        from=args[source].__to_int; from+=value.__core_string_bytesize if from<0
        amount=args[source+1].__to_int
      end
      raise IndexError if from<0 || from>value.__core_string_bytesize || amount<0
      amount=value.__core_string_bytesize-from if amount>value.__core_string_bytesize-from
      raise IndexError unless value.__core_ruby_string_byte_boundary(from) && value.__core_ruby_string_byte_boundary(from+amount)
      value=value.__core_string_slice(from,amount)
    end
    __core_string_replace(__core_string_slice(0,first)+value+__core_string_slice(first+count,__core_string_bytesize))
    self
  end
  def reverse
    result=''; i=__core_string_length-1
    while i>=0
      result=result.__core_string_add(__core_string_char_slice(i,1)); i-=1
    end
    result
  end
  def reverse!; __core_string_replace(reverse); end
  def __core_ruby_string_case(mode,options)
    raise ArgumentError if options.length>2
    ascii=false; turkic=false
    options.each do |option|
      if option==:ascii
        raise ArgumentError unless options.length==1
        ascii=true
      elsif option==:fold
        raise ArgumentError unless mode==0 && options.length==1
        mode=4
      elsif option==:turkic; turkic=true
      elsif option!=:lithuanian; raise ArgumentError
      end
    end
    __core_string_unicode_case(mode+(ascii ? 8 : turkic ? 16 : 0))
  end
  alias __string_case __core_ruby_string_case
  def upcase(*options); __core_ruby_string_case(1,options); end
  def downcase(*options); __core_ruby_string_case(0,options); end
  def capitalize(*options); __core_ruby_string_case(2,options); end
  def swapcase(*options); __core_ruby_string_case(3,options); end
  def casecmp(other)
    other=other.__string_try_to_str; return nil if other.__core_nil
    __core_string_unicode_case(5) <=> other.__core_string_unicode_case(5)
  end
  def casecmp?(other)
    other=other.__string_try_to_str; return nil if other.__core_nil
    __core_string_unicode_case(4)==other.__core_string_unicode_case(4)
  end
  def __core_ruby_string_space(byte); byte==32 || byte==9 || byte==10 || byte==11 || byte==12 || byte==13; end
  alias __string_space __core_ruby_string_space
  def __core_ruby_string_lstrip
    i=0; i+=1 while i<__core_string_length && (__core_ruby_string_space(__core_string_codepoint(i)) || __core_string_codepoint(i)==0)
    __core_string_char_slice(i,__core_string_length)
  end
  alias lstrip __core_ruby_string_lstrip
  def __core_ruby_string_rstrip
    i=__core_string_length
    i-=1 while i>0 && (__core_ruby_string_space(__core_string_codepoint(i-1)) || __core_string_codepoint(i-1)==0)
    __core_string_char_slice(0,i)
  end
  alias rstrip __core_ruby_string_rstrip
  def strip; __core_ruby_string_lstrip.__core_ruby_string_rstrip; end
  def chop
    n=__core_string_length
    n-=1 if n>0
    n-=1 if n>0 && __core_string_codepoint(n)==10 && __core_string_codepoint(n-1)==13
    __core_string_char_slice(0,n)
  end
  def __core_ruby_string_chomp(separator="\n")
    return dup if separator.__core_nil
    separator=separator.__to_str
    if separator=="\n"
      return chop if end_with?("\n")
      return __core_string_char_slice(0,__core_string_length-1) if end_with?("\r")
    elsif separator.empty?
      n=__core_string_length
      while n>0 && __core_string_codepoint(n-1)==10
        n-=1; n-=1 if n>0 && __core_string_codepoint(n-1)==13
      end
      return __core_string_char_slice(0,n)
    elsif end_with?(separator)
      return __core_string_char_slice(0,__core_string_length-separator.length)
    end
    dup
  end
  alias chomp __core_ruby_string_chomp
  def __core_ruby_string_pad(width,pad,side)
    width=width.__to_int; pad=pad.__to_str; raise ArgumentError if pad.empty?
    return dup if width<=__core_string_length
    n=width-__core_string_length; left=side==0 ? n : side==1 ? 0 : n/2
    right=n-left
    ((pad*((left+pad.length-1)/pad.length)).__core_string_char_slice(0,left))+self+((pad*((right+pad.length-1)/pad.length)).__core_string_char_slice(0,right))
  end
  alias __string_pad __core_ruby_string_pad
  def ljust(width,pad=' '); __core_ruby_string_pad(width,pad,1); end
  def rjust(width,pad=' '); __core_ruby_string_pad(width,pad,0); end
  def center(width,pad=' '); __core_ruby_string_pad(width,pad,2); end
  def each_byte
    return to_enum(:each_byte) unless __core_block_given
    i=0
    while i<__core_string_bytesize
      yield __core_string_byte(i); i+=1
    end
    self
  end
  def bytes
    if __core_block_given; each_byte{|v|yield v}; else; result=[]; each_byte{|v|result<<v}; result; end
  end
  def each_char
    return to_enum(:each_char) unless __core_block_given
    i=0
    while i<__core_string_length
      yield __core_string_char_slice(i,1); i+=1
    end
    self
  end
  def chars
    if __core_block_given; each_char{|v|yield v}; else; result=[]; each_char{|v|result<<v}; result; end
  end
  def each_codepoint
    return to_enum(:each_codepoint) unless __core_block_given
    i=0
    while i<__core_string_length; yield __core_string_codepoint(i); i+=1; end
    self
  end
  def codepoints
    if __core_block_given; each_codepoint{|v|yield v}; else; result=[]; each_codepoint{|v|result<<v}; result; end
  end
  def ord
    raise ArgumentError if empty?
    __core_string_codepoint(0)
  end
  def chr; __core_string_char_slice(0,empty? ? 0 : 1); end
  def each_line(separator="\n",chomp: false)
    unless __core_block_given
      return to_enum(:each_line,separator) unless chomp
      return Enumerator.new{|y| each_line(separator,chomp: true){|line| y << line}}
    end
    if separator.__core_nil
      yield dup; return self
    end
    separator=separator.__to_str; start=0
    paragraph=separator.empty?
    separator="\n\n" if paragraph
    while start<__core_string_length
      at=index(separator,start)
      if at.__core_nil; yield __core_string_char_slice(start,__core_string_length); break; end
      finish=at+separator.length
      line=__core_string_char_slice(start,finish-start)
      line=line.__core_ruby_string_chomp(paragraph ? "" : separator) if chomp
      yield line
      start=finish
      start+=1 while start<__core_string_length && __core_string_codepoint(start)==10 && paragraph
    end
    self
  end
  def lines(separator="\n",chomp: false)
    if __core_block_given; each_line(separator,chomp: chomp){|v|yield v}; else; result=[]; each_line(separator,chomp: chomp){|v|result.__core_array_push(v)}; result; end
  end
  def split(separator=nil,limit=0)
    values=__core_ruby_string_split(separator,limit)
    return values unless __core_block_given
    i=0
    while i<values.__core_array_length
      yield values.__core_array_get(i)
      i+=1
    end
    self
  end
  def __core_ruby_string_split(separator,limit)
    limit=limit.__to_int
    if empty?
      separator=' ' if separator.__core_nil
      return __core_string_split_regexp(separator,limit) if separator.__core_type(Regexp)
      return []
    end
    return [dup] if limit==1
    separator=' ' if separator.__core_nil
    return __core_string_split_regexp(separator,limit) if separator.__core_type(Regexp)
    separator=separator.__to_str; result=[]; start=0
    if separator==' '
      start+=1 while start<__core_string_length && __core_ruby_string_space(__core_string_codepoint(start))
      while start<__core_string_length
        if limit>0 && result.length==limit-1; result<<__core_string_char_slice(start,__core_string_length); break; end
        finish=start
        finish+=1 while finish<__core_string_length && !__core_ruby_string_space(__core_string_codepoint(finish))
        result<<__core_string_char_slice(start,finish-start); start=finish
        start+=1 while start<__core_string_length && __core_ruby_string_space(__core_string_codepoint(start))
      end
    elsif separator.empty?
      while start<__core_string_length
        if limit>0 && result.length==limit-1; result<<__core_string_char_slice(start,__core_string_length); break; end
        result<<__core_string_char_slice(start,1); start+=1
      end
      result<<'' if limit<0
    else
      while start<=__core_string_length
        if limit>0 && result.length==limit-1; result<<__core_string_char_slice(start,__core_string_length); break; end
        at=index(separator,start)
        if at.__core_nil; result<<__core_string_char_slice(start,__core_string_length); break; end
        result<<__core_string_char_slice(start,at-start); start=at+separator.length
      end
      result.pop while limit==0 && !result.empty? && result[-1].empty?
    end
    result
  end
  # All supported encodings are ASCII compatible. Return a representative
  # string so callers can use its encoding mode without converting bytes.
  def __core_ruby_string_compatible(other)
    return self if encoding==other.encoding || other.empty?
    return other if empty? && !other.ascii_only?
    return self if other.ascii_only?
    return other if ascii_only?
    left=__core_string_binary? ? 'BINARY (ASCII-8BIT)' : encoding.name
    right=other.__core_string_binary? ? 'BINARY (ASCII-8BIT)' : other.encoding.name
    raise Encoding::CompatibilityError, 'incompatible character encodings: '+left+' and '+right
  end

  def __core_ruby_string_set(pattern,complement=true,limit=nil)
    pattern=pattern.__to_str
    size=pattern.bytesize
    negate=complement && size>1 && pattern.__core_string_byte(0)==94
    at=negate ? 1 : 0; codes=[]
    while at<size && (limit.__core_nil || codes.length<limit)
      at+=1 if pattern.__core_string_byte(at)==92 && at+1<size
      first=pattern.__core_string_decode(at); code=first[0]; at+=first[1]
      raise ArgumentError, 'invalid byte sequence in '+pattern.encoding.name if code<0
      last=code
      if at+1<size && pattern.__core_string_byte(at)==45
        bound=pattern.__core_string_decode(at+1); last=bound[0]; at+=1+bound[1]
        raise ArgumentError, 'invalid byte sequence in '+pattern.encoding.name if last<0
        raise ArgumentError, 'invalid range in string transliteration' if code>last
      end
      while code<=last && (limit.__core_nil || codes.length<limit)
        codes<<code; code+=1
      end
    end
    [codes,negate]
  end
  alias __string_set __core_ruby_string_set
  def __core_ruby_string_sets(patterns)
    sets=[]
    patterns.each do |pattern|
      pattern=pattern.__to_str
      __core_ruby_string_compatible(pattern)
      sets<<__core_ruby_string_set(pattern)
    end
    sets
  end
  alias __string_sets __core_ruby_string_sets
  def __core_ruby_string_selected(byte,sets)
    sets.each{|set|return false if (!set[0].index(byte).__core_nil)==set[1]}
    true
  end
  alias __string_selected __core_ruby_string_selected
  def count(*patterns)
    raise ArgumentError if patterns.empty?
    sets=__core_ruby_string_sets(patterns); n=0
    each_codepoint{|byte|n+=1 if __core_ruby_string_selected(byte,sets)}; n
  end
  def __core_ruby_string_filter(patterns,squeeze,bang=false)
    if !squeeze
      return bang ? nil : dup if empty?
      raise ArgumentError if patterns.empty?
    end
    patterns=patterns.map{|pattern|pattern.__to_str}
    sets=__core_ruby_string_sets(patterns)
    __core_string_mutable if bang
    result=dup; read=0; write=0; previous=nil
    byte_mode=__core_string_binary? || (squeeze && __core_string_ascii? && patterns.all?{|p|p.ascii_only? || p.encoding!=Encoding::UTF_8})
    while read<__core_string_bytesize
      if byte_mode
        code=__core_string_byte(read); width=1
      else
        decoded=__core_string_decode(read); code=decoded[0]; width=decoded[1]
        raise ArgumentError, 'invalid byte sequence in '+encoding.name if code<0
      end
      unless (!squeeze || code==previous) && __core_ruby_string_selected(code,sets)
        if read!=write
          i=0
          while i<width
            result.__core_string_setbyte(write+i,__core_string_byte(read+i)); i+=1
          end
        end
        write+=width
      end
      read+=width; previous=code
    end
    return bang ? nil : result if write==read
    result=result.__core_string_slice(0,write)
    bang ? __core_string_replace(result) : result
  end
  def delete(*patterns)
    __core_ruby_string_filter(patterns,false)
  end
  def squeeze(*patterns)
    __core_ruby_string_filter(patterns,true)
  end
  def __core_ruby_string_translate(from,to,squash,bang=false)
    from=from.__to_str; to=to.__to_str
    return bang ? nil : dup if empty?
    return __core_ruby_string_filter([from],false,bang) if to.empty?
    input_encoding=__core_ruby_string_compatible(from)
    output_encoding=__core_ruby_string_compatible(to)
    output_encoding=from.__core_ruby_string_compatible(to) if input_encoding.encoding!=output_encoding.encoding
    source=__core_ruby_string_set(from)
    replacement=__core_ruby_string_set(to,false,source[1] ? nil : source[0].length)[0]
    __core_string_mutable if bang
    # CRuby 4.0 uses a one-byte translation table for a complemented byte
    # pattern on a single-byte receiver. tr_s uses its codepoint loop instead.
    byte_set=source[1] && !source[0].any?{|value|value>255}
    byte_replacement=!squash && byte_set && (__core_string_binary? || __core_string_ascii? || ascii_only?)
    byte_mode=input_encoding.__core_string_binary? || (!squash && input_encoding.__core_string_ascii? && output_encoding.encoding!=Encoding::UTF_8)
    result=__core_string_slice(0,0); read=0; start=0; previous=nil; modified=false
    while read<__core_string_bytesize
      if byte_mode
        code=__core_string_byte(read); width=1
      else
        decoded=__core_string_decode(read); code=decoded[0]; width=decoded[1]
        raise ArgumentError, 'invalid byte sequence in '+input_encoding.encoding.name if code<0
      end
      index=source[0].rindex(code)
      selected=source[1] ? index.__core_nil : !index.__core_nil
      if selected && !(squash && byte_set && code>255)
        result=result.__core_string_add(__core_string_slice(start,read-start)) if read>start
        mapped=replacement[source[1] || index>=replacement.length ? replacement.length-1 : index]
        unless squash && mapped==previous
          piece=(output_encoding.__core_string_binary? || byte_replacement) ? __core_string_chr(mapped) : __core_string_utf8_chr(mapped)
          result=result.__core_string_add(piece)
        end
        previous=mapped; start=read+width; modified=true
      else
        previous=nil
      end
      read+=width
    end
    if !modified && !(squash && input_encoding.encoding!=output_encoding.encoding)
      return bang ? nil : dup
    end
    result=result.__core_string_add(__core_string_slice(start,read-start)) if read>start
    result.__core_string_force_encoding(output_encoding.__core_string_binary? ? true : (output_encoding.__core_string_ascii? ? 2 : false))
    bang ? __core_string_replace(result) : result
  end
  alias __string_translate __core_ruby_string_translate
  def tr(from,to); __core_ruby_string_translate(from,to,false); end
  def tr_s(from,to); __core_ruby_string_translate(from,to,true); end
  def __core_ruby_string_replacement(replacement,match,at)
    result=''; i=0
    while i<replacement.length
      c=replacement.__core_string_codepoint(i)
      if c==92 && i+1<replacement.length
        i+=1; c=replacement.__core_string_codepoint(i)
        if c==38 || c==48; result=result+match
        elsif c==96; result=result+__core_string_char_slice(0,at)
        elsif c==39; result=result+__core_string_char_slice(at+match.length,__core_string_length)
        elsif c==92; result=result+__core_string_utf8_chr(92)
        elsif c<49 || c>57; result=result+__core_string_utf8_chr(92)+__core_string_utf8_chr(c)
        end
      else; result=result+__core_string_utf8_chr(c)
      end
      i+=1
    end
    result
  end
  alias __string_replacement __core_ruby_string_replacement
  def __chiburu_backref_substitution_set(value); __chiburu_backref_set(value); end
  private :__chiburu_backref_substitution_set
  def __string_sub(pattern,replacements,global)
    regexp=pattern.__core_type(Regexp)
    pattern=pattern.__to_str unless regexp
    backref_regexp=regexp ? pattern : Regexp.new(Regexp.escape(pattern))
    raise ArgumentError if replacements.length>1 || (replacements.empty? && !__core_block_given)
    replacement=replacements.empty? ? nil : replacements[0]
    replacement=replacement.__to_str unless replacement.__core_nil || replacement.__core_type(Hash)
    result=''; start=0; scan=0; matched=false; last_backref=nil
    __chiburu_backref_substitution_set(nil)
    while scan<=__core_string_length
      match=backref_regexp.match(self,scan)
      break if match.__core_nil
      at=regexp ? match.begin(0) : index(pattern,scan)
      break if at.__core_nil
      text=match[0]
      matched=true; result=result+__core_string_char_slice(start,at-start)
      last_backref=match
      __chiburu_backref_substitution_set(match)
      value=if replacements.empty?; yield text.dup
        elsif replacement.__core_type(Hash); replacement[text].to_s
        else; __core_ruby_string_replacement(replacement,text,at); end
      value=value.to_s unless value.__core_type(String)
      result=result+value; start=at+text.length
      break unless global
      scan=text.empty? ? at+1 : start
    end
    __chiburu_backref_substitution_set(last_backref)
    [result+__core_string_char_slice(start,__core_string_length),matched]
  end
  def sub(pattern,*replacements)
    with_block=__core_block_given
    result=with_block ? __string_sub(pattern,replacements,false){|v|yield v} : __string_sub(pattern,replacements,false)
    result[0]
  end
  def scan(pattern)
    result=[]
    if pattern.__core_type(Regexp)
      offset=0
      while offset<=__core_string_length
        match=pattern.match(self,offset)
        break if match.__core_nil
        captures=match.captures
        value=captures.empty? ? match[0] : captures
        __core_block_given ? yield(value) : result.push(value)
        bounds=match.offset(0); first=bounds[0]; last=bounds[1]
        offset=last==first ? last+1 : last
      end
    else
      pattern=pattern.__to_str
      offset=0
      while offset<=__core_string_length
        at=index(pattern,offset)
        break if at.__core_nil
        __core_block_given ? yield(pattern.dup) : result.push(pattern.dup)
        offset=pattern.empty? ? at+1 : at+pattern.length
      end
    end
    __core_block_given ? self : result
  end
  def gsub(pattern,*replacements)
    return to_enum(:gsub,pattern) if replacements.empty? && !__core_block_given
    result=__core_block_given ? __string_sub(pattern,replacements,true){|v|yield v} : __string_sub(pattern,replacements,true)
    result[0]
  end
  def sub!(pattern,*replacements)
    __core_string_mutable
    result=__core_block_given ? __string_sub(pattern,replacements,false){|v|yield v} : __string_sub(pattern,replacements,false)
    result[1] ? __core_string_replace(result[0]) : nil
  end
  def gsub!(pattern,*replacements)
    __core_string_mutable
    return to_enum(:gsub!,pattern) if replacements.empty? && !__core_block_given
    result=__core_block_given ? __string_sub(pattern,replacements,true){|v|yield v} : __string_sub(pattern,replacements,true)
    result[1] ? __core_string_replace(result[0]) : nil
  end
  def __core_ruby_string_succ_chr(codepoint)
    __core_string_binary? ? __core_string_chr(codepoint).b : __core_string_utf8_chr(codepoint)
  end
  alias __string_succ_chr __core_ruby_string_succ_chr
  # Invalid UTF-8 bytes stay in place; only valid character boundaries advance.
  def __core_ruby_string_succ_invalid_utf8
    result=__core_string_binary_copy
    tokens=[];at=0
    while at<__core_string_bytesize
      decoded=__core_string_decode(at)
      if decoded[0]>=0 && decoded[1]>0
        tokens << [at,decoded[1],decoded[0]]
        at+=decoded[1]
      else
        at+=1
      end
    end
    i=tokens.length-1
    i-=1 while i>=0 && !__core_string_succ_info(tokens[i][2])[0]
    alnum=i>=0;i=tokens.length-1 unless alnum;carry=1;insert_at=0
    while i>=0
      token=tokens[i];info=__core_string_succ_info(token[2])
      if alnum && !info[0];i-=1;next;end
      result[token[0],token[1]]=__core_ruby_string_succ_chr(info[1]).__core_string_binary_copy
      return result.__core_string_force_encoding(__core_string_ascii? ? 2 : false) if info[2].__core_nil
      carry=info[2];insert_at=token[0];i-=1
    end
    result.insert(insert_at,__core_ruby_string_succ_chr(carry).__core_string_binary_copy).__core_string_force_encoding(__core_string_ascii? ? 2 : false)
  end
  def __core_ruby_string_succ
    return __core_ruby_string_succ_invalid_utf8 unless valid_encoding?
    result=dup; return result if empty?
    i=__core_string_length-1
    i-=1 while i>=0 && !__core_string_succ_info(__core_string_codepoint(i))[0]
    alnum=i>=0; i=__core_string_length-1 unless alnum; carry=1; insert_at=0
    while i>=0
      info=__core_string_succ_info(__core_string_codepoint(i))
      if alnum && !info[0]; i-=1; next; end
      result[i,1]=__core_ruby_string_succ_chr(info[1]).__core_string_binary_copy
      return result if info[2].__core_nil
      carry=info[2];insert_at=i; i-=1
    end
    result.insert(insert_at,__core_ruby_string_succ_chr(carry).__core_string_binary_copy); result
  end
  alias succ __core_ruby_string_succ
  def next; __core_ruby_string_succ; end
  def succ!; __core_string_replace(succ); end
  def next!; __core_string_replace(succ); end
  def upto(last,exclusive=false)
    return to_enum(:upto,last,exclusive) unless __core_block_given
    last=last.__to_str; value=dup
    return self if empty? && !last.empty?
    if !empty? && !last.empty? && bytes.all?{|byte|byte>=48 && byte<=57} && last.bytes.all?{|byte|byte>=48 && byte<=57}
      number=to_i;limit=last.to_i;width=length
      while exclusive ? number<limit : number<=limit
        yield number.to_s.rjust(width,'0')
        number+=1
      end
      return self
    end
    if length==1 && last.length==1
      codepoint=ord;limit=last.ord
      while exclusive ? codepoint<limit : codepoint<=limit
        yield(__core_string_binary? ? __core_string_chr(codepoint) : __core_string_utf8_chr(codepoint))
        codepoint+=1
      end
      return self
    end
    while value.length<=last.length && (value<=>last)<=0
      break if exclusive && value==last
      yield value.dup; break if value==last
      value=value.succ
    end
    self
  end
  def hex; to_i(16); end
  def oct; to_i(8); end
end

class String
  def upcase!(*args)
    __core_string_mutable
    result=upcase(*args)
    result==self ? nil : __core_string_replace(result)
  end
end

class String
  def downcase!(*args)
    __core_string_mutable
    result=downcase(*args)
    result==self ? nil : __core_string_replace(result)
  end
end

class String
  def capitalize!(*args)
    __core_string_mutable
    result=capitalize(*args)
    result==self ? nil : __core_string_replace(result)
  end
end

class String
  def swapcase!(*args)
    __core_string_mutable
    result=swapcase(*args)
    result==self ? nil : __core_string_replace(result)
  end
end

class String
  def lstrip!(*args)
    __core_string_mutable
    result=lstrip(*args)
    result==self ? nil : __core_string_replace(result)
  end
end

class String
  def rstrip!(*args)
    __core_string_mutable
    result=rstrip(*args)
    result==self ? nil : __core_string_replace(result)
  end
end

class String
  def strip!(*args)
    __core_string_mutable
    result=strip(*args)
    result==self ? nil : __core_string_replace(result)
  end
end

class String
  def chop!(*args)
    __core_string_mutable
    result=chop(*args)
    result==self ? nil : __core_string_replace(result)
  end
end

class String
  def chomp!(*args)
    __core_string_mutable
    result=chomp(*args)
    result==self ? nil : __core_string_replace(result)
  end
end

class String
  def delete_prefix!(*args)
    __core_string_mutable
    result=delete_prefix(*args)
    result==self ? nil : __core_string_replace(result)
  end
end

class String
  def delete_suffix!(*args)
    __core_string_mutable
    result=delete_suffix(*args)
    result==self ? nil : __core_string_replace(result)
  end
end

class String
  def delete!(*patterns)
    __core_ruby_string_filter(patterns,false,true)
  end
end

class String
  def squeeze!(*patterns)
    __core_ruby_string_filter(patterns,true,true)
  end
end

class String
  def tr!(from,to)
    __core_ruby_string_translate(from,to,false,true)
  end
end

class String
  def tr_s!(from,to)
    __core_ruby_string_translate(from,to,true,true)
  end
end
class String
  def to_i(base=10)
    base=base.__to_int
    raise ArgumentError if base<0 || base==1 || base>36
    i=0; i+=1 while i<__core_string_bytesize && __core_ruby_string_space(__core_string_byte(i))
    negative=false
    if __core_string_byte(i)==45; negative=true; i+=1; elsif __core_string_byte(i)==43; i+=1; end
    if __core_string_byte(i)==48
      c=__core_string_byte(i+1)
      prefix=(c==120 || c==88) ? 16 : (c==98 || c==66) ? 2 : (c==111 || c==79) ? 8 : (c==100 || c==68) ? 10 : 0
      if base==0; base=prefix==0 ? 8 : prefix; end
      i+=2 if prefix==base
    end
    base=10 if base==0
    value=0; seen=false
    while i<__core_string_bytesize
      c=__core_string_byte(i); digit=c>=48 && c<=57 ? c-48 : c>=65 && c<=90 ? c-55 : c>=97 && c<=122 ? c-87 : 36
      if c==95 && seen
        i+=1; seen=false; next
      end
      break if digit>=base
      value=value*base+digit; i+=1; seen=true
    end
    negative ? 0-value : value
  end
  def to_f; __core_string_float; end
  def to_sym; __string_intern; end
  def intern; __string_intern; end
  def dump
    result='"'; i=0; hex='0123456789ABCDEF'
    escapes={7=>'a',8=>'b',9=>'t',10=>'n',11=>'v',12=>'f',13=>'r',27=>'e'}
    while i<__core_string_bytesize
      decoded=__core_string_decode(i); c=decoded[0]; width=decoded[1]
      if c<0; c=getbyte(i); width=1; invalid=true; else; invalid=false; end
      if escapes.key?(c); result=result+'\\'+escapes[c]
      elsif c==34 || c==92; result=result+'\\'+__core_string_chr(c)
      elsif c==35 && i+1<__core_string_bytesize && (getbyte(i+1)==36 || getbyte(i+1)==64 || getbyte(i+1)==123); result=result+'\\#'
      elsif c>=128 && !invalid && !__core_string_binary?
        digits=''; number=c; lower='0123456789ABCDEF'
        while number>0; digits=lower[number%16]+digits; number=number/16; end
        result=result+(c<=65535 ? '\\u'+digits.rjust(4,'0') : '\\u{'+digits+'}')
      elsif c<32 || c>=127; result=result+'\\x'+hex[c/16]+hex[c%16]
      else; result=result+__core_string_chr(c)
      end
      i+=width
    end
    result+'"'
  end
end
