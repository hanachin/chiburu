# frozen_string_literal: true
module ChiburuPrototype
  module GuestMethodValues
    def initialize(bytes)
      super
      %w[Method UnboundMethod].each do |name|
        @classes[name] ||= {'id'=>@classes.values.map{|entry|entry['id']}.max+1,'super'=>@classes.fetch('Object')['id'],'builtin'=>true}
        (@classes['Object']['constants'] ||= {})[name] ||= class_value(name)
      end
    end
    def initialization_closure_reachable?(id,visited={})
      record=@rite.records.fetch(id)
      return true if record[:instructions].any?{|ins|%w[SEND SEND0 SSEND SSEND0 SENDB SSENDB].include?(ins[:op]) && %w[instance_method method define_method remove_method bind bind_call].include?(symbol(record,ins[:args][1]))}
      super(id,visited)
    end
    def method_value_selector(value,record,ins)
      return @intern_symbols.key(value['symbol']) if value.is_a?(Hash) && value['symbol']
      object=value.is_a?(Hash) && value['ref'] && obj(value)
      return [object['bytes']].pack('H*') if object && object['kind']=='String'
      core_error('TypeError','method name must be a Symbol or String')
    end
    def method_value_allocate(kind,owner,selector,id,receiver=nil,bound:nil,native_target:nil,original_name:nil)
      intern_symbol(selector)
      intern_symbol(native_target) if native_target
      original_name ||= id==-3 ? (native_target || selector) : @method_definition_names[owner+'#'+selector] || selector
      intern_symbol(original_name)
      intern_symbol('@receiver') if kind=='Method'
      bound = kind=='Method' if bound.nil?
      closure_class_contract!
      @classes[kind] ||= {'id'=>@classes.values.map{|entry|entry['id']}.max+1,'super'=>1,'builtin'=>true}
      raise Unsupported,'saved Method requires a builtin class layout' unless @classes[kind]['builtin']
      @object_graph_used=true
      allocate('Instance','class'=>kind,'ivars'=>bound ? {'@receiver'=>receiver} : {},
        'method_value'=>{'owner'=>owner,'selector'=>selector,'irep'=>id,'bound'=>bound,'receiver'=>receiver,
          'body'=>@method_closures[owner+'#'+selector], 'native'=>id==-3,
          'native_target'=>id==-3 ? (native_target || selector) : nil,
          'original_name'=>original_name,
          'ruby2_keywords'=>!!@method_ruby2_keywords[owner+'#'+selector],
          'definition_token'=>@method_definition_tokens[owner+'#'+selector]})
    end
    def method_value_entry(owner,selector)
      id=@methods[owner+'#'+selector]
      [owner,id,@method_closures[owner+'#'+selector]] if id
    end
    def method_value_equal(left,right)
      return false unless right && left['owner']==right['owner'] && left['irep']==right['irep'] && left['bound']==right['bound'] && left['receiver']==right['receiver'] && left['body']==right['body']
      return true if left['irep']>=0
      return false if left['native_target']!=right['native_target'] || left['original_name']!=right['original_name']
      return true if left['irep']==-3
      left['selector']==right['selector'] || (%w[Method UnboundMethod].include?(left['owner']) && [left['selector'],right['selector']].sort==%w[== eql?])
    end
    def core_equal(left,right,**options)
      a=core_object(left);b=core_object(right)
      if a && a['method_value']
        selected=closed_guest_method(a['class'],options[:eql] ? 'eql?' : '==')
        return method_value_equal(a['method_value'],b && b['method_value']) unless selected && !(@installed_core_methods || {}).value?(selected)
      end
      super
    end
    def method_value_parameters(value)
      return allocate('Array','elements'=>[allocate('Array','elements'=>[intern_symbol('rest')])]) if value['missing_proxy']
      if value['native']
        arity=method_value_arity(value);items=arity<0 ? [[:rest]] : Array.new(arity){[:req]}
        return allocate('Array','elements'=>items.map{|entry|allocate('Array','elements'=>entry.map{|name|intern_symbol(name.to_s)})})
      end
      rows=ProcMetadata.parameters(@rite.records.fetch(value.fetch('irep')),true).map do |kind,name|
        allocate('Array','elements'=>[intern_symbol(kind.to_s),name && intern_symbol(name.to_s)].compact)
      end.then{|rows|allocate('Array','elements'=>rows)}
      if value['ruby2_keywords']
        elements=obj(rows).fetch('elements')
        block_index=elements.index{|pair|pair_names= obj(pair).fetch('elements');pair_names[0]==intern_symbol('block')}
        elements.insert(block_index || elements.length,allocate('Array','elements'=>[intern_symbol('keyrest'),intern_symbol('**')]))
      end
      rows
    end
    def method_value_arity(value)
      return -1 if value['missing_proxy']
      if value['native']
        return {'object_id'=>0,'__id__'=>0,'class'=>0,'+'=>1,'-'=>1,'*'=>1,'/'=>1,'%'=>1,'=='=>1,'<=>'=>1,'size'=>0,'length'=>0,'empty?'=>0,'[]'=>1,'first'=>-1,'last'=>-1}.fetch(value.fetch('native_target',value['selector']),-1)
      end
      ProcMetadata.arity(@rite.records.fetch(value.fetch('irep')),true)
    end
    def method_value_super(value,receiver)
      return nil if value['missing_proxy']
      actual=core_object(receiver)
      start=value['bound'] ? (actual && actual['singleton_class'] || core_class(receiver)) : value.fetch('owner')
      chain=definition_ancestors(start);index=chain.index(value.fetch('owner'))
      return nil unless index
      chain[(index+1)..].to_a.each do |owner|
        entry=method_value_entry(owner,value.fetch('selector'))
        return method_value_allocate(value['bound'] ? 'Method' : 'UnboundMethod',owner,value['selector'],entry[1],receiver) if entry
      end
      nil
    end
    def method_value_format(value)
      owner=value['owner'];entry=@classes.fetch(owner)
      separator='#';label=definition_class_module_text(owner)
      if value['bound'] && entry['singleton_of']
        object=core_object(value['receiver'])
        label=object && object['kind']=='ClassRef' ? definition_class_module_text(object['name']) : "#<#{core_class(value['receiver'])}:0x#{object.fetch('id').to_s(16)}>"
        separator='.'
      elsif value['bound'] && core_class(value['receiver'])!=owner && !entry['module']
        label=definition_class_module_text(core_class(value['receiver']))+'('+label+')'
      end
      code=value['irep']>=0 ? @rite.records.fetch(value['irep']) : nil
      signature=code ? ProcMetadata.inspect_signature(code) : (method_value_arity(value)==0 ? '' : '*')
      location=code && code[:source_location]
      suffix=location ? " #{location[0]}:#{location[1]}" : ''
      type=value['bound'] ? 'Method' : 'UnboundMethod'
      core_string("#<#{type}: #{label}#{separator}#{value['selector']}(#{signature})#{suffix}>")
    end
    METHOD_NATIVE_NAMES={
      'BasicObject'=>%w[__id__ equal? == ! != instance_eval instance_exec],
      'Integer'=>%w[+ - * / % modulo < <= > >= <=> == != === abs -@ +@ to_i to_int to_f floor ceil truncate round & | ^ ~ << >> ** hash eql?],
      'Float'=>%w[+ - * / % modulo < <= > >= <=> == != === abs -@ +@ to_i to_int to_f floor ceil truncate round finite? infinite? nan? ** hash eql?],
      'String'=>%w[+ * length size bytesize empty? [] to_s to_str encode inspect == eql? hash],
      'Array'=>%w[+ * length size empty? [] first last to_a to_ary each],
      'Hash'=>%w[length size empty? [] keys values to_h to_hash default default_proc each],
      'NilClass'=>%w[to_s nil?],
      'Object'=>%w[object_id __id__ to_s inspect == equal? eql? hash nil? freeze frozen? dup clone],
      'Kernel'=>%w[class method public_send send __send__ inspect to_s caller caller_locations respond_to?],
      'Symbol'=>%w[to_s inspect to_sym == eql? hash],
      'Proc'=>%w[call [] === yield arity parameters lambda?],
      'Class'=>%w[new superclass name allocate],
      'Module'=>%w[private_constant public_constant deprecate_constant private_class_method public_class_method],
      'Method'=>%w[call [] owner receiver name original_name arity parameters unbind super_method to_proc eql? ==],
      'UnboundMethod'=>%w[owner name original_name arity parameters super_method bind bind_call eql? ==]
    }.freeze
    def method_value_native_owner(receiver,selector,owner:nil)
      klass=owner || core_class(receiver)
      ancestors=definition_ancestors(klass) rescue [klass]
      ancestors.find do |ancestor|
        !@classes[ancestor].fetch('removed_native_methods',[]).include?(selector) &&
          (METHOD_NATIVE_NAMES.fetch(ancestor,[]).include?(selector) ||
           GuestReflection::REFLECTION_NATIVE_METHODS.fetch(ancestor,[]).include?(selector) ||
           @classes[ancestor].fetch('native_methods',[]).include?(selector))
      end
    end
    # A ClassRef's instance metadata is held by the guest class table, while
    # ordinary instances keep singleton_class on their heap object. Native
    # alias forwarding must use the same dispatch owner selected for a class
    # object or it can re-enter a later singleton override of the original name.
    def method_value_native_dispatch_owner(receiver)
      object=core_object(receiver)
      if object && object['kind']=='ClassRef'
        @classes.dig(object['name'],'singleton_class') || core_class(receiver)
      else
        object && object['singleton_class'] || core_class(receiver)
      end
    end
    def method_value_make(receiver,selector,record,ins,unbound:false,owner:nil)
      object=core_object(receiver)
      klass=owner || (unbound ? (object && object['name'] || receiver) : (object && object['singleton_class'] || core_class(receiver)))
      entry=lookup_instance_method_entry(klass,selector) if klass
      if !entry && !unbound && klass
        missing=lookup_instance_method_entry(klass,'method_missing')
        hook=lookup_instance_method_entry(klass,'respond_to_missing?')
        if hook && core_truth(execute_guest_method_entry(hook[0],hook[1],receiver,[intern_symbol(selector),false],closure:hook[2]))
          return method_value_allocate('Method',klass,selector,-7,receiver).tap do |method|
            obj(method)['method_value']['missing_proxy']=true
          end
        end
      end
      if entry
        return method_value_allocate(unbound ? 'UnboundMethod' : 'Method',entry[0].split('#',2)[0],selector,entry[1],unbound ? nil : receiver).tap do |method|
          obj(method)['method_value']['body']=entry[2]
        end
      end
      alias_entry=nil
      (definition_ancestors(klass) rescue [klass]).each do |ancestor|
        break if @classes[ancestor].fetch('undefined_methods',[]).include?(selector)
        alias_entry=@method_native_aliases[ancestor+'#'+selector]
        break if alias_entry
        next if @classes[ancestor].fetch('removed_native_methods',[]).include?(selector)
      end
      if alias_entry
        target=alias_entry.fetch('name')
        alias_owner=alias_entry.fetch('owner')
        return method_value_allocate(unbound ? 'UnboundMethod' : 'Method',alias_owner,selector,-3,unbound ? nil : receiver,native_target:target,original_name:target)
      end
      native_owner=unbound ? method_value_native_owner(receiver,selector,owner:klass) : method_value_native_owner(receiver,selector)
      if native_owner
        original=@method_definition_names[native_owner+'#'+selector] || selector
        return method_value_allocate(unbound ? 'UnboundMethod' : 'Method',native_owner,selector,-3,unbound ? nil : receiver,native_target:selector,original_name:original).tap{|method|obj(method)['method_value']['native']=true}
      end
      core_error(unbound ? 'NameError' : 'NameError',"undefined method `#{selector}' for #{klass || core_class(receiver)}")
    end
    def method_value_receiver!(value,receiver,record,ins)
      object=receiver.is_a?(Hash) && receiver['ref'] && obj(receiver)
      klass=if object && object['kind']=='ClassRef'
        @classes.dig(object['name'],'singleton_class') || definition_singleton(receiver)
      else
        object && (object['singleton_class'] || object['class'] || object['kind']) || core_class(receiver)
      end
      seen={}
      return receiver if @classes.dig(value['owner'],'module')
      return receiver if klass && definition_ancestors(klass).include?(value['owner'])
      while klass && !seen[klass]
        return receiver if klass==value['owner']
        seen[klass]=true;parent=@classes.fetch(klass)['super'];klass=@classes.find{|_,entry|entry['id']==parent}&.first
      end
      raise initializer_exception('TypeError',"bind argument must be an instance of #{value['owner']}")
    end
    def method_value_clone(record,parent,depth=0)
      unsupported(parent,{pc:0},'define_method captured outer locals require a retained method environment') if record[:instructions].any?{|ins|%w[GETUPVAR SETUPVAR].include?(ins[:op]) && ins[:args][2]>=depth}
      copy=Marshal.load(Marshal.dump(record));copy[:id]=@rite.records.length;copy[:children]=[]
      copy[:instructions].each{|ins|ins[:op]='RETURN' if depth==0 && ins[:op]=='RETURN_BLK'}
      @rite.records << copy
      record[:children].each{|child|copy[:children] << method_value_clone(@rite.records.fetch(child),parent,depth+1)[:id]}
      copy
    end
    def dispatch(receiver,name,arguments,record,ins,block:nil,keywords:[])
      previous_native_context=@method_value_native_context
      if previous_native_context && !(ins && ins[:method_value_native_dispatch] && receiver==previous_native_context[:receiver] && name==previous_native_context[:selector])
        @method_value_native_context=nil
      end
      object=receiver.is_a?(Hash) && receiver['ref'] && obj(receiver)
      if object && object['kind']=='ClassRef' && %w[instance_method define_method remove_method].include?(name) && !closed_guest_method('Class',name)
        owner=object['name']
        unsupported(record,ins,'method definition/reflection requires a selector and no keywords') unless (arguments.length==1 || (name=='define_method' && arguments.length==2)) && keywords.empty?
        selector=method_value_selector(arguments.first,record,ins)
        if name=='instance_method'
          return method_value_make(receiver,selector,record,ins,unbound:true,owner:owner)
        elsif name=='remove_method'
          unsupported(record,ins,'remove_method requires a directly defined guest method') unless @methods.delete(owner+'#'+selector)
          @method_visibility.delete(owner+'#'+selector)
          @method_ruby2_keywords.delete(owner+'#'+selector)
          @method_definition_tokens.delete(owner+'#'+selector)
          return receiver
        else
          supplied=arguments.length==2 ? arguments[1] : block
          closure=supplied.is_a?(Hash) && supplied['ref'] ? obj(supplied) : nil
          method_descriptor=closure && closure['kind']!='Closure' && closure['method_value']
          if closure && closure['kind']=='Closure'
            # A block passed to define_method remains lexically closed over its
            # original Env. Cloning the IREP detaches GETUPVAR/SETUPVAR from the
            # captured activation, so install the body with the original IREP
            # and retain a strict method-closure descriptor for dispatch.
            body=allocate('Closure',closure.reject{|key,_|%w[id kind].include?(key)}.merge('strict'=>true,'orphan'=>false,'method_definition'=>true))
            body_irep=closure.fetch('irep')
          elsif method_descriptor
            if method_descriptor['native'] || method_descriptor.fetch('irep',-1)<0
              unsupported(record,ins,'define_method from native Method/UnboundMethod is not supported')
            end
            method_value_receiver!(method_descriptor,receiver,record,ins)
            body_irep=method_descriptor.fetch('irep')
            body=method_descriptor['body']
            body=obj(body) if body.is_a?(Hash) && body['ref']
            unsupported(record,ins,'define_method method body has no retained closure') if method_descriptor['body'] && !body
            if body
              body=allocate('Closure',body.reject{|key,_|%w[id kind].include?(key)}.merge('strict'=>true,'orphan'=>false,'method_definition'=>true))
            end
          else
            raise initializer_exception('TypeError','wrong argument type (expected Proc)') if arguments.length==2
            unsupported(record,ins,'define_method requires a guest block')
          end
          register_guest_method(owner,selector,body_irep)
          @method_closures[owner+'#'+selector]=body if body
          @method_ruby2_keywords[owner+'#'+selector]=true if method_descriptor && method_descriptor['ruby2_keywords']
          @initializer_capture_slots=nil
          return intern_symbol(selector)
        end
      end
      if object && object['kind']=='ClassRef' && name=='singleton_method' && arguments.length==1 && keywords.empty?
        selector=method_value_selector(arguments.first,record,ins)
        owner=@classes.dig(object['name'],'singleton_class') || definition_singleton(receiver)
        core_error('NameError',"undefined singleton method `#{selector}'") unless @methods.key?(owner+'#'+selector)
        return method_value_make(receiver,selector,record,ins,owner:owner)
      end
      if object && object['kind']=='ClassRef' && name=='method' && arguments.length==1 && keywords.empty?
        selector=method_value_selector(arguments.first,record,ins)
        return method_value_make(receiver,selector,record,ins,owner:definition_singleton(receiver))
      end
      if object && object['kind']=='Instance' && name=='singleton_method' && arguments.length==1 && keywords.empty?
        selector=method_value_selector(arguments.first,record,ins)
        owner=object['singleton_class']
        core_error('NameError',"undefined singleton method `#{selector}'") unless owner
        core_error('NameError',"undefined singleton method `#{selector}'") unless @methods.key?(owner+'#'+selector)
        return method_value_make(receiver,selector,record,ins,owner:owner)
      end
      if name=='method' && arguments.length==1 && keywords.empty? && !closed_guest_method(core_class(receiver),'method')
        selector=method_value_selector(arguments.first,record,ins)
        return method_value_make(receiver,selector,record,ins)
      end
      if object && object['kind']=='ClassRef' && %w[new allocate].include?(name) && %w[Method UnboundMethod].include?(object['name'])
        core_error('NoMethodError',"undefined method `#{name}' for #{object['name']}")
      end
      if object && (value=object['method_value']) && (!(selected=closed_guest_method(object['class'],name)) || (@installed_core_methods || {}).value?(selected))
        if %w[dup clone].include?(name) && arguments.empty? && !block && keywords.empty?
          copy=method_value_allocate(value['bound'] ? 'Method' : 'UnboundMethod',value['owner'],value['selector'],value['irep'],value['receiver'])
          obj(copy)['method_value']=value.dup
          obj(copy)['frozen']=name=='clone' && !!object['frozen']
          return copy
        end
        if !value['bound'] && name=='bind' && keywords.empty? && !block
          core_arity!(arguments,1)
          actual=method_value_receiver!(value,arguments.first,record,ins)
          return method_value_allocate('Method',value['owner'],value['selector'],value['irep'],actual).tap{|m|obj(m)['method_value'].merge!(value.reject{|k,_|%w[receiver bound].include?(k)})}
        elsif !value['bound'] && name=='bind_call'
          core_arity!(arguments,1..)
          actual=method_value_receiver!(value,arguments.first,record,ins)
          return method_value_invoke(value,actual,arguments.drop(1),record,ins,block,keywords)
        elsif value['bound'] && name=='call'
          return method_value_invoke(value,value.fetch('receiver'){object['ivars'].fetch('@receiver')},arguments,record,ins,block,keywords)
        elsif value['bound'] && %w[[] ===].include?(name)
          return dispatch(receiver,'call',arguments,record,ins,block:block,keywords:keywords)
        elsif value['bound'] && %w[<< >>].include?(name) && arguments.length==1 && keywords.empty? && !block
          other=arguments.first.is_a?(Hash) && arguments.first['ref'] && obj(arguments.first)
          right=other && other['method_value']
          core_error('TypeError','argument must be a Method') unless right && right['bound']
          return initializer_method_compose(receiver,arguments.first,name,record,ins)
        elsif value['bound'] && value['selector'] && arguments.empty? && keywords.empty? && !block && %w[owner name original_name receiver arity parameters unbind super_method].include?(name)
          actual=value.fetch('receiver'){object['ivars'].fetch('@receiver')}
          return class_value(value['owner']) if name=='owner'
          return intern_symbol(value['selector']) if name=='name'
          return intern_symbol(value.fetch('original_name',value['selector'])) if name=='original_name'
          return actual if name=='receiver'
          return method_value_arity(value) if name=='arity'
          return method_value_parameters(value) if name=='parameters'
          return method_value_allocate('UnboundMethod',value['owner'],value['selector'],value['irep']).tap{|m|obj(m)['method_value'].merge!(value.reject{|k,_|k=='receiver'||k=='bound'})} if name=='unbind'
          return method_value_super(value,actual) if name=='super_method'
        elsif !value['bound'] && arguments.empty? && keywords.empty? && !block && %w[owner name original_name arity parameters super_method].include?(name)
          return class_value(value['owner']) if name=='owner'
          return intern_symbol(value['selector']) if name=='name'
          return intern_symbol(value.fetch('original_name',value['selector'])) if name=='original_name'
          return method_value_arity(value) if name=='arity'
          return method_value_parameters(value) if name=='parameters'
          return method_value_super(value,nil) if name=='super_method'
        elsif %w[== eql?].include?(name) && arguments.length==1
          other=arguments.first.is_a?(Hash) && arguments.first['ref'] && obj(arguments.first)
          right=other && other['method_value']
          return method_value_equal(value,right)
        elsif value['selector'] && arguments.empty? && keywords.empty? && !block && %w[inspect to_s].include?(name)
          return method_value_format(value)
        elsif value['bound'] && name=='to_proc' && arguments.empty? && keywords.empty? && !block
          return initializer_method_proc({'descriptor'=>receiver},record,ins)
        end
      end
      super(receiver,name,arguments,record,ins,block:block,keywords:keywords)
    ensure
      @method_value_native_context=previous_native_context
    end
    def method_value_invoke(value,actual,arguments,record,ins,block,keywords)
      if value['native']
        return method_value_native_invoke(value,actual,arguments,record,ins,block,keywords)
      elsif value['missing_proxy']
        object=core_object(actual);owner=object && object['singleton_class'] || core_class(actual)
        entry=lookup_instance_method_entry(owner,'method_missing')
        return execute_guest_method_entry(entry[0],entry[1],actual,[intern_symbol(value['selector'])]+arguments,closure:entry[2],block:block,keywords:keywords) if entry
        return dispatch(actual,'method_missing',[intern_symbol(value['selector'])]+arguments,record,ins,block:block,keywords:keywords)
      end
      execute_guest_method_entry(value['owner']+'#'+value['selector'],value['irep'],actual,arguments,closure:value['body'] || @method_closures[value['owner']+'#'+value['selector']],block:block,keywords:keywords,ruby2_keywords:value.fetch('ruby2_keywords',false))
    end
    def method_value_native_lookup?(owner,name)
      context=@method_value_native_context
      context && context[:selector]==name && context[:owners].include?(owner)
    end
    def native_method_defined_at?(owner,name)
      return true if method_value_native_lookup?(owner,name)
      super
    end
    def lookup_instance_method(owner,name)
      return nil if method_value_native_lookup?(owner,name)
      super
    end
    def lookup_instance_method_entry(owner,name)
      return nil if method_value_native_lookup?(owner,name)
      super
    end
    def method_value_native_invoke(value,actual,arguments,record,ins,block,keywords)
      previous=@method_value_native_context
      owner=method_value_native_dispatch_owner(actual)
      target=value.fetch('native_target',value['selector'])
      @method_value_native_context={receiver:actual,selector:target,owners:definition_ancestors(owner)}
      dispatch(actual,target,arguments,record,ins.merge(method_value_native_dispatch:true),block:block,keywords:keywords)
    ensure
      @method_value_native_context=previous
    end
    def initializer_native_method_proc(value,record,ins)
      arity=method_value_arity(value)
      unsupported(record,ins,'native Method#to_proc requires a fixed positional native method') if arity<0 || arity>14
      id=@rite.records.length;names=Array.new(arity)
      @rite.records << {id:id,nlocals:arity+2,nregs:arity*2+4,ilen:1,instructions:[{op:'ENTER',args:[arity<<18],pc:0}],symbols:[value['selector']],pool:[],children:[],catch_handlers:[],local_names:names}
      initializer_method_proc({'irep'=>id,'method'=>value['selector'],'receiver'=>value['receiver']},record,ins)
    end
    def initializer_method_compose(left_ref,right_ref,operator,record,ins)
      left=obj(left_ref)['method_value'] || obj(left_ref);right=obj(right_ref)['method_value'] || obj(right_ref)
      first=operator=='<<' ? right : left;second=operator=='<<' ? left : right
      if first['native'] || !first['irep']
        # Native entry metadata is not represented by an IREP. Use a
        # forwarding signature that accepts every channel; the captured
        # Method performs the authoritative native arity/keyword checks.
        source_aspec=(1<<12)|(1<<1)|1
        names=[]
      else
        source_code=@rite.records.fetch(first.fetch('irep'))
        source_aspec=source_code.fetch(:instructions).first.fetch(:args).first
        names=source_code[:local_names] || []
      end
      spec=ClosureValues::PositionalEntry.decode(source_aspec)
      pack=((spec[:required]+spec[:optional])<<11)|(spec[:rest]<<10)|(spec[:post]<<5)|((spec[:keywords]>0 || spec[:keyword_rest]>0) ? 16 : 0)
      left_slot=initializer_api_slot(record,left_ref);right_slot=initializer_api_slot(record,right_ref)
      code=@rite.records;id=code.length
      max_pos=spec[:required]+spec[:optional]+spec[:rest]+spec[:post]
      base=max_pos+2;first_reg=base+3;array_reg=first_reg+1
      body=[{'op'=>'ENTER','args'=>[source_aspec|1]},{'op'=>'ARGARY','args'=>[base,pack|(1<<30)]},
        {'op'=>'GETUPVAR','args'=>[first_reg,operator=='<<' ? right_slot : left_slot,0]},
        {'op'=>'MOVE','args'=>[array_reg,base]}]
      keyworded=spec[:keywords]>0 || spec[:keyword_rest]>0
      if keyworded
        body<<{'op'=>'MOVE','args'=>[array_reg+1,base+1]}
        body<<{'op'=>'MOVE','args'=>[array_reg+2,base+2]}
      else
        body<<{'op'=>'MOVE','args'=>[array_reg+1,base+1]}
      end
      body<<{'op'=>'SENDB','args'=>[first_reg,0,keyworded ? 255 : 15]}
      next_reg=first_reg
      body<<{'op'=>'MOVE','args'=>[next_reg+1,first_reg]}
      body<<{'op'=>'GETUPVAR','args'=>[next_reg,operator=='<<' ? left_slot : right_slot,0]}
      body<<{'op'=>'SEND','args'=>[next_reg,0,1]}
      body<<{'op'=>'RETURN','args'=>[next_reg]}
      spec[:optional].times{body.insert(1,{'op'=>'JMP','args'=>[0]})}
      record[:children]<<id
      code<<{id:id,nlocals:next_reg+2,nregs:[next_reg+4,array_reg+4].max,ilen:body.length,instructions:body.each_with_index.map{|entry,pc|entry.transform_keys(&:to_sym).merge(pc:pc)},symbols:['call'],pool:[],children:[],catch_handlers:[],local_names:names}
      record[:instructions].find{|entry|entry[:pc]==ins[:pc]}.merge!(op:'LAMBDA',args:[ins[:args][0],record[:children].length-1],proc_api_strict:first.fetch('strict',true))
      @initializer_capture_slots=nil
      initializer_closure(@initializer_frames.last,id,first.fetch('strict',true))
    end
  end
  GuestVM.prepend(GuestMethodValues)
end
