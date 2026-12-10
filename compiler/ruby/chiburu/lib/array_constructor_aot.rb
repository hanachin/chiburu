# frozen_string_literal: true
module ChiburuPrototype
  class WatGenerator
    # Lower constructors to native allocation. Conversion remains an
    # ordinary Ruby SEND, so its effects and control outcomes are not folded.
    alias_method :prepare_before_array_constructor, :prepare_instance_receivers!
    def prepare_instance_receivers!
      lower_array_constructors!
      if @array_constructor_dispatch_requested || @array_constructor_sites.any?{|site|%w[block-loop initialize-loop initialize-copy type-error method-error custom-initialize].include?(site['lowering'])}
        raise Unsupported,'native Array initializer requires an object-graph snapshot; recapture the source' unless @snapshot['schema_version']==4
        lower_array_opcodes!
        @arithmetic_profile=true
        prepare_singleton_catalog!
        @app_allocation_requested=true;@app_collection_requested=true;@app_returned_reference_requested=true
        prepare_app_instance_contexts!
        prepare_scalar_method_aliases!
      else
        prepare_before_array_constructor
      end
    end

    def array_constructor_value(record, register, pc, seen=Set.new)
      key=[record['id'],register,pc];return nil if seen.include?(key);seen=seen.dup.add(key)
      definitions=app_reaching_reference_definitions(record,register,pc)
      if definitions.uniq.length>1
        values=definitions.map{|d|d && array_constructor_value(record,d['args'][0],d['pc']+1,seen)}
        return values.first if values.all? && values.uniq.one?
        return [:integer,nil] if values.all?{|value|value && value.first==:integer}
        return [:array_integer,nil] if values.all?{|value|value && %i[array integer].include?(value.first)}
        return nil
      end
      definition=app_reference_definition(record,register,pc)
      return nil unless definition
      return [:unsupported_float,record.fetch('pool')[definition['args'][1]]['float']] if definition['op']=='LOADL' && record.fetch('pool')[definition['args'][1]].key?('float')
      return [:string,nil] if definition['op']=='STRING'
      return [:nil,nil] if definition['op']=='LOADNIL'
      return [:true,nil] if %w[LOADTRUE LOADT].include?(definition['op'])
      return [:false,nil] if %w[LOADFALSE LOADF].include?(definition['op'])
      if definition['op']=='GETUPVAR'
        owner=record;boundary=pc;slot=definition['args'][1]
        (definition['args'][2]+1).times do
          parents=@ireps.select{|r|r['children'].include?(owner['id'])};return nil unless parents.one?
          parent=parents.first
          creator=instructions(parent).find{|i|%w[BLOCK LAMBDA].include?(i['op']) && parent['children'][i['args'][1]]==owner['id']}
          boundary=creator ? creator['pc'] : parent['ilen'];owner=parent
        end
        return array_constructor_value(owner,slot,boundary)
      end
      return array_constructor_value(record,definition['args'][0],definition['pc']) if definition['array_initialize_loop']
      if %w[SEND SEND0 SENDB].include?(definition['op']) && symbol(record,definition['args'][1])=='new'
        klass=app_reference_definition(record,definition['args'][0],definition['pc'])
        return [:array,nil] if klass && klass['op']=='GETCONST' && symbol(record,klass['args'][1])=='Array'
      end
      integer=app_integer_definition(definition)
      return [:integer,integer] unless integer.nil?
      return [:array,nil] if %w[ARRAY ARRAY2].include?(definition['op'])
      if definition['op']=='GETIV'
        name=symbol(record,definition['args'][1])
        write=instructions(record).reverse.find{|i|i['pc']<definition['pc'] && i['op']=='SETIV' && symbol(record,i['args'][1])==name}
        if write && array_initializer_definition_dominates?(record,write['pc'],definition['pc']) && instructions(record).none?{|i|i['pc']>write['pc'] && i['pc']<definition['pc'] && %w[SEND SEND0 SENDB SSEND SSEND0 SSENDB BLKCALL].include?(i['op'])}
          return array_constructor_value(record,write['args'][0],write['pc'],seen)
        end
        owner_record=record
        owner=@methods.find{|_,id|id==owner_record['id']}&.first&.split('#',2)&.first
        until owner
          parents=@ireps.select{|r|r['children'].include?(owner_record['id'])};break unless parents.one?
          owner_record=parents.first;owner=@methods.find{|_,id|id==owner_record['id']}&.first&.split('#',2)&.first
        end
        values=@objects.select{|o|o['kind']=='Instance' && o['class']==owner}.map{|o|o.fetch('ivars',{})[symbol(record,definition['args'][1])]}
        return nil if values.empty?
        return [:integer,nil] if values.all?{|v|v.is_a?(Integer)}
        objects=values.map{|v|v.is_a?(Hash) && @object_by_id[v['ref']]}
        return nil unless objects.all?
        return [:array,nil] if objects.all?{|o|o['kind']=='Array'}
        classes=objects.map{|o|o['class']}.uniq
        return [:instance,classes.first] if classes.one? && objects.all?{|o|o['kind']=='Instance'}
      end
      nil
    end

    def array_constructor_return(klass,name)
      return nil if @ireps.any?{|r|instructions(r).any?{|i|i['op']=='SDEF' && symbol(r,i['args'][1])==name}}
      found=closed_instance_method_lookup(klass,name);return nil unless found
      record=@ireps.fetch(found.last)
      returns=instructions(record).select{|i|%w[RETURN RETNIL RETSELF RETTRUE RETFALSE].include?(i['op'])}
      values=returns.map do |ret|
        next [:nil,nil] if ret['op']=='RETNIL'
        next nil unless ret['op']=='RETURN'
        definitions=app_reaching_reference_definitions(record,ret['args'][0],ret['pc'])
        candidates=definitions.map do |d|
          next nil unless d
          next [:unsupported_float,nil] if d['op']=='LOADL' && record.fetch('pool')[d['args'][1]].key?('float')
          n=app_integer_definition(d)
          next [:integer,n] unless n.nil?
          next [:nil,nil] if d['op']=='LOADNIL'
          next [:array,nil] if %w[ARRAY ARRAY2].include?(d['op'])
          nil
        end
        candidates.first if !candidates.empty? && candidates.uniq.one?
      end
      values.first if !values.empty? && values.all? && values.uniq.one?
    end

    def array_constructor_return_kinds(klass,name)
      found=closed_instance_method_lookup(klass,name);return nil unless found
      record=@ireps.fetch(found.last)
      returns=instructions(record).select{|i|%w[RETURN RETNIL RETTRUE RETFALSE].include?(i['op'])}
      values=returns.flat_map do |ret|
        next [:nil] if ret['op']=='RETNIL'
        next [ret['op']=='RETTRUE' ? :true : :false] if %w[RETTRUE RETFALSE].include?(ret['op'])
        app_reaching_reference_definitions(record,ret['args'][0],ret['pc']).map do |d|
          next nil unless d
          case d['op']
          when /\ALOADI/ then :integer
          when 'STRING' then :string
          when 'LOADNIL' then :nil
          when 'LOADTRUE','LOADT' then :true
          when 'LOADFALSE','LOADF' then :false
          when 'ARRAY','ARRAY2' then :array
          when 'LOADL' then record.fetch('pool')[d['args'][1]].key?('float_bits') ? :unsupported_float : :integer
          end
        end
      end
      values.uniq if !values.empty? && values.all?
    end

    def lower_array_constructors!
      return if @array_constructor_lowered
      @array_constructor_lowered=true;@array_constructor_sites=[]
      reachable=Set.new;queue=[@methods.fetch('App#call')]
      while (id=queue.shift)
        next unless reachable.add?(id)
        record=@ireps.fetch(id)
        queue.concat(record.fetch('children',[]))
        instructions(record).each do |call|
          next unless %w[SEND SEND0 SSEND SSEND0 SENDB SSENDB].include?(call['op'])
          name=symbol(record,call['args'][1])
          names=[name]
          if name=='new'
            origin=app_reference_definition(record,call['args'][0],call['pc'])
            klass=origin && origin['op']=='GETCONST' && symbol(record,origin['args'][1])
            queue << @methods["#{klass}#initialize"] if klass && @methods["#{klass}#initialize"]
            names+=%w[to_int to_ary] if klass=='Array'
          end
          @methods.each{|key,target|queue << target if names.include?(key.split('#',2).last)}
        end
      end
      @ireps.each do |record|
        next unless reachable.include?(record['id'])
        old=instructions(record);expanded=[];entries={};jumps={};temp=record['nregs'];maximum=temp
        old.each_with_index do |ins,index|
          entries[ins['pc']]=expanded.length;steps=[]
          a,b,c=ins['args'];op=ins['op']
          name=%w[SEND SEND0 SENDB].include?(op) && symbol(record,b)
          offset=1
          if %w[SEND SENDB].include?(op) && %w[send __send__].include?(name) && c>=1
            method_arg=app_reference_definition(record,a+1,ins['pc'])
            if method_arg && method_arg['op']=='LOADSYM' && symbol(record,method_arg['args'][1])=='initialize'
              name='initialize';offset=2;c-=1
            end
          end
          initializing=name=='initialize' && offset==2 && (target_shape=array_constructor_value(record,a,ins['pc'])) && target_shape.first==:array
          if initializing && closed_instance_method_lookup('Array',symbol(record,b))
            @array_constructor_dispatch_requested=true;initializing=false
          end
          source=%w[SEND SEND0 SENDB].include?(op) && symbol(record,b)=='new' && app_reference_definition(record,a,ins['pc'])
          if initializing && [0,1,2].include?(c) || (source && source['op']=='GETCONST' && symbol(record,source['args'][1])=='Array' && %w[SEND SENDB].include?(op) && [0,1,2].include?(c))
            if (overridden=closed_instance_method_lookup('Array','initialize'))
              body=@ireps.fetch(overridden.last)
              if !initializing && instructions(body).none?{|i|%w[SEND SEND0 SENDB SSEND SSEND0 SSENDB BLKCALL BLKPUSH BLOCK LAMBDA SUPER ARGARY].include?(i['op'])} && proc_entry_spec(body)[:block]==0
                if op=='SENDB'
                  ignored=app_reference_definition(record,a+c+offset,ins['pc'])
                  raise Unsupported,'custom Array initializer needs literal block proof' unless ignored && ignored['op']=='BLOCK'
                  expanded.find{|i|i['op']=='BLOCK' && i['args']==ignored['args']}.tap{|i|raise Unsupported,'custom Array initializer block creation missing' unless i;i['op']='LOADNIL';i['args']=[i['args'][0]]}
                end
                steps<<{'op'=>'ARRAY','args'=>[a,0]}
                method=record['symbols'].index('initialize') || record['symbols'].length.tap{record['symbols']<<'initialize'}
                copy=temp;maximum=[maximum,copy+1].max
                steps<<{'op'=>'MOVE','args'=>[copy,a]}
                steps<<{'op'=>'SEND','args'=>[a,method,c]}
                steps<<{'op'=>'MOVE','args'=>[a,copy]}
                @array_constructor_sites<<{'irep'=>record['id'],'source_pc'=>ins['pc'],'argument_count'=>c,'shape'=>[:array,nil],'lowering'=>'custom-initialize','conversion'=>'ordinary Ruby initializer dispatch; no VM fallback'}
                start=expanded.length;expanded.concat(steps);next
              end
              raise Unsupported,'redefined Array#initialize requires constructor dispatch'
            end
            raise Unsupported,'Array initializer reflective dispatch is overridden' if initializing && closed_instance_method_lookup('Array',symbol(record,b))
            shape=c==0 ? [:integer,0] : array_constructor_value(record,a+offset,ins['pc']);cursor=temp
            emit=lambda{|name,args|steps<<{'op'=>name,'args'=>args}}
            conversion_error=nil
            block=nil
            if op=='SENDB'
              block=cursor;cursor+=1;emit.call('MOVE',[block,a+c+offset])
              block_shape=array_constructor_value(record,a+c+offset,ins['pc'])
              block_error=nil;converted=false
              if block_shape && block_shape.first==:instance && closed_instance_method_lookup(block_shape.last,'to_proc')
                sym=record['symbols'].index('to_proc') || record['symbols'].length.tap{record['symbols']<<'to_proc'}
                emit.call('SEND0',[block,sym]);converted=true
                kinds=array_constructor_return_kinds(block_shape.last,'to_proc')
                if kinds && kinds.one?
                  given={nil:'NilClass',integer:'Integer',string:'String',array:'Array',true:'TrueClass',false:'FalseClass',unsupported_float:'Float'}[kinds.first]
                  block_error="can't convert #{block_shape.last} to Proc (#{block_shape.last}#to_proc gives #{given})" if given
                end
              elsif block_shape && (given={integer:'Integer',string:'String',array:'Array',true:'TrueClass',false:'FalseClass',unsupported_float:'Float',instance:block_shape.last}[block_shape.first])
                raise Unsupported,'block conversion lookup requires ordinary dynamic dispatch' if %w[to_proc method_missing respond_to_missing? respond_to?].any?{|method|closed_instance_method_lookup(given,method)}
                block_error="no implicit conversion of #{given} into Proc"
              end
              if block_error
                emit.call('APPSPLATERROR',[block]);steps.last['array_type_error']=block_error
              else
                emit.call('MOVE',[block,block]);steps.last['array_block_argument']=block;steps.last['array_block_converted']=converted
              end
            end
            target=nil
            if initializing
              target=cursor;cursor+=1;emit.call('MOVE',[target,a])
              guard=cursor;cursor+=2;array_initialize_guard_steps!(steps,target,guard,guard+1)
            end
            arg=cursor;cursor+=1;emit.call(c==0 ? 'LOADI_0' : 'MOVE',c==0 ? [arg] : [arg,a+offset])
            array_copy_exit=nil
            copy_or_continue=lambda do |source_register|
              raise Unsupported,'mixed Array conversion currently requires Array.new with one argument' unless !initializing && c==1
              test=cursor;cursor+=1
              emit.call('APPCLASSIS',[test,source_register,0]);steps.last.merge!('splat_class'=>'Array','class_name'=>'Array')
              emit.call('JMPNOT',[test,0]);fallback=steps.last;fallback['splat_class_test']={'class'=>'Array','receiver'=>source_register}
              emit.call('MOVE',[a,source_register]);steps.last['array_constructor_copy_check']=true
              emit.call('ARYSPLAT',[a]);emit.call('JMP',[0]);array_copy_exit=steps.last
              fallback['constructor_jump']=steps.length
            end
            if shape && shape.first==:array_integer
              copy_or_continue.call(arg);shape=[:integer,nil]
            end
            if shape && shape.first==:instance
              klass=shape.last
              dynamic_lookup=%w[method_missing respond_to_missing? respond_to?].any?{|method|closed_instance_method_lookup(klass,method)}
              if dynamic_lookup && ((c==1 && !closed_instance_method_lookup(klass,'to_ary')) || !closed_instance_method_lookup(klass,'to_int'))
                raise Unsupported,'implicit Array conversion needs a closed method lookup; dynamic missing-method dispatch is uncomputed'
              end
              if c==1 && closed_instance_method_lookup(klass,'to_ary')
                result=array_constructor_return(klass,'to_ary')
                kinds=array_constructor_return_kinds(klass,'to_ary')
                mixed=result.nil? && kinds && kinds.sort==%i[array nil].sort
                raise Unsupported,'Array.new to_ary result requires a finite AOT shape proof' unless result || mixed
                call=cursor;cursor+=1;emit.call('MOVE',[call,arg])
                sym=record['symbols'].index('to_ary') || record['symbols'].length.tap{record['symbols']<<'to_ary'}
                emit.call('SEND0',[call,sym])
                if mixed
                  copy_or_continue.call(call)
                elsif result.first==:array
                  emit.call('MOVE',[arg,call]);shape=result
                elsif result.first!=:nil
                  raise Unsupported,'Array.new invalid to_ary result requires TypeError lowering'
                end
              end
              if shape.first==:instance
                result=array_constructor_return(klass,'to_int')
                kinds=array_constructor_return_kinds(klass,'to_int')
                if !closed_instance_method_lookup(klass,'to_int')
                  conversion_error="no implicit conversion of #{klass} into Integer"
                else
                  if kinds && kinds.one? && kinds.first!=:integer
                    given={nil:'NilClass',unsupported_float:'Float',string:'String',array:'Array',true:'TrueClass',false:'FalseClass'}.fetch(kinds.first)
                    conversion_error="can't convert #{klass} to Integer (#{klass}#to_int gives #{given})"
                  elsif result && result.first!=:integer
                    raise Unsupported,'Array.new to_int result is not Integer'
                  end
                  result=[:integer,nil] unless result
                  call=cursor;cursor+=1;emit.call('MOVE',[call,arg])
                  sym=record['symbols'].index('to_int') || record['symbols'].length.tap{record['symbols']<<'to_int'}
                  emit.call('SEND0',[call,sym]);emit.call('MOVE',[arg,call]);shape=result
                  if kinds && kinds.include?(:integer) && kinds.any?{|kind|kind!=:integer}
                    test=cursor;cursor+=1
                    emit.call('APPCLASSIS',[test,arg,0]);steps.last.merge!('splat_class'=>'Integer','class_name'=>'Integer')
                    emit.call('JMPIF',[test,0]);ok=steps.last;ok['splat_class_test']={'class'=>'Integer','receiver'=>arg}
                    bad=kinds-[:integer]
                    bad.each_with_index do |kind,index|
                      given={nil:'NilClass',unsupported_float:'Float',string:'String',array:'Array',true:'TrueClass',false:'FalseClass'}.fetch(kind)
                      skip=nil
                      if index<bad.length-1
                        emit.call('APPCLASSIS',[test,arg,0]);steps.last.merge!('splat_class'=>given,'class_name'=>given)
                        emit.call('JMPNOT',[test,0]);skip=steps.last;skip['splat_class_test']={'class'=>given,'receiver'=>arg}
                      end
                      emit.call('APPSPLATERROR',[test]);steps.last['array_type_error']="can't convert #{klass} to Integer (#{klass}#to_int gives #{given})"
                      skip['constructor_jump']=steps.length if skip
                    end
                    ok['constructor_jump']=steps.length;shape=[:integer,nil]
                  end
                end
              end
            end
            if shape && shape.first==:unsupported_float && !conversion_error
              n=shape.last
              raise Unsupported,'Float size requires a finite int61 conversion proof' unless n && n.finite? && n.to_i>=-(2**60) && n.to_i<2**60 && !closed_instance_method_lookup('Float','to_int') && !(c==1 && %w[to_ary method_missing respond_to_missing? respond_to?].any?{|method|closed_instance_method_lookup('Float',method)})
              emit.call('APPFLOATTOINT',[arg,arg]);shape=[:integer,n.to_i]
            end
            if shape && %i[string nil true false].include?(shape.first)
              klass={string:'String',nil:'nil',true:'true',false:'false'}[shape.first]
              owner={string:'String',nil:'NilClass',true:'TrueClass',false:'FalseClass'}[shape.first]
              raise Unsupported,'scalar conversion override requires conversion dispatch' if %w[to_int method_missing respond_to_missing? respond_to?].any?{|method|closed_instance_method_lookup(owner,method)} || (c==1 && closed_instance_method_lookup(owner,'to_ary'))
              conversion_error ||= "no implicit conversion of #{klass} into Integer"
            end
            wrapped_block=nil
            if block && !conversion_error && (!shape || shape.first==:integer) && shape&.last!=0
              origin=app_reference_definition(record,a+c+offset,ins['pc'])
              unless origin && origin['op']=='BLOCK'
                saved=cursor;cursor+=1;emit.call('MOVE',[saved,block]);record['nlocals']=[record['nlocals'],saved+1].max
                saved_fill=cursor;cursor+=1;emit.call(c==2 ? 'MOVE' : 'LOADNIL',c==2 ? [saved_fill,a+offset+1] : [saved_fill]);record['nlocals']=[record['nlocals'],saved_fill+1].max
                child=@ireps.length
                @ireps<<{'id'=>child,'array_proc_forwarder'=>true,'nlocals'=>3,'nregs'=>4,'rlen'=>0,'clen'=>0,'ilen'=>10,'instructions'=>[
                  {'op'=>'ENTER','args'=>[262144],'pc'=>0},{'op'=>'GETUPVAR','args'=>[2,saved,0],'pc'=>1},
                  {'op'=>'APPCLASSIS','args'=>[3,2,0],'pc'=>2,'splat_class'=>'NilClass','class_name'=>'NilClass'},
                  {'op'=>'JMPNOT','args'=>[3,2],'pc'=>3,'aot_jump_target'=>6,'splat_class_test'=>{'class'=>'NilClass','receiver'=>2}},
                  {'op'=>'GETUPVAR','args'=>[2,saved_fill,0],'pc'=>4},{'op'=>'RETURN','args'=>[2],'pc'=>5},
                  {'op'=>'MOVE','args'=>[3,1],'pc'=>6},{'op'=>'SEND','args'=>[2,0,1],'pc'=>7},{'op'=>'RETURN','args'=>[2],'pc'=>8}],
                  'catch_handlers'=>[],'pool'=>[],'symbols'=>['call'],'children'=>[]}
                nil_guard=!converted
                nil_guard=false if origin && origin['op']=='LAMBDA'
                if !converted && origin && origin['op']=='GETIV'
                  field=symbol(record,origin['args'][1]);value=@app.fetch('ivars',{})[field]
                  object=value.is_a?(Hash) && @object_by_id[value['ref']]
                  if object && object['kind']=='Closure'
                    nil_guard=@ireps.any? do |writer|
                      next false if writer['id']==@snapshot.fetch('methods')['App#initialize']
                      instructions(writer).any?{|write|write['op']=='SETIV' && symbol(writer,write['args'][1])==field}
                    end
                  end
                end
                unless nil_guard
                  @ireps.last['array_proc_forwarder']=false;@ireps.last['ilen']=5
                  @ireps.last['instructions']=[{'op'=>'ENTER','args'=>[262144],'pc'=>0},{'op'=>'GETUPVAR','args'=>[2,saved,0],'pc'=>1},{'op'=>'MOVE','args'=>[3,1],'pc'=>2},{'op'=>'SEND','args'=>[2,0,1],'pc'=>3},{'op'=>'RETURN','args'=>[2],'pc'=>4}]
                end
                record['children']<<child;wrapped_block={'op'=>'BLOCK','args'=>[block,record['children'].length-1]}
                emit.call('BLOCK',wrapped_block['args'])
              end
            end
            if conversion_error
              if op=='SENDB'
                ignored=app_reference_definition(record,a+c+offset,ins['pc'])
                if ignored && ignored['op']=='BLOCK'
                  expanded.find{|i|i['op']=='BLOCK' && i['args']==ignored['args']}.tap{|i|raise Unsupported,'ignored error block creation missing' unless i;i['op']='LOADNIL';i['args']=[i['args'][0]]}
                end
              end
              error=cursor;cursor+=1;emit.call('APPSPLATERROR',[error]);steps.last['array_type_error']=conversion_error
            elsif shape && shape.first==:array && c==1
              if op=='SENDB'
                ignored=app_reference_definition(record,a+c+offset,ins['pc'])
                if ignored && ignored['op']=='BLOCK'
                  expanded.find{|i|i['op']=='BLOCK' && i['args']==ignored['args']}.tap{|i|raise Unsupported,'ignored block creation missing' unless i; i['op']='LOADNIL';i['args']=[i['args'][0]]}
                end
              end
              if initializing
                guard=cursor;cursor+=2;array_initialize_guard_steps!(steps,target,guard,guard+1)
                emit.call('MOVE',[a,target]);steps.last['array_initialize_copy']={'source_register'=>arg,'target_register'=>target}
              else
                emit.call('MOVE',[a,arg]);steps.last['array_constructor_copy_check']=true;emit.call('ARYSPLAT',[a])
              end
            elsif !shape || shape.first==:integer
              fill=cursor;cursor+=1
              emit.call(c==2 ? 'MOVE' : 'LOADNIL',c==2 ? [fill,a+offset+1] : [fill])
              test=cursor;cursor+=2;error=cursor;cursor+=1
              [[0,'LT'],[131000,'GT']].each do |limit,comparison|
                emit.call('MOVE',[test,arg]);emit.call('LOADI32',[test+1,limit>>16,limit & 65535]);emit.call(comparison,[test])
                emit.call('JMPNOT',[test,0]);branch=steps.last
                emit.call('APPSPLATERROR',[error]);steps.last['array_size_error']=limit==0 ? 'negative array size' : 'array size too big'
                branch['constructor_jump']=steps.length
              end
              if initializing && op=='SENDB' && app_reference_definition(record,a+c+offset,ins['pc'])&.fetch('op')!='BLOCK'
                nil_test=cursor;cursor+=1
                emit.call('APPCLASSIS',[nil_test,wrapped_block ? saved : block,0]);steps.last.merge!('splat_class'=>'NilClass','class_name'=>'NilClass')
                emit.call('JMPNOT',[nil_test,0]);not_nil=steps.last;not_nil['splat_class_test']={'class'=>'NilClass','receiver'=>wrapped_block ? saved : block}
                emit.call('MOVE',[nil_test,target]);steps.last['array_initialize_zero_clear']=true
                not_nil['constructor_jump']=steps.length
              end
              zero_block=block && shape && shape.first==:integer && shape.last==0
              if zero_block
                ignored=app_reference_definition(record,a+c+offset,ins['pc'])
                if ignored && ignored['op']=='BLOCK'
                  expanded.find{|i|i['op']=='BLOCK' && i['args']==ignored['args']}.tap{|i|raise Unsupported,'zero block creation missing' unless i;i['op']='LOADNIL';i['args']=[i['args'][0]]}
                end
                if initializing
                  emit.call('MOVE',[a,target]);steps.last['array_initialize_zero_clear']=true if c==0
                else
                  emit.call('ARRAY',[a,0])
                end
              end
              if initializing && !block
                block=cursor;cursor+=1
                record['nlocals']=[record['nlocals'],fill+1].max
                child=@ireps.length
                @ireps<<{'id'=>child,'nlocals'=>3,'nregs'=>4,'rlen'=>0,'clen'=>0,'ilen'=>3,'instructions'=>[{'op'=>'ENTER','args'=>[262144],'pc'=>0},{'op'=>'GETUPVAR','args'=>[2,fill,0],'pc'=>1},{'op'=>'RETURN','args'=>[2],'pc'=>2}],'catch_handlers'=>[],'pool'=>[],'symbols'=>[],'children'=>[]}
                record['children']<<child
                emit.call('BLOCK',[block,record['children'].length-1])
              end
              if block && !zero_block
                if initializing
                  guard=cursor;cursor+=2;array_initialize_guard_steps!(steps,target,guard,guard+1)
                  record['nlocals']=[record['nlocals'],target+1].max
                  block_definition=wrapped_block || (op=='SENDB' ? app_reference_definition(record,a+c+offset,ins['pc']) : {'args'=>[block,record['children'].length-1]})
                  raise Unsupported,'Array initializer requires a direct block' unless block_definition && (op!='SENDB' || block_definition['op']=='BLOCK')
                  array_initialize_guard_returns!(@ireps.fetch(record['children'].fetch(block_definition['args'][1])),target) if op=='SENDB'
                end
                if initializing
                  emit.call('MOVE',[a,target])
                else
                  emit.call('ARRAY',[a,0]);steps.last['array_initialize_target']=true
                end
                each=record['symbols'].index('each') || record['symbols'].length.tap{record['symbols']<<'each'}
                emit.call('MOVE',[a+1,block])
                zero_branch=nil
                if op=='SENDB' && (!shape || shape.last.nil?)
                  emit.call('MOVE',[test,arg]);emit.call('LOADI_0',[test+1]);emit.call('EQ',[test]);emit.call('JMPIF',[test,0]);zero_branch=steps.last
                end
                emit.call('SENDB',[a,each,0])
                steps.last['array_initialize_loop']={'count_register'=>arg,'clear_zero'=>(initializing && (op!='SENDB' || c==0)),'constructor'=>!initializing}
                steps.last['array_initialize_loop']['fill_register']=fill if initializing && op!='SENDB'
                zero_branch['constructor_jump']=steps.length if zero_branch
              elsif !zero_block
                emit.call('ARRAY',[a,0]);steps.last['array_dynamic_fill']={'count_register'=>arg,'fill_register'=>fill}
              end
              shape=[:integer,shape && shape.last]
            else
              raise Unsupported,'Array.new argument conversion is not yet accepted by AOT'
            end
            array_copy_exit['constructor_jump']=steps.length if array_copy_exit
            raise Unsupported,'Array.new finite expansion exceeds register ABI' if cursor>255
            maximum=[maximum,cursor].max
            @array_constructor_sites<<{'irep'=>record['id'],'source_pc'=>ins['pc'],'argument_count'=>c,'shape'=>shape,'lowering'=>(conversion_error ? 'type-error' : (shape.first==:array ? (initializing ? 'initialize-copy' : 'copy') : (initializing ? 'initialize-loop' : (block ? 'block-loop' : 'dynamic-fill')))),'conversion'=>'ordinary Ruby SEND; no VM fallback'}
          elsif op=='SSENDB' && c<16 && (block_shape=array_constructor_value(record,a+c+1,ins['pc'])) && block_shape.first==:instance && closed_instance_method_lookup(block_shape.last,'to_proc')
            sym=record['symbols'].index('to_proc') || record['symbols'].length.tap{record['symbols']<<'to_proc'}
            steps=[{'op'=>'MOVE','args'=>[temp,a+c+1]},{'op'=>'SEND0','args'=>[temp,sym]},{'op'=>'MOVE','args'=>[a+c+1,temp]},Marshal.load(Marshal.dump(ins))]
            maximum=[maximum,temp+1].max
            @array_constructor_dispatch_requested=true
            @array_constructor_sites<<{'irep'=>record['id'],'source_pc'=>ins['pc'],'lowering'=>'block-conversion','conversion'=>'ordinary to_proc SEND for method block argument'}
          elsif name=='initialize' && offset==1 && array_constructor_value(record,a,ins['pc'])&.first==:array && %w[initialize method_missing].none?{|method|closed_instance_method_lookup('Array',method)}
            steps=[{'op'=>'APPSPLATERROR','args'=>[a],'array_size_error'=>"private method 'initialize' called for an instance of Array",'array_error_class'=>'NoMethodError'}]
            @array_constructor_sites<<{'irep'=>record['id'],'source_pc'=>ins['pc'],'lowering'=>'method-error','conversion'=>'sealed private Array#initialize'}
          elsif name=='length' && (op=='SEND0' || c==0) && (origin=app_reference_definition(record,a,ins['pc'])) && %w[GETIDX GETIDX0].include?(origin['op']) && %w[Integer NilClass].none?{|klass|%w[length method_missing].any?{|method|closed_instance_method_lookup(klass,method)}}
            test=temp;maximum=[maximum,test+1].max
            %w[Integer NilClass].each do |klass|
              steps<<{'op'=>'APPCLASSIS','args'=>[test,a,0],'splat_class'=>klass,'class_name'=>klass}
              steps<<{'op'=>'JMPNOT','args'=>[test,0],'splat_class_test'=>{'class'=>klass,'receiver'=>a}}
              skip=steps.last
              message=klass=='Integer' ? "undefined method 'length' for an instance of Integer" : "undefined method 'length' for nil"
              steps<<{'op'=>'APPSPLATERROR','args'=>[test],'array_size_error'=>message,'array_error_class'=>'NoMethodError'}
              skip['constructor_jump']=steps.length
            end
            steps<<Marshal.load(Marshal.dump(ins))
            @array_constructor_sites<<{'irep'=>record['id'],'source_pc'=>ins['pc'],'lowering'=>'method-error','conversion'=>'sealed Integer/NilClass missing length lookup'}
          else
            steps=[Marshal.load(Marshal.dump(ins))]
          end
          start=expanded.length
          steps.each{|s|s['constructor_target']=start+s.delete('constructor_jump') if s.key?('constructor_jump');expanded<<s}
          if %w[JMP JMPUW JMPIF JMPNOT JMPNIL].include?(op)
            following=old[index+1]&.fetch('pc') || record['ilen']
            jumps[steps.last.object_id]=jump_target(ins,following)
          end
        end
        next unless @array_constructor_sites.any?{|s|s['irep']==record['id']}
        entries[record['ilen']]=expanded.length
        expanded.each_with_index do |ins,index|
          ins['pc']=index
          if ins.key?('constructor_target')
            target=ins.delete('constructor_target');operand=ins['op']=='JMP' ? 0 : 1;ins['args'][operand]=target-index-1;ins['aot_jump_target']=target
          end
          if jumps.key?(ins.object_id)
            destination=entries.fetch(jumps[ins.object_id]);operand=%w[JMP JMPUW].include?(ins['op']) ? 0 : 1
            ins['args'][operand]=destination-index-1;ins['aot_jump_target']=destination
          end
        end
        record.fetch('catch_handlers',[]).each{|h|%w[begin end target].each{|k|h[k]=entries.fetch(h[k])}}
        record['instructions']=expanded;record['ilen']=expanded.length;record['nregs']=maximum
      end
      if @array_constructor_sites.any?{|site|%w[dynamic-fill block-loop initialize-loop initialize-copy type-error method-error].include?(site['lowering'])}
        { 'Exception'=>['Object',69], 'StandardError'=>['Exception',65], 'ArgumentError'=>['StandardError',66] }.each do |name,(parent,id)|
          next if @snapshot['classes'].key?(name)
          raise Unsupported,'array error class ID collision' if @snapshot['classes'].values.any?{|meta|meta['id']==id}
          @snapshot['classes'][name]={'id'=>id,'super'=>@snapshot['classes'].fetch(parent)['id'],'builtin'=>true}
        end
      end
      if @ireps.any?{|record|instructions(record).any?{|ins|ins['array_error_class']=='NoMethodError'}}
        {'NameError'=>'StandardError','NoMethodError'=>'NameError'}.each do |name,parent|
          @snapshot['classes'][name] ||= {'id'=>@snapshot['classes'].values.map{|m|m['id']}.max+1,'super'=>@snapshot['classes'].fetch(parent)['id'],'builtin'=>true}
        end
      end
      if @ireps.any?{|record|instructions(record).any?{|ins|ins['array_type_error']}}
        @snapshot['classes']['TypeError'] ||= {'id'=>@snapshot['classes'].values.map{|m|m['id']}.max+1,'super'=>@snapshot['classes'].fetch('StandardError')['id'],'builtin'=>true}
      end
      if @array_constructor_sites.any?{|site|%w[initialize-loop initialize-copy].include?(site['lowering'])}
        @snapshot['classes']['FrozenError'] ||= {'id'=>@snapshot['classes'].values.map{|m|m['id']}.max+1,'super'=>@snapshot['classes'].fetch('RuntimeError')['id'],'builtin'=>true}
      end
      @app_reference_reaching_cache={}
      @snapshot['ireps']=Marshal.load(Marshal.dump(@ireps)) unless @array_constructor_sites.empty?
    end

    alias_method :generate_before_array_constructor, :generate
    def generate
      wat=generate_before_array_constructor
      @manifest['array_constructor_aot']={'sites'=>@array_constructor_sites,'scope'=>'Array.new and Array#initialize via send/__send__; runtime Integer size, direct block and Ruby conversions in AOT'} unless @array_constructor_sites.empty?
      wat
    end
  end
end
