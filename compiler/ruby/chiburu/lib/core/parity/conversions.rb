class Object
  def Integer(value,base=0)
    unless value.__core_type(String)
      raise ArgumentError unless base==0
      return value if value.__core_type(Integer)
      raise TypeError if value.__core_nil
      converted=value.respond_to?(:to_int) ? value.to_int : value.to_i
      raise TypeError unless converted.__core_type(Integer)
      return converted
    end
    base=base.__to_int
    raise ArgumentError if base<0 || base==1 || base>36
    raise ArgumentError if value.include?("\0")
    text=value.strip; i=0; n=text.bytesize; negative=false
    c=text.getbyte(i)
    if c==45 || c==43; negative=c==45; i+=1; end
    if text.getbyte(i)==48
      c=text.getbyte(i+1)
      prefix=(c==120 || c==88) ? 16 : (c==98 || c==66) ? 2 : (c==111 || c==79) ? 8 : (c==100 || c==68) ? 10 : 0
      base=prefix==0 ? 8 : prefix if base==0
      i+=2 if prefix==base
    end
    base=10 if base==0
    number=0; seen=false; previous=false
    while i<n
      c=text.getbyte(i); i+=1
      if c==95
        raise ArgumentError unless previous && i<n
        previous=false; next
      end
      digit=c>=48 && c<=57 ? c-48 : c>=65 && c<=90 ? c-55 : c>=97 && c<=122 ? c-87 : 36
      raise ArgumentError if digit>=base
      number=number*base+digit; seen=true; previous=true
    end
    raise ArgumentError unless seen && previous
    negative ? -number : number
  end
  def Float(value)
    unless value.__core_type(String)
      raise TypeError if value.__core_nil
      result=value.to_f
      raise TypeError unless result.__core_type(Float)
      return result
    end
    raise ArgumentError if value.include?("\0")
    text=value.strip; i=0; n=text.bytesize
    # mruby's Float accepts the same hexadecimal integer spelling as Integer.
    # Route it through the shared radix parser so signs, prefixes, and digits
    # keep the same validation rules.
    if text.start_with?('0x','0X','+0x','+0X','-0x','-0X')
      return Integer(text,0).to_f
    end
    i+=1 if text.getbyte(i)==43 || text.getbyte(i)==45
    seen=false; previous=false; decimal=false; exponent=false; exponent_seen=false
    while i<n
      c=text.getbyte(i); i+=1
      if c>=48 && c<=57
        seen=true; previous=true; exponent_seen=true if exponent
      elsif c==95
        raise ArgumentError unless previous && i<n
        following=text.getbyte(i);raise ArgumentError unless following>=48 && following<=57
        previous=false
      elsif c==46 && !decimal && !exponent
        decimal=true;previous=false
      elsif (c==101 || c==69) && !exponent && seen && previous
        exponent=true;previous=false
        i+=1 if text.getbyte(i)==43 || text.getbyte(i)==45
      else;raise ArgumentError
      end
    end
    raise ArgumentError unless seen && previous && (!exponent || exponent_seen)
    text.to_f
  end
end
