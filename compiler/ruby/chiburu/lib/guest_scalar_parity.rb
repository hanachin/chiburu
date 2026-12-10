# frozen_string_literal: true
module ChiburuPrototype
  module GuestScalarParity
    STRING_PRIMITIVES=%w[__string_succ_info __string_unicode_case __string_bytesize __string_char_slice __string_codepoint __string_utf8_chr __string_binary_copy __string_binary? __string_ascii? __string_decode __string_length __string_byte __string_setbyte __string_slice __string_replace __string_mutable __string_add __string_chr __string_float __string_encode].freeze
    def install_core(bytes)
      result=super
      {'RangeError'=>'StandardError','FloatDomainError'=>'RangeError','IndexError'=>'StandardError'}.each do |name,parent|
        @classes[name] ||= {'id'=>(@classes.values.map{|c|c['id']}+ClosureValues::CLASS_IDS.values).max+1,'super'=>@classes.fetch(parent)['id'],'builtin'=>true}
      end
      constants=(@classes.fetch('Float')['constants'] ||= {})
      %w[INFINITY NAN EPSILON MAX MIN RADIX MANT_DIG DIG MIN_EXP MAX_EXP MIN_10_EXP MAX_10_EXP].each do |name|
        constants[name] ||= string_core_value(Float.const_get(name))
      end
      object_constants=(@classes.fetch('Object')['constants'] ||= {})
      %w[Numeric Float FloatDomainError].each do |name|
        object_constants[name] ||= class_value(name) if @classes.key?(name)
      end
      result
    end
    NUMERIC_PRIMITIVES=%w[-@ +@ abs magnitude to_i to_int to_f floor ceil round truncate finite? infinite? nan? & | ^ ~ << >> [] ** chr __vm_float_decimal].freeze
    def dispatch(receiver,name,args,record,ins,block:nil,keywords:[])
      if receiver.is_a?(Hash) && receiver.key?('symbol') && name=='<=>' && !lookup_instance_method('Symbol',name)
        core_arity!(args,1)
        other=args.first
        return nil unless other.is_a?(Hash) && other.key?('symbol')
        return @intern_symbols.key(receiver['symbol']) <=> @intern_symbols.key(other['symbol'])
      end
      object=core_object(receiver)
      numeric=(receiver.is_a?(Integer) || object && object['kind']=='Float') && NUMERIC_PRIMITIVES.include?(name)
      string=object && object['kind']=='String' && STRING_PRIMITIVES.include?(name)
      return super unless numeric || string
      if numeric
        method=lookup_instance_method(core_class(receiver),name)
        return super if method && !(@installed_core_methods || {}).value?(method)
      end
      scalar_primitive_dispatch(receiver,name,args,record,ins,block:block,keywords:keywords)
    end
    def scalar_primitive_dispatch(receiver,name,args,record,ins,block:nil,keywords:[])
      object=core_object(receiver)
      if (receiver.is_a?(Integer) || object && object['kind']=='Float') && name=='**'
        core_arity!(args,1)
        exponent_object=core_object(args[0])
        exponent=args[0].is_a?(Integer) ? args[0] : exponent_object && exponent_object['kind']=='Float' ? [exponent_object['bits']].pack('Q<').unpack1('d') : nil
        core_error('TypeError','Numeric exponent required') unless exponent
        base=object && object['kind']=='Float' ? [object['bits']].pack('Q<').unpack1('d') : receiver
        # Negative integer exponents promote Integer bases to Float, matching
        # Numeric#** while keeping nonnegative integer powers exact.
        result=base.is_a?(Integer) && exponent.is_a?(Integer) && exponent>=0 ? base**exponent : base.to_f**exponent
        return string_core_value(result)
      end
      if name=='__vm_float_decimal' && (receiver.is_a?(Integer) || object && object['kind']=='Float')
        core_arity!(args,2)
        number=object ? [object['bits']].pack('Q<').unpack1('d') : receiver
        precision,mode=args
        if mode!=0
          rendered=Kernel.sprintf('%.*e',precision,number.abs)
          mantissa,exponent=rendered.split('e');digits=mantissa.delete('.');exponent=exponent.to_i
        else
          rendered=Kernel.sprintf('%.*f',precision,number.abs)
          point=rendered.index('.') || rendered.length
          digits=rendered.delete('.');exponent=point-1
          while digits.length>1 && digits.start_with?('0');digits=digits[1..];exponent-=1;end
          exponent=0 if number==0
        end
        digits=digits.sub(/0+\z/,'') if digits.length>1
        digits='0' if digits.empty?
        return allocate('Array','elements'=>[core_string(digits),exponent])
      end
      if (receiver.is_a?(Integer) || object && object['kind']=='Float') && name=='[]' && receiver.is_a?(Integer)
        core_arity!(args,1)
        index=args[0]
        unless index.is_a?(Integer)
          index=core_send(index,'__to_int')
          core_error('TypeError','no implicit conversion into Integer') unless index.is_a?(Integer)
        end
        return 0 if index<0
        return receiver<0 ? 1 : 0 if index>=61
        return (receiver >> index) & 1
      end
      if (receiver.is_a?(Integer) || object && object['kind']=='Float') && %w[-@ +@ abs magnitude to_i to_int to_f floor ceil round truncate finite? infinite? nan? & | ^ ~ << >> ** chr].include?(name)
        method=lookup_instance_method(core_class(receiver),name)
        unless method && !(@installed_core_methods || {}).value?(method)
          value=object && object['kind']=='Float' ? [object['bits']].pack('Q<').unpack1('d') : receiver
          if name=='chr'
            core_arity!(args,0..1)
            encoding=args.empty? ? (value.between?(0,127) ? Encoding::US_ASCII : nil) : scalar_chr_encoding(args.first)
            host_result=encoding ? value.chr(encoding) : value.chr
            result=string_core_value(host_result)
            obj(result)['string_mode']='us_ascii' if host_result.encoding==Encoding::US_ASCII
            return result
          end
          host_args=args.map{|arg|string_core_host(arg)}
          return string_core_value(value.public_send(name,*host_args))
        end
      end
      text=string_core_host(receiver)
      arity={'__string_succ_info'=>1,'__string_unicode_case'=>1,'__string_bytesize'=>0,'__string_char_slice'=>2,'__string_codepoint'=>1,'__string_utf8_chr'=>1,'__string_binary_copy'=>0,'__string_binary?'=>0,'__string_ascii?'=>0,'__string_force_encoding'=>1,'__string_decode'=>1,'__string_length'=>0,'__string_byte'=>1,'__string_setbyte'=>2,'__string_slice'=>2,'__string_replace'=>1,'__string_mutable'=>0,'__string_add'=>1,'__string_chr'=>1,'__string_float'=>0,'__string_encode'=>2}.fetch(name)
      core_arity!(args,arity)
      case name
      when '__string_bytesize' then text.bytesize
      when '__string_length' then text.length
      when '__string_ascii?' then object['string_mode']=='us_ascii'
      when '__string_binary?' then object['string_mode']=='binary'
      when '__string_force_encoding' then core_mutable!(object); object['string_mode']=args[0]==2 ? 'us_ascii' : (args[0] ? 'binary' : 'utf8'); receiver
      when '__string_binary_copy' then string_core_value(text.b)
      when '__string_encode'
        target=string_core_encoding_argument(args[0])
        source=args[1].nil? ? text.encoding : string_core_encoding_argument(args[1])
        begin;string_core_value(text.encode(target,source));rescue EncodingError,ArgumentError,TypeError=>error;core_error(error.class.name,error.message);end
      when '__string_byte' then text.getbyte(args[0])
      when '__string_setbyte'
        core_mutable!(object);value=text.setbyte(args[0],args[1]);object['bytes']=text.unpack1('H*');value
      when '__string_slice' then string_core_value(text.byteslice(*args))
      when '__string_char_slice' then string_core_value(text[*args] || '')
      when '__string_codepoint'
        char=text[args[0]];core_error('ArgumentError','invalid byte sequence') unless char && char.valid_encoding?
        char.ord
      when '__string_utf8_chr' then string_core_value(args[0].chr(Encoding::UTF_8))
      when '__string_chr' then string_core_value((args[0]&255).chr.force_encoding(Encoding::UTF_8))
      when '__string_decode'
        at=args[0];rest=at>=0 ? text.byteslice(at,text.bytesize) : nil
        char=rest && !rest.empty? ? rest.each_char.first : nil
        value=char ? [char.valid_encoding? ? char.ord : -1,char.bytesize] : [-1,0]
        allocate('Array','elements'=>value)
      when '__string_mutable' then core_mutable!(object);receiver
      when '__string_replace'
        core_mutable!(object);other=core_object(args[0]);core_error('TypeError','String required') unless other && other['kind']=='String'
        object['bytes']=other['bytes'].dup;object['string_mode']=other['string_mode'];receiver
      when '__string_add'
        other=core_object(args[0]);core_error('TypeError','String required') unless other && other['kind']=='String'
        string_core_value(text+string_core_host(args[0]))
      when '__string_float' then string_core_value(text.to_f)
      when '__string_unicode_case'
        mode=args[0];base=mode&7;options=[];options<<:ascii if (mode&8)!=0;options<<:turkic if (mode&16)!=0
        value=case base
        when 0 then text.downcase(*options)
        when 1 then text.upcase(*options)
        when 2 then text.capitalize(*options)
        when 3 then text.swapcase(*options)
        when 4 then text.downcase(:fold)
        when 5 then text.downcase(:ascii)
        else text.dup
        end
        string_core_value(value)
      when '__string_succ_info'
        @scalar_succ_table ||= JSON.parse(File.read(File.join(__dir__,'string_succ_tables.json')))
        cp=args[0];alnum=@scalar_succ_table['ranges'].any?{|a,b|cp>=a && cp<=b};following=cp+1;carry=nil
        if object['string_mode']=='binary'
          alnum=false if cp>=128
          if cp==255;following=0;carry=1;end
        end
        if alnum && (row=@scalar_succ_table['special'].find{|v|v[0]==cp});following=row[1];carry=row[2];end
        allocate('Array','elements'=>[alnum,following,carry])
      end
    rescue ArgumentError,TypeError,IndexError,RangeError => error
      core_error(error.class.name,error.message)
    end
    def scalar_chr_encoding(value)
      object=core_object(value)
      if object && object['kind']=='Instance' && object['class']=='Encoding'
        name=object.fetch('ivars',{})['@name']
        core_error('TypeError','invalid Encoding object') unless name
        label=string_core_host(name)
      elsif object && object['kind']=='String'
        label=string_core_host(value)
      else
        # Let the host Integer#chr produce CRuby's TypeError for Symbols and
        # other values that cannot be converted to an encoding name.
        return string_core_host(value)
      end
      normalized=label.downcase
      case normalized
      when 'utf-8' then Encoding::UTF_8
      when 'binary','ascii-8bit' then Encoding::BINARY
      when 'us-ascii','ascii' then Encoding::US_ASCII
      else raise ArgumentError,"unknown encoding name - #{label}"
      end
    end
  end
  GuestVM.prepend(GuestScalarParity)
end
