class Object
# Adapted from Chiburu Rust runtime/core/sprintf-extra.rb (MIT).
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

  def sprintf(format,*args); __sprintf(format,*args); end
  def format(pattern,*args); __sprintf(pattern,*args); end
end
class String
  def initialize(value=''); __core_string_replace(value.__to_str); end
  def %(args); args=[args] unless args.__core_type(Array); __sprintf(self,*args); end
end
class Object
  def __vm_format_field(value,type,width,precision,flags)
    raise ArgumentError if width<0 || width>1048520 || precision>1048520
    left=(flags&1)!=0; plus=(flags&2)!=0; space=(flags&4)!=0; zero=(flags&8)!=0; alternate=(flags&16)!=0
    prefix=''; body=''
    if type==115 || type==112 || type==99
      zero=false
      if type==99
        body=value.__core_type(Integer) ? value.chr('UTF-8') : value
        raise ArgumentError unless body.length==1
      else
        body=precision<0 ? value : value[0,precision]
      end
    elsif type==102 || type==70 || type==101 || type==69 || type==103 || type==71
      # NaN is unordered in Ruby; avoid routing it through the integer
      # comparison path before rendering its sign and width.
      nan=value.__core_type(Float) && value.nan?
      negative=!nan && (value<0 || (value==0 && (1.0/value).infinite? == -1))
      prefix=negative ? '-' : plus ? '+' : space ? ' ' : ''
      if value.nan?; body='NaN'; zero=false
      elsif value.infinite?; body='Inf'; zero=false
      else
        value=-value if negative
        precision=6 if precision<0
        exponential=type==101 || type==69
        general=type==103 || type==71
        precision=6 if precision<0
        precision=1 if general && precision==0
        digits,exponent=value.__vm_float_decimal(general ? precision-1 : precision,(exponential || general) ? 1 : 0)
        if general
          exponential=exponent< -4 || exponent>=precision
          precision=exponential ? precision-1 : precision-exponent-1
        end
        if exponential
          body=digits[0]
          fraction=digits[1,digits.length] || ''
        else
          point=exponent+1
          if point<=0; body='0'; fraction='0'*(-point)+digits
          elsif point>=digits.length; body=digits+'0'*(point-digits.length); fraction=''
          else; body=digits[0,point]; fraction=digits[point,digits.length]
          end
        end
        fraction=(fraction+'0'*precision)[0,precision]
        if general && !alternate
          fraction=fraction[0,fraction.length-1] while !fraction.empty? && fraction[-1]=='0'
        end
        body+='.'+fraction if !fraction.empty? || alternate
        if exponential
          body+=((type==69 || type==71) ? 'E' : 'e')+(exponent<0 ? '-' : '+')+exponent.abs.to_s.rjust(2,'0')
        end
      end
    else
      base=(type==98 || type==66) ? 2 : type==111 ? 8 : (type==120 || type==88) ? 16 : 10
      complement=value<0 && base!=10 && !plus && !space
      if complement
        n = ~value; body=''; digits=type==88 ? '0123456789ABCDEF' : '0123456789abcdef'
        while true
          body=digits[base-1-(n%base)]+body; n=n/base; break if n==0
        end
        fill=digits[base-1]; body=fill+body unless body[0]==fill
        prefix='..'
      else
        prefix=value<0 ? '-' : plus ? '+' : space ? ' ' : ''
        body=value.abs.to_s(base)
        body=body.upcase if type==88
      end
      body='' if precision==0 && value==0
      min=precision<0 ? 0 : precision
      minimum=complement ? min-2 : min
      body=(complement ? body[0] : '0')*(minimum-body.length)+body if minimum>body.length
      prefix+='0'+type.chr if alternate && value!=0 && (base==2 || base==16)
      body='0'+body if alternate && base==8 && (body.empty? || body[0]!='0') && !complement
      zero=false if precision>=0
    end
    padding=width-prefix.length-body.length
    padding=0 if padding<0
    if left; prefix+body+' '*padding
    elsif zero; prefix+(complement ? body[0] : '0')*padding+body
    else; ' '*padding+prefix+body
    end
  end
end
