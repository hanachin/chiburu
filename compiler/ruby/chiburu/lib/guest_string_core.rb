# frozen_string_literal: true
module ChiburuPrototype
  module GuestStringCore
    STRING_ENUMS=%w[each_byte each_char each_codepoint each_line upto gsub gsub!].freeze
    STRING_APIS=%w[split length size bytesize getbyte setbyte byteslice bytesplice [] []= slice slice! b dup clone empty? ascii_only? encoding force_encoding encode encode! to_s to_str + * << concat append_as_bytes prepend replace initialize_copy clear +@ -@ index rindex byteindex byterindex include? start_with? end_with? partition rpartition delete_prefix delete_prefix! delete_suffix delete_suffix! insert reverse reverse! upcase upcase! downcase downcase! capitalize capitalize! swapcase swapcase! casecmp casecmp? lstrip lstrip! rstrip rstrip! strip strip! chop chop! chomp chomp! ljust rjust center bytes chars codepoints ord chr lines count delete delete! squeeze squeeze! tr tr! tr_s tr_s! sub sub! gsub gsub! succ succ! next next! to_i to_f hex oct dump to_sym intern each_byte each_char each_codepoint each_line upto].freeze
    def snapshot
      @object_graph_used=true if @rite.records.any?{|r|(r[:symbols]&STRING_APIS).any? || (r[:symbols].include?('String') && r[:symbols].include?('new'))} && @heap.values.any?{|o|o['kind']=='String'}
      super
    end
    def string_core_convert(value)
      return value if core_object(value)&.[]('kind')=='String'
      method=lookup_instance_method(core_class(value),'to_str')
      core_error('TypeError','no implicit conversion into String') unless method
      previous=@implicit_private_conversion
      @implicit_private_conversion=[value,'to_str']
      begin
        converted=core_send(value,'to_str')
      ensure
        @implicit_private_conversion=previous
      end
      core_error('TypeError','to_str must return String') unless core_object(converted)&.[]('kind')=='String'
      converted
    end
    def string_core_host(value)
      return @intern_symbols.key(value['symbol']).to_sym if value.is_a?(Hash) && value.key?('symbol')
      object=core_object(value)
      case object && object['kind']
      when 'String' then [object['bytes']].pack('H*').force_encoding(object['string_mode']=='binary' ? Encoding::ASCII_8BIT : (object['string_mode']=='us_ascii' ? Encoding::US_ASCII : Encoding::UTF_8))
      when 'Range' then Range.new(object['begin'],object['end'],object['exclude_end'])
      when 'Instance'
        if object['class']=='Regexp'
          source=core_object(object.fetch('ivars',{})['@source'])
          options=object.fetch('ivars',{})['@options']
          core_error('TypeError','Regexp needs a String source and integer options') unless source && source['kind']=='String' && options.is_a?(Integer)
          Regexp.new(string_core_host({'ref'=>source.fetch('id')}),options)
        else
          value
        end
      else value
      end
    end
    def string_core_value(value)
      case value
      when String
        result=core_string(value);obj(result)['string_mode']=value.encoding==Encoding::ASCII_8BIT ? 'binary' : (value.encoding==Encoding::US_ASCII ? 'us_ascii' : 'utf8');result
      when Array then allocate('Array','elements'=>value.map{|v|string_core_value(v)})
      when Symbol then intern_symbol(value.to_s)
      when Float
        @classes['Float'] ||= {'id'=>@classes.values.map{|c|c['id']}.max+1,'super'=>@classes['Numeric']['id'],'builtin'=>true}
        allocate('Float','bits'=>[value].pack('d').unpack1('Q<'),'frozen'=>true)
      else value
      end
    end
    def string_core_index(text,pattern,offset)
      return text.index(pattern,offset) if pattern.is_a?(Regexp)
      chars=[];byte_offsets=[0];byte_at=0
      text.each_char do |char|
        chars << char
        byte_at+=char.bytesize
        byte_offsets << byte_at
      end
      char_length=chars.length
      start=offset || 0
      start+=char_length if start<0
      return nil if start<0 || start>char_length
      needle=pattern.b
      return start if needle.empty?
      from=byte_offsets[start]
      while (found=text.b.index(needle,from))
        char_index=byte_offsets.index(found)
        return char_index if char_index
        from=found+1
      end
      nil
    end
    def dispatch(receiver,name,args,record,ins,block:nil,keywords:[])
      value=core_object(receiver)
      if name=='__string_try_to_str'
        core_arity!(args,0)
        return nil unless value&.[]('kind')=='String' || lookup_instance_method(core_class(receiver),'to_str')
        return string_core_convert(receiver)
      end
      if name=='__to_str'
        core_arity!(args,0);return string_core_convert(receiver)
      end
      if value && value['kind']=='String' && name=='__core_ruby_string_space'
        helper_owner=value['singleton_class'] || core_class(receiver)
        helper=lookup_instance_method_entry(helper_owner,name)
        return super if helper && !(@installed_core_methods || {}).value?(helper[1])
        return super if @method_native_aliases.key?(helper_owner+'#'+name)
        core_arity!(args,1)
        byte=args[0]
        core_error('TypeError','no implicit conversion into Integer') unless byte.is_a?(Integer)
        core_error('ArgumentError','String helper does not accept keywords') unless keywords.empty?
        core_error('ArgumentError','String helper does not accept a block') if block
        return [9,10,11,12,13,32].include?(byte)
      end
      if value && value['kind']=='String' && name=='__core_ruby_string_split'
        # Preserve an explicitly installed guest helper. The captured core
        # source can omit this private shim from older snapshots; in that case
        # use the same native split implementation for both String and Regexp
        # separators.
        helper_owner=value['singleton_class'] || core_class(receiver)
        helper=lookup_instance_method_entry(helper_owner,name)
        return super if helper || @method_native_aliases.key?(helper_owner+'#'+name)
        core_arity!(args,2)
        core_error('ArgumentError','String#split helper does not accept keywords') unless keywords.empty?
        core_error('ArgumentError','String#split helper does not accept a block') if block
        return string_core_dispatch(receiver,'split',args,nil)
      end
      if value && value['kind']=='ClassRef' && definition_native_ancestor?(value['name'],'String') && name=='new'
        core_arity!(args,0..1)
        result=core_string(args.empty? ? '' : string_core_host(string_core_convert(args[0])))
        obj(result)['class']=value['name']
        return result
      end
      if value && value['kind']=='String' && STRING_APIS.include?(name)
        method=lookup_instance_method(value['class'] || 'String',name)
        # The GuestVM's host String implementation is the CRuby compatibility
        # source for these selectors. Keep guest overrides first, then bypass
        # only the captured bundled shim so the host path retains full edge
        # behavior for insertion and iteration.
        shim=method && @installed_core_methods && @installed_core_methods.value?(method)
        regexp_split=name=='split' && core_object(args[0])&.[]('kind')=='Instance' && core_object(args[0])&.[]('class')=='Regexp'
        native_shim=%w[upcase upcase! downcase downcase! capitalize capitalize! swapcase swapcase! encode encode!].include?(name)
        return execute(method,receiver,args,block:block,keywords:keywords) if method && !(shim && (%w[dump insert upto].include?(name) || regexp_split || native_shim))
        core_error('ArgumentError','String operation does not accept keywords') unless keywords.empty?
        if STRING_ENUMS.include?(name) && !block && (!%w[gsub gsub!].include?(name) || args.length==1)
          return array_ext_enum(receiver,name,args)
        end
        if block && obj(block)['kind']=='Closure' && obj(block).dig('break_home','state')=='unbound'
          @initializer_scope_counter=(@initializer_scope_counter||0)+1;scope=@initializer_scope_counter
          (@initializer_frames ||=[])<<{scope:scope,id:record[:id],env:nil};obj(block)['break_home']={'state'=>'active','scope'=>scope,'scope_irep'=>record[:id]}
          begin
            return string_core_dispatch(receiver,name,args,block)
          rescue GuestVM::GuestControl=>control
            return control.value if control.kind=='BREAK_TO' && control.target==scope
            raise
          ensure
            @initializer_frames.pop;obj(block)['break_home']['state']='inactive'
          end
        end
        return string_core_dispatch(receiver,name,args,block)
      end
      super
    end
    def string_core_dispatch(receiver,name,args,block)
      object=obj(receiver);text=string_core_host(receiver);guest_args=args.dup
      if name=='encoding'
        core_arity!(args,0)
        return definition_constant_path(class_value('Encoding'),object['string_mode']=='binary' ? 'BINARY' : (object['string_mode']=='us_ascii' ? 'US_ASCII' : 'UTF_8'),false)
      elsif %w[encode encode!].include?(name)
        core_arity!(args,0..2)
        raise Unsupported,'String#encode options are not implemented' if args.length>2
        core_mutable!(object) if name=='encode!'
        return name=='encode!' ? receiver : string_core_value(text.dup) if args.empty?
        target=string_core_encoding_argument(args[0])
        source=args.length==2 ? string_core_encoding_argument(args[1]) : text.encoding
        begin
          converted=text.encode(target,source)
          if name=='encode!'
            object['bytes']=converted.unpack1('H*')
            object['string_mode']=converted.encoding==Encoding::ASCII_8BIT ? 'binary' : (converted.encoding==Encoding::US_ASCII ? 'us_ascii' : 'utf8')
            return receiver
          end
          return string_core_value(converted)
        rescue EncodingError, ArgumentError, TypeError => error
          core_error(error.class.name,error.message)
        end
      elsif name=='force_encoding'
        core_arity!(args,1)
        core_error('TypeError','no implicit conversion into Encoding') unless core_class(args[0])=='Encoding'
        name=string_core_host(core_send(args[0],'name')).downcase
        if %w[utf-8].include?(name)
          object['string_mode']='utf8'
        elsif %w[us-ascii ascii].include?(name)
          object['string_mode']='us_ascii'
        elsif %w[ascii-8bit binary].include?(name)
          object['string_mode']='binary'
        else
          core_error('ArgumentError','unknown encoding name - '+string_core_host(args[0]))
        end
        return receiver
      end
      aliases={'append_as_bytes'=>'__append_as_bytes'}
      name=aliases.fetch(name,name)
      if name=='__append_as_bytes'
        core_mutable!(object); args.each{|v|text.append_as_bytes(v.is_a?(Integer) ? v : string_core_host(string_core_convert(v)))}
        object['bytes']=text.unpack1('H*');return receiver
      end
      mutable=name.end_with?('!') || %w[[]= setbyte bytesplice << concat prepend replace initialize_copy clear insert].include?(name)
      core_mutable!(object) if mutable
      return receiver if %w[to_s to_str].include?(name) && args.empty?
      return intern_symbol(text) if %w[to_sym intern].include?(name) && args.empty?
      return text.ord if name=='ord' && args.empty?
      integer_positions=case name
      when 'getbyte','setbyte','insert','*','to_i','ljust','rjust','center' then [0]
      when 'bytesplice' then core_object(args[0])&.[]('kind')=='Range' ? (core_object(args[2])&.[]('kind')=='Range' ? [] : [2,3]) : (core_object(args[3])&.[]('kind')=='Range' ? [0,1] : [0,1,3,4])
      when 'split' then [1]
      when 'index','rindex','byteindex','byterindex' then [1]
      when 'byteslice','[]','slice','slice!','[]=' then core_object(args[0])&.[]('kind')=='String' || core_object(args[0])&.[]('kind')=='Range' ? [] : args.length>1 && name!='[]=' ? [0,1] : name=='[]=' && args.length==3 ? [0,1] : [0]
      else [] end
      integer_positions.each{|i|args=args.dup;args[i]=core_send(args[i],'__to_int') if i<args.length}
      string_positions=case name
      when '+','replace','initialize_copy','insert','delete_prefix','delete_prefix!','delete_suffix','delete_suffix!','include?','index','rindex','byteindex','byterindex','partition','rpartition','upto','tr','tr!','tr_s','tr_s!' then name=='insert' ? [1] : name.start_with?('tr') ? [0,1] : [0]
      when '[]=' then [args.length-1]
      when 'concat','prepend','<<','start_with?','end_with?','count','delete','delete!','squeeze','squeeze!' then args.each_index.reject{|i|name=='concat' && args[i].is_a?(Integer) || name=='<<' && args[i].is_a?(Integer)}
      when 'ljust','rjust','center' then [1]
      when 'chomp','chomp!','lines','each_line' then [0]
      when 'sub','sub!','gsub','gsub!' then args.length>1 && core_object(args[1])&.[]('kind')!='Hash' ? [0,1] : [0]
      else [] end
      string_positions.each{|i|args=args.dup;args[i]=string_core_convert(args[i]) if i<args.length && !args[i].nil?}
      host_args=args.map{|v|string_core_host(v)}
      if name=='codepoints' || name=='each_codepoint'
        points=text.codepoints
        if block;points.each{|v|core_call(block,[v])};return receiver;end
        return string_core_value(points)
      end
      if %w[casecmp casecmp?].include?(name)
        core_arity!(args,1)
        return nil unless core_object(args[0])&.[]('kind')=='String' || lookup_instance_method(core_class(args[0]),'to_str')
        args[0]=string_core_convert(args[0]);host_args[0]=string_core_host(args[0])
      end
      if name=='index'
        core_arity!(args,1..2)
        pattern=args[0]
        pattern=string_core_host(string_core_convert(pattern)) unless pattern.is_a?(Regexp)
        return string_core_index(text,pattern,args[1])
      end
      if %w[sub sub! gsub gsub!].include?(name) && args.length==2 && core_object(args[1])&.[]('kind')=='Hash'
        replacement=args[1]
        result=text.public_send(name,host_args[0]){|match|string_core_host(core_send(core_send(replacement,'[]',[core_string(match)]),'to_s'))}
      elsif block
        result=text.public_send(name,*host_args) do |item|
          yielded=core_call(block,[string_core_value(item)])
          %w[sub sub! gsub gsub!].include?(name) ? string_core_host(core_send(yielded,'to_s')) : yielded
        end
      else
        result=text.public_send(name=='initialize_copy' ? 'replace' : name,*host_args)
      end
      if mutable
        object['bytes']=text.unpack1('H*')
        object['string_mode']=text.encoding==Encoding::ASCII_8BIT ? 'binary' : (text.encoding==Encoding::US_ASCII ? 'us_ascii' : 'utf8')
      end
      return guest_args.last if name=='[]='
      return receiver if result.equal?(text)
      string_core_value(result)
    rescue ArgumentError,TypeError,IndexError,RangeError => error
      core_error(error.class.name,error.message)
    end
    def string_core_encoding_argument(value)
      object=core_object(value)
      label_object=nil
      if object && object['kind']=='Instance' && object['class']=='Encoding'
        label_object=core_object(object.fetch('ivars',{})['@name'])
      elsif object && object['kind']=='String'
        converted=string_core_convert(value)
        return Encoding.find(string_core_host(converted))
      end
      core_error('TypeError','no implicit conversion into Encoding') unless label_object && label_object['kind']=='String'
      label=[label_object.fetch('bytes')].pack('H*').force_encoding(Encoding::US_ASCII)
      Encoding.find(label)
    rescue ArgumentError => error
      core_error('ArgumentError',error.message)
    end
  end
  GuestVM.prepend(GuestStringCore)
end
