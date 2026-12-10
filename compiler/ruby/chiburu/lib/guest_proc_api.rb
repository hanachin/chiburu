# frozen_string_literal: true
require_relative 'proc_metadata'
require_relative 'proc_api_builder'
module ChiburuPrototype
  module GuestProcApi
    def initialization_closure_reachable?(id,visited={})
      record=@rite.records.fetch(id)
      return true if record[:instructions].any?{|ins|%w[SEND SEND0 SSEND SSEND0].include?(ins[:op]) && %w[method to_proc curry arity parameters lambda? === yield << >>].include?(symbol(record,ins[:args][1]))}
      super(id,visited)
    end
    def dispatch(receiver,name,arguments,record,ins,block:nil,keywords:[])
      object=receiver.is_a?(Hash) && receiver.key?('ref') ? obj(receiver) : nil
      if object && object['kind']=='Closure' && %w[<< >>].include?(name) && arguments.length==1 && keywords.empty? && !closed_guest_method('Proc',name)
        other=core_object(arguments.first)
        callable=other && (%w[Closure NativeProc].include?(other['kind']) || other.dig('method_value','bound'))
        core_error('TypeError','callable argument required') unless callable || core_truth(core_send(arguments.first,'respond_to?',[intern_symbol('call')]))
        return initializer_method_compose(receiver,arguments.first,name,record,ins)
      end
      if object && object['kind']=='Closure' && %w[inspect to_s].include?(name) && arguments.empty? && keywords.empty? && !closed_guest_method('Proc','inspect')
        location=@rite.records.fetch(object['irep'])[:source_location]
        suffix=location ? " #{location[0]}:#{location[1]}" : ''
        suffix+=' (lambda)' if object['strict']
        return core_string("#<Proc:0x#{object.fetch('id').to_s(16)}#{suffix}>")
      end
      if object && object['kind']=='Closure' && %w[[] === yield].include?(name) && !closed_guest_method('Proc',name)
        unsupported(record,ins,"native Proc##{name} requires sealed Proc#call lowering") if closed_guest_method('Proc','call')
        return super(receiver,'call',arguments,record,ins,block:block,keywords:keywords)
      end
      if object && object['kind']=='Closure' && name=='to_proc' && !closed_guest_method('Proc','to_proc') && arguments.empty? && keywords.empty?
        return receiver
      end
      if object && object['kind']=='Closure' && %w[dup clone].include?(name) && arguments.empty? && keywords.empty? && !block && !closed_guest_method('Proc',name)
        copy=allocate('Closure',object.reject{|key,_|%w[id kind].include?(key)})
        if name=='clone'
          definition_copy_singleton(receiver,copy)
          obj(copy)['frozen']=true if object['frozen']
        else
          obj(copy).delete('frozen')
        end
        return copy
      end
      if object && object['kind']=='Closure' && %w[arity parameters lambda?].include?(name) && arguments.empty? && keywords.empty?
        code=@rite.records.fetch(object['irep'])
        return ProcMetadata.arity(code,object['strict']) if name=='arity'
        return object['strict'] if name=='lambda?'
        rows=ProcMetadata.parameters(code,object['strict']).map{|pair|allocate('Array','elements'=>pair.map{|value|intern_symbol(value.to_s)})}
        if name=='parameters' && @irep_ruby2_keywords.fetch(object['irep'],false) &&
            !rows.any?{|row|obj(row)['elements'].first==intern_symbol('keyrest')}
          entries=rows
          block_index=entries.index{|row|obj(row)['elements'].first==intern_symbol('block')}
          entries.insert(block_index || entries.length,allocate('Array','elements'=>[intern_symbol('keyrest'),intern_symbol('**')]))
        end
        return allocate('Array','elements'=>rows)
      end
      if object && object['kind']=='Closure' && name=='ruby2_keywords' && !closed_guest_method('Proc',name)
        core_arity!(arguments,0)
        core_error('ArgumentError','no keywords accepted') unless keywords.empty?
        code=@rite.records.fetch(object['irep'])
        spec=ProcMetadata.spec(code)
        eligible=spec[:rest].positive? && spec[:post].zero? && spec[:keywords].zero? && spec[:keyword_rest].zero?
        if eligible
          id=object.fetch('irep')
          @irep_ruby2_keywords[id]=true
          @methods.each{|key,method_id|@method_ruby2_keywords[key]=true if method_id==id}
        else
          warn('Skipping set of ruby2_keywords flag for proc (proc accepts keywords or post arguments or proc does not accept argument splat)')
        end
        return receiver
      end
      if object && object['kind']=='Instance' && name=='method' && arguments.length==1 && keywords.empty? && !closed_guest_method(object['class'],'method')
        target=arguments.first;selector=target.is_a?(Hash) && target.key?('symbol') && @intern_symbols.key(target['symbol'])
        found=selector && closed_guest_method(object['class'],selector)
        unsupported(record,ins,'method requires a known guest method') unless found
        return allocate('BoundMethodRef','receiver'=>receiver,'method'=>selector,'irep'=>found)
      end
      if object && object['kind']=='BoundMethodRef' && name=='to_proc' && arguments.empty? && keywords.empty?
        return initializer_method_proc(object,record,ins)
      end
      if object && object['kind']=='Closure' && name=='curry' && arguments.length<=1 && keywords.empty?
        spec=ProcMetadata.spec(@rite.records.fetch(object['irep']))
        unsupported(record,ins,'curry requires fixed positional source entry') unless spec.values_at(:keywords,:keyword_rest,:block).all?(&:zero?)
        minimum=spec[:required]+spec[:post];maximum=minimum+spec[:optional];forward=spec[:rest]>0 || spec[:optional]>0 || spec[:post]>0 || !object['strict']
        count=arguments.empty? || arguments.first.nil? ? minimum : arguments.first
        unsupported(record,ins,'curry arity must be Integer') unless count.is_a?(Integer)
        if object['strict'] && (count<minimum || spec[:rest]==0 && count>maximum)
          raise initializer_exception('ArgumentError',"wrong number of arguments (given #{count}, expected #{spec[:rest]>0 ? "#{minimum}+" : maximum>minimum ? "#{minimum}..#{maximum}" : minimum})")
        end
        unsupported(record,ins,'curry positional entry exceeds direct-call limit (14)') unless (0..14).cover?(count)
        return initializer_curry_proc(receiver,record,ins,count,object['strict'],forward)
      end
      super(receiver,name,arguments,record,ins,block:block,keywords:keywords)
    end
    def closed_guest_method(klass,name)
      seen={}
      while klass && !seen[klass]
        seen[klass]=true;return @methods[klass+'#'+name] if @methods.key?(klass+'#'+name)
        parent=@classes.fetch(klass)['super'];klass=@classes.find{|_,entry|entry['id']==parent}&.first
      end
      nil
    end
    def initializer_api_slot(record,value)
      frame=@initializer_frames.last
      raise Unsupported,'Proc API requires a guest activation' unless frame && frame[:id]==record[:id]
      slot=record[:nregs];record[:nregs]+=1;record[:nlocals]=record[:nregs]
      record[:local_names] ||= [];record[:local_names]<<nil while record[:local_names].length<record[:nlocals]-1
      obj(frame[:env])['cells']<<[slot,allocate('Cell','value'=>value)]
      @initializer_capture_slots=nil
      slot
    end
    def initializer_method_proc_context(record,value,ins,records=@rite.records)
      unless ins[:implicit_block_conversion]
        return {slot:initializer_api_slot(record,value),holder_id:nil,env:nil}
      end
      parent=records.fetch(record[:id])
      holder_id=records.length
      string_keys=parent.key?('id')
      children=string_keys ? parent.fetch('children') : parent.fetch(:children)
      children << holder_id
      holder=if string_keys
        {'id'=>holder_id,'nlocals'=>2,'nregs'=>3,'ilen'=>3,
          'instructions'=>[{'op'=>'ENTER','args'=>[1<<18],'pc'=>0},
            {'op'=>'LAMBDA','args'=>[2,0],'pc'=>1,'proc_api_strict'=>true},
            {'op'=>'RETURN','args'=>[2],'pc'=>2}],'symbols'=>[],
          'pool'=>[],'children'=>[],'catch_handlers'=>[],'local_names'=>[nil],
          'method_proc_capture_holder'=>true}
      else
        {id:holder_id,nlocals:2,nregs:3,ilen:3,
          instructions:[{op:'ENTER',args:[1<<18],pc:0},
            {op:'LAMBDA',args:[2,0],pc:1,proc_api_strict:true},
            {op:'RETURN',args:[2],pc:2}],symbols:[],pool:[],
          children:[],catch_handlers:[],local_names:[nil],
          method_proc_capture_holder:true}
      end
      records << holder
      @initializer_capture_slots=nil
      {slot:1,holder_id:holder_id,value:value}
    end
    def initializer_method_proc_container(record,context)
      context[:holder_id] ? @rite.records.fetch(context[:holder_id]) : record
    end
    def initializer_method_proc_closure(frame,child,strict,context)
      return initializer_closure(frame,child,strict) unless context[:holder_id]
      parent=allocate('Closure','irep'=>frame[:id],'self'=>frame[:self],
        'env'=>frame[:env],'strict'=>true,'orphan'=>false,'creation_kind'=>'block',
        'defined_super_method_entry'=>@execution_method_entries&.last,
        'defined_super_method_name'=>@execution_method_names&.last,
        'visibility_scope'=>@visibility_frames.last && ref(@visibility_frames.last.fetch('id')),
        'return_home'=>{'env'=>frame[:env],'scope_irep'=>frame[:id],'scope_kind'=>'lambda'},
        'return_guard_env'=>frame[:env],
        'break_home'=>{'state'=>'inactive','scope_irep'=>frame[:id]})
      execute_closure_initializer(context[:holder_id],frame[:self],[context[:value]],
        closure:parent,block:nil,keywords:[])
    end
    def initializer_method_proc(method,record,ins)
      if method['descriptor']
        descriptor=obj(method['descriptor']);value=descriptor.fetch('method_value')
        if value['native']
          required=method_value_arity(value);optional=0;names=Array.new(required+1)
          unsupported(record,ins,'native Method#to_proc requires fixed positional native method') unless (0..14).cover?(required)
        else
          code=@rite.records.fetch(value.fetch('irep'));spec=ProcMetadata.spec(code)
          if spec.values_at(:rest,:post,:keywords,:keyword_rest,:block).any?(&:positive?)
            return initializer_method_proc_forwarder(method,record,ins,code,spec)
          end
          required=spec[:required];optional=spec[:optional];names=code[:local_names] || Array.new(required+optional+1)
        end
        context=initializer_method_proc_context(record,method['descriptor'],ins);slot=context[:slot];maximum=required+optional;base=maximum+2
        body=[{op:'ENTER',args:[(required<<18)|(optional<<13)]}]
        (optional+1).times{body<<{op:'JMP',args:[0]}} if optional>0
        branches=[]
        (0..optional).each do |supplied|
          branches<<body.length;argc=required+supplied
          body<<{op:'GETUPVAR',args:[base,slot,0]}
          argc.times{|index|body<<{op:'MOVE',args:[base+1+index,index+1]}}
          body<<{op:argc.zero? ? 'SEND0' : 'SEND',args:argc.zero? ? [base,0] : [base,0,argc]}
          body<<{op:'RETURN',args:[base]}
        end
        branches.each_with_index{|pc,index|body[index+1][:aot_jump_target]=pc} if optional>0
        id=@rite.records.length;parent=initializer_method_proc_container(record,context)
        parent[:children]<<id
        @rite.records<<{id:id,nlocals:maximum+2,nregs:maximum*2+4,ilen:body.length,instructions:body.each_with_index.map{|entry,pc|entry.merge(pc:pc)},symbols:['call'],pool:[],children:[],catch_handlers:[],local_names:names}
        unless ins[:implicit_block_conversion]
          parent[:instructions].find{|entry|entry[:pc]==ins[:pc]}.merge!(op:'LAMBDA',args:[ins[:args][0],parent[:children].length-1],proc_api_strict:true)
        end
        @initializer_capture_slots=nil
        return initializer_method_proc_closure(@initializer_frames.last,id,true,context)
      end
      code=@rite.records.fetch(method['irep']);spec=ProcMetadata.spec(code)
      unsupported(record,ins,'Method forwarding requires fixed positional source entry') unless spec.values_at(:rest,:post,:keywords,:keyword_rest,:block).all?(&:zero?)
      argc=spec[:required];records=JSON.parse(JSON.generate(@rite.records));context=initializer_method_proc_context(record,method['receiver'],ins,records);slot=context[:slot];parent=records.fetch(record[:id]);container=context[:holder_id] ? records.fetch(context[:holder_id]) : parent;id=@rite.records.length
      receiver=obj(method['receiver']) || {'class'=>core_class(method['receiver']),'id'=>0}
      source=records.fetch(method['irep'])
      if spec[:optional]>0
        unsupported(record,ins,'optional Method forwarding currently requires root self') unless method['receiver']==@initializer_frames.last[:self]
        source=source.merge('proc_api_direct_body'=>true)
      end
      wrapper,index=ProcCurryBuilder.new(records).method_proc(container,source,receiver,slot,method['method'],method['irep'])
      unless ins[:implicit_block_conversion]
        parent['instructions'].find{|op|op['pc']==ins[:pc]}.merge!('op'=>'LAMBDA','args'=>[ins[:args][0],index])
      end
      records.each_with_index do |value,index|
        converted=JSON.parse(JSON.generate(value),symbolize_names:true)
        if index<@rite.records.length then @rite.records[index].replace(converted) else @rite.records<<converted end
      end
      id=wrapper['id']
      @initializer_capture_slots=nil
      initializer_method_proc_closure(@initializer_frames.last,id,true,context)
    end
    def initializer_method_proc_forwarder(method,record,ins,code,spec)
      descriptor=method.fetch('descriptor')
      context=initializer_method_proc_context(record,descriptor,ins);slot=context[:slot]
      aspec=code.fetch(:instructions).first.fetch(:args).first
      required,optional,rest,post=spec.values_at(:required,:optional,:rest,:post)
      has_keywords=spec[:keywords].positive? || spec[:keyword_rest].positive?
      has_block=true
      wrapper_aspec=aspec | 1 # The Proc accepts a caller block even when the source method has no &block local.
      pack=((required+optional)<<11)|(rest<<10)|(post<<5)|(has_keywords ? 16 : 0)
      max_pos=required+optional+rest+post
      base=max_pos+2;receiver=base+3;array_arg=receiver+1
      body=[{op:'ENTER',args:[wrapper_aspec]},{op:'ARGARY',args:[base,pack|(1<<30)]},
        {op:'GETUPVAR',args:[receiver,slot,0]},
        {op:'MOVE',args:[array_arg,base]}]
      keyword_arg=nil;block_arg=nil
      if has_keywords
        keyword_arg=array_arg+1;block_arg=array_arg+2
        body << {op:'MOVE',args:[keyword_arg,base+1]}
        body << {op:'MOVE',args:[block_arg,base+2]} if has_block
      elsif has_block
        block_arg=array_arg+1
        body << {op:'MOVE',args:[block_arg,base+1]}
      end
      call_args=[receiver,0,has_keywords ? 255 : 15]
      body << {op:has_block ? 'SENDB' : 'SEND',args:call_args}
      body << {op:'RETURN',args:[receiver]}
      optional.times{body.insert(1,{op:'JMP',args:[0]})}
      id=@rite.records.length;container=initializer_method_proc_container(record,context);container[:children] << id
      body.find{|entry|%w[SEND SENDB].include?(entry[:op])}[:args][1]=0
      @rite.records << {id:id,nlocals:receiver+1,nregs:array_arg+4,ilen:body.length,
        instructions:body.each_with_index.map{|entry,pc|entry.merge(pc:pc)},symbols:['call'],pool:[],children:[],catch_handlers:[],
        local_names:code[:local_names],method_proc:true,method_proc_forwarding:true,
        method_proc_source_aspec:aspec,method_proc_slot:slot}
      parent_ins=record[:instructions].find{|entry|entry[:pc]==ins[:pc]}
      unless ins[:implicit_block_conversion]
        parent_ins.merge!(op:'LAMBDA',args:[ins[:args][0],record[:children].length-1],proc_api_strict:true)
      end
      @initializer_capture_slots=nil
      initializer_method_proc_closure(@initializer_frames.last,id,true,context)
    end
    def initializer_curry_proc(receiver,record,ins,total,strict,forward=false)
      slot=initializer_api_slot(record,receiver)
      records=JSON.parse(JSON.generate(@rite.records));parent=records.fetch(record[:id])
      wrapper,index=ProcCurryBuilder.new(records).build(parent,total,slot,strict,forward)
      parent['instructions'].find{|op|op['pc']==ins[:pc]}.merge!('op'=>'LAMBDA','args'=>[ins[:args][0],index],'proc_api_strict'=>strict)
      records.each_with_index do |value,id|
        converted=JSON.parse(JSON.generate(value),symbolize_names:true)
        if id<@rite.records.length then @rite.records[id].replace(converted) else @rite.records<<converted end
      end
      @initializer_capture_slots=nil
      initializer_closure(@initializer_frames.last,wrapper['id'],strict)
    end
  end
  GuestVM.prepend(GuestProcApi)
end
