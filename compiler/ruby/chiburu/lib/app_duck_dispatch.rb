# frozen_string_literal: true
module ChiburuPrototype
  class WatGenerator
    # Forward reaching definitions retain aliases across CFG joins. Handler
    # edges see both pre/post state, conservatively covering an abrupt transfer.
    def app_reaching_reference_definitions(record,register,pc,parameters:false)
      list=instructions(record);return [] if list.empty?
      @app_reference_reaching_cache ||= {}
      cache_key=[record.object_id,list.hash,record.fetch('catch_handlers',[]).hash]
      cached=@app_reference_reaching_cache[cache_key]
      resolve=lambda{|origin|origin && (origin<0 ? (parameters ? {'op'=>'APPPARAMETER','args'=>[-origin],'pc'=>-1} : nil) : list.find{|i|i['pc']==origin})}
      return Array(cached[pc]&.fetch(register,Set[nil])).map(&resolve) if cached
      by_pc=list.to_h{|i|[i['pc'],i]};next_pc=list.each_with_index.to_h{|i,n|[i['pc'],list[n+1]&.fetch('pc')]}
      parameters=AppKeywordEntry.decode(list.first['args'][0])[:block_slot]
      initial=(1..parameters).to_h{|slot|[slot,Set[-slot]]}
      inputs={list.first['pc']=>initial};queue=[list.first['pc']];updates=0
      nondefs=%w[APPMETHODGUARD APPCLASSGUARD ENTER NOP DEBUG SETIV INSTANCESETIV SETIDX APPSETIDX APPPUSH JMP JMPUW JMPIF JMPNOT JMPNIL RETURN RETURN_BLK BREAK RETSELF RETNIL RETTRUE RETFALSE RAISEIF]
      until queue.empty?
        at=queue.shift;ins=by_pc.fetch(at);before=inputs.fetch(at);after=before.transform_values(&:dup);a,b=ins['args']
        unless nondefs.include?(ins['op'])
          slot=ins['op']=='RESCUE' ? b : a
          after[slot]=ins['op']=='MOVE' ? before.fetch(b,Set[nil]).dup : Set[at] if slot
        end
        following=next_pc[at]
        successors=case ins['op']
        when 'JMP','JMPUW' then [jump_target(ins,following)]
        when 'JMPIF','JMPNOT','JMPNIL' then [following,jump_target(ins,following)]
        when 'RETURN','RETURN_BLK','RETSELF','RETNIL','RETTRUE','RETFALSE','BREAK' then []
        else [following] end
        transfers=successors.compact.filter_map{|target|[target,after] if by_pc.key?(target)}
        record.fetch('catch_handlers',[]).each do |handler|
          if at>=catch_field(handler,'begin') && at<catch_field(handler,'end') && by_pc.key?(catch_field(handler,'target'))
            conservative=(before.keys|after.keys).to_h{|r|[r,before.fetch(r,Set[nil])|after.fetch(r,Set[nil])]}
            transfers << [catch_field(handler,'target'),conservative]
          end
        end
        transfers.each do |target,state|
          old=inputs[target]
          merged=old ? (old.keys|state.keys).to_h{|r|[r,old.fetch(r,Set[nil])|state.fetch(r,Set[nil])]} : state.transform_values(&:dup)
          next if old==merged
          inputs[target]=merged;queue<<target unless queue.include?(target)
        end
        updates+=1;raise Unsupported,'reference reaching-definition worklist limit' if updates>list.length*128
      end
      @app_reference_reaching_cache[cache_key]=inputs
      Array(inputs[pc]&.fetch(register,Set[nil])).map(&resolve)
    end

    # A finite pure scalar method can be inlined without creating a fake
    # method/Capture producer summary. Each arm retains its original IREP.
    def app_duck_leaf(record)
      raise Unsupported, 'duck dispatch requires zero-argument pure Integer leaf methods' unless instructions(record).first == {'pc'=>0,'op'=>'ENTER','args'=>[0]} && record.fetch('catch_handlers',[]).empty?
      values={};result=nil
      instructions(record).each_with_index do |ins,index|
        a,b=ins['args'];op=ins['op']
        case op
        when 'ENTER','NOP','DEBUG'
        when 'GETIV' then values[a]={'kind'=>'field','name'=>symbol(record,b)}
        when 'MOVE' then values[a]=values.fetch(b)
        when 'LOADI__1' then values[a]={'kind'=>'literal','value'=>-1}
        when /\ALOADI_([0-7])\z/ then values[a]={'kind'=>'literal','value'=>Regexp.last_match(1).to_i}
        when 'LOADI8' then values[a]={'kind'=>'literal','value'=>b}
        when 'LOADINEG' then values[a]={'kind'=>'literal','value'=>-b}
        when 'ADDI'
          values[a]={'kind'=>'add','left'=>values.fetch(a),'right'=>{'kind'=>'literal','value'=>b}}
        when 'ADD'
          values[a]={'kind'=>'add','left'=>values.fetch(a),'right'=>values.fetch(a+1)}
        when 'RETURN'
          raise Unsupported, 'duck dispatch leaf must end at RETURN' unless index==instructions(record).length-1
          result=values.fetch(a)
        else
          raise Unsupported, "duck dispatch pure Integer leaf does not admit #{op}"
        end
      end
      result || raise(Unsupported,'duck dispatch leaf has no RETURN')
    rescue KeyError
      raise Unsupported,'duck dispatch leaf has an uncomputed register'
    end

    def app_duck_fields(expression)
      return [expression.fetch('name')] if expression['kind']=='field'
      %w[left right].flat_map{|key|expression[key] ? app_duck_fields(expression[key]) : []}.uniq
    end

    def app_prepare_duck_binding(record,ins,targets)
      return nil unless targets.all?{|object|object['kind']=='Instance'}
      found=targets.map{|object|instance_method_lookup(object['class'],symbol(record,ins['args'][1]))}
      if targets.map{|object|object['class']}.uniq.length>1 && !found.all?
        raise Unsupported,'duck dispatch candidate has no method'
      end
      return nil if found.compact.uniq.length<2
      argc=%w[SEND0 SSEND0].include?(ins['op']) ? 0 : AppKeywordEntry.decode_call(ins['args'][2])[:positional_count]
      raise Unsupported,'duck dispatch currently admits positional/keyword-free calls only' unless argc==0 && (%w[SEND0 SSEND0].include?(ins['op']) || ins['args'][2]==0)
      arms=targets.zip(found).group_by{|object,method|[object['class'],*method]}.map do |(klass,owner,id),members|
        {'class'=>klass,'owner'=>owner,'target_irep'=>id,'object_ids'=>members.map{|object,_|object['id']},'expression'=>app_duck_leaf(@snapshot.fetch('ireps').fetch(id))}
      end
      source=app_reference_definition(record,ins['args'][0],ins['pc'])
      {'receiver_read_pc'=>(source && source['op']=='GETIV' ? source['pc'] : nil),'version'=>'finite-pure-integer-duck-v1','method'=>symbol(record,ins['args'][1]),'arms'=>arms,'object_ids'=>targets.map{|o|o['id']},'receiver_register'=>ins['args'][0]}
    end

    def app_duck_expression_wat(expression,layout,pointer)
      case expression.fetch('kind')
      when 'literal' then "(i64.const #{(expression.fetch('value')<<3)|1})"
      when 'field'
        field=layout.fetch('fields').fetch(expression.fetch('name'))
        "(block (result i64) (if (i64.eqz (i64.and (i64.load offset=#{field['presence_offset']} #{pointer}) (i64.const #{field['presence_mask']}))) (then unreachable)) (local.set $value (i64.load offset=#{field['value_offset']} #{pointer})) (if (i64.ne (i64.and (local.get $value) (i64.const 7)) (i64.const 1)) (then unreachable)) (local.get $value))"
      when 'add','subtract'
        left=app_duck_expression_wat(expression.fetch('left'),layout,pointer);right=app_duck_expression_wat(expression.fetch('right'),layout,pointer)
        @component_roots << Components.resolve_core_opcode(:integer,'ADD').fetch(:component)
        "(call $int_add #{left} #{right})"
      end
    end

    def app_duck_wat(ins,receiver)
      data=ins.fetch('app_duck_dispatch');pointer='(i32.wrap_i64 (local.get $tmp))'
      result='(unreachable)'
      data.fetch('arms').reverse_each do |arm|
        layout=(@app_physical_instance_layouts || @instance_layouts).fetch(arm.fetch('object_ids').first)
        class_id=@snapshot.fetch('classes').fetch(arm.fetch('class')).fetch('id')
        expression=app_duck_expression_wat(arm.fetch('expression'),layout,pointer)
        checks="(if (i32.ne (i32.load offset=24 #{pointer}) (i32.const #{layout['runtime_shape_id']})) (then unreachable)) (if (i32.ne (i32.load offset=12 #{pointer}) (i32.const #{layout['payload_bytes']})) (then unreachable))"
        result="(if (result i64) (i32.eq (i32.load offset=8 #{pointer}) (i32.const #{class_id})) (then #{checks} #{expression}) (else #{result}))"
      end
      "(block (result i64) (if (i32.or (i64.eqz #{receiver}) (i64.ne (i64.and #{receiver} (i64.const 7)) (i64.const 0))) (then unreachable)) (if (i64.gt_u #{receiver} (i64.const 4294967295)) (then unreachable)) (local.set $tmp #{receiver}) (if (i32.ne (i32.load #{pointer}) (i32.const 4)) (then unreachable)) #{result})"
    end

    def app_duck_heap_read!(record,ins,operation,state,capture_before,capture_heap,forwarded_reads,read_facts)
      data=ins.fetch('app_duck_dispatch');value=capture_before.fetch(:capture_values,{})[ins['args'][0]]
      ids=value&.points_to || read_facts[data['receiver_read_pc']]&.points_to || []
      if ids.empty? && (@heap_probe || @capture_finalizing_context)
        operation['duck_current_proof']={'uncomputed'=>true}
        return
      end
      unless @heap_probe || @capture_finalizing_context
        receiver_types=value ? value.types.atoms : read_facts[data['receiver_read_pc']]&.type&.split('|')&.map(&:to_sym)
        raise Unsupported,'duck dispatch receiver requires current Instance-only type proof' unless receiver_types==[:instance]
      end
      raise Unsupported,'duck dispatch receiver has no current points_to proof' if ids.empty? || !(ids-data.fetch('object_ids')).empty?
      reads=[]
      ids.each do |oid|
        arm=data.fetch('arms').find{|candidate|candidate['object_ids'].include?(oid)}
        app_duck_fields(arm.fetch('expression')).each do |slot|
          fact=state.fetch(['Instance.ivar',oid,slot])
          if fact.type.empty? && (@heap_probe || @capture_finalizing_context)
            operation['duck_current_proof']={'uncomputed'=>true};return
          end
          raise Unsupported,'duck dispatch field requires current Integer proof' unless fact.type=='integer'
          reads << {'object_id'=>oid,'kind'=>'Instance.ivar','selector'=>slot,'type'=>'integer','source_pc'=>ins['pc'],'guarded_integer_string'=>false}
        end
      end
      forwarded_reads.concat(reads)
      operation['duck_current_proof']={'receiver_types'=>(value ? value.types.to_s : read_facts[data['receiver_read_pc']]&.type),'object_ids'=>ids,'reads'=>reads,'proof'=>'current receiver Value.points_to and current HeapFact; no snapshot seed'}
      capture_heap_read(record,ins,HeapFact.new(type:'integer',literals:[],points_to:[],versions:["duck:#{record['id']}:#{ins['pc']}"]),capture_heap)
    end

    alias_method :generate_before_pure_duck, :generate
    def generate
      wat=generate_before_pure_duck
      sites=@method_ir.values.flat_map{|method|method.fetch('operations')}.select{|operation|operation['rite_op']=='APPDUCKCALL'}
      sites.each do |site|
        proof=site['duck_current_proof']
        raise Unsupported,'finalized duck dispatch current proof is uncomputed' unless proof && !proof['uncomputed']
        raise Unsupported,'duck dispatch receiver requires current Instance-only type proof' unless proof['receiver_types']=='instance'
      end
      @manifest['duck_dispatch']={'version'=>'finite-pure-integer-duck-v1','scope'=>'zero-argument, no effects/raises/capture, Integer leaf expressions','sites'=>sites} unless sites.empty?
      wat
    end
  end
end
