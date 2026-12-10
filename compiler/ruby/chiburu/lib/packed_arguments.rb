# frozen_string_literal: true
module ChiburuPrototype
  class WatGenerator
    def lower_runtime_proc_entries!
      return if !@runtime_proc_entry_ids || @runtime_proc_entry_ids.empty?
      targets=@runtime_proc_entry_ids.reject{|id|@ireps.fetch(id)['runtime_proc_entry']}
      return if targets.empty?
      @ireps.each do |record|
        list=instructions(record);output=[];changed=false;maximum=record['nregs']
        list.each do |ins|
          steps=[Marshal.load(Marshal.dump(ins))]
          if %w[SEND SEND0].include?(ins['op']) && symbol(record,ins['args'][1])=='call' && (closure=proc_api_static_closure(record,ins['args'][0],ins['pc'])) && targets.include?(closure['irep'])
            entry=ClosureValues::PositionalEntry.decode(instructions(@ireps.fetch(closure['irep'])).first['args'][0])
            raise Unsupported,'runtime code shared with incompatible loose Proc' unless closure['strict'] || entry[:post]==0
            loose=@runtime_proc_loose_ids&.include?(closure['irep'])
            raise Unsupported,'runtime code shared by strict and loose Proc requires distinct entry adapters' if !!loose==!!closure['strict']
            changed=true;a=ins['args'][0];copy=steps.first
            if ins['proc_argument_array_register']
              steps.unshift({'op'=>'MOVE','args'=>[a+1,ins['proc_argument_array_register']]}) unless ins['proc_argument_array_register']==a+1
            else
              count=ins['op']=='SEND0' ? 0 : ins['args'][2]
              raise Unsupported,'runtime lambda transport requires positional arguments' unless count<15
              steps.unshift({'op'=>'ARRAY2','args'=>[maximum,a+1,count]},{'op'=>'MOVE','args'=>[a+1,maximum]});maximum+=1
            end
            %w[proc_argument_array_register proc_argument_array_length runtime_proc_packed curry_extra_by_context].each{|key|copy.delete(key)}
            copy['op']='SEND';copy['args']=[a,ins['args'][1],1];copy['runtime_proc_arguments']=true
          end
          steps.each_with_index{|op,index|op['pc']=ins['pc']*1000+index;output << op}
        end
        next unless changed
        output.each{|op|op['aot_jump_target']*=1000 if op['aot_jump_target']}
        record['instructions']=output;record['nregs']=maximum;record['ilen']*=1000
        record.fetch('catch_handlers').each{|handler|%w[begin end target].each{|key|handler[key]*=1000}}
      end
      targets.each do |id|
        record=@ireps.fetch(id)
        app_lower_runtime_positional_entry!(record)
        record['runtime_proc_entry']=true
      end
    end

    def app_lower_runtime_positional_entry!(record)
      old=instructions(record);aspec=old.first['args'][0]
      spec=ClosureValues::PositionalEntry.decode(aspec)
      req,opt,rest,post=spec.values_at(:required,:optional,:rest,:post)
      keyword=spec[:keywords]>0 || spec[:keyword_rest]>0
      slots=AppKeywordEntry.decode(aspec)
      record['positional_keyword_slots']=slots.values_at(:keyword_slot,:block_slot) if keyword
      base=[record['nregs'],req+opt+rest+post+3].max
      argv=base;count=base+1;test=base+2;limit=base+3;key=base+4;block=base+5;read=base+6
      prefix=[];labels={};fixups=[]
      emit=->(op,args,meta={}){prefix << {'op'=>op,'args'=>args}.merge(meta)}
      jump=->(op,args,label){emit.call(op,args);fixups << [prefix.last,label]}
      mark=->(label){labels[label]=prefix.length}
      emit.call('ENTER',[(1<<18)|(spec[:keywords]<<2)|(spec[:keyword_rest]<<1)|spec[:block]])
      emit.call('MOVE',[argv,1]);emit.call('MOVE',[count,argv])
      length=record['symbols'].index('length') || record['symbols'].length.tap{record['symbols'] << 'length'}
      emit.call('SEND0',[count,length])
      emit.call('MOVE',[key,2]) if keyword
      emit.call('MOVE',[block,keyword ? 3 : 2]) if spec[:block]!=0
      minimum=req+post;maximum=minimum+opt
      loose=(req>0 || opt>0 || rest==0) && @runtime_proc_loose_ids&.include?(record['id'])
      record['runtime_proc_loose']=true if loose
      unless loose
        emit.call('MOVE',[test,count]);emit.call('LOADI16',[test+1,minimum]);emit.call('LT',[test]);jump.call('JMPIF',[test,0],:error)
        if rest==0
          emit.call('LOADI16',[test,maximum]);emit.call('MOVE',[test+1,count]);emit.call('LT',[test]);jump.call('JMPIF',[test,0],:error)
        end
      end
      opt.times do |supplied|
        emit.call('MOVE',[test,count]);emit.call('LOADI16',[test+1,minimum+supplied+1]);emit.call('LT',[test]);jump.call('JMPIF',[test,0],[:arm,supplied])
      end
      jump.call('JMP',[0],[:arm,opt])
      (0..opt).each do |supplied|
        mark.call([:arm,supplied])
        (req+supplied).times do |index|
          emit.call('MOVE',[read,argv]);emit.call('LOADI16',[read+1,index]);emit.call('GETIDX',[read],{'finite_argument_read'=>{'source_register'=>argv,'index'=>index,'runtime_entry'=>true,'loose'=>!!loose && index<req,'loose_scalar_argument'=>!!loose}});emit.call('MOVE',[index+1,read])
        end
        (supplied...opt).each{|index|emit.call('LOADNIL',[req+index+1])}
        if rest==1
          emit.call('ARRAY',[req+opt+1,0],{'array_runtime'=>{'source_register'=>argv,'start'=>req+opt,'suffix'=>post}})
        end
        post.times do |index|
          emit.call('MOVE',[read,argv]);emit.call('LOADI16',[read+1,(-post+index)&65535]);emit.call('GETIDX',[read],{'finite_argument_read'=>{'source_register'=>argv,'index'=>-post+index,'runtime_entry'=>true,'loose'=>!!loose}});emit.call('MOVE',[req+opt+rest+index+1,read])
        end
        emit.call('MOVE',[slots[:keyword_slot],key]) if keyword
        emit.call('MOVE',[slots[:block_slot],block]) if spec[:block]!=0
        target=opt>0 ? old.fetch(supplied+1)['pc'] : old.fetch(1)['pc']
        jump.call('JMP',[0],[:old,target])
      end
      mark.call(:error);@app_positional_error_requested=true
      expected=rest==1 ? "#{minimum}+" : minimum==maximum ? minimum.to_s : "#{minimum}..#{maximum}"
      emit.call('PROCAPIERROR',[read],{'proc_api_error'=>'wrong number of arguments','runtime_arity_error'=>{'count_register'=>count,'expected'=>expected}})
      emit.call('RETURN',[read])
      mapping={old.first['pc']=>0};result=prefix
      old.drop(1).each do |ins|
        mapping[ins['pc']]=result.length;copy=Marshal.load(Marshal.dump(ins));copy['runtime_original_target']=jump_target(ins,old[old.index(ins)+1]&.fetch('pc') || record['ilen']) if %w[JMP JMPUW JMPIF JMPNOT JMPNIL].include?(ins['op']);result << copy
      end
      mapping[record['ilen']]=result.length
      fixups.each{|ins,label|ins['aot_jump_target']=label.is_a?(Array) && label.first==:old ? mapping.fetch(label.last) : labels.fetch(label)}
      result.each_with_index{|ins,pc|ins['aot_jump_target']=mapping.fetch(ins.delete('runtime_original_target')) if ins['runtime_original_target'];ins['pc']=pc}
      record['catch_handlers'].each{|handler|%w[begin end target].each{|key|handler[key]=mapping.fetch(handler[key])}}
      record['instructions']=result;record['ilen']=result.length;record['nregs']=read+2;record['nlocals']=[record['nlocals'],3].max
      record['packed_rest_entry']={'source_aspec'=>aspec,'binding'=>'runtime positional Array'}
      app_prune_positional_entry!(record)
    end
  end
end
