# Binary codecs ported from the old Chiburu Rust runtime (MIT). Native integer
# sizes and endian order follow the existing WebAssembly little-endian ABI.
class Object
  def __pack_specs(format)
    format=format.__to_str
    result=[]; i=0
    while i<format.bytesize
      c=format.getbyte(i); i+=1
      if c==35
        i+=1 while i<format.bytesize && format.getbyte(i)!=10
        next
      end
      next if c==32 || (c>=9 && c<=13)
      type=c.chr; big=(type=='n' || type=='N' || type=='g' || type=='G')
      if format.getbyte(i)==60 || format.getbyte(i)==62; big=format.getbyte(i)==62; i+=1; end
      # Native-size suffix is redundant for the wasm32 directive widths below.
      i+=1 if format.getbyte(i)==33 || format.getbyte(i)==95
      star=format.getbyte(i)==42
      if star; i+=1; count=0
      else
        start=i; count=0
        while i<format.bytesize && format.getbyte(i)>=48 && format.getbyte(i)<=57
          count=count*10+format.getbyte(i)-48; i+=1
          raise ArgumentError if count>1048520
        end
        count=1 if i==start
      end
      width= type=='C' || type=='c' ? 1 : ['S','s','n','v'].include?(type) ? 2 : ['L','l','I','i','N','V','f','F','e','g'].include?(type) ? 4 : ['Q','q','d','D','E','G'].include?(type) ? 8 : 0
      floating=['f','F','e','g','d','D','E','G'].include?(type)
      signed=['c','s','l','i','q'].include?(type)
      result << [type,count,star,big,width,floating,signed]
    end
    result
  end
  def __pack_hex(c)
    return c-48 if c>=48 && c<=57
    return c-97+10 if c>=97 && c<=102
    return c-65+10 if c>=65 && c<=70
    nil
  end
  def __pack_codec(type,text,count,star)
    out=''; count=1 if star
    if type=='M'
      limit=count<=1 ? 72 : count; col=0; i=0; hex='0123456789ABCDEF'
      while i<text.bytesize
        c=text.getbyte(i)
        if c==10; out<<10.chr; col=0
        elsif ((c>=32 && c<=126 && c!=61) || c==9) && !((c==32 || c==9) && text.getbyte(i+1)==10)
          out<<c.chr; col+=1
        else; out<<'='+hex[c/16]+hex[c%16]; col+=3
        end
        if col>limit; out<<"=\n"; col=0; end
        i+=1
      end
      out<<"=\n" if col>0
      return out
    end
    if type=='m'
      return text.__vm_base64_encode if count==0
      line=count<3 ? 45 : count-count%3
      return text.__vm_base64_encode_lines(line)
    end
    line=type=='u' ? (count<=1 ? 45 : count) : count==0 ? (text.bytesize==0 ? 1 : text.bytesize) : count<3 ? 45 : count-count%3
    at=0; alphabet='ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'
    while at<text.bytesize
      take=[line,text.bytesize-at].min
      out<<((take&63)==0 ? '`' : ((take&63)+32).chr) if type=='u'
      i=0
      while i<take
        bytes=[3,take-i].min; bits=0; k=0
        while k<bytes; bits|=text.getbyte(at+i+k)<<(16-k*8); k+=1; end
        k=0
        while k<4
          digit=(bits>>(18-k*6))&63
          out<<(type=='u' ? (digit==0 ? '`' : (digit+32).chr) : k>bytes ? '=' : alphabet[digit])
          k+=1
        end
        i+=bytes
      end
      out<<"\n" if type=='u' || count!=0
      at+=take
    end
    out
  end
  def __unpack_codec(type,text,offset)
    return [text.__vm_base64_decode_text(offset),text.__vm_base64_decode_end(offset)] if type=='m'
    out=''; n=text.bytesize
    if type=='M'
      while offset<n
        c=text.getbyte(offset); offset+=1
        if c!=61; out<<c.chr; next; end
        if text.getbyte(offset)==10; offset+=1; next; end
        if text.getbyte(offset)==13 && text.getbyte(offset+1)==10; offset+=2; next; end
        a=offset<n ? __pack_hex(text.getbyte(offset)) : nil
        b=offset+1<n ? __pack_hex(text.getbyte(offset+1)) : nil
        if a && b; out<<((a<<4)|b).chr; offset+=2
        else; out<<'='
        end
      end
    elsif type=='u'
      while offset<n
        c=text.getbyte(offset); offset+=1
        next if c==10 || c==13
        count=(c-32)&63
        if count==0
          offset+=1 while offset<n && text.getbyte(offset)!=10
          offset+=1 if offset<n
          break
        end
        while count>0 && offset<n
          bits=0; k=0
          while k<4
            c=text.getbyte(offset) || 32; offset+=1; bits=(bits<<6)|((c-32)&63); k+=1
          end
          take=[3,count].min; k=0
          while k<take; out<<((bits>>(16-k*8))&255).chr; k+=1; end
          count-=take
        end
        offset+=1 while offset<n && text.getbyte(offset)!=10
        offset+=1 if offset<n
      end
    else
      alphabet='ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'
      bits=0; digits=0
      while offset<n
        c=text.getbyte(offset); offset+=1
        if c==61
          if digits==2; out<<((bits>>4)&255).chr
          elsif digits==3; out<<((bits>>10)&255).chr; out<<((bits>>2)&255).chr
          end
          digits=0
          offset+=1 while offset<n && (text.getbyte(offset)==61 || text.getbyte(offset)==10 || text.getbyte(offset)==13)
          break
        end
        digit=alphabet.index(c.chr)
        next unless digit
        bits=(bits<<6)|digit; digits+=1
        if digits==4
          out<<((bits>>16)&255).chr<<((bits>>8)&255).chr<<(bits&255).chr
          bits=0; digits=0
        end
      end
      if offset>=n
        if digits==2; out<<((bits>>4)&255).chr
        elsif digits==3; out<<((bits>>10)&255).chr; out<<((bits>>2)&255).chr
        end
      end
    end
    [out.b,offset]
  end
end
class Array
  def pack(format)
    out=''; index=0
    specs=__pack_specs(format); spec_index=0
    while spec_index<specs.length
      spec=specs[spec_index]; spec_index+=1
      type,count,star,big,width,floating,signed=spec
      if type=='x' || type=='X' || type=='@'
        target=type=='X' ? out.bytesize-count : type=='@' ? count : out.bytesize+count
        raise ArgumentError if target<0
        out=target>out.bytesize ? out+"\0"*(target-out.bytesize) : out.byteslice(0,target)
      elsif width>0
        repeat=star ? __core_array_length-index : [count,__core_array_length-index].min; j=0
        while j<repeat
          value=self[index]; index+=1; j+=1
          if floating
            raise TypeError unless value.__core_type(Numeric)
            out<<value.__vm_pack_float(width,big)
          else
            raise TypeError unless value.__core_type(Integer)
            out<<value.__vm_pack_integer(width,big)
          end
        end
      elsif type=='U' || type=='w'
        raise ArgumentError if type=='U' && !star && count==1 && index>=__core_array_length
        repeat=star ? __core_array_length-index : [count,__core_array_length-index].min; j=0
        while j<repeat
          value=self[index]; index+=1; j+=1
          raise TypeError unless value.__core_type(Integer)
          if type=='U'
            raise RangeError if value<0 || value>0x7fffffff
            if value<=0x10ffff
              out<<value.chr('UTF-8')
            else
              # mruby's pack U codec supports the historical six-byte UTF-8
              # range. CRuby preserves these bytes with a UTF-8 tag, even
              # though the result is intentionally not valid UTF-8.
              width=value<=0x1fffff ? 4 : value<=0x3ffffff ? 5 : 6
              lead=width==4 ? 0xf0 : width==5 ? 0xf8 : 0xfc
              lead|=value>>(6*(width-1))
              out<<lead.chr
              shift=6*(width-2)
              while shift>=0
                out<<((0x80|((value>>shift)&0x3f)).chr)
                shift-=6
              end
            end
          else
            raise ArgumentError if value<0
            bytes=[value&127]; value>>=7
            while value>0; bytes.unshift((value&127)|128); value>>=7; end
            byte_index=0
            while byte_index<bytes.length; out<<bytes[byte_index].chr; byte_index+=1; end
          end
        end
      elsif ['m','M','u'].include?(type)
        if index<__core_array_length
          value=self[index]; index+=1; raise TypeError unless value.__core_type(String)
          out<<__pack_codec(type,value,count,star)
        end
      elsif ['a','A','Z','b','B','h','H'].include?(type)
        if index<__core_array_length
          value=self[index]; index+=1; raise TypeError unless value.__core_type(String)
          count=value.bytesize+(type=='Z' ? 1 : 0) if star
          if type=='a' || type=='A' || type=='Z'
            k=0
            while k<count; out<<(k<value.bytesize ? value.getbyte(k) : type=='A' ? 32 : 0).chr; k+=1; end
          else
            bits=type=='b' || type=='B' ? 1 : 4; per=8/bits; bytes=[]; k=0
            while k<(count+per-1)/per; bytes<<0; k+=1; end
            k=0
            while k<count
              c=k<value.bytesize ? value.getbyte(k) : 48
              digit=bits==1 ? c&1 : (__pack_hex(c) || c&15)
              shift=type=='B' || type=='H' ? 8-bits-(k%per)*bits : (k%per)*bits
              bytes[k/per]|=digit<<shift; k+=1
            end
            byte_index=0
            while byte_index<bytes.length; out<<bytes[byte_index].chr; byte_index+=1; end
          end
        end
      else; raise ArgumentError
      end
    end
    # `U` selects UTF-8; the text codecs produce ASCII text, and all other
    # directives are binary byte sequences.
    if specs.any?{|spec| spec[0]=='U'}
      out.__core_string_force_encoding(false)
    elsif !specs.empty? && specs.all?{|spec| ['m','M','u'].include?(spec[0])}
      out.__core_string_force_encoding(2)
    else
      out.b
    end
  end
end
class String
  def unpack(format, offset: 0)
    result=[]; offset=offset.__to_int; n=__core_string_bytesize
    raise ArgumentError if offset<0 || offset>n
    specs=__pack_specs(format); spec_index=0
    while spec_index<specs.length
      spec=specs[spec_index]; spec_index+=1
      type,count,star,big,width,floating,signed=spec
      if type=='x' || type=='X' || type=='@'
        offset=type=='X' ? offset-count : type=='@' ? (star ? n : count) : star ? n : offset+count
        raise ArgumentError if offset<0 || offset>n
      elsif width>0
        repeat=star ? (n-offset)/width : count; j=0
        while j<repeat
          break if offset==n
          j+=1
          if n-offset<width; result<<nil; next; end
          if floating; value=byteslice(offset,width).__vm_unpack_float(width,big)
          else
            if width==8
              high=getbyte(offset+(big ? 0 : 7))
              raise RangeError if signed ? (high>=16 && high<240) : high>=16
            end
            value=__vm_unpack_integer(offset,width,big,signed)
          end
          result<<value; offset+=width
        end
      elsif type=='U' || type=='w'
        repeat=star ? n-offset : count; j=0
        while j<repeat && offset<n
          j+=1; value=0
          if type=='U'
            c=getbyte(offset)
            width=c<128 ? 1 : c>=0xc2 && c<=0xdf ? 2 : c>=0xe0 && c<=0xef ? 3 : c>=0xf0 && c<=0xf4 ? 4 : 0
            raise ArgumentError if width==0 || offset+width>n
            value=c&(width==1 ? 127 : ((1<<(7-width))-1)); k=1
            while k<width
              c=getbyte(offset+k); raise ArgumentError unless (c&0xc0)==0x80
              value=(value<<6)|(c&63); k+=1
            end
            minimum=width==1 ? 0 : width==2 ? 128 : width==3 ? 2048 : 65536
            raise ArgumentError if value<minimum || value>0x10ffff
            offset+=width
          else
            while offset<n
              c=getbyte(offset); offset+=1; value=(value<<7)|(c&127)
              break if (c&128)==0
            end
          end
          result<<value
        end
      elsif ['m','M','u'].include?(type)
        value,offset=__unpack_codec(type,self,offset); result<<value.b
      elsif ['a','A','Z','b','B','h','H'].include?(type)
        value=''
        if type=='a' || type=='A' || type=='Z'
          take=star ? n-offset : [count,n-offset].min; consumed=take; k=0
          while k<take
            c=getbyte(offset+k)
            if type=='Z' && c==0; consumed=k+1 if star; break; end
            value<<c.chr; k+=1
          end
          while type=='A' && value.bytesize>0 && (value.getbyte(-1)==0 || value.getbyte(-1)==32)
            value=value.byteslice(0,value.bytesize-1)
          end
          offset+=consumed
        else
          bits=type=='b' || type=='B' ? 1 : 4; per=8/bits; available=(n-offset)*per
          take=star ? available : [count,available].min; k=0; digits='0123456789abcdef'
          while k<take
            shift=type=='B' || type=='H' ? 8-bits-(k%per)*bits : (k%per)*bits
            value<<digits[(getbyte(offset+k/per)>>shift)&((1<<bits)-1)]; k+=1
          end
          offset+=(take+per-1)/per
        end
        result<<value
      else; raise ArgumentError
      end
    end
    if __core_block_given
      result.each{|value| yield value}
      nil
    else
      result
    end
  end
  def unpack1(format, offset: 0); unpack(format, offset: offset)[0]; end
end
