# frozen_string_literal: true
module ChiburuPrototype
  class WatGenerator
    alias_method :seed_before_initializer_index, :app_iteration_seed_value
    def app_iteration_seed_value(record,register,pc,receiver)
      initializer=Array(@app_iteration_sites&.values).any?{|site|site['block_irep']==record['id'] && site['count_register']}
      if initializer && register==1 && !app_reference_definition(record,register,pc)
        return HeapFact.new(type:'integer',literals:[],points_to:[],versions:['native-initializer-index'])
      end
      seed_before_initializer_index(record,register,pc,receiver)
    end

    # This seed describes every value an initializer can leave for a later
    # request. Keep all incoming definitions; a last syntactic branch is not
    # an entry invariant. Unknown inputs stay unknown rather than borrowing
    # a concrete initialization observation.
    def array_initializer_entry_seed(record,register,pc,seen=Set.new)
      key=[record['id'],register,pc]
      return nil if seen.include?(key)
      value=array_initializer_entry_seed_without_cell_writes(record,register,pc,seen)
      return nil unless value
      writes=array_initializer_capture_writes(record,register,seen.dup.add(key))
      return nil unless writes.all?
      ([value]+writes).reduce{|l,r|l.join(r)}
    end

    def array_initializer_entry_seed_without_cell_writes(record,register,pc,seen=Set.new)
      key=[record['id'],register,pc]
      return nil if seen.include?(key)
      seen=seen.dup.add(key)
      defs=app_reaching_reference_definitions(record,register,pc)
      if defs==[nil]
        native=Array(@app_iteration_sites&.values).any?{|site|site['count_register'] && site['block_irep']==record['id']} || seen.include?([:native_proc_index,record['id']])
        spec=native && proc_entry_spec(record)
        if native && !last_register_def(instructions(record),register,pc)
          initial=if register==1 && (spec[:required]>0 || (spec[:optional]>0 && spec[:post]==0))
            HeapFact.new(type:'integer',literals:[],points_to:[],versions:['persistent-initializer-index'])
          elsif register>1 && register<=spec[:required] && spec.values_at(:optional,:rest,:post).all?(&:zero?)
            heap_fact_for_snapshot_value(nil)
          end
          return initial if initial
        end
        move=last_register_def(instructions(record),register,pc)
        if move && move['op']=='MOVE' && array_initializer_definition_dominates?(record,move['pc'],pc)
          return array_initializer_entry_seed(record,move['args'][1],move['pc'],seen)
        end
        return nil
      end
      return nil if defs.empty? || defs.any?(&:nil?)
      values=defs.map do |definition|
        a,b=definition['args'];op=definition['op']
        if %w[GETIV INSTANCEGETIV].include?(op) && array_initializer_app_self?(record)
          name=definition.dig('instance_ivar','name') || symbol(record,b)
          initial=@objects.select{|o|o['kind']=='Instance' && o['class']=='App'}.map{|o|heap_fact_for_snapshot_value(o.fetch('ivars',{})[name])}
          writes=@ireps.flat_map do |r|
            next [] if @snapshot.fetch('methods')['App#initialize']==r['id'] && @app_receiver_contexts && !@app_receiver_contexts.key?(r['id'])
            instructions(r).select{|i|%w[SETIV INSTANCESETIV].include?(i['op']) && (i.dig('instance_ivar','name') || symbol(r,i['args'][1]))==name}.map do |i|
              array_initializer_app_self?(r) ? array_initializer_entry_seed(r,i['args'][0],i['pc'],seen) : nil
            end
          end
          if !initial.empty? && writes.all?
            joined=(initial+writes).reduce{|l,r|l.join(r)}
            next HeapFact.new(type:joined.type,literals:[],points_to:[],versions:['persistent-initializer-field-all-writes'])
          end
        end
        if op=='GETUPVAR'
          owner,boundary=array_initializer_capture_owner(record,definition['args'][2])
          if owner
            seeds=[array_initializer_entry_seed(owner,b,boundary,seen)]
            seeds+=instructions(owner).select{|i|i['pc']>boundary && last_register_def([i],b,owner['ilen'])}.map{|i|array_initializer_entry_seed(owner,b,i['pc']+1,seen)}
            seeds+=array_initializer_capture_writes(owner,b,seen)
            next seeds.reduce{|l,r|l.join(r)} if seeds.all?
          end
        end
        if op=='SEND' && symbol(record,b)=='call' && definition['args'][2]==1 && Array(@app_iteration_sites&.values).any?{|site|site['count_register'] && site['block_irep']==record['id']}
          receiver=array_initializer_entry_seed(record,a,definition['pc'],seen)
          next HeapFact.new(type:'',literals:[],points_to:[],versions:['unreachable-nil-proc-arm']) if record['array_proc_forwarder'] && receiver&.type=='nil'
          kinds=receiver && receiver.type.split('|')
          if kinds && !kinds.empty? && kinds.all?{|kind|kind.start_with?('saved_proc_')}
            closures=kinds.flat_map{|kind|saved_object_ids(kind.to_sym)}.map{|id|@object_by_id[id]}
            seeds=closures.map do |closure|
              next nil unless closure && closure['kind']=='Closure'
              child=closure.fetch('irep');proc_seen=seen.dup.add([:native_proc_index,child])
              body=@ireps.fetch(child)
              returns=instructions(body).select{|i|%w[RETURN RETNIL RETTRUE RETFALSE].include?(i['op'])}
              values=returns.map do |ret|
                case ret['op']
                when 'RETNIL' then heap_fact_for_snapshot_value(nil)
                when 'RETTRUE','RETFALSE' then heap_fact_for_snapshot_value(ret['op']=='RETTRUE')
                else array_initializer_entry_seed(body,ret['args'][0],ret['pc'],proc_seen)
                end
              end
              values.reduce{|left,right|left.join(right)} if !values.empty? && values.all?
            end
            next seeds.reduce{|left,right|left.join(right)} if !seeds.empty? && seeds.all?
          end
        end
        if %w[SSEND SSEND0].include?(op) && (op=='SSEND0' || definition['args'][2]==0)
          child=@methods["App##{symbol(record,b)}"]
          if child && array_initializer_app_self?(record)
            body=@ireps.fetch(child)
            returns=instructions(body).select{|i|%w[RETURN RETNIL RETTRUE RETFALSE].include?(i['op'])}
            seeds=returns.map do |ret|
              case ret['op']
              when 'RETNIL' then heap_fact_for_snapshot_value(nil)
              when 'RETTRUE','RETFALSE' then heap_fact_for_snapshot_value(ret['op']=='RETTRUE')
              else array_initializer_entry_seed(body,ret['args'][0],ret['pc'],seen)
              end
            end
            next seeds.reduce{|l,r|l.join(r)} if !seeds.empty? && seeds.all?
          end
        end
        type=case op
        when /\ALOADI/ then 'integer'
        when 'STRING' then 'string'
        when 'LOADNIL' then 'nil'
        when 'LOADTRUE','LOADFALSE','LOADT','LOADF' then 'bool'
        when 'ADDI','SUBI','ADD','SUB','MUL','DIV'
          left=array_initializer_entry_seed(record,a,definition['pc'],seen)
          right=%w[ADDI SUBI].include?(op) ? left : array_initializer_entry_seed(record,a+1,definition['pc'],seen)
          'integer' if left&.type=='integer' && right&.type=='integer'
        end
        if type
          HeapFact.new(type:type,literals:[],points_to:[],versions:['persistent-initializer-all-paths'])
        else
          nil
        end
      end
      return nil unless values.all?
      values.reduce{|l,r|l.join(r)}
    end

    def array_initializer_capture_owner(record,depth)
      owner=record;boundary=nil
      (depth+1).times do
        parents=@ireps.select{|r|r['children'].include?(owner['id'])};return [nil,nil] unless parents.one?
        parent=parents.first
        creators=instructions(parent).select{|i|%w[BLOCK LAMBDA].include?(i['op']) && parent['children'][i['args'][1]]==owner['id']}
        return [nil,nil] unless creators.one?
        boundary=creators.first['pc'];owner=parent
      end
      [owner,boundary]
    end

    def array_initializer_definition_dominates?(record,definition,read)
      list=instructions(record);by_pc=list.to_h{|i|[i['pc'],i]}
      following=list.each_with_index.to_h{|i,n|[i['pc'],list[n+1]&.fetch('pc')]}
      queue=[list.first['pc']];visited=Set.new
      while (pc=queue.shift)
        next if pc==definition || !visited.add?(pc)
        return false if pc==read
        ins=by_pc[pc];next unless ins
        successors=case ins['op']
        when 'JMP','JMPUW' then [jump_target(ins,following[pc])]
        when 'JMPIF','JMPNOT','JMPNIL' then [following[pc],jump_target(ins,following[pc])]
        when 'RETURN','RETURN_BLK','RETSELF','RETNIL','RETTRUE','RETFALSE','BREAK' then []
        else [following[pc]] end
        record.fetch('catch_handlers',[]).each{|h|successors<<catch_field(h,'target') if pc>=catch_field(h,'begin') && pc<catch_field(h,'end')}
        queue.concat(successors.compact)
      end
      true
    end

    def array_initializer_capture_writes(owner,slot,seen)
      @ireps.flat_map do |record|
        instructions(record).select{|i|i['op']=='SETUPVAR'}.filter_map do |ins|
          target,_boundary=array_initializer_capture_owner(record,ins['args'][2])
          next [nil] unless target
          next unless target['id']==owner['id'] && ins['args'][1]==slot
          [array_initializer_entry_seed(record,ins['args'][0],ins['pc'],seen)]
        end.flatten(1)
      end
    end

    # SSEND is resolved only for the closed App method table. A lexical block
    # inherits self from its owner; arbitrary instance methods cannot borrow
    # that lookup, and recursive producers remain unknown through `seen`.
    def array_initializer_app_self?(record,seen=Set.new)
      return false if seen.include?(record['id'])
      return true if @methods.any?{|name,id|name.start_with?('App#') && id==record['id']}
      parents=@ireps.select{|r|r['children'].include?(record['id'])}
      parents.one? && array_initializer_app_self?(parents.first,seen.dup.add(record['id']))
    end

    def array_initializer_persistent_fact(oid,selector,original,seen=Set.new)
      return HeapFact.new(type:'unknown',literals:[],points_to:[],versions:['cyclic-persistent-copy']) if seen.include?(oid)
      seen=seen.dup.add(oid)
      object=@object_by_id[oid];return original unless object && object['kind']=='Array' && !object['shape_identity_only']
      sites=Array(@app_iteration_sites&.to_a).select{|_,site|site['count_register'] && site['object_ids'].include?(oid)}
      copies=@ireps.flat_map{|r|instructions(r).filter_map{|i|[r,i] if i.dig('array_initialize_copy','target_ids')&.include?(oid)}}
      return original if sites.empty? && copies.empty?
      values=sites.map do |(id,pc),site|
        record=@snapshot['ireps'].fetch(id);ins=instructions(record).find{|i|i['pc']==pc}
        if site['fill_register']
          value=array_initializer_entry_seed(record,site['fill_register'],pc)
        else
          body=@snapshot['ireps'].fetch(site['block_irep'])
          returns=instructions(body).select{|i|%w[RETURN RETNIL RETTRUE RETFALSE].include?(i['op'])}
          values=returns.map do |ret|
            case ret['op']
            when 'RETNIL' then heap_fact_for_snapshot_value(nil)
            when 'RETTRUE','RETFALSE' then heap_fact_for_snapshot_value(ret['op']=='RETTRUE')
            else array_initializer_entry_seed(body,ret['args'][0],ret['pc'])
            end
          end
          value=values.all? && !values.empty? ? values.reduce{|l,r|l.join(r)} : nil
        end
        value && !value.type.empty? ? value : HeapFact.new(type:'unknown',literals:[],points_to:[],versions:['unproved-persistent-initializer-result'])
      end
      copies.each do |_record,ins|
        data=ins.fetch('array_initialize_copy')
        sources=data.fetch('source_ids').map do |source_id|
          source=@object_by_id[source_id]
          next nil unless source && source['kind']=='Array' && !source['shape_identity_only']
          initial=source.fetch('elements').map{|e|heap_fact_for_snapshot_value(e)}.reduce{|l,r|l.join(r)} || heap_fact_for_snapshot_value(nil)
          future=array_initializer_persistent_fact(source_id,'*',initial,seen)
          writes=@ireps.flat_map do |record|
            instructions(record).select{|i|%w[APPSETIDX APPPUSH].include?(i['op']) && ((Array(i.dig('collection_operation','object_ids'))|Array(i.dig('collection_operation','location_object_ids'))).include?(source_id))}.map do |i|
              array_initializer_entry_seed(record,i['args'][0]+(i['op']=='APPPUSH' ? 1 : 2),i['pc'])
            end
          end
          writes.all? ? ([future]+writes).reduce{|l,r|l.join(r)} : nil
        end
        values << (sources.all? && !sources.empty? ? sources.reduce{|l,r|l.join(r)} : HeapFact.new(type:'unknown',literals:[],points_to:[],versions:['unproved-persistent-array-copy']))
      end
      initial=if selector=='*'
        object.fetch('elements').map{|element|heap_fact_for_snapshot_value(element)}.reduce{|l,r|l.join(r)}
      elsif selector.is_a?(Integer) && selector>=0
        heap_fact_for_snapshot_value(object.fetch('elements')[selector])
      else
        object.fetch('elements').map{|element|heap_fact_for_snapshot_value(element)}.reduce{|l,r|l.join(r)}
      end
      original=original.join(initial) if initial
      value=values.reduce{|l,r|l.join(r)}
      value=value.join(heap_fact_for_snapshot_value(nil)) if selector!='*'
      joined=original.join(value)
      # The entry is a type invariant, never a constant-value observation.
      # Empty seed literals mean unbounded values, not an empty alternative.
      HeapFact.new(type:joined.type,literals:[],points_to:joined.points_to,
        versions:joined.versions|['persistent-initializer-entry'])
    end

    alias_method :snapshot_before_persistent_initializer, :snapshot_heap_facts
    def snapshot_heap_facts
      result=snapshot_before_persistent_initializer
      # Relative and initially out-of-range reads need a real entry location
      # too. Seeding a missing physical slot as nil later would discard the
      # persistent element union used by the type solver.
      Array(@app_collection_fact_keys&.keys).each do |kind,oid,selector|
        next unless kind=='Array.slot' && !result.key?([kind,oid,selector])
        empty=heap_fact_for_snapshot_value(nil)
        object=@object_by_id[oid]
        if selector=='*' && object && object['kind']=='Array' && !object['shape_identity_only']
          empty=object.fetch('elements').map{|e|heap_fact_for_snapshot_value(e)}.reduce{|l,r|l.join(r)} || empty
          result[[kind,oid,selector]]=empty
        end
        value=array_initializer_persistent_fact(oid,selector,empty)
        result[[kind,oid,selector]]=value unless value.equal?(empty)
      end
      result.each do |(kind,oid,selector),fact|
        result[[kind,oid,selector]]=array_initializer_persistent_fact(oid,selector,fact) if kind=='Array.slot'
      end
      result
    end

    alias_method :entry_before_persistent_initializer, :instance_type_entry
    def instance_type_entry(record,entry)
      entry_before_persistent_initializer(record,entry)
      return entry unless @array_initialize_aot_profile && record['id']==@methods['App#call']
      initial_heap=snapshot_heap_facts
      @app_collection_fact_keys.each do |(kind,oid,selector),key|
        next unless kind=='Array.slot'
        value=entry[key] ? HeapFact.new(type:entry[key].first.to_s,literals:[],points_to:[],versions:[]) : initial_heap[[kind,oid,selector]]
        next unless value
        value=value.join(initial_heap[[kind,oid,selector]]) if initial_heap[[kind,oid,selector]] && selector=='*'
        fact=array_initializer_persistent_fact(oid,selector,value)
        entry[key]=[TypeSet.new(fact.type.split('|')),'persistent-array-initializer']
      end
      entry
    end
    alias_method :reads_before_array_initialize_api, :app_lower_array_index_reads!
    def app_lower_array_index_reads!(record,receiver)
      reads_before_array_initialize_api(record,receiver)
      instructions(record).each do |ins|
        next unless (ins['op']=='SEND0' && %w[freeze frozen? clear].include?(symbol(record,ins['args'][1]))) || (ins['op']=='SEND' && ins['args'][2]==1 && symbol(record,ins['args'][1])=='equal?')
        name=symbol(record,ins['args'][1]);a=ins['args'][0]
        objects=app_receiver_candidates(record,a,ins['pc'],receiver)
        next if objects.empty? || objects.any?{|o|o['kind']!='Array'}
        raise Unsupported,"Array##{name} method lookup overridden" if instance_method_lookup('Array',name)
        if name=='clear' && (objects.any?{|o|o['frozen']} || @ireps.any?{|r|instructions(r).any?{|i|%w[SEND SEND0].include?(i['op']) && symbol(r,i['args'][1])=='freeze'}})
          raise Unsupported,'AOT Array#clear needs a proven unfrozen receiver'
        end
        ins['array_aot_api']={'name'=>name,'object_ids'=>objects.map{|o|o['id']}}
        ins['op']={'freeze'=>'APPARRAYFREEZE','clear'=>'APPARRAYCLEAR','frozen?'=>'APPARRAYFROZEN','equal?'=>'APPARRAYIDENTITY'}[name]
        ins['args']=name=='frozen?' ? [a,a] : (name=='equal?' ? [a,a+1] : [a])
        target=instructions(@ireps.fetch(record['id'])).find{|i|i['pc']==ins['pc']}
        target.replace(Marshal.load(Marshal.dump(ins))) if target
      end
    end

    alias_method :capture_after_before_array_initialize_api, :capture_type_after
    def capture_type_after(record,ins,facts,domain,literals)
      return if %w[APPARRAYFREEZE APPARRAYCLEAR].include?(ins['op'])
      capture_after_before_array_initialize_api(record,ins,facts,domain,literals)
    end
    def array_initialize_guard_steps!(steps,target,test,error)
      steps << {'op'=>'APPARRAYFROZEN','args'=>[test,target]}
      steps << {'op'=>'JMPNOT','args'=>[test,0]};branch=steps.last
      steps << {'op'=>'APPSPLATERROR','args'=>[error],'array_size_error'=>"can't modify frozen Array",'array_error_class'=>'FrozenError'}
      branch['constructor_jump']=steps.length
    end

    def array_initialize_guard_returns!(record,target_slot)
      raise Unsupported,'initializer block reused by multiple acceptance sites' if record['array_initializer_guard']
      record['array_initializer_guard']=true
      old=instructions(record);expanded=[];entries={};jumps={};temp=record['nregs']
      raise Unsupported,'initializer block guard exceeds register ABI' if temp+3>255
      old.each_with_index do |ins,index|
        entries[ins['pc']]=expanded.length;steps=[]
        if %w[RETURN RETNIL RETTRUE RETFALSE].include?(ins['op'])
          steps << {'op'=>'GETUPVAR','args'=>[temp,target_slot,0]}
          array_initialize_guard_steps!(steps,temp,temp+1,temp+2)
        end
        steps << Marshal.load(Marshal.dump(ins))
        start=expanded.length
        steps.each{|s|s['constructor_target']=start+s.delete('constructor_jump') if s.key?('constructor_jump');expanded<<s}
        jumps[steps.last.object_id]=jump_target(ins,old[index+1]&.fetch('pc') || record['ilen']) if %w[JMP JMPUW JMPIF JMPNOT JMPNIL].include?(ins['op'])
      end
      entries[record['ilen']]=expanded.length
      expanded.each_with_index do |ins,index|
        ins['pc']=index
        if ins.key?('constructor_target')
          to=ins.delete('constructor_target');ins['args'][1]=to-index-1;ins['aot_jump_target']=to
        elsif jumps.key?(ins.object_id)
          to=entries.fetch(jumps[ins.object_id]);operand=%w[JMP JMPUW].include?(ins['op']) ? 0 : 1
          ins['args'][operand]=to-index-1;ins['aot_jump_target']=to
        end
      end
      record.fetch('catch_handlers',[]).each{|h|%w[begin end target].each{|k|h[k]=entries.fetch(h[k])}}
      record['instructions']=expanded;record['ilen']=expanded.length;record['nregs']=temp+3
    end
    alias_method :receiver_before_array_initialize_loop, :app_receiver_candidates
    def app_receiver_candidates(record,register,pc,receiver,seen=Set.new)
      definition=app_reference_definition(record,register,pc)
      if definition && definition['op']=='GETUPVAR'
        owner=record;boundary=definition['pc'];slot=definition['args'][1]
        (definition['args'][2]+1).times do
          parents=@snapshot['ireps'].select{|r|r['children'].include?(owner['id'])}
          return [] unless parents.one?
          parent=parents.first
          creator=instructions(parent).find{|i|%w[BLOCK LAMBDA].include?(i['op']) && parent['children'][i['args'][1]]==owner['id']}
          boundary=creator ? creator['pc'] : parent['ilen'];owner=parent
        end
        found=receiver_before_array_initialize_loop(owner,slot,boundary,receiver,seen)
        @ireps.each do |writer|
          instructions(writer).each do |ins|
            next unless ins['op']=='SETUPVAR' && ins['args'][1]==slot
            target,_creator=array_initializer_capture_owner(writer,ins['args'][2])
            next unless target && target['id']==owner['id']
            found+=receiver_before_array_initialize_loop(writer,ins['args'][0],ins['pc'],receiver,seen)
          end
        end
        instructions(owner).each do |ins|
          next unless ins['pc']>boundary && last_register_def([ins],slot,owner['ilen'])
          found+=receiver_before_array_initialize_loop(owner,slot,ins['pc']+1,receiver,seen)
        end
        found=found.uniq{|o|o['id']}
        return found unless found.empty?
      end
      if definition && definition['array_initialize_loop']
        return receiver_before_array_initialize_loop(record,definition['args'][0],definition['pc'],receiver,seen)
      end
      receiver_before_array_initialize_loop(record,register,pc,receiver,seen)
    end

    alias_method :discover_before_array_initialize_loop, :app_discover_iteration!
    def app_discover_iteration!(record,ins,receiver)
      init=ins['array_initialize_loop']
      return discover_before_array_initialize_loop(record,ins,receiver) unless init
      @array_initialize_aot_profile=true
      a=ins['args'][0]
      objects=app_receiver_candidates(record,a,ins['pc'],receiver)
      raise Unsupported,'Array initialization receiver must be Array' if objects.empty? || objects.any?{|o|o['kind']!='Array'}
      definition=app_reference_definition(record,a+1,ins['pc'])
      raise Unsupported,'Array initialization requires a direct block' unless definition && definition['op']=='BLOCK'
      block=record['children'][definition['args'][1]]
      seed=HeapFact.new(type:'integer',literals:[],points_to:[],versions:['native-initializer-index'])
      data=init.merge('mode'=>1,'object_ids'=>objects.map{|o|o['id']},'element_seed'=>seed,'block_pc'=>definition['pc'],'block_irep'=>block,'block_register'=>a+1)
      (@app_iteration_sites ||= {})[[record['id'],ins['pc']]]=data
    end

    alias_method :collections_before_initializer_copy, :prepare_app_collection_operations!
    def prepare_app_collection_operations!(originals)
      collections_before_initializer_copy(originals)
      @app_receiver_contexts.each do |id,context|
        instructions(@ireps.fetch(id)).each do |ins|
          data=ins['array_initialize_copy'];next unless data
          %w[target source].each do |name|
            objects=context['object_ids'].flat_map{|oid|app_receiver_candidates(originals.fetch(id),data.fetch(name+'_register'),ins['pc'],@object_by_id.fetch(oid))}.uniq{|o|o['id']}
            raise Unsupported,'Array initializer copy requires proven Array identities' if objects.empty? || objects.any?{|o|o['kind']!='Array'}
            data[name+'_ids']=objects.map{|o|o['id']}
          end
          ins['collection_operation']={'kind'=>'Array.slot','object_ids'=>data['target_ids'],'selector'=>'*','receiver_register'=>data['target_register']}
          @array_initialize_aot_profile=true
        end
      end
    end

    alias_method :facts_before_initializer_copy, :prepare_app_collection_facts!
    def prepare_app_collection_facts!
      facts_before_initializer_copy
      key=@app_collection_fact_keys.values.min.to_i-1
      @ireps.each do |record|
        instructions(record).each do |ins|
          data=ins['array_initialize_copy'];next unless data
          (data['source_ids']+data['target_ids']).uniq.each do |oid|
            loc=['Array.slot',oid,'*'];next if @app_collection_fact_keys.key?(loc)
            @app_collection_fact_keys[loc]=key;key-=1
          end
        end
      end
    end

    def array_initializer_target_ids(ins)
      physical=ins['array_initialize_copy'] ? ins['array_initialize_copy']['target_ids'] : ins['app_iteration']['object_ids']
      data=ins['array_initialize_copy'] ? ins['collection_operation'] : ins['iteration_collection_location']
      physical | Array(data && data['location_object_ids'])
    end

    alias_method :input_before_array_initialize_loop, :app_iteration_current_input!
    def app_iteration_current_input!(record,ins,operation,state)
      return input_before_array_initialize_loop(record,ins,operation,state) unless ins['array_initialize_loop']
      operation['iteration_input_proof']={'phase'=>'native initializer index; Integer in 0...count','element'=>ins['app_iteration']['element_seed'].manifest}
    end

    alias_method :emit_before_array_initialize_loop, :emit_saved_proc_call
    def emit_saved_proc_call(record,ins,binding)
      type,effects,code=emit_before_array_initialize_loop(record,ins,binding)
      data=ins['array_initialize_loop'];return [type,effects,code] unless data
      call="(call $app_array_iterate (local.get $ctx) #{get(ins['args'][0])} (i64.const 0) #{get(ins['app_iteration']['block_register'])} (i32.const 1))"
      replacement=if data['fill_register']
        "(call $app_array_initialize_fill #{get(ins['args'][0])} #{get(data['count_register'])} #{get(data['fill_register'])})"
      else
        "(call $app_array_initialize_loop (local.get $ctx) #{get(ins['args'][0])} #{get(data['count_register'])} #{get(ins['app_iteration']['block_register'])} (i32.const #{data['clear_zero'] ? 1 : 0}))"
      end
      raise Unsupported,'Array initializer native call emission missing' unless code.include?(call)
      effects=effects.merge('writes'=>Array(effects['writes'])|['current.Array.element','current.Array.length'],'allocs'=>Array(effects['allocs'])|['arena.Array.payload'])
      [type,effects,code.sub(call,replacement)]
    end

    alias_method :array_runtime_before_initializer_copy, :app_array_runtime_wat
    def app_array_runtime_wat
      wat=array_runtime_before_initializer_copy
      return wat unless @array_constructor_sites&.any?{|site|site['lowering']=='initialize-copy'}
      wat + <<~WAT
        (func $app_array_initialize_copy (param $target i64) (param $source i64) (result i64)
          (local $p i32) (local $q i32) (local $n i32)
          (local.set $p (call $app_collection_ptr (local.get $target) (i32.const 2)))
          (local.set $q (call $app_collection_ptr (local.get $source) (i32.const 2)))
          (call $app_collection_mutable (local.get $p))
          (local.set $n (i32.load offset=32 (local.get $q)))
          (call $app_collection_reserve (local.get $p) (local.get $n) (i32.const 8) (i32.const 131000))
          (memory.copy (i32.load offset=40 (local.get $p)) (i32.load offset=40 (local.get $q)) (i32.mul (local.get $n) (i32.const 8)))
          (i32.store offset=32 (local.get $p) (local.get $n)) (local.get $target))
      WAT
    end

    alias_method :runtime_before_array_initialize_loop, :app_iteration_runtime_wat
    def app_iteration_runtime_wat
      wat=runtime_before_array_initialize_loop
      return wat unless @array_initialize_aot_profile
      wat+ArrayInitializeRuntimeNativeIR.write
    end



































    alias_method :creation_types_before_array_initialize_target, :app_collection_created_types!
    def app_collection_created_types!(record,ins,before,state)
      return creation_types_before_array_initialize_target(record,ins,before,state) unless ins['array_initialize_target']
      oid=ins.fetch('app_collection_site')['site_id']
      @app_collection_fact_keys.each do |(kind,id,selector),key|
        next unless kind=='Array.slot' && id==oid
        state[key]=[TypeSet.new(selector=='*' ? [] : [:nil]), 'initializer-empty-target']
      end
    end

    def array_initialize_callback_fact(record,ins)
      value=hash_iteration_callback_fact(record,ins)
      return value unless value.type.empty?
      analyses=(@capture_context_analyses || {}).select{|key,_|key[2]==[record['id'],ins['pc']]}.values
      types=analyses.flat_map{|analysis|analysis[:outcomes].select(&:normal?).filter_map(&:value_types)}.reduce(TypeSet.new([])){|l,r|l.union(r)}
      HeapFact.new(type:types.to_s,literals:[],points_to:[],versions:['provisional-initializer-result'])
    end

    alias_method :type_before_array_initialize_loop, :capture_type_before
    def capture_type_before(record,ins,facts,domain,phase,last:)
      if (register=ins['array_block_argument'])
        types=facts[register]&.first
        raise Unsupported,'Array block argument requires current Proc, literal block or nil; to_proc conversion is not proved' unless types && !types.atoms.empty? && types.atoms.all?{|kind|kind==:block || (kind==:nil && !ins['array_block_converted']) || saved_proc_kind?(kind)}
      end
      if %w[APPARRAYFROZEN APPARRAYIDENTITY].include?(ins['op'])
        if ins['op']=='APPARRAYFROZEN'
          receiver=facts[ins['args'][1]]&.first
          raise Unsupported,'Array frozen guard requires Array on every path' unless receiver && !receiver.atoms.empty? && receiver.atoms.all?{|kind|kind.to_s.start_with?('saved_array_')}
        end
        facts[ins['args'][0]]=[TypeSet.new([:bool]),'current-array-frozen-flag']
        return true
      end
      if %w[APPARRAYFREEZE APPARRAYCLEAR].include?(ins['op'])
        current=facts.fetch(ins['args'][0]).first
        ids=current.atoms.flat_map{|kind|kind.to_s.start_with?('saved_array_') ? saved_object_ids(kind) : []}
        raise Unsupported,'Array API current receiver differs from its proven binding' if ids.empty? || (ids-ins['array_aot_api']['object_ids']).any?
        if ins['op']=='APPARRAYCLEAR'
          @app_collection_fact_keys.each do |(kind,oid,selector),key|
            next unless kind=='Array.slot' && ids.include?(oid)
            type=TypeSet.new(selector=='*' ? [] : [:nil])
            type=type.union(facts[key].first) if ids.length>1 && facts[key]
            facts[key]=[type,'current-array-clear']
          end
        end
        return true
      end
      if ins['array_initialize_zero_clear']
        types=facts[ins['args'][1]]&.first
        ids=types.atoms.flat_map{|kind|saved_object_ids(kind)}
        @app_collection_fact_keys.each do |(kind,oid,selector),key|
          facts[key]=[TypeSet.new(selector=='*' ? [] : [:nil]),'zero-array-clear'] if kind=='Array.slot' && ids.include?(oid)
        end
      end
      if ins['array_constructor_copy_check']
        source=facts.fetch(ins['args'][1]).first
        raise Unsupported,'Array.new copy source must be Array on every path' if source.atoms.empty? || source.atoms.any?{|kind|!kind.to_s.start_with?('saved_array_')}
      end
      before=facts.transform_values(&:dup)
      result=type_before_array_initialize_loop(record,ins,facts,domain,phase,last:last)
      if (copy=ins['array_initialize_copy'])
        %w[target source].each do |name|
          type=before.fetch(copy[name+'_register']).first
          raise Unsupported,'Array initializer copy operand must be Array on every path' if type.atoms.empty? || type.atoms.any?{|kind|!kind.to_s.start_with?('saved_array_')}
          ids=type.atoms.flat_map{|kind|saved_object_ids(kind)}
          raise Unsupported,'Array initializer copy binding changed' if (ids-copy[name+'_ids']).any?
        end
        values=copy['source_ids'].filter_map{|oid|before[@app_collection_fact_keys[['Array.slot',oid,'*']]]&.first}.reduce(TypeSet.new([])){|l,r|l.union(r)}
        @app_collection_fact_keys.each do |(kind,oid,selector),key|
          next unless kind=='Array.slot' && array_initializer_target_ids(ins).include?(oid)
          incoming=selector=='*' ? values : values.union(TypeSet.new([:nil]))
          facts[key]=[(copy['target_ids'].length>1 && before[key] ? incoming.union(before[key].first) : incoming),'array-initializer-copy']
        end
      end
      data=ins['array_initialize_loop'];return result unless data
      actual=before.fetch(ins['args'][0]).first.atoms.flat_map{|kind|kind.to_s.start_with?('saved_array_') ? saved_object_ids(kind) : []}
      raise Unsupported,'Array initialization receiver binding changed' if actual.empty? || (actual-ins['app_iteration']['object_ids']).any?
      count=before[data['count_register']]&.first
      raise Unsupported,'Array initialization size must be Integer on every path' unless count && count.atoms==[:integer]
      value=data['fill_register'] ? before.fetch(data['fill_register']).first : TypeSet.new(array_initialize_callback_fact(record,ins).type.split('|'))
      ids=array_initializer_target_ids(ins)
      @app_collection_fact_keys.each do |(kind,oid,selector),key|
        next unless kind=='Array.slot' && ids.include?(oid)
        type=selector=='*' ? value : value.union(TypeSet.new([:nil]))
        type=type.union(before[key].first) if before[key] && (!data['fill_register'] || ins['app_iteration']['object_ids'].length>1)
        facts[key]=[type,"array-initializer:#{ins['pc']}"]
      end
      result
    end

    alias_method :edge_before_array_initialize_loop, :capture_type_edge
    def capture_type_edge(record,ins,transfer,facts,domain,payloads,phase)
      result=edge_before_array_initialize_loop(record,ins,transfer,facts,domain,payloads,phase)
      if ins['array_initialize_loop']
        data=ins['array_initialize_loop']
        value=data['fill_register'] ? facts.fetch(data['fill_register']).first : TypeSet.new(array_initialize_callback_fact(record,ins).type.split('|'))
        @app_collection_fact_keys.each do |(kind,oid,selector),key|
          next unless kind=='Array.slot' && array_initializer_target_ids(ins).include?(oid)
          type=selector=='*' ? value : value.union(TypeSet.new([:nil]))
          facts[key]=[data['fill_register'] && ins['app_iteration']['object_ids'].length==1 ? type : type.union(facts[key]&.first || TypeSet.new([])), 'initializer-prefix']
        end
      end
      result
    end

    alias_method :bound_heap_before_array_initializer_store, :apply_bound_heap_payload!
    def apply_bound_heap_payload!(record,ins,operation,state,symbolic,payload,**options)
      result=bound_heap_before_array_initializer_store(record,ins,operation,state,symbolic,payload,**options)
      # The callback may clear or rebind a captured Array. On NORMAL the native
      # initializer then stores the callback result into its original receiver.
      # Replay that store after the callback effects, never on abrupt exits.
      if ins['array_initialize_loop'] && !ins['array_initialize_loop']['fill_register'] && options.fetch(:outcome_kind,'NORMAL')=='NORMAL' && payload
        app_collection_created!(record,ins,operation,state,symbolic,{capture_values:{}})
      end
      result
    end

    alias_method :heap_before_array_initialize_loop, :app_collection_created!
    def app_collection_created!(record,ins,operation,state,symbolic,capture_before)
      heap_before_array_initialize_loop(record,ins,operation,state,symbolic,capture_before)
      if (copy=ins['array_initialize_copy'])
        values=copy['source_ids'].filter_map{|oid|state[['Array.slot',oid,'*']]}.reduce{|l,r|l.join(r)} || HeapFact.new(type:'',literals:[],points_to:[],versions:['empty-source'])
        lengths=copy['source_ids'].filter_map{|oid|state[['Array.length',oid,'length']]}.reduce{|l,r|l.join(r)}
        @app_collection_fact_keys.each_key do |kind,oid,selector|
          next unless kind=='Array.slot' && array_initializer_target_ids(ins).include?(oid)
          key=[kind,oid,selector];fact=selector=='*' ? values : values.join(heap_fact_for_snapshot_value(nil))
          fact=state[key].join(fact) if state[key] && copy['target_ids'].length>1
          state[key]=fact;symbolic[key]=[{'source_pc'=>ins['pc'],'fact'=>fact}]
        end
        array_initializer_target_ids(ins).each do |oid|
          key=['Array.length',oid,'length'];state[key]=lengths || HeapFact.new(type:'integer',literals:[],points_to:[],versions:['array-copy-length']);symbolic[key]=[{'source_pc'=>ins['pc'],'fact'=>state[key]}]
        end
      end
      if ins['op']=='APPARRAYCLEAR' || ins['array_initialize_zero_clear']
        ids=ins['array_initialize_zero_clear'] ? capture_before[:capture_values].fetch(ins['args'][1]).points_to : (capture_before[:capture_values][ins['args'][0]]&.points_to || ins['array_aot_api']['object_ids'])
        ids.each do |oid|
          state.keys.select{|kind,id,_|kind=='Array.slot' && id==oid}.each do |key|
            fact=key.last=='*' ? HeapFact.new(type:'',literals:[],points_to:[],versions:['current-array-clear']) : heap_fact_for_snapshot_value(nil)
            fact=state[key].join(fact) if ids.length>1 && state[key]
            state[key]=fact;symbolic[key]=[{'source_pc'=>ins['pc'],'fact'=>fact}]
          end
          key=['Array.length',oid,'length'];previous=state[key]
          literals=ids.length>1 && previous ? (previous.literals.empty? ? [] : previous.literals|[0]) : [0]
          state[key]=HeapFact.new(type:'integer',literals:literals,points_to:[],versions:['current-array-clear']);symbolic[key]=[{'source_pc'=>ins['pc'],'fact'=>state[key]}]
        end
      end
      return unless ins['array_initialize_loop']
      data=ins['array_initialize_loop']
      fill=data['fill_register'] && capture_before[:capture_values].fetch(data['fill_register'])
      values=fill ? HeapFact.new(type:fill.types.to_s,literals:fill.literals,points_to:fill.points_to,versions:['initializer-fill']) : array_initialize_callback_fact(record,ins)
      array_initializer_target_ids(ins).each do |oid|
        @app_collection_fact_keys.each_key do |kind,id,selector|
          next unless kind=='Array.slot' && id==oid
          key=[kind,id,selector];fact=selector=='*' ? values : values.join(heap_fact_for_snapshot_value(nil))
          fact=state[key].join(fact) if state[key] && (!fill || ins['app_iteration']['object_ids'].length>1)
          state[key]=fact;symbolic[key]=[{'source_pc'=>ins['pc'],'fact'=>fact}]
        end
        key=['Array.length',oid,'length'];state[key]=HeapFact.new(type:'integer',literals:[],points_to:[],versions:["array-initializer:#{ins['pc']}"])
        symbolic[key]=[{'source_pc'=>ins['pc'],'fact'=>state[key]}]
      end
    end
  end
end
