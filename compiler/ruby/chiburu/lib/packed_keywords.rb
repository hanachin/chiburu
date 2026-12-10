# frozen_string_literal: true
module ChiburuPrototype
  class WatGenerator
    # A literal Hash has a finite key channel independent of positional arity.
    # Keep its evaluated values in the existing Hash domain; only transport is
    # unpacked. Effectful intervening evaluation needs an owned keyword copy.
    def literal_packed_keyword_source(record,register,pc,seen=Set.new)
      return nil unless seen.add?([register,pc])
      list=instructions(record);definition=last_register_def(list,register,pc)
      return nil unless definition
      case definition['op']
      when 'MOVE'
        literal_packed_keyword_source(record,definition['args'][1],definition['pc'],seen)
      when 'HASHCAT'
        destination=last_register_def(list,definition['args'][0],definition['pc'])
        return nil unless destination && destination['op']=='HASH' && destination['args'][1]==0
        result=literal_packed_keyword_source(record,definition['args'][0]+1,definition['pc'],seen)
        result && result.merge(copy_pc:definition['pc'])
      when 'HASH'
        return nil if list.any?{|op|op['pc']>definition['pc'] && op['pc']<pc && (%w[SEND SEND0 SENDB SSEND SSEND0 SSENDB SETIV SETUPVAR BLKCALL].include?(op['op']) || (op['op']=='SETIDX' && !op['array_runtime_concat']))}
        keys=definition['args'][1].times.map do |index|
          key=last_register_def(list,definition['args'][0]+index*2,definition['pc'])
          return nil unless key && key['op']=='LOADSYM'
          symbol(record,key['args'][1])
        end
        return nil if keys.uniq.length>14
        {register:definition['args'][0],keys:keys.uniq,origin_pc:definition['pc']}
      end
    end

    def materialize_named_keyword_rest_calls!(record)
      list=instructions(record);plans={}
      list.each do |ins|
        next unless %w[SSEND SSENDB].include?(ins['op'])
        raw=ins['args'][2];count=raw&15;keys=raw>>4
        next unless keys>0 && keys<15 && count<15
        id=@snapshot.fetch('methods')["App##{symbol(record,ins['args'][1])}"]
        next unless id
        spec=ClosureValues::PositionalEntry.decode(instructions(@ireps.fetch(id)).first['args'][0])
        plans[ins['pc']]=[count,keys] if spec[:keywords]>0 && spec[:keyword_rest]>0
      end
      return if plans.empty?
      output=[];maximum=record['nregs']
      list.each_with_index do |ins,index|
        steps=[];pc=ins['pc']
        if (plan=plans[pc])
          count,keys=plan;a=ins['args'][0];base=record['nregs'];maximum=[maximum,base+keys*2+1].max
          (keys*2).times{|offset|steps << {'op'=>'MOVE','args'=>[base+offset,a+count+1+offset]}}
          steps << {'op'=>'HASH','args'=>[base,keys]}
          copy=Marshal.load(Marshal.dump(ins));copy['args'][2]=count;copy['dynamic_keyword_register']=base
          copy['dynamic_block_register']=a+count+keys*2+1 if ins['op']=='SSENDB'
          steps << copy
        else
          steps << Marshal.load(Marshal.dump(ins))
        end
        steps.each_with_index{|op,offset|op['pc']=pc*1000+offset;output << op}
        if %w[JMP JMPUW JMPIF JMPNOT JMPNIL].include?(ins['op'])
          output.last['aot_jump_target']=jump_target(ins,list[index+1]&.fetch('pc') || record['ilen'])*1000
        end
      end
      raise Unsupported,'keyword-rest transport exceeds register ABI' if maximum>255
      record['instructions']=output;record['nregs']=maximum;record['ilen']*=1000
      record.fetch('catch_handlers').each{|handler|%w[begin end target].each{|key|handler[key]*=1000}}
    end

    def lower_dynamic_packed_keywords!(records:nil)
      (records || @ireps).each do |record|
        materialize_named_keyword_rest_calls!(record)
        list=instructions(record);plans={};copies=Set.new;merges=Set.new
        list.each do |ins|
          next unless %w[SEND SSEND SENDB SSENDB].include?(ins['op']) && (ins['args'][2]>>4)==15
          a=ins['args'][0];count=ins['args'][2]&15;width=count==15 ? 1 : count
          source=a+width+1;definition=last_register_def(list,source,ins['pc'])
          next unless definition && definition['op']=='HASHCAT'
          chain=[];cursor=definition
          while cursor && cursor['op']=='HASHCAT'
            chain.unshift(cursor);cursor=last_register_def(list,source,cursor['pc'])
          end
          next unless cursor && cursor['op']=='HASH'
          plans[ins['pc']]=[source,count,width]
          if chain.length==1 && cursor['args'][1]==0
            copies.add(definition['pc'])
          else
            chain.each{|item|merges.add(item['pc'])}
          end
        end
        next if plans.empty?
        output=[];maximum=record['nregs'];dup=record['symbols'].index('dup') || record['symbols'].length.tap{record['symbols'] << 'dup'}
        list.each_with_index do |ins,index|
          steps=[];pc=ins['pc']
          if merges.include?(pc)
            merge=record['symbols'].index('merge!') || record['symbols'].length.tap{record['symbols'] << 'merge!'}
            steps << ins.merge('op'=>'SEND','args'=>[ins['args'][0],merge,1],'keyword_merge'=>true)
          elsif copies.include?(pc)
            steps << ins.merge('op'=>'MOVE','args'=>[ins['args'][0],ins['args'][0]+1])
          elsif (plan=plans[pc])
            source,count,width=plan;a=ins['args'][0];base=record['nregs'];maximum=[maximum,base+1].max
            steps << {'op'=>'MOVE','args'=>[base,source]}
            steps << {'op'=>'SEND0','args'=>[base,dup],'keyword_copy_source'=>base}
            copy=Marshal.load(Marshal.dump(ins));copy['dynamic_keyword_register']=base
            copy['dynamic_block_register']=a+width+2 if ins['op'].end_with?('B')
            copy['args'][2]=count;steps << copy
          else
            steps << Marshal.load(Marshal.dump(ins))
          end
          steps.each_with_index{|op,offset|op['pc']=pc*1000+offset;output << op}
          if %w[JMP JMPUW JMPIF JMPNOT JMPNIL].include?(ins['op'])
            output.last['aot_jump_target']=jump_target(ins,list[index+1]&.fetch('pc') || record['ilen'])*1000
          end
        end
        raise Unsupported,'packed keyword copy exceeds register ABI' if maximum>255
        record['instructions']=output;record['nregs']=maximum;record['ilen']*=1000
        record.fetch('catch_handlers').each{|handler|%w[begin end target].each{|key|handler[key]*=1000}}
      end
      @snapshot['ireps']=Marshal.load(Marshal.dump(@ireps)) unless records
    end

    def lower_literal_packed_keywords!(records:nil)
      return if instance_method_lookup('Hash','[]')
      changed=false
      (records || @ireps).each do |record|
        list=instructions(record);plans={}
        list.each do |ins|
          next unless %w[SEND SSEND SENDB SSENDB].include?(ins['op']) && (ins['args'][2]>>4)==15
          a=ins['args'][0];count=ins['args'][2]&15;width=count==15 ? 1 : count
          source=literal_packed_keyword_source(record,a+width+1,ins['pc'])
          packed_register=a+width+1
          definition=last_register_def(list,packed_register,ins['pc'])
          next unless source && definition && definition['op']=='HASHCAT' && packed_register>=record['nlocals']
          unsafe=list.any? do |op|
            op['pc']>source[:origin_pc] && op['pc']<ins['pc'] && (%w[SEND SEND0 SENDB SSEND SSEND0 SSENDB SETIV SETUPVAR BLKCALL HASHADD].include?(op['op']) || (op['op']=='SETIDX' && !op['array_runtime_concat']) || (op['op']=='HASHCAT' && op['pc']!=definition['pc']))
          end
          unsafe ||= list.any?{|op|op['pc']>source[:origin_pc] && op['pc']<ins['pc'] && %w[ARYCAT ARYSPLAT].include?(op['op'])} && @snapshot.fetch('aot_lookup_methods',@snapshot.fetch('methods')).keys.any?{|key|key.end_with?('#to_a')}
          next if unsafe
          between=list.select{|op|op['pc']>definition['pc'] && op['pc']<ins['pc']}
          next unless between.all?{|op|op['op']=='MOVE' ? !op['args'].include?(packed_register) : %w[LOADSYM LOADI8 LOADI_0 LOADI_1 LOADI_2 LOADI_3 LOADI_4 LOADI_5 LOADI_6 LOADI_7 LOADI16 LOADI32 STRING GETIV LOADNIL BLOCK LAMBDA].include?(op['op']) && op['args'][0]!=packed_register}
          plans[ins['pc']]=source.merge(register:packed_register,copy_pc:definition['pc'])
        end
        next if plans.empty?
        changed=true
        output=[];mapping={};jumps={};scale=1000;maximum=record['nregs']
        list.each_with_index do |ins,index|
          pc=ins['pc'];mapping[pc]=pc*scale;steps=[];source=plans[pc]
          if source
            a,b,raw=ins['args'];count=raw&15;width=count==15 ? 1 : count
            call=record['nregs'];cursor=call+width+source[:keys].length*2+2
            raise Unsupported,'literal keyword transport exceeds register ABI' if cursor>255
            maximum=[maximum,cursor].max
            steps << (ins['op'].start_with?('SSEND') ? {'op'=>'LOADSELF','args'=>[call]} : {'op'=>'MOVE','args'=>[call,a]})
            width.times{|offset|steps << {'op'=>'MOVE','args'=>[call+offset+1,a+offset+1]}}
            source[:keys].each_with_index do |key,offset|
              symbol_index=record['symbols'].index(key) || record['symbols'].length.tap{record['symbols'] << key}
              key_slot=call+width+1+offset*2;value_slot=key_slot+1
              steps << {'op'=>'LOADSYM','args'=>[key_slot,symbol_index]}
              steps << {'op'=>'MOVE','args'=>[value_slot,source[:register]]}
              steps << {'op'=>'LOADSYM','args'=>[value_slot+1,symbol_index]}
              steps << {'op'=>'GETIDX','args'=>[value_slot]}
            end
            if ins['op'].end_with?('B')
              steps << {'op'=>'MOVE','args'=>[call+width+1+source[:keys].length*2,a+width+2]}
            end
            copy=Marshal.load(Marshal.dump(ins));copy['args']=[call,b,count+(source[:keys].length<<4)]
            copy['literal_keyword_transport']={'keys'=>source[:keys],'source_register'=>source[:register]}
            steps << copy;steps << {'op'=>'MOVE','args'=>[a,call]}
          elsif ins['op']=='HASHCAT'
            # Elide only empty-destination copies proven exclusive to the
            # keyword transport above. Every other HASHCAT keeps its opcode.
            used=plans.values.any?{|plan|plan[:copy_pc]==pc}
            steps << (used ? ins.merge('op'=>'MOVE','args'=>[ins['args'][0],ins['args'][0]+1]) : Marshal.load(Marshal.dump(ins)))
          else
            steps << Marshal.load(Marshal.dump(ins))
          end
          steps.each_with_index{|step,offset|step['pc']=pc*scale+offset;output << step}
          if %w[JMP JMPUW JMPIF JMPNOT JMPNIL].include?(ins['op'])
            jumps[pc*scale]=jump_target(ins,list[index+1]&.fetch('pc') || record['ilen'])*scale
          end
        end
        output.each{|ins|ins['aot_jump_target']=jumps[ins['pc']] if jumps.key?(ins['pc'])}
        record['instructions']=output;record['nregs']=maximum;record['ilen']*=scale
        record.fetch('catch_handlers',[]).each{|handler|%w[begin end target].each{|key|handler[key]*=scale}}
      end
      lower_dynamic_packed_keywords!(records:records)
      @snapshot['ireps']=Marshal.load(Marshal.dump(@ireps)) if changed && !records
    end
  end
end

module ChiburuPrototype
  class WatGenerator
    alias_method :keyword_receiver_before_intrinsic_merge, :app_receiver_candidates
    def app_receiver_candidates(record,register,pc,receiver,seen=Set.new)
      definition=app_reference_definition(record,register,pc)
      if definition && definition['keyword_merge']
        return app_receiver_candidates(record,definition['args'][0],definition['pc'],receiver,seen)
      end
      keyword_receiver_before_intrinsic_merge(record,register,pc,receiver,seen)
    end
  end
end
