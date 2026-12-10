# frozen_string_literal: true
module ChiburuPrototype
  module GuestArrayExt
    def snapshot
      @object_graph_used=true if @rite.records.any?{|record|(record[:symbols] & %w[join size length empty? chomp chop reverse to_i to_int ceil floor round truncate succ next pred abs zero? positive? negative? odd? even? to_sym intern]).any?}
      @object_graph_used=true if @heap.values.any?{|v|v['kind']=='Array'} && @rite.records.any?{|r|(r[:symbols] & (ARRAY_EXT_ENUMS+%w[rotate rotate! uniq uniq! fill fetch fetch_values product transpose to_h compact compact! flatten! intersection union difference intersect? append prepend deconstruct assoc rassoc values_at insert slice! to_a entries])).any?}
      super
    end
    ARRAY_EXT_ENUMS=%w[each each_index map collect map! collect! select filter reject reverse_each delete_if reject! keep_if select! filter! bsearch bsearch_index permutation combination repeated_combination repeated_permutation find rfind sort_by sort_by!].freeze
    def array_ext_enum(receiver,name,args)
      fields={'receiver'=>receiver,'method'=>name,'arguments'=>args.dup,'cursor'=>0}
      fields['arguments_array']=allocate('Array','elements'=>args.dup) unless args.empty?
      allocate('Enumerator',fields)
    end
    def array_ext_flatten(items,level,seen)
      return [items.dup,false] if level==0
      result=[];changed=false
      items.each do |v|
        child=core_try_conversion(v,'to_ary','Array')
        if child
          o=obj(child)
          core_error('ArgumentError','tried to flatten recursive array') if level<0 && seen.include?(o['id'])
          values,_=array_ext_flatten(o['elements'],level<0 ? -1 : level-1,seen.dup.add(o['id']))
          result.concat(values);changed=true
        else result << v end
      end
      [result,changed]
    end
    def dispatch(receiver,name,args,record,ins,block:nil,keywords:[])
      value=core_object(receiver)
      if name=='__array_try_to_ary'
        core_arity!(args,0)
        return core_try_conversion(receiver,'to_ary','Array')
      end
      if value && value['kind']=='Float' && %w[< <= > >= <=> + - * / % modulo divmod].include?(name)
        method=core_comparison_method('Float',name)
        return execute(method,receiver,args,block:block,keywords:keywords) if method
        core_arity!(args,1);other=core_object(args[0])
        right=args[0].is_a?(Integer) ? args[0] : other && other['kind']=='Float' ? [other['bits']].pack('Q<').unpack1('d') : nil
        return nil if right.nil? && name=='<=>'
        core_error('TypeError','Float operand required') if right.nil?
        if name=='divmod'
          values=[value['bits']].pack('Q<').unpack1('d').divmod(right)
          return allocate('Array','elements'=>values.map{|item|item.is_a?(Float) ? allocate('Float','bits'=>[item].pack('d').unpack1('Q<')) : item})
        end
        result=[value['bits']].pack('Q<').unpack1('d').public_send(name,right)
        return result.is_a?(Float) ? allocate('Float','bits'=>[result].pack('d').unpack1('Q<')) : result
      end
      if name=='<=>' && (receiver.is_a?(Integer) || value && value['kind']=='String')
        method=core_comparison_method(core_class(receiver),name)
        return execute(method,receiver,args,block:block,keywords:keywords) if method
        core_arity!(args,1)
        return receiver<=>(core_object(args[0])&.[]('kind')=='Float' ? [obj(args[0])['bits']].pack('Q<').unpack1('d') : args[0]) if receiver.is_a?(Integer)
        other=core_object(args[0])
        return other && other['kind']=='String' ? [value['bytes']].pack('H*')<=>[other['bytes']].pack('H*') : nil
      end
      if value && value['kind']=='Array'
        method=%w[== eql? hash].include?(name) ? core_comparison_method(value['class'] || 'Array',name) : lookup_instance_method(value['class'] || 'Array',name)
        return execute(method,receiver,args,block:block,keywords:keywords) if method
        if name=='to_enum'
          method=args.empty? ? 'each' : @intern_symbols.key(args[0].fetch('symbol')) if args.empty? || (args[0].is_a?(Hash) && args[0].key?('symbol'))
          core_error('TypeError','Enumerator method must be Symbol') unless method
          return array_ext_enum(receiver,method,args.drop(1))
        end
        if ARRAY_EXT_ENUMS.include?(name) && !block
          arities={'permutation'=>0..1,'combination'=>1,'repeated_combination'=>1,'repeated_permutation'=>1,'find'=>0..1,'rfind'=>0..1}
          core_arity!(args,arities.fetch(name,0))
          enum_args=args.dup
          enum_args=[core_send(args.empty? ? value['elements'].length : args[0],'__to_int')] if %w[permutation combination repeated_combination repeated_permutation].include?(name)
          return array_ext_enum(receiver,name,enum_args)
        end
        names=%w[[] []= each each_index map collect map! collect! select filter reject first last at slice slice! values_at insert clear delete_at pop shift unshift concat replace dup clone to_a entries append prepend fill fetch fetch_values rotate rotate! uniq uniq! reverse_each delete_if reject! keep_if select! filter! bsearch bsearch_index permutation combination repeated_combination repeated_permutation product transpose to_h compact compact! flatten! & | - intersection union difference intersect? find rfind sort_by sort_by! deconstruct assoc rassoc]
        if names.include?(name)
          core_error('ArgumentError','native operation does not accept explicit keywords') unless keywords.empty?
          # Bind native iteration's break target just as Hash callbacks do.
          if block && obj(block)['kind']=='Closure' && obj(block).dig('break_home','state')=='unbound'
            @initializer_scope_counter=(@initializer_scope_counter || 0)+1;scope=@initializer_scope_counter
            (@initializer_frames ||= []) << {scope:scope,id:record[:id],env:nil}
            obj(block)['break_home']={'state'=>'active','scope'=>scope,'scope_irep'=>record[:id]}
            begin
              return array_ext_dispatch(receiver,name,args,block)
            rescue GuestVM::GuestControl=>control
              return control.value if control.kind=='BREAK_TO' && control.target==scope
              raise
            ensure
              @initializer_frames.pop;obj(block)['break_home']['state']='inactive'
            end
          end
          return array_ext_dispatch(receiver,name,args,block)
        end
      end
      super
    end
    def array_ext_dispatch(receiver,name,args,block)
      object=obj(receiver);items=object['elements'];array=->(values){allocate('Array','elements'=>values)}
      integer=->(v){core_send(v,'__to_int')}
      convert=->(v){core_try_conversion(v,'to_ary','Array') || core_error('TypeError','Array required')}
      mutable=-> {core_mutable!(object)}
      case name
      when '[]='
        core_arity!(args,2..3);mutable.call;range=core_object(args[0])
        index=range && range['kind']=='Range' ? Range.new(range['begin'],range['end'],range['exclude_end']) : integer.call(args[0])
        value=args.last
        if args.length==3 || index.is_a?(Range)
          converted=core_try_conversion(value,'to_ary','Array');replacement=converted ? obj(converted)['elements'] : value
          begin
            args.length==3 ? items[index,integer.call(args[1])]=replacement : items[index]=replacement
          rescue IndexError;core_error('IndexError','index too small')
          end
        else
          begin;items[index]=value;rescue IndexError;core_error('IndexError','index too small');end
        end
        value
      when 'each','each_index','map','collect','map!','collect!'
        core_arity!(args,0);mutable.call if %w[map! collect!].include?(name)
        result=[];i=0
        while i<items.length
          v=core_call(block,[name=='each_index' ? i : items[i]])
          items[i]=v if %w[map! collect!].include?(name)
          result << v if %w[map collect].include?(name)
          i+=1
        end
        %w[map collect].include?(name) ? array.call(result) : receiver
      when 'select','filter','reject'
        core_arity!(args,0);result=[]
        core_with_block(receiver,'each') do |v|
          keep=core_truth(core_call(block,[v]));keep=!keep if name=='reject';result << v if keep
        end
        array.call(result)
      when 'deconstruct','to_a','entries' then core_arity!(args,0);receiver
      when 'dup','clone'
        core_arity!(args,0)
        source=object
        copy=allocate('Array','elements'=>items.dup,'class'=>source['class'] || 'Array','ivars'=>source.fetch('ivars',{}).dup)
        owner=source['class'] || 'Array'
        definition_copy_singleton(receiver,copy) if name=='clone'
        copy_hook=lookup_instance_method(owner,name=='clone' ? 'initialize_clone' : 'initialize_dup')
        initialize_copy=lookup_instance_method(owner,'initialize_copy')
        if copy_hook
          execute(copy_hook,copy,[receiver])
        elsif initialize_copy
          execute(initialize_copy,copy,[receiver])
        end
        obj(copy)['frozen']=true if name=='clone' && source['frozen']
        copy
      when 'replace','concat'
        core_arity!(args,name=='replace' ? 1 : 0..);mutable.call
        values=args.map{|v|obj(convert.call(v))['elements'].dup}
        name=='replace' ? items.replace(values[0]) : values.each{|a|items.concat(a)};receiver
      when 'unshift','prepend','append'
        mutable.call;name=='append' ? items.concat(args) : items.unshift(*args);receiver
      when 'clear' then core_arity!(args,0);mutable.call;items.clear;receiver
      when 'first','last','pop','shift'
        core_arity!(args,0..1);mutable.call if %w[pop shift].include?(name)
        return items.public_send(name) if args.empty?
        count=integer.call(args[0]);core_error('ArgumentError','negative array size') if count<0
        array.call(items.public_send(name,count))
      when 'at','delete_at'
        core_arity!(args,1);mutable.call if name=='delete_at';items.public_send(name,integer.call(args[0]))
      when '[]','slice','slice!'
        mutable.call if name=='slice!'
        core_arity!(args,1..2);key=core_object(args[0]);index=key && key['kind']=='Range' ? Range.new(key['begin'],key['end'],key['exclude_end']) : integer.call(args[0])
        operation=name=='[]' ? 'slice' : name
        result=args.length==2 ? items.public_send(operation,index,integer.call(args[1])) : items.public_send(operation,index)
        result.is_a?(Array) ? array.call(result) : result
      when 'values_at'
        indices=args.map do |v|
          key=core_object(v)
          key && key['kind']=='Range' ? Range.new(key['begin'],key['end'],key['exclude_end']) : integer.call(v)
        end
        begin;array.call(items.values_at(*indices));rescue RangeError;core_error('RangeError','range out of bounds');end
      when 'insert'
        core_arity!(args,1..);index=integer.call(args[0]);mutable.call
        begin;items.insert(index,*args.drop(1));rescue IndexError;core_error('IndexError','index out of bounds');end
        receiver
      when 'fetch'
        core_arity!(args,1..2);index=integer.call(args[0]);normalized=index<0 ? index+items.length : index
        return items[normalized] if normalized>=0 && normalized<items.length
        return core_call(block,[args[0]]) if block
        return args[1] if args.length==2
        core_error('IndexError',"index #{index} outside of array bounds: #{-items.length}...#{items.length}")
      when 'fetch_values'
        array.call(args.map{|v|core_send(receiver,'fetch',[v],block:block)})
      when 'rotate','rotate!'
        core_arity!(args,0..1);mutable.call if name=='rotate!';count=args.empty? ? 1 : integer.call(args[0]);result=items.rotate(count)
        name=='rotate!' ? (items.replace(result);receiver) : array.call(result)
      when 'uniq','uniq!'
        core_arity!(args,0);mutable.call if name=='uniq!'
        seen=allocate('Hash','entries'=>[]);result=[]
        items.each do |v|
          key=block ? core_call(block,[v]) : v
          next if core_send(seen,'key?',[key])
          core_send(seen,'[]=',[key,true]);result << v
        end
        return array.call(result) if name=='uniq'
        return nil if result.length==items.length
        items.replace(result);receiver
      when 'reverse_each'
        core_arity!(args,0);i=items.length-1
        while i>=0;core_call(block,[items[i]]);i-=1;end;receiver
      when 'delete_if','reject!','keep_if','select!','filter!'
        core_arity!(args,0);mutable.call;n=items.length;result=[];i=0
        while i<n
          v=items[i];keep=core_truth(core_call(block,[v]));keep=!keep if %w[delete_if reject!].include?(name)
          result << v if keep;i+=1
        end
        return nil if %w[reject! select! filter!].include?(name) && result.length==n
        items.replace(result);receiver
      when 'bsearch','bsearch_index'
        core_arity!(args,0)
        fn=->(v) do
          result=core_call(block,[v]);o=core_object(result)
          result=o && o['kind']=='Float' ? [o['bits']].pack('Q<').unpack1('d') : result
          core_error('TypeError','invalid block result') unless result.nil? || result==true || result==false || result.is_a?(Numeric)
          result
        end
        items.public_send(name,&fn)
      when 'permutation','combination','repeated_combination','repeated_permutation'
        core_arity!(args,name=='permutation' ? 0..1 : 1);count=args.empty? ? items.length : integer.call(args[0])
        items.public_send(name,count){|v|core_call(block,[array.call(v)])};receiver
      when 'product'
        others=args.map{|v|obj(convert.call(v))['elements']}
        if block;items.product(*others){|v|core_call(block,[array.call(v)])};receiver
        else array.call(items.product(*others).map{|v|array.call(v)}) end
      when 'transpose'
        core_arity!(args,0);rows=items.map{|v|o=core_object(v);core_error('TypeError','row must be Array') unless o && o['kind']=='Array';o['elements']}
        core_error('IndexError','element size differs') unless rows.empty? || rows.all?{|row|row.length==rows[0].length}
        array.call(rows.transpose.map{|v|array.call(v)})
      when 'to_h'
        core_arity!(args,0);result=allocate('Hash','entries'=>[])
        items.each do |v|
          v=core_call(block,[v]) if block;o=core_object(v)
          core_error('TypeError','pair must be Array') unless o && o['kind']=='Array'
          core_error('ArgumentError','pair length must be 2') unless o['elements'].length==2
          core_send(result,'[]=',o['elements'])
        end;result
      when 'compact','compact!'
        core_arity!(args,0);mutable.call if name=='compact!';result=items.reject(&:nil?)
        return array.call(result) if name=='compact'
        return nil if result.length==items.length
        items.replace(result);receiver
      when 'flatten!'
        core_arity!(args,0..1);mutable.call;level=args.empty? ? -1 : integer.call(args[0]);return nil if level==0
        result,changed=array_ext_flatten(items,level,Set.new([object['id']]))
        return nil unless changed
        items.replace(result);receiver
      when 'find','rfind'
        core_arity!(args,0..1);range=name=='find' ? (0...items.length).to_a : (0...items.length).to_a.reverse
        range.each{|i|v=items[i];return v if core_truth(core_call(block,[v]))}
        args.empty? || args[0].nil? ? nil : core_send(args[0],'call')
      when 'sort_by','sort_by!'
        core_arity!(args,0);mutable.call if name=='sort_by!'
        pairs=items.map{|v|[core_call(block,[v]),v]}
        pairs.sort! do |a,b|
          comparison=core_send(a[0],'<=>',[b[0]]);core_error('ArgumentError','comparison failed') unless comparison.is_a?(Integer);comparison
        end
        result=pairs.map(&:last)
        name=='sort_by!' ? (items.replace(result);receiver) : array.call(result)
      when 'assoc','rassoc'
        core_arity!(args,1);i=name=='assoc' ? 0 : 1
        items.find{|v|o=core_object(v);o && o['kind']=='Array' && o['elements'].length>i && core_truth(core_send(o['elements'][i],'==',[args[0]]))}
      when 'fill'
        core_arity!(args,block ? 0..2 : 1..3);mutable.call
        value=block ? nil : args[0];rest=block ? args : args.drop(1)
        start=rest.empty? || rest[0].nil? ? 0 : rest[0];range=core_object(start)
        if range && range['kind']=='Range'
          core_error('TypeError','length with range') if rest.length>1
          start=range['begin'].nil? ? 0 : integer.call(range['begin']);start+=items.length if start<0
          core_error('RangeError','range out of bounds') if start<0
          last=range['end'].nil? ? items.length-1 : integer.call(range['end']);last+=items.length if last<0
          last-=1 if range['exclude_end'] && !range['end'].nil?;count=last-start+1
        else
          start=integer.call(start);start+=items.length if start<0;start=0 if start<0
          count=rest.length<2 || rest[1].nil? ? items.length-start : integer.call(rest[1])
        end
        i=start;while i<start+count;items[i]=block ? core_call(block,[i]) : value;i+=1;end;receiver
      when '&','|','-','intersection','union','difference','intersect?'
        core_arity!(args,%w[& | - intersect?].include?(name) ? 1 : 0..)
        mode={'&'=>'intersection','|'=>'union','-'=>'difference','intersect?'=>'intersection'}.fetch(name,name)
        result=items.dup
        result=obj(core_send(array.call(result),'uniq'))['elements'] unless mode=='difference'
        args.each do |other|
          other_items=obj(convert.call(other))['elements']
          if mode=='union';result=obj(core_send(array.call(result+other_items),'uniq'))['elements']
          else
            keys=allocate('Hash','entries'=>[]);other_items.each{|v|core_send(keys,'[]=',[v,true])}
            result=result.select{|v|core_send(keys,'key?',[v])==(mode=='intersection')}
          end
        end
        name=='intersect?' ? !result.empty? : array.call(result)
      end
    end
  end
  GuestVM.prepend(GuestArrayExt)
end
