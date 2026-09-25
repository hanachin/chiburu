# Internal IREPs 236..237. Snapshot before any user conversion callback.
def __sprintf(format,*args)
  raise TypeError unless String===format
  format=format.dup
  output=format[0,0]
  at=0
  next_arg=0
  mode=0
  while at<format.bytesize
    if format.getbyte(at)!=37
      start=at
      at+=1
      at+=1 while at<format.bytesize && format.getbyte(at)!=37
      output << format.byteslice(start,at-start)
      next
    end
    at+=1
    raise ArgumentError if at>=format.bytesize
    if format.getbyte(at)==37
      output << 37.chr
      at+=1
      next
    end
    selected=nil
    named=false
    direct=false
    value=nil
    if format.getbyte(at)==123 || format.getbyte(at)==60
      ending=format.getbyte(at)==123 ? 125 : 62
      direct=ending==125
      start=at+1
      at=start
      at+=1 while at<format.bytesize && format.getbyte(at)!=ending
      raise ArgumentError if at==format.bytesize || mode==1 || mode==2
      mode=3
      raise ArgumentError unless args.length==1 && Hash===args[0]
      value=args[0].fetch(format.byteslice(start,at-start).to_sym)
      at+=1
      named=true
    else
      start=at
      number=0
      while at<format.bytesize && format.getbyte(at)>=48 && format.getbyte(at)<=57
        number=number*10+format.getbyte(at)-48
        at+=1
      end
      if format.getbyte(at)==36
        raise ArgumentError if number==0 || mode==1 || mode==3
        mode=2
        selected=number-1
        at+=1
      else
        at=start
      end
    end
    flags=0
    width=0
    precision=-1
    unless direct
      while true
        c=format.getbyte(at)
        bit=case c
        when 45 then 1
        when 43 then 2
        when 32 then 4
        when 48 then 8
        when 35 then 16
        else 0
        end
        break if bit==0
        flags=flags|bit
        at+=1
      end
      part=0
      while part<2
        if part==1
          break unless format.getbyte(at)==46
          at+=1
        end
        number=0
        if format.getbyte(at)==42
          at+=1
          start=at
          slot=0
          while at<format.bytesize && format.getbyte(at)>=48 && format.getbyte(at)<=57
            slot=slot*10+format.getbyte(at)-48
            at+=1
          end
          if format.getbyte(at)==36
            raise ArgumentError if slot==0 || mode==1 || mode==3
            mode=2
            at+=1
            slot-=1
          else
            raise ArgumentError if at!=start || mode==2 || mode==3
            mode=1
            slot=next_arg
            next_arg+=1
          end
          raise ArgumentError if slot>=args.length
          number=Integer(args[slot])
        else
          while at<format.bytesize && format.getbyte(at)>=48 && format.getbyte(at)<=57
            number=number*10+format.getbyte(at)-48
            raise ArgumentError if number>65535
            at+=1
          end
        end
        if part==0
          if number<0
            flags=flags|1
            number=-number
          end
          width=number
        else
          precision=number
        end
        part+=1
      end
    end
    type=direct ? 115 : format.getbyte(at)
    at+=1 unless direct
    unless named
      if selected==nil
        raise ArgumentError if mode==2 || mode==3
        mode=1
        selected=next_arg
        next_arg+=1
      end
      raise ArgumentError if selected>=args.length
      value=args[selected]
    end
    case type
    when 115
      value=value.to_s
    when 112
      value=value.inspect
    when 100,105,117,98,66,111,120,88
      value=Integer(value)
    when 102,70,101,69,103,71
      value=Float(value)
    when 99
      value=Integer(value) unless String===value
    else
      raise ArgumentError
    end
    output << __vm_format_field(value,type,width,precision,flags)
  end
  output
end

def __string_format(args)
  args=[args] unless Array===args
  __sprintf(self,*args)
end
