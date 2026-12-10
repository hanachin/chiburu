# frozen_string_literal: true
require 'set'
require_relative 'native_equality'
require_relative 'symbol_labels'
module ChiburuPrototype
  class GuestVM
    CORE_HASH_ARITY = {
      '[]'=>1, '[]='=>2, 'store'=>2, 'size'=>0, 'length'=>0, 'empty?'=>0,
      'keys'=>0, 'values'=>0, 'to_a'=>0, 'to_h'=>0, 'to_hash'=>0,
      'clear'=>0, 'dup'=>0, 'clone'=>0, 'freeze'=>0, 'frozen?'=>0,
      'key?'=>1, 'has_key?'=>1, 'include?'=>1, 'member?'=>1,
      'value?'=>1, 'has_value?'=>1, 'assoc'=>1, 'rassoc'=>1, 'key'=>1,
      'default'=>0..1, 'default='=>1, 'default_proc'=>0, 'default_proc='=>1,
      'delete'=>1, '__delete'=>1, 'shift'=>0, 'replace'=>1, 'initialize_copy'=>1,
      'initialize'=>0..1, 'merge'=>0.., 'merge!'=>0.., 'update'=>0.., '__merge'=>0..,
      'compact'=>0, 'compact!'=>0, '__compact'=>0, 'invert'=>0,
      'values_at'=>0.., 'fetch_values'=>0.., 'fetch'=>1..2, 'dig'=>1..,
      'slice'=>0.., 'except'=>0.., '__except'=>1, '__pat_values'=>1,
      'rehash'=>0, 'inspect'=>0, 'to_s'=>0, 'flatten'=>0..1, 'to_proc'=>0,
      '=='=>1, 'eql?'=>1, '<'=>1, '<='=>1, '>'=>1, '>='=>1,
      'each'=>0, 'each_pair'=>0, 'each_key'=>0, 'each_value'=>0, 'all?'=>0,
      'select'=>0, 'filter'=>0, 'reject'=>0, 'select!'=>0, 'filter!'=>0, 'reject!'=>0,
      'delete_if'=>0, 'keep_if'=>0, 'transform_keys'=>0, 'transform_keys!'=>0,
      'transform_values'=>0, 'transform_values!'=>0,
      'compare_by_identity'=>0, 'compare_by_identity?'=>0, 'deconstruct_keys'=>1
    }.freeze
    CORE_HASH_ITERATORS=%w[each each_pair each_key each_value select filter reject select! filter! reject! delete_if keep_if transform_keys transform_keys! transform_values transform_values!].freeze

    alias_method :initialize_before_core_hash, :initialize
    def initialize(bytes)
      initialize_before_core_hash(bytes)
      %w[Symbol NilClass TrueClass FalseClass].each do |name|
        # Scalar builtins must not consume IDs reserved for a later closure
        # contract (which can be installed only when a callback first runs).
        @classes[name] ||= {'id'=>(@classes.values.map{|c|c['id']}+ClosureValues::CLASS_IDS.values).max+1,'super'=>@classes.fetch('Object')['id'],'builtin'=>true}
      end
      %w[ArgumentError RuntimeError TypeError FrozenError StopIteration NoMethodError].each do |name|
        next unless @rite.records.any?{|record|record[:symbols].include?(name)}
        closure_class_contract!
        @classes[name] ||= {'id'=>@classes.values.map{|c|c['id']}.max+1,'super'=>@classes[name=='FrozenError' ? 'RuntimeError' : 'StandardError']['id'],'builtin'=>true}
      end
    end
    alias_method :initialization_reachable_before_core_hash, :initialization_closure_reachable?
    def initialization_closure_reachable?(id,visited={})
      record=@rite.records.fetch(id)
      return true if record[:catch_handlers].any? || record[:instructions].any?{|ins|%w[HASH ADDI SUBI ARRAY2 SENDB SSENDB EQ LT LE GT GE ADD SUB MUL DIV STRCAT JMP JMPIF JMPNOT JMPNIL JMPUW RANGE_INC RANGE_EXC ARYCAT ARYSPLAT].include?(ins[:op])}
      initialization_reachable_before_core_hash(id,visited)
    end
    def core_hash_method(owner,name,builtin_owner:'Hash')
      while owner
        method=@methods["#{owner}##{name}"];return method if method
        return nil if NativeEquality::OWNERS.fetch(name,[]).include?(owner)
        return nil if owner==builtin_owner && CORE_HASH_ARITY.key?(name) && !%w[dup clone freeze frozen?].include?(name)
        parent=@classes.fetch(owner)['super'];owner=@classes.find{|_,c|c['id']==parent}&.first
      end
      nil
    end
    def core_object(value)
      value.is_a?(Hash) && value.key?('ref') ? obj(value) : nil
    end
    def core_comparison_method(owner,name)
      # Guest methods can come from included or prepended modules as well as
      # the superclass chain. Use Ruby's actual lookup order here; otherwise
      # core_equal bypasses Comparable#== (and other included equality hooks).
      ancestors=if respond_to?(:definition_ancestors) && @classes.key?(owner)
        definition_ancestors(owner)
      else
        list=[]
        while owner
          list<<owner
          parent=@classes.fetch(owner)['super'];owner=@classes.find{|_,c|c['id']==parent}&.first
        end
        list
      end
      ancestors.each do |ancestor|
        return nil if @classes.dig(ancestor,'undefined_methods')&.include?(name)
        method=@methods["#{ancestor}##{name}"];return method if method
        return nil if NativeEquality::OWNERS.fetch(name,[]).include?(ancestor)
      end
      nil
    end
    def core_class(value)
      object=core_object(value)
      return object['class'] || {'Closure'=>'Proc','NativeProc'=>'Proc'}.fetch(object['kind'],object['kind']) if object
      return 'Symbol' if value.is_a?(Hash) && value.key?('symbol')
      return 'NilClass' if value.nil?
      return value ? 'TrueClass' : 'FalseClass' if value==true || value==false
      'Integer'
    end
    def core_error(klass,message)
      closure_class_contract!
      @classes[klass] ||= {'id'=>@classes.values.map{|c|c['id']}.max+1,'super'=>@classes['StandardError']['id'],'builtin'=>true}
      raise initializer_exception(klass,message)
    end
    def core_arity!(args,spec)
      return if spec.is_a?(Range) ? spec.cover?(args.length) : args.length==spec
      expected=spec.is_a?(Range) ? (spec.end ? "#{spec.begin}..#{spec.end}" : "#{spec.begin}+") : spec.to_s
      core_error('ArgumentError',"wrong number of arguments (given #{args.length}, expected #{expected})")
    end
    def core_string(text)
      allocate('String','bytes'=>text.b.unpack1('H*'),'encoding'=>'binary')
    end
    def core_send(receiver,name,args=[],block:nil)
      record,ins=@core_hash_context || [@rite.records.first,{pc:0,op:'SEND',args:[]}]
      dispatch(receiver,name,args,record,ins,block:block)
    end
    def core_call(block,args)
      core_send(block,'call',args)
    end
    def core_try_conversion(receiver,name,kind)
      return receiver if core_object(receiver)&.[]('kind')==kind
      object=core_object(receiver)
      owner=object && object['singleton_class'] || core_class(receiver)
      return nil unless @classes.key?(owner) && lookup_instance_method(owner,name)
      converted=core_send(receiver,name)
      core_error('TypeError',"conversion must return #{kind}") unless converted.nil? || core_object(converted)&.[]('kind')==kind
      converted
    end
    def core_truth(value) = !value.nil? && value!=false
    def core_mutable!(object)
      core_error('FrozenError',"can't modify frozen #{object['class'] || object['kind']}") if object['frozen']
    end
    def core_hash!(value)
      object=core_object(value)
      core_error('TypeError',"Hash required (#{core_class(value)} given)") unless object && object['kind']=='Hash'
      object
    end
    def core_convert_hash(value)
      return value if core_object(value)&.[]('kind')=='Hash'
      method=lookup_instance_method(core_class(value),'to_hash') if @classes.key?(core_class(value))
      core_error('TypeError',"can't convert #{core_class(value)} into Hash") unless method
      result=core_send(value,'to_hash');core_hash!(result);result
    end
    def core_equal(left,right,eql:false,seen:Set.new)
      return true if left==right
      return false if eql && left.is_a?(Hash) && left.key?('symbol') && !@methods.key?('Symbol#eql?')
      a=core_object(left);b=core_object(right)
      method=core_comparison_method(core_class(left),eql ? 'eql?' : '==') if @classes.key?(core_class(left))
      return core_truth(core_send(left,eql ? 'eql?' : '==',[right])) if method
      if !eql && ((left.is_a?(Integer) && b && b['kind']=='Float') || (right.is_a?(Integer) && a && a['kind']=='Float'))
        return left.is_a?(Integer) ? left==[b['bits']].pack('Q<').unpack1('d') : [a['bits']].pack('Q<').unpack1('d')==right
      end
      if eql && left.is_a?(Integer) && right.is_a?(Integer) && @classes.key?('Integer') && lookup_instance_method('Integer','==')
        return core_truth(core_send(left,'==',[right]))
      end
      if a && %w[Hash Array].include?(a['kind']) && b&.[]('kind')!=a['kind']
        marker=a['kind']=='Hash' ? 'to_hash' : 'to_ary'
        if (a['kind']=='Hash' || !eql) && @classes.key?(core_class(right)) && lookup_instance_method(core_class(right),marker)
          return core_truth(core_send(right,eql ? 'eql?' : '==',[left]))
        end
        return false
      end
      return false unless a && b && a['kind']==b['kind']
      pair=[a['id'],b['id'],eql];return true if seen.include?(pair)
      seen=seen.dup.add(pair)
      case a['kind']
      when 'ClassRef' then a['name']==b['name']
      when 'String' then a['bytes']==b['bytes']
      when 'Float' then [a['bits']].pack('Q<').unpack1('d')==[b['bits']].pack('Q<').unpack1('d')
      # mruby Proc equality is lexical: two closures for the same IREP in
      # the same captured environment compare equal, while closures created
      # from another block activation remain distinct.
      when 'Closure' then a['irep']==b['irep'] && a.dig('env','ref')==b.dig('env','ref') && core_equal(a['self'],b['self'],eql:eql,seen:seen)
      when 'Array','Hash' then core_collection_equal(a,b,eql:eql)
      else false end
    end
    def core_collection_equal(a,b,eql:)
      field=a['kind']=='Hash' ? 'entries' : 'elements'
      return false unless a[field].length==b[field].length
      @core_equal_active ||= Set.new
      pair=[a['id'],b['id'],a['kind']=='Hash' ? false : eql]
      return true if @core_equal_active.include?(pair)
      @core_equal_active.add(pair)
      @core_hash_equal_iterators ||= Hash.new(0)
      @core_hash_equal_iterators[a['id']]+=1 if a['kind']=='Hash'
      begin
        if a['kind']=='Hash'
          a['entries'].map(&:first).all? do |key|
            left_index=a['entries'].index{|stored,_|stored==key}
            next true unless left_index
            left=a['entries'][left_index][1]
            right=core_hash_lookup(b,key)
            right && core_equal(left,right[1][1],eql:eql)
          end
        else
          i=0
          while i<a['elements'].length
            return false unless core_equal(a['elements'][i],b['elements'][i],eql:eql)
            i+=1
          end
          true
        end
      ensure
        @core_equal_active.delete(pair)
        @core_hash_equal_iterators[a['id']]-=1 if a['kind']=='Hash'
      end
    end
    def guest_equal?(left,right) = core_equal(left,right)
    def core_key_equal(left,right)
      a=core_object(left);b=core_object(right)
      return right.is_a?(Integer) && left==right if left.is_a?(Integer)
      return left==right if left.is_a?(Hash) && left.key?('symbol')
      if a && a['kind']=='String';return b && b['kind']=='String' && a['bytes']==b['bytes'] end
      core_equal(left,right,eql:true)
    end
    HASH_CODE_MASK=(1<<60)-1
    def core_native_hash(key,seen=Set.new)
      o=core_object(key)
      return ((key<<3)|1)&HASH_CODE_MASK if key.is_a?(Integer)
      return ((key['symbol']<<3)|3)&HASH_CODE_MASK if key.is_a?(Hash) && key.key?('symbol')
      return key.nil? ? 0 : key ? 6 : 2 unless o
      case o['kind']
      when 'String'
        [o['bytes']].pack('H*').bytes.reduce(2166136261){|h,c|((h^c)*16777619)&HASH_CODE_MASK}
      when 'Float'
        [o['bits']].pack('Q<').unpack1('d')==0 ? 0 : o['bits']&HASH_CODE_MASK
      when 'Array','Hash'
        if seen.include?(o['id']);@core_hash_cycle_seq=(@core_hash_cycle_seq || 0)+1;return 1;end
        before_cycle=@core_hash_cycle_seq || 0
        path=seen.dup.add(o['id'])
        # All cyclic structures may collide; equality still distinguishes them.
        begin
          cyclic=false
          part=lambda do |v|
            vo=core_object(v)
            cyclic=true if vo && %w[Array Hash].include?(vo['kind']) && path.include?(vo['id'])
            core_hash_code(v,path,key_lookup:false)
          end
          h=if o['kind']=='Array'
            o['elements'].dup.reduce(1469598103934665603){|h,v|((h^part.call(v))*1099511628211)&HASH_CODE_MASK}
          else
            # Hash/eql? hooks can mutate the object being hashed. Iterate the
            # entry snapshot so callbacks cannot invalidate the active pair.
            o['entries'].map(&:dup).reduce(0){|h,(k,v)|h^((part.call(k)^part.call(v))*1099511628211)&HASH_CODE_MASK}
          end
          (cyclic || (@core_hash_cycle_seq || 0)!=before_cycle) ? 1 : h
        end
      when 'ClassRef' then @classes.fetch(o['name'])['id']&HASH_CODE_MASK
      when 'Closure'
        env=o.dig('env','ref') || 0
        ((o.fetch('irep') * 1_000_003) ^ (env * 97) ^ core_native_hash(o['self'],seen)) & HASH_CODE_MASK
      else o['id']&HASH_CODE_MASK
      end
    end
    def core_hash_code(key,seen=Set.new,key_lookup:true)
      o=core_object(key)
      # CRuby bypasses hash/eql? redefinitions for immediate and String keys.
      fast=key_lookup && (key.is_a?(Integer) || !o || o['kind']=='String')
      method=core_comparison_method(core_class(key),'hash') if !fast && @classes.key?(core_class(key))
      if method
        result=core_send(key,'hash')
        unless result.is_a?(Integer)
          result=core_send(result,'__to_int')
          core_error('TypeError','hash must return Integer') unless result.is_a?(Integer)
        end
        return result&HASH_CODE_MASK
      end
      core_native_hash(key,seen)
    end
    def core_integer_coerce_operation(receiver,name,other)
      coerce=lookup_instance_method(core_class(other),'coerce') if @classes.key?(core_class(other))
      core_error('TypeError',"#{core_class(other)} can't be coerced into Integer") unless coerce
      pair=core_object(core_send(other,'coerce',[receiver]))
      core_error('TypeError','coerce must return [x, y]') unless pair && pair['kind']=='Array' && pair['elements'].length==2
      left,right=pair['elements']
      core_send(left,name,[right])
    end
    def core_key_hash(key,seen=Set.new) = core_hash_code(key,seen)
    def core_hash_lookup(hash,key,code=nil)
      return nil if hash['entries'].empty?
      if hash['compare_by_identity']
        entries=hash['entries'].dup
        i=entries.index{|stored,_|stored==key};return i && [i,entries[i].dup,entries[i]]
      end
      code ||= core_hash_code(key)
      entries=hash['entries'].dup
      hashes=hash['key_hashes']
      unless hashes
        hashes=entries.map{|stored,_|core_hash_code(stored)}
        # Only cache if callbacks left the original table intact.
        hash['key_hashes']=hashes if hash['entries'].length==entries.length && hash['entries'].each_index.all?{|i|hash['entries'][i].equal?(entries[i])}
      end
      hashes=hashes.dup if hashes
      entries.each_with_index do |entry,i|
        next unless hashes && hashes[i]==code
        snapshot=entry.dup
        # Ruby hashes ask the stored key to compare itself with the lookup
        # key. This direction is observable for asymmetric eql? overrides.
        return [i,snapshot,entry] if core_key_equal(key,entry[0])
      end
      nil
    end
    def core_hash_index(hash,key,code=nil) = core_hash_lookup(hash,key,code)&.first
    def core_hash_set(hash,key,value)
      core_mutable!(hash)
      code=hash['compare_by_identity'] ? 0 : core_hash_code(key)
      found=core_hash_lookup(hash,key,code)
      if found
        index=hash['entries'].index{|entry|entry.equal?(found[2] || found[1])}
        hash['entries'][index][1]=value if index
        found=nil unless index
      end
      unless found
        core_error('RuntimeError',"can't add a new key into hash during iteration") if @core_hash_equal_iterators && @core_hash_equal_iterators[hash['id']]>0
        hash['entries']<<[insertion_hash_key(key,identity:hash['compare_by_identity']),value]
        (hash['key_hashes'] ||= []) << code
      end
      value
    end
    def core_hash_delete(hash,key)
      core_mutable!(hash);found=core_hash_lookup(hash,key);return nil unless found
      index=hash['entries'].index{|entry|entry.equal?(found[2] || found[1])}
      if index;hash['key_hashes']&.delete_at(index);hash['entries'].delete_at(index);end
      found[1][1]
    end
    def core_hash_copy(receiver,clone:false)
      hash=obj(receiver)
      allocate('Hash',hash.reject{|key,_|%w[id kind entries frozen ruby2_keywords_hash].include?(key)}.merge('entries'=>hash['entries'].map(&:dup),'key_hashes'=>hash['key_hashes']&.dup,'ivars'=>hash.fetch('ivars',{}).dup,'frozen'=>clone && hash['frozen']))
    end
    alias_method :allocate_before_core_hash, :allocate
    def allocate(kind,fields)
      result=allocate_before_core_hash(kind,fields)
      if kind=='Hash' && !fields.key?('key_hashes')
        hash=obj(result);entries=hash['entries'];hash['entries']=[];hash['key_hashes']=[]
        frozen=hash['frozen'];hash['frozen']=false
        entries.each{|key,value|core_hash_set(hash,key,value)}
        hash['frozen']=frozen
      end
      result
    end
    def core_inspect(value,seen=nil,native:false)
      previous=@core_inspect_path
      seen ||= @core_inspect_path || Set.new
      object=core_object(value)
      unless native
        method=core_comparison_method(core_class(value),'inspect') if @classes.key?(core_class(value))
        if method
          result=core_send(value,'inspect');original=result;result=core_send(result,'to_s') unless core_object(result)&.[]('kind')=='String'
          return core_inspect(original,native:true) unless core_object(result)&.[]('kind')=='String'
          return [core_object(result)['bytes']].pack('H*')
        end
      end
      return 'nil' if value.nil?
      return value.to_s unless value.is_a?(Hash)
      if value.key?('symbol')
        name=@intern_symbols.key(value['symbol']);return name.to_sym.inspect
      end
      return object['kind']=='Array' ? '[...]' : '{...}' if seen.include?(object['id'])
      seen=seen.dup.add(object['id']);@core_inspect_path=seen
      case object['kind']
      when 'String' then object['string_mode']=='binary' ? [object['bytes']].pack('H*').b.inspect : core_quote([object['bytes']].pack('H*'))
      when 'Array' then '['+object['elements'].map{|v|core_inspect(v,seen)}.join(', ')+']'
      when 'Hash'
        @core_hash_equal_iterators ||= Hash.new(0);@core_hash_equal_iterators[object['id']]+=1
        begin
          parts=[]
          object['entries'].map(&:first).each do |key|
            entry=object['entries'].find{|k,_|k==key};next unless entry
            item=entry[1]
            label=key.is_a?(Hash) && key.key?('symbol') && @intern_symbols.key(key['symbol'])
            label=SymbolLabels.text(label) if label
            parts << (label ? label+': '+core_inspect(item,seen) : core_inspect(key,seen)+' => '+core_inspect(item,seen))
          end
          '{'+parts.join(', ')+'}'
        ensure
          @core_hash_equal_iterators[object['id']]-=1
        end
      when 'ClassRef' then respond_to?(:definition_display_name) ? (definition_display_name(object['name']) || object['name']) : object['name']
      when 'GuestException'
        message=[core_object(object['message']).fetch('bytes')].pack('H*')
        message.empty? ? object['class'] : "#<#{object['class']}: #{message}>"
      when 'Float' then [object['bits']].pack('Q<').unpack1('d').to_s
      else "#<#{core_class(value)}:0x#{object['id'].to_s(16)}>"
      end
    ensure
      @core_inspect_path=previous if defined?(previous)
    end
    def core_enum_finished(value)
      error=initializer_exception('StopIteration','iteration reached an end')
      obj(error.value)['result']=value['stop_result']
      error
    end
    def core_quote(text)
      source=text.dup.force_encoding(Encoding::UTF_8)
      binary=!source.valid_encoding?
      escapes={7=>'a',8=>'b',9=>'t',10=>'n',11=>'v',12=>'f',13=>'r',27=>'e'}
      out='"'
      characters=binary ? source.bytes.map{|byte|byte.chr(Encoding::ASCII_8BIT)} : source.each_char
      characters.each do |char|
        cp=char.ord
        if escapes.key?(cp)
          out+='\\'+escapes.fetch(cp)
        elsif cp==34 || cp==92
          out+='\\'+char
        elsif cp<32 || cp==127 || (binary && cp>=128)
          out+='\\x'+cp.to_s(16).upcase.rjust(2,'0')
        else
          out+=char
        end
      end
      out+'"'
    end
    def core_flatten(array,level,seen=Set.new)
      return array.dup if level==0
      output=[]
      array.each do |value|
        object=core_object(value)
        if (!object || object['kind']!='Array') && @classes.key?(core_class(value)) && lookup_instance_method(core_class(value),'to_ary')
          converted=core_send(value,'to_ary')
          unless converted.nil?
            object=core_object(converted);core_error('TypeError','to_ary must return Array') unless object && object['kind']=='Array'
          end
        end
        if object && object['kind']=='Array'
          core_error('ArgumentError','tried to flatten recursive array') if level<0 && seen.include?(object['id'])
          output.concat(core_flatten(object['elements'],level<0 ? -1 : level-1,seen.dup.add(object['id'])))
        else output<<value end
      end
      output
    end
    def core_with_block(receiver,name,args=[],&callback)
      @core_native_callbacks ||= {};token=(@core_native_callback_counter=(@core_native_callback_counter || 0)+1)
      @core_native_callbacks[token]=callback
      block=allocate('NativeProc','method'=>'internal','callback'=>token,'arity'=>nil)
      core_send(receiver,name,args,block:block)
    ensure
      @core_native_callbacks.delete(token) if token
    end
    def core_pair(args)
      if args.length==1 && core_object(args[0])&.[]('kind')=='Array'
        obj(args[0])['elements'][0,2]
      else args[0,2] end
    end
    def core_portable_enum?(value)
      return true if value.key?('sequence')
      target=core_object(value['receiver'])
      target && target['kind']=='Hash' && %w[each each_pair each_key each_value].include?(value['method']) &&
        !core_hash_method(target['class'] || 'Hash',value['method'])
    end
    def core_enum_step(value,name)
      unless value.key?('sequence')
        receiver=value['receiver'];method=value['method']
        if %w[each each_pair].include?(method)
          keys=obj(core_send(receiver,'keys'))['elements'];values=obj(core_send(receiver,'values'))['elements']
          items=core_send(receiver,'size').times.map{|i|[allocate('Array','elements'=>[keys[i],values[i]])]}
        else
          items=obj(core_send(receiver,method=='each_key' ? 'keys' : 'values'))['elements'].map{|item|[item]}
        end
        value['sequence']=allocate('Array','elements'=>items.map{|tuple|allocate('Array','elements'=>tuple)})
      end
      tuples=obj(value['sequence'])['elements'];cursor=value.fetch('cursor')
      # The last yielded value's feed is consumed when the caller asks for
      # the following item, including the request that observes exhaustion.
      value.delete('feed') if cursor>0 && !value.key?('peek_values')
      if cursor>=tuples.length
        # Hash#each and its projections return the Hash. Preserve that method
        # result on StopIteration instead of returning nil from the prebuilt
        # portable sequence path.
        value['stop_result']=value['receiver']
        raise core_enum_finished(value)
      end
      tuple=tuples[cursor];items=obj(tuple)['elements']
      if name.start_with?('peek')
        value['peek_values']=tuple
      else
        value.delete('peek_values');value['cursor']=cursor+1
      end
      return allocate('Array','elements'=>items.dup) if name.end_with?('_values')
      items.length==1 ? items[0] : allocate('Array','elements'=>items.dup)
    end
    def core_hash_iteration(receiver,name,block)
      return core_hash_iteration_body(receiver,name,block) unless block && %w[each each_pair each_key each_value].include?(name)
      @core_hash_equal_iterators ||= Hash.new(0)
      @core_hash_equal_iterators[receiver['ref']]+=1
      begin
        core_hash_iteration_body(receiver,name,block)
      ensure
        @core_hash_equal_iterators[receiver['ref']]-=1
      end
    end
    def core_hash_iteration_body(receiver,name,block)
      hash=obj(receiver)
      return allocate('Enumerator','receiver'=>receiver,'method'=>{'filter'=>'select','filter!'=>'select!'}.fetch(name,name),'arguments'=>[],'cursor'=>0) unless block
      if %w[each each_pair].include?(name)
        keys=obj(core_send(receiver,'keys'))['elements'];values=obj(core_send(receiver,'values'))['elements'];length=core_send(receiver,'size')
        length.times{|index|core_call(block,[allocate('Array','elements'=>[keys[index],values[index]])])};return receiver
      end
      if %w[each_key each_value].include?(name)
        array=core_send(receiver,name=='each_key' ? 'keys' : 'values')
        core_with_block(array,'each'){|item|core_call(block,[item])};return receiver
      end
      if name.start_with?('transform')
        if name=='transform_keys!'
          result=core_send(receiver,'transform_keys',[],block:block)
          core_send(receiver,'replace',[result]);return receiver
        end
        result=%w[transform_values!].include?(name) ? receiver : allocate('Hash','entries'=>[])
        core_with_block(core_send(receiver,'keys'),'each') do |key|
          if name.start_with?('transform_keys')
            new_key=core_call(block,[key]);core_hash_set(obj(result),new_key,core_index_read(receiver,key))
          else
            value=core_call(block,[core_index_read(receiver,key)]);core_hash_set(obj(result),key,value)
          end
        end
        if name=='transform_keys!';core_send(receiver,'replace',[result]);return receiver end
        return result
      end
      result=%w[select filter reject].include?(name) ? allocate('Hash','entries'=>[]) : receiver
      deletes=[]
      core_with_block(receiver,'each') do |*args|
        key,value=core_pair(args);pair=allocate('Array','elements'=>[key,value])
        if %w[delete_if keep_if].include?(name)
          accepted=core_truth(core_call(block,name=='delete_if' ? [key,value] : [pair]))
          core_send(receiver,'delete',[key]) if name=='delete_if' ? accepted : !accepted
        else
          accepted=core_truth(core_call(block,[pair]));keep=%w[reject reject!].include?(name) ? !accepted : accepted
          if name.end_with?('!');deletes<<key unless keep
          elsif keep;core_hash_set(obj(result),key,value) end
        end
      end
      if %w[select! filter! reject!].include?(name)
        return nil if deletes.empty?
        deletes.each{|key|core_send(receiver,'delete',[key])}
      end
      result
    end
    def core_index_read(receiver,key)
      object=core_object(receiver)
      return core_hash_dispatch(receiver,'[]',[key],nil) if object && object['kind']=='Hash'
      if object && object['kind']=='Array'
        return object['elements'][key] if key.is_a?(Integer)
        return core_send(receiver,'[]',[key])
      end
      core_send(receiver,'[]',[key])
    end
    def core_index_write(receiver,key,value)
      # Use the normal dispatcher so overrides, aliases, visibility, undef,
      # and native collection implementations all share explicit []= rules.
      core_send(receiver,'[]=',[key,value])
      value
    end
    def core_validate_default_proc(value)
      object=core_object(value)
      if object['kind']=='NativeProc'
        arity=object.fetch('arity',1)
        core_error('TypeError',"default_proc takes two arguments (2 for #{arity})") unless arity==2
      elsif object['kind']=='Closure' && object['strict']
        spec=ClosureValues::PositionalEntry.decode(@rite.records[object['irep']][:instructions].first[:args].first)
        min=spec[:required]+spec[:post];variable=spec[:rest]==1 || spec[:optional]>0
        core_error('TypeError',"default_proc takes two arguments (2 for #{min})") unless variable ? min<=2 : min==2
      end
    end
    def core_hash_dispatch(receiver,name,args,block)
      hash=obj(receiver)
      if (name=='fetch' && !(1..2).cover?(args.length)) || (name=='flatten' && args.length>1)
        core_arity!(args,name=='fetch' ? 1 : 0)
      end
      core_arity!(args,CORE_HASH_ARITY.fetch(name))
      return core_hash_iteration(receiver,name,block) if CORE_HASH_ITERATORS.include?(name)
      case name
      when '[]'
        found=core_hash_lookup(hash,args[0]);return found[1][1] if found
        return core_send(receiver,'default',args)
      when '[]=','store' then core_hash_set(hash,args[0],args[1])
      when 'size','length' then hash['entries'].length
      when 'empty?' then hash['entries'].empty?
      when 'keys','values' then allocate('Array','elements'=>hash['entries'].map{|entry|entry[name=='keys' ? 0 : 1]})
      when 'to_a'
        array=allocate('Array','elements'=>[]);core_with_block(receiver,'each'){|*args|obj(array)['elements']<<(args.length==1 ? args[0] : allocate('Array','elements'=>args));array};array
      when 'to_h','to_hash','deconstruct_keys' then receiver
      when 'dup','clone' then core_hash_copy(receiver,clone:name=='clone')
      when 'freeze' then hash['frozen']=true;receiver
      when 'frozen?' then !!hash['frozen']
      when 'clear' then core_mutable!(hash);hash['entries']=[];hash['key_hashes']=[];receiver
      when 'key?','has_key?','include?','member?' then !core_hash_index(hash,args[0]).nil?
      when 'value?','has_value?' then hash['entries'].any?{|_,v|core_equal(v,args[0])}
      when 'assoc','rassoc','key'
        entry=hash['entries'].find{|k,v|name=='key' ? core_equal(v,args[0]) : core_key_equal(name=='assoc' ? k : v,args[0])}
        entry && (name=='key' ? entry[0] : allocate('Array','elements'=>entry.dup))
      when 'default'
        hash['default_proc'] ? (args.empty? ? nil : core_call(hash['default_proc'],[receiver,args[0]])) : hash['default']
      when 'default='
        core_mutable!(hash);hash['default_proc']=nil;hash['default_mode']='value';hash['default']=args[0]
      when 'default_proc' then hash['default_proc']
      when 'default_proc='
        core_mutable!(hash);value=args[0]
        if !value.nil? && !%w[Closure NativeProc].include?(core_object(value)&.[]('kind'))
          core_error('TypeError',"wrong argument type #{value==false ? 'false' : core_class(value)} (expected Proc)") unless %w[Closure NativeProc].include?(core_object(value)&.[]('kind'))
        end
        if value
          if hash['default_mode']=='proc';hash['default_proc']=value;elsif !hash['default'].nil?;hash['default']=value;end
          core_validate_default_proc(value)
        end
        hash['default']=nil;hash['default_mode']=value ? 'proc' : 'value';hash['default_proc']=value
      when 'initialize'
        core_mutable!(hash);core_error('ArgumentError','wrong number of arguments (given 1, expected 0)') if block && !args.empty?
        if block
          core_validate_default_proc(block)
          hash['default']=nil;hash['default_proc']=block;hash['default_mode']='proc'
        elsif !args.empty? && !args[0].nil?
          hash[hash['default_mode']=='proc' ? 'default_proc' : 'default']=args[0]
        end
        receiver
      when 'delete','__delete'
        return core_call(block,args) if name=='delete' && block && core_hash_index(hash,args[0]).nil?
        core_hash_delete(hash,args[0])
      when 'shift'
        core_mutable!(hash);return nil if hash['entries'].empty?
        hash['key_hashes']&.shift;allocate('Array','elements'=>hash['entries'].shift)
      when 'replace','initialize_copy'
        core_mutable!(hash);source=obj(core_convert_hash(args[0]));return receiver if source.equal?(hash)
        core_error('RuntimeError',"can't replace hash during iteration") if @core_hash_equal_iterators && @core_hash_equal_iterators[hash['id']]>0
        %w[default default_proc default_mode compare_by_identity].each{|key|hash[key]=source[key]}
        hash['entries']=source['entries'].map(&:dup);hash['key_hashes']=source['key_hashes']&.dup;receiver
      when 'merge','merge!','update','__merge'
        target=name=='merge' ? core_send(receiver,'dup') : receiver
        return core_send(target,'__merge',args) if !block && name!='__merge'
        if name=='__merge'
          core_arity!(args,1..)
          args.each do |other|
            core_error('TypeError',"no implicit conversion of #{core_class(other)} into Hash") unless core_object(other)&.[]('kind')=='Hash'
            core_mutable!(obj(target))
            obj(other)['entries'].map(&:dup).each{|key,value|core_hash_set(obj(target),key,value)}
          end
          return target
        end
        args.each do |other|
          core_hash!(other)
          core_with_block(other,'each_key') do |key|
            lookup=name=='merge' ? receiver : target
            value=core_index_read(other,key)
            value=core_call(block,[key,core_index_read(lookup,key),value]) if core_truth(core_send(lookup,'has_key?',[key]))
            core_hash_set(obj(target),key,value)
          end
        end
        target
      when 'compact' then copy=core_send(receiver,'dup');core_send(copy,'__compact');copy
      when 'compact!' then core_send(receiver,'__compact')
      when '__compact'
        core_mutable!(hash);keys=hash['entries'].select{|_,value|value.nil?}.map(&:first);keys.each{|key|core_hash_delete(hash,key)};keys.empty? ? nil : receiver
      when 'invert'
        target=core_send(class_value(hash['class'] || 'Hash'),'new')
        core_with_block(receiver,'each'){|*args|k,v=core_pair(args);core_hash_set(obj(target),v,k)};target
      when 'values_at' then allocate('Array','elements'=>args.map{|key|core_hash_dispatch(receiver,'[]',[key],nil)})
      when 'fetch_values' then allocate('Array','elements'=>args.map{|key|core_send(receiver,'fetch',[key],block:block)})
      when 'fetch'
        return core_index_read(receiver,args[0]) if core_truth(core_send(receiver,'key?',[args[0]]))
        return core_call(block,[args[0]]) if block
        return args[1] if args.length==2
        core_error('KeyError','Key not found: '+core_inspect(args[0]))
      when 'dig'
        value=core_index_read(receiver,args.first);return value if args.length==1 || value.nil?
        core_send(value,'dig',args.drop(1))
      when 'all?'
        catch(:core_all_done) do
          core_with_block(receiver,'each'){|*values|throw(:core_all_done,false) unless core_truth(block ? core_call(block,values) : (values.length==1 ? values[0] : allocate('Array','elements'=>values)))}
          true
        end
      when 'slice','except','__except','__pat_values'
        if %w[__except __pat_values].include?(name)
          keys=core_object(args[0]);core_error('TypeError','expected Array') unless keys && keys['kind']=='Array';args=keys['elements']
        end
        if name=='__pat_values'
          indexes=args.map{|key|core_hash_index(hash,key)};return false if indexes.any?(&:nil?)
          return allocate('Array','elements'=>indexes.map{|i|hash['entries'][i][1]})
        end
        selected=name=='except' ? core_hash_copy(receiver) : allocate('Hash','entries'=>[])
        if name=='slice'
          args.each{|key|index=core_hash_index(hash,key);core_hash_set(obj(selected),key,hash['entries'][index][1]) if index}
          return selected if name=='slice'
          removed=allocate('Hash','entries'=>[])
          hash['entries'].map(&:first).each do |key|
            next if core_hash_index(obj(selected),key)
            value=core_hash_delete(hash,key);core_hash_set(obj(removed),key,value)
          end
          return removed
        end
        if name=='except'
          args.each{|key|core_hash_delete(obj(selected),key)}
        else
          hash['entries'].each{|key,value|core_hash_set(obj(selected),key,value) unless args.any?{|excluded|core_equal(key,excluded)}}
        end
        selected
      when 'rehash'
        core_mutable!(hash)
        core_error('RuntimeError','rehash during iteration') if @core_hash_equal_iterators && @core_hash_equal_iterators[hash['id']]>0
        copy=allocate('Hash','entries'=>hash['entries'].map(&:dup),'compare_by_identity'=>hash['compare_by_identity'],
          'ruby2_keywords_hash'=>hash.fetch('ruby2_keywords_hash',false))
        hash['entries']=obj(copy)['entries'];hash['key_hashes']=obj(copy)['key_hashes'];receiver
      when 'compare_by_identity'
        core_mutable!(hash);core_error('RuntimeError','identity change during iteration') if @core_hash_equal_iterators && @core_hash_equal_iterators[hash['id']]>0;hash['compare_by_identity']=true;receiver
      when 'compare_by_identity?' then !!hash['compare_by_identity']
      when 'inspect','to_s' then core_string(core_inspect(receiver,native:true))
      when 'flatten'
        array=hash['entries'].map{|pair|allocate('Array','elements'=>pair.dup)};level=args.empty? ? 1 : core_send(args[0],'__to_int');allocate('Array','elements'=>core_flatten(array,level))
      when 'to_proc' then allocate('NativeProc','receiver'=>receiver,'method'=>'[]','opcode'=>'GETIDX','arity'=>1)
      when '==','eql?'
        core_equal(receiver,args[0],eql:name=='eql?')
      when '<','<=','>','>='
        other=core_hash!(args[0]);left,right=%w[> >=].include?(name) ? [other,hash] : [hash,other]
        left_ref=ref(left['id']);right_ref=ref(right['id'])
        core_send(receiver,'size').public_send(name.to_sym,core_send(args[0],'size')) && core_with_block(left_ref,'all?'){|*values|key,v=core_pair(values);core_truth(core_send(right_ref,'key?',[key])) && core_equal(core_index_read(right_ref,key),v)}
      end
    end

    module CoreHashDispatch
    def dispatch(receiver,name,args,record,ins,block:nil,keywords:[])
      previous=@core_hash_context;@core_hash_context=[record,ins]
      value=core_object(receiver)
      if name=='to_enum' && !lookup_instance_method(core_class(receiver),name)
        method=args.empty? ? 'each' : args[0].is_a?(Hash) && args[0].key?('symbol') ? @intern_symbols.key(args[0]['symbol']) : nil
        core_error('TypeError','Enumerator method must be Symbol') unless method
        arguments=args.drop(1)
        fields={'receiver'=>receiver,'method'=>method,'arguments'=>arguments,'cursor'=>0}
        fields['arguments_array']=allocate('Array','elements'=>arguments.dup) unless arguments.empty?
        return allocate('Enumerator',fields)
      end
      if %w[== eql?].include?(name) && (!value || !%w[Hash Array Instance].include?(value['kind'])) && @classes.key?(core_class(receiver))
        method=core_comparison_method(core_class(receiver),name)
        return execute(method,receiver,args,block:block,keywords:keywords) if method
      end
      if value && value['kind']=='Instance'
        method=lookup_instance_method(value['class'],name)
        return execute(method,receiver,args,block:block,keywords:keywords) if method
      end
      if value && value['kind']=='Hash'
        method=core_hash_method(value['class'] || 'Hash',name)
        return execute(method,receiver,args,block:block,keywords:keywords) if method
      end
      if value && value['kind']=='Hash' && %w[send __send__ public_send].include?(name)
        core_arity!(args,1..)
        target=args.first.is_a?(Hash) && args.first.key?('symbol') ? @intern_symbols.key(args.first['symbol']) : nil
        target=[core_object(args.first)['bytes']].pack('H*') if core_object(args.first)&.[]('kind')=='String'
        core_error('TypeError','method name must be Symbol or String') unless target
        return dispatch(receiver,target,args.drop(1),record,ins,block:block,keywords:keywords)
      end
      if value && value['kind']=='Hash' && CORE_HASH_ARITY.key?(name)
        core_error('ArgumentError','native operation does not accept explicit keywords') unless keywords.empty?
        if block && obj(block)['kind']=='Closure' && obj(block)['creation_kind']=='block' && obj(block).dig('break_home','state')=='unbound' && name!='initialize'
          @initializer_scope_counter=(@initializer_scope_counter || 0)+1
          scope=@initializer_scope_counter;(@initializer_frames ||= []) << {scope:scope,id:record[:id],env:nil}
          obj(block)['break_home']={'state'=>'active','scope'=>scope,'scope_irep'=>record[:id]}
          begin
            return core_hash_dispatch(receiver,name,args,block)
          rescue GuestControl=>control
            return control.value if control.kind=='BREAK_TO' && control.target==scope
            raise
          ensure
            @initializer_frames.pop;obj(block)['break_home']['state']='inactive'
          end
        end
        return core_hash_dispatch(receiver,name,args,block)
      end
      if value && value['kind']=='ClassRef' && value['name']=='Class' && name=='new'
        parent=args.empty? ? 'Object' : obj(args[0])['name']
        klass="AnonymousClass#{@classes.length}";@classes[klass]={'id'=>@classes.values.map{|c|c['id']}.max+1,'super'=>@classes.fetch(parent)['id']}
        return class_value(klass)
      end
      if name=='instance_of?' && args.length==1
        return core_class(receiver)==obj(args[0])['name']
      end
      if value && value['kind']=='ClassRef' && @classes.key?(value['name'])
        klass=value['name'];is_hash=false;cursor=klass
        while cursor
          is_hash=true if cursor=='Hash';parent=@classes[cursor]['super'];cursor=@classes.find{|_,c|c['id']==parent}&.first
        end
        if is_hash && %w[ruby2_keywords_hash ruby2_keywords_hash?].include?(name)
          core_error('ArgumentError','wrong number of arguments') unless args.length==1 && keywords.empty? && !block
          source=core_object(args[0])
          core_error('TypeError',"wrong argument type #{core_class(args[0])} (expected Hash)") unless source && source['kind']=='Hash'
          if name=='ruby2_keywords_hash?'
            return !!source['ruby2_keywords_hash']
          end
          copy=allocate('Hash','class'=>klass,'ivars'=>{},'entries'=>source['entries'].map(&:dup),
            'default'=>source['default'],'default_proc'=>source['default_proc'],'default_mode'=>source['default_mode'],
            'compare_by_identity'=>source['compare_by_identity'],'ruby2_keywords_hash'=>true)
          return copy
        end
        if is_hash && %w[new []].include?(name)
          args=args+[allocate('Hash','entries'=>keywords)] unless keywords.empty?
          if name=='new'
            hash=allocate('Hash','class'=>klass,'ivars'=>{},'entries'=>[]);core_send(hash,'initialize',args,block:block);return hash
          end
          if args.length==1
            converted=core_try_conversion(args[0],'to_hash','Hash') || core_try_conversion(args[0],'to_ary','Array')
            args=[converted] unless converted.nil?
          end
          hash=allocate('Hash','class'=>klass,'ivars'=>{},'entries'=>[])
          if args.length==1 && core_object(args[0])&.[]('kind')=='Hash'
            obj(args[0])['entries'].each{|k,v|core_hash_set(obj(hash),k,v)}
          elsif args.length==1 && core_object(args[0])&.[]('kind')=='Array'
            obj(args[0])['elements'].each do |pair|
              converted=core_try_conversion(pair,'to_ary','Array')
              elements=core_object(converted)&.[]('elements');core_error('ArgumentError',"wrong element type #{core_class(pair)} (expected array)") unless elements
              core_error('ArgumentError',"invalid number of elements (#{elements.length} for 1..2)") unless (1..2).cover?(elements.length)
              core_hash_set(obj(hash),elements[0],elements[1])
            end
          else
            core_error('ArgumentError','odd number of arguments for Hash') if args.length.odd?
            args.each_slice(2){|k,v|core_hash_set(obj(hash),k,v)}
          end
          return hash
        end
      end
      if value && value['kind']=='NativeProc'
        if %w[call []].include?(name) && value['method']=='symbol_send'
          core_arity!(args,1..)
          selector=@intern_symbols.key(value.fetch('receiver').fetch('symbol'))
          return dispatch(args.first,selector,args.drop(1),record,ins,block:block,keywords:keywords)
        end
        if %w[call []].include?(name)
          core_arity!(args,value['arity']) if value['arity']
          if value['method']=='collect'
            item=args.length==1 ? args[0] : allocate('Array','elements'=>args)
            obj(value['receiver'])['elements']<<item;return nil
          end
          return @core_native_callbacks.fetch(value['callback']).call(*args) if value['method']=='internal'
          return Fiber.yield(args) if value['method']=='enum_yield'
          return core_index_read(value['receiver'],args[0]) if value['opcode']=='GETIDX'
          return core_send(value['receiver'],value['method'],args)
        end
        return value['method']=='symbol_send' ? -2 : value['arity'] || -1 if name=='arity'
        if name=='parameters' && value['method']=='symbol_send'
          core_arity!(args,0)
          return allocate('Array','elements'=>%w[req rest].map{|kind|allocate('Array','elements'=>[intern_symbol(kind)])})
        end
        return true if name=='lambda?'
        return receiver if name=='to_proc'
      end
      if value && value['kind']=='Enumerator'
        case name
        when 'feed'
          core_arity!(args,1)
          core_error('TypeError','feed value already set') if value.key?('feed')
          value['feed']=args[0];return nil
        when 'each'
          return receiver if !block && args.empty?
          combined=value['arguments']+args
          return array_ext_enum(value['receiver'],value['method'],combined) unless block
          return core_send(value['receiver'],value['method'],combined,block:block)
        when 'to_a','entries'
          target=allocate('Array','elements'=>[])
          collector=allocate('NativeProc','receiver'=>target,'method'=>'collect','arity'=>nil)
          core_send(value['receiver'],value['method'],value['arguments'],block:collector)
          return target
        when 'rewind'
          @core_enum_fibers&.delete(value['id']);@core_enum_frames&.delete(value['id']);@core_enum_contexts&.delete(value['id'])
          value.delete('peek');value.delete('peek_values');value.delete('sequence');value.delete('feed');value.delete('enum_started');value.delete('stop_result');value['cursor']=0;return receiver
        when 'next','next_values','peek','peek_values'
          return core_enum_step(value,name) if core_portable_enum?(value)
          @core_enum_fibers ||= {}
          fiber=(@core_enum_fibers[value['id']] ||= Fiber.new do
            yielder=allocate('NativeProc','receiver'=>receiver,'method'=>'enum_yield','arity'=>nil)
            core_send(value['receiver'],value['method'],value['arguments'],block:yielder)
          end)
          if value.key?('peek');items=value['peek']
          else
            raise core_enum_finished(value) unless fiber.alive?
            # A suspended Ruby call also owns its lexical-definition stack.
            # Sharing it with the caller misplaces later constants/classes.
            keys=[:@initializer_frames,:@definition_frames,:@execution_ids,:@core_hash_context]
            main=keys.to_h{|key|[key,instance_variable_get(key)]}
            @core_enum_contexts ||= {}
            context=(@core_enum_contexts[value['id']] ||= main.transform_values{|v|v.is_a?(Array) ? v.dup : v})
            context.each{|key,v|instance_variable_set(key,v)}
            begin
              items=value['enum_started'] ? fiber.resume(value.delete('feed')) : fiber.resume
              value['enum_started']=true
            rescue GuestRaised
              @core_enum_fibers.delete(value['id']);value.delete('enum_started')
              raise
            ensure
              if fiber.alive?
                @core_enum_contexts[value['id']]=keys.to_h{|key|[key,instance_variable_get(key)]}
              else
                @core_enum_contexts.delete(value['id'])
              end
              main.each{|key,v|instance_variable_set(key,v)}
            end
            unless fiber.alive?
              value['stop_result']=items
              raise core_enum_finished(value)
            end
          end
          if name.start_with?('peek');value['peek']=items.dup
          else value.delete('peek') end
          return allocate('Array','elements'=>items) if name.end_with?('_values')
          return items.empty? ? nil : items.length==1 ? items[0] : allocate('Array','elements'=>items)
        end
      end
      if name=='__to_int' && !(@classes.key?(core_class(receiver)) && lookup_instance_method(core_class(receiver),name))
        core_arity!(args,0)
        return receiver if receiver.is_a?(Integer)
        if value && value['kind']=='Float'
          number=[value['bits']].pack('Q<').unpack1('d')
          core_error('FloatDomainError','non-finite conversion') unless number.finite?
          core_error('RangeError','integer out of range') if number>=2**60 || number<-(2**60)
          return number.to_i
        end
        if @classes.key?(core_class(receiver)) && lookup_instance_method(core_class(receiver),'to_int')
          converted=core_send(receiver,'to_int')
          core_error('TypeError','conversion must return Integer') unless converted.is_a?(Integer)
          return converted
        end
        core_error('TypeError','cannot convert to Integer')
      end
      if name=='inspect' || name=='to_s'
        method=core_comparison_method(core_class(receiver),name) if @classes.key?(core_class(receiver))
        return execute(method,receiver,args,block:block,keywords:keywords) if method
        if receiver.is_a?(Integer) && name=='to_s'
          core_arity!(args,0..1)
          radix=args.empty? ? 10 : args[0]
          core_error('ArgumentError','radix must be an Integer') unless radix.is_a?(Integer)
          core_error('ArgumentError','invalid radix') unless (2..36).cover?(radix)
          return core_string(receiver.to_s(radix))
        end
        core_arity!(args,0)
        return receiver if name=='to_s' && value && value['kind']=='String'
        unless value && value['kind']=='Instance' && @classes.key?(core_class(receiver)) && lookup_instance_method(core_class(receiver),name)
          return core_string(name=='to_s' && receiver.nil? ? '' : (name=='to_s' && value && value['kind']=='String' ? [value['bytes']].pack('H*') : core_inspect(receiver,native:true)))
        end
      end
      if value && value['kind']=='Array'
        method=%w[== eql?].include?(name) ? core_comparison_method(value['class'] || 'Array',name) : lookup_instance_method(value['class'] || 'Array',name)
        return execute(method,receiver,args,block:block,keywords:keywords) if method
        case name
        when 'flatten'
          core_arity!(args,0..1);level=args.empty? ? -1 : core_send(args[0],'__to_int')
          return allocate('Array','elements'=>core_flatten(value['elements'],level,Set.new([value['id']])))
        when 'dig'
          core_arity!(args,1..)
          found=value['elements'][core_send(args[0],'__to_int')];return found if found.nil? || args.length==1
          return core_send(found,'dig',args.drop(1))
        when 'size','length' then return value['elements'].length
        when '[]'
          key=args[0];range=core_object(key)
          if range && range['kind']=='Range'
            first=range['begin'];last=range['end'];last-=1 if range['exclude_end']
            return allocate('Array','elements'=>value['elements'][first..last] || [])
          end
          return value['elements'][key]
        when '[]='
          core_mutable!(value);core_arity!(args,2);index=args[0];core_error('TypeError','Array index must be Integer') unless index.is_a?(Integer)
          value['elements'][index]=args[1];return args[1]
        when 'push','<<'
          core_mutable!(value);value['elements'].concat(args);return receiver
        when 'each'
          return allocate('Enumerator','receiver'=>receiver,'method'=>'each','arguments'=>[],'cursor'=>0) unless block
          value['elements'].each{|item|core_call(block,[item])};return receiver
        end
      end
      if receiver.is_a?(Integer) && %w[+ - * / % < <= > >=].include?(name) && args.length==1
        method=lookup_instance_method('Integer',name)
        return execute(method,receiver,args,block:block,keywords:keywords) if method
        other=core_object(args[0])
        if other && other['kind']=='Float' && %w[+ - * / %].include?(name)
          right=[other['bits']].pack('Q<').unpack1('d')
          core_error('ZeroDivisionError','divided by 0') if %w[/ %].include?(name) && right==0.0 && name=='%'
          result=receiver.public_send(name,right)
          return allocate('Float','bits'=>[result].pack('d').unpack1('Q<'))
        end
        return core_integer_coerce_operation(receiver,name,args[0]) if other && other['kind']=='Instance' && %w[+ - * / %].include?(name)
        core_error('TypeError','Integer operand required') unless args[0].is_a?(Integer)
        core_error('ZeroDivisionError','divided by 0') if %w[/ %].include?(name) && args[0]==0
        return receiver.public_send(name,args[0])
      end
      if value && value['kind']=='String' && name=='+' && args.length==1
        method=lookup_instance_method('String','+')
        return execute(method,receiver,args,block:block,keywords:keywords) if method
        other=core_object(args[0]);core_error('TypeError','String operand required') unless other && other['kind']=='String'
        return allocate('String','bytes'=>value['bytes']+other['bytes'],'encoding'=>'binary')
      end
      if value && value['kind']=='Range' && name=='each'
        last=value['end']-(value['exclude_end'] ? 1 : 0)
        (value['begin']..last).each{|item|core_call(block,[item])};return receiver
      end
      if value && value['kind']=='String' && name=='to_i'
        return [value['bytes']].pack('H*').to_i(args.empty? ? 10 : args[0])
      end
      core_error('NoMethodError',"undefined method 'dig' for #{core_class(receiver)}") if name=='dig'
      if name=='hash'
        core_arity!(args,0)
        method=core_comparison_method(core_class(receiver),'hash') if @classes.key?(core_class(receiver))
        return execute(method,receiver,args,block:block,keywords:keywords) if method
        return core_native_hash(receiver)
      end
      return receiver if value && value['kind']=='Float' && name=='freeze' && args.empty?
      if name=='class' && args.empty?;return class_value(core_class(receiver)) end
      return value ? !!value['frozen'] : true if name=='frozen?' && args.empty?
      if %w[== eql? equal?].include?(name) && args.length==1
        return name=='equal?' ? receiver==args[0] : core_equal(receiver,args[0],eql:name=='eql?')
      end
      super(receiver,name,args,record,ins,block:block,keywords:keywords)
    ensure
      @core_hash_context=previous
    end
    end
    prepend CoreHashDispatch

    alias_method :snapshot_before_core_hash, :snapshot
    def snapshot
      @object_graph_used=true if @heap.values.any?{|object|object['kind']=='Hash'}
      data=snapshot_before_core_hash
      # Cached insertion hashes survive restoration without replaying callbacks.
      data
    end
  end
end
