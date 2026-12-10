# frozen_string_literal: true
module ChiburuPrototype
  class WatGenerator
    # Specialize only allocation-bearing call paths. The existing Fact solver
    # then sees distinct parameter, return and allocation locations. Runtime
    # objects still have their actual pointers; no source method is renamed.
    def initialize_app_call_contexts!(originals)
      @app_context_originals=originals
      @app_context_targets={};@app_context_clones=[];@app_positional_contexts={}
      @app_factory_ids=Set.new
      @snapshot.fetch('methods').each do |method,id|
        next if method.split('#',2).last.start_with?('__chiburu_internal_base64_')
        record=originals.fetch(id)
        @app_factory_ids << id if instructions(record).any? do |ins|
          %w[ARRAY ARRAY2 HASH].include?(ins['op']) ||
            (%w[SEND SEND0].include?(ins['op']) && symbol(record,ins['args'][1])=='new' &&
              (source=app_reference_definition(record,ins['args'][0],ins['pc'])) && source['op']=='GETCONST' &&
              (klass=@snapshot.fetch('classes')[symbol(record,source['args'][1])]) && !klass['builtin'])
        end
      end
      loop do
        prior=@app_factory_ids.dup
        @snapshot.fetch('methods').each do |method,id|
          next if method.split('#',2).last.start_with?('__chiburu_internal_base64_')
          owner=method.split('#',2).first;record=originals.fetch(id)
          @app_factory_ids << id if instructions(record).any? do |ins|
            next false unless %w[SEND SEND0 SSEND SSEND0].include?(ins['op'])
            name=symbol(record,ins['args'][1])
            target=instance_method_lookup(owner,name)&.last
            target && @app_factory_ids.include?(target)
          end
        end
        break if prior==@app_factory_ids
      end
    end

    def app_context_target(record,ins,target,name)
      return [target['class'],target['singleton_target_irep']] if target['singleton_target_irep']
      found=instance_method_lookup(target['class'],name)
      return nil unless found
      owner,source_id=found
      return found unless @app_factory_ids.include?(source_id) || (name=='initialize' && target['allocation_site'])
      ancestry=record.fetch('allocation_context',[])
      # Recursive paths retain the shared, weak allocation abstraction rather
      # than creating an unbounded family of supposedly fresh instances.
      return found if ancestry.include?(source_id)
      key=[record['id'],ins['pc'],source_id]
      id=@app_context_targets[key] ||= begin
        raise Unsupported,'allocation call context budget exceeded' if @app_context_clones.length>=256
        source=@app_context_originals.fetch(source_id)
        # Captured lexical/control owners require a separate specialization
        # proof; keep their existing conservative analysis for now.
        if !source.fetch('children').empty? || instructions(source).any?{|i|%w[BLOCK LAMBDA GETUPVAR SETUPVAR].include?(i['op'])}
          source_id
        else
          clone=Marshal.load(Marshal.dump(source));new_id=@ireps.length
          clone['id']=new_id;clone['allocation_context']=ancestry+[source_id]
          clone['context_origin_irep']=source_id;clone['context_method']=name
          @app_context_originals << clone
          @snapshot.fetch('ireps') << clone
          @snapshot.fetch('ireps').first.fetch('children') << new_id
          @ireps << Marshal.load(Marshal.dump(clone))
          @app_context_clones << {'irep'=>new_id,'source_irep'=>source_id,'caller_irep'=>record['id'],'pc'=>ins['pc'],'method'=>name}
          new_id
        end
      end
      [owner,id]
    end
    alias_method :context_target_before_positional_entry, :app_context_target
    def app_context_target(record,ins,target,name)
      found=context_target_before_positional_entry(record,ins,target,name)
      return found unless found
      owner,source_id=found;source=@app_context_originals.fetch(source_id)
      if ins['packed_rest_call']
        original=source['context_origin_irep'] || source_id
        spec=ClosureValues::PositionalEntry.decode(instructions(source).first['args'][0])
        @app_packed_rest_contexts ||= {}
        target=@app_packed_rest_contexts[original] ||= begin
          raise Unsupported,'packed rest call context budget exceeded' if @app_context_clones.length>=256
          clone=app_clone_positional_record!(source)
          clone['context_origin_irep']=original;clone['context_method']=name
          if spec[:rest]==1 && spec.values_at(:required,:optional,:post,:keyword_rest).all?(&:zero?)
          instructions(clone).first['args'][0]=(1<<18)|(spec[:keywords]<<2)|spec[:block]
          clone['packed_rest_entry']={'source_aspec'=>instructions(source).first['args'][0],'binding'=>'owned argument Array'}
          else
            app_lower_runtime_positional_entry!(clone)
          end
          @ireps[clone['id']]=Marshal.load(Marshal.dump(clone))
          @snapshot['ireps'].first['children'] << clone['id']
          @app_context_clones << {'irep'=>clone['id'],'source_irep'=>original,'caller_irep'=>record['id'],'pc'=>ins['pc'],'method'=>name,'packed_rest'=>true}
          clone['id']
        end
        return [owner,target]
      end
      spec=ClosureValues::PositionalEntry.decode(instructions(source).first['args'][0])

      call=%w[SEND0 SSEND0].include?(ins['op']) ? {positional_count:0,keyword_count:0} : AppKeywordEntry.decode_call(ins['args'][2])
      return found if call[:keyword_count]==15 || (call[:keyword_count]!=0 && spec[:keywords]==0 && spec[:keyword_rest]==0)
      rest_keys=nil
      if spec[:keyword_rest]>0 && !ins['dynamic_keyword_register']
        return found if spec[:keywords]>0
        rest_keys=call[:keyword_count].times.map do |index|
          key=app_reference_definition(record,ins['args'][0]+call[:positional_count]+1+index*2,ins['pc'])
          return found unless key && key['op']=='LOADSYM'
          symbol(record,key['args'][1])
        end.uniq
      end
      argc=call[:positional_count]
      return found if argc>=15
      return found if !rest_keys && spec.values_at(:optional,:rest,:post).all?(&:zero?) && !ClosureValues::PositionalEntry.arity_error(spec,argc,strict:true)
      @app_positional_contexts ||= {}
      key=[source_id,argc,rest_keys]
      id=@app_positional_contexts[key] ||= begin
        raise Unsupported,'positional call context budget exceeded' if @app_context_clones.length>=256
        origin=source['context_origin_irep'] || source_id
        raise Unsupported,'recursive positional method specialization requires a recursive binding proof' if record.fetch('positional_ancestry',[]).include?(origin)
        clone=app_clone_positional_record!(source)
        clone['context_origin_irep']=origin;clone['context_method']=name
        clone['positional_ancestry']=record.fetch('positional_ancestry',[])+[origin]
        app_lower_positional_entry!(clone,argc)
        if rest_keys && !clone.dig('positional_entry_plan','arity_error')
          app_materialize_keyword_rest!(clone,rest_keys)
          lower_literal_packed_keywords!(records:[clone])
          array_lowering_before_hash_default_calls(records:[clone])
        end
        @ireps[clone['id']]=Marshal.load(Marshal.dump(clone))
        @snapshot['ireps'].first['children'] << clone['id']
        @app_context_clones << {'irep'=>clone['id'],'source_irep'=>origin,'caller_irep'=>record['id'],'pc'=>ins['pc'],'method'=>name,'positional_argc'=>argc}
        clone['id']
      end
      [owner,id]
    end

    def app_materialize_keyword_rest!(record,keys)
      record['finite_keyword_rest_keys']=keys
      list=instructions(record);slot=record.fetch('positional_keyword_slots')[0]
      # The positional prelude finishes before the original method body.
      count=list.index{|op|op['pc']==record.fetch('positional_body_pc')}
      raise Unsupported,'keyword rest materialization has no entry boundary' unless count
      base=record['nregs'];added=[]
      keys.each_with_index do |key,index|
        symbol_index=record['symbols'].index(key) || record['symbols'].length.tap{record['symbols'] << key}
        added << {'op'=>'LOADSYM','args'=>[base+index*2,symbol_index]}
        added << {'op'=>'KARG','args'=>[base+index*2+1,symbol_index]}
      end
      added << {'op'=>'HASH','args'=>[base,keys.length]}
      added << {'op'=>'MOVE','args'=>[slot,base]}
      delta=added.length;threshold=list.fetch(count)['pc']
      list.each do |op|
        op['pc']+=delta if op['pc']>=threshold
        op['aot_jump_target']+=delta if op['aot_jump_target'] && op['aot_jump_target']>=threshold
      end
      added.each_with_index{|op,index|op['pc']=threshold+index}
      record['instructions']=list.first(count)+added+list.drop(count)
      record['catch_handlers'].each{|handler|%w[begin end target].each{|key|handler[key]+=delta if handler[key]>=threshold}}
      record['ilen']+=delta;record['nregs']=[base+keys.length*2+1,base+1].max
    end

    def app_clone_positional_record!(source)
      clone=Marshal.load(Marshal.dump(source));clone['id']=@ireps.length;clone['children']=[]
      @app_context_originals << clone;@snapshot['ireps'] << clone;@ireps << Marshal.load(Marshal.dump(clone))
      source['children'].each do |child|
        copied=app_clone_positional_record!(@app_context_originals.fetch(child));clone['children'] << copied['id']
      end
      @ireps[clone['id']]['children']=clone['children'].dup
      clone
    end


    def app_prune_positional_entry!(record)
      list=instructions(record);by_pc=list.to_h{|ins|[ins['pc'],ins]}
      next_pc=list.each_with_index.to_h{|ins,index|[ins['pc'],list[index+1]&.fetch('pc')]}
      reachable=Set.new;queue=[list.first['pc']]
      until queue.empty?
        pc=queue.shift;next unless by_pc.key?(pc) && reachable.add?(pc)
        ins=by_pc.fetch(pc);following=next_pc[pc]
        targets=case ins['op']
        when 'JMP','JMPUW' then [jump_target(ins,following)]
        when 'JMPIF','JMPNOT','JMPNIL' then [following,jump_target(ins,following)]
        when 'RETURN','RETURN_BLK','RETSELF','RETNIL','RETTRUE','RETFALSE','BREAK' then []
        else [following] end
        record.fetch('catch_handlers',[]).each{|handler|targets << handler['target'] if pc>=handler['begin'] && pc<handler['end']}
        queue.concat(targets.compact)
      end
      kept=list.select{|ins|reachable.include?(ins['pc'])};mapping=kept.each_with_index.to_h{|ins,index|[ins['pc'],index]}
      boundaries=lambda{|pc|kept.find{|ins|ins['pc']>=pc}&.then{|ins|mapping.fetch(ins['pc'])} || kept.length}
      record['catch_handlers']=record.fetch('catch_handlers',[]).filter_map do |handler|
        next unless kept.any?{|ins|ins['pc']>=handler['begin'] && ins['pc']<handler['end']}
        handler.merge('begin'=>boundaries.call(handler['begin']),'end'=>boundaries.call(handler['end']),'target'=>mapping.fetch(handler['target']))
      end
      kept.each_with_index do |ins,index|
        ins['aot_jump_target']=mapping.fetch(jump_target(ins,next_pc[ins['pc']])) if %w[JMP JMPUW JMPIF JMPNOT JMPNIL].include?(ins['op'])
        ins['pc']=index
      end
      record['instructions']=kept;record['ilen']=kept.length
    end

    # Specialize the existing positional binder to the known call count.
    # Its prelude is ordinary RITE, so Cell/Heap/control use their usual rules.
    def app_lower_positional_entry!(record,argc)
      old=instructions(record);aspec=old.first['args'][0];base=[record['nregs'],argc+2].max
      actuals=argc.times.map{|index|base+index}
      positional_aspec=aspec & ~((31<<2)|(1<<1))
      plan=ClosureValues::PositionalEntry.bind(positional_aspec,actuals,strict:true,
        array_elements:->(_value){nil},make_array:->(values){{rest:values}},missing_value:nil)
      spec=ClosureValues::PositionalEntry.decode(aspec)
      keyword=spec[:keywords]>0 || spec[:keyword_rest]>0
      original_slots=AppKeywordEntry.decode(aspec)
      record['positional_keyword_slots']=original_slots.values_at(:keyword_slot,:block_slot) if keyword
      prefix=[{'op'=>'ENTER','args'=>[(argc<<18)|(spec[:keywords]<<2)|(spec[:keyword_rest]<<1)|spec[:block]]}]
      if plan[:error]
        @app_positional_error_requested=true
        prefix << {'op'=>'PROCAPIERROR','args'=>[1],'proc_api_error'=>plan[:error]}
        prefix << {'op'=>'RETURN','args'=>[1]}
        record['instructions']=prefix.each_with_index.map{|ins,pc|ins.merge('pc'=>pc)}
        record['catch_handlers']=[];record['ilen']=prefix.length
      else
        prefix << {'op'=>'MOVE','args'=>[base+argc,argc+(keyword ? 2 : 1)]} if spec[:block]!=0
        actuals.each_with_index{|register,index|prefix << {'op'=>'MOVE','args'=>[register,index+1]}}
        keyword_temp=base+argc+1
        prefix << {'op'=>'MOVE','args'=>[keyword_temp,argc+1]} if keyword
        plan[:values].each_with_index do |value,index|
          slot=index+1
          prefix << if value.is_a?(Hash)
            elements=value[:rest];{'op'=>'ARRAY2','args'=>[slot,elements.first || base,elements.length]}
          elsif value.nil? then {'op'=>'LOADNIL','args'=>[slot]}
          else {'op'=>'MOVE','args'=>[slot,value]} end
        end
        prefix << {'op'=>'MOVE','args'=>[original_slots[:keyword_slot],keyword_temp]} if keyword
        prefix << {'op'=>'MOVE','args'=>[plan[:values].length+(keyword ? 2 : 1),base+argc]} if spec[:block]!=0
        spec=plan[:spec];optional=spec[:optional]
        prefix << {'op'=>'JMP','args'=>[0],'positional_target'=>old.fetch(plan[:optional_supplied]+1)['pc']} if optional>0
        record['positional_body_pc']=prefix.length
        result=prefix;mapping={old.first['pc']=>0}
        old.drop(1).each_with_index do |ins,index|
          mapping[ins['pc']]=result.length;copy=Marshal.load(Marshal.dump(ins))
          copy['positional_target']=jump_target(ins,old[index+2]&.fetch('pc') || record['ilen']) if %w[JMP JMPUW JMPIF JMPNOT JMPNIL].include?(ins['op'])
          result << copy
        end
        mapping[record['ilen']]=result.length
        result.each_with_index{|ins,pc|ins['aot_jump_target']=mapping.fetch(ins.delete('positional_target')) if ins.key?('positional_target');ins['pc']=pc}
        record['catch_handlers'].each{|handler|%w[begin end target].each{|key|handler[key]=mapping.fetch(handler[key])}}
        record['instructions']=result;record['ilen']=result.length
      end
      app_prune_positional_entry!(record)
      record['nregs']=base+argc+2;record['nlocals']=[record['nlocals'],argc+2].max
      record['positional_entry_plan']={'argc'=>argc,'source_aspec'=>aspec,'optional_supplied'=>plan[:optional_supplied],'arity_error'=>plan[:error]}
    end
  end
end
