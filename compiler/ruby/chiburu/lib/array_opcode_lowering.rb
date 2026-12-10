# frozen_string_literal: true
require_relative 'packed_keywords'
require_relative 'packed_arguments'
module ChiburuPrototype
  class WatGenerator
    ARRAY_EXPANSION_OPS=%w[ARYCAT ARYPUSH ARYSPLAT AREF ASET APOST].freeze
    alias_method :prepare_before_array_opcodes, :prepare_instance_receivers!
    def prepare_instance_receivers!
      lower_literal_packed_keywords! if @snapshot['schema_version']==4
      if @snapshot['schema_version']==4 && @ireps.any?{|r|instructions(r).any?{|i|ARRAY_EXPANSION_OPS.include?(i['op']) || (%w[SEND SSEND SENDB SSENDB].include?(i['op']) && (i['args'][2].to_i&15)==15) || i['op']=='SETIDX' || (%w[SEND SEND0].include?(i['op']) && %w[[]= << push join size length empty? chomp chop reverse to_i to_int ceil floor round truncate succ next pred abs zero? positive? negative? odd? even? to_sym intern].include?(symbol(r,i['args'][1])))}}
        lower_array_opcodes!
        @arithmetic_profile=true
        prepare_singleton_catalog!
        @app_allocation_requested=true;@app_collection_requested=true;@app_returned_reference_requested=true
        prepare_app_instance_contexts!
        prepare_scalar_method_aliases!
      else
        prepare_before_array_opcodes
      end
    end

    def scalar_splat_method_defined?(klass)
      return @snapshot.fetch('methods')['NilClass#to_a'] && instance_method_lookup('NilClass','to_a') if klass=='NilClass'
      owner=@snapshot.fetch('classes').key?(klass) ? klass : 'Object'
      instance_method_lookup(owner,'to_a')
    end

    def app_lower_array_index_reads!(record,receiver)
      return unless @array_opcode_sites && !@array_opcode_sites.empty?
      instructions(record).each do |ins|
        next unless ins['op']=='SEND' && ins['args'][2]==1 && symbol(record,ins['args'][1])=='[]'
        objects=app_receiver_candidates(record,ins['args'][0],ins['pc'],receiver)
        next if objects.empty? || objects.any?{|object|object['kind']!='Array'}
        next if instance_method_lookup('Array','[]')
        ins['array_send_source_opcode']='SEND'
        ins['op']='GETIDX';ins['args']=[ins['args'][0]]
        destination=instructions(@ireps.fetch(record['id'])).find{|entry|entry['pc']==ins['pc']}
        destination.replace(Marshal.load(Marshal.dump(ins))) if destination
        @app_reference_reaching_cache={}
      end
    end

    # Transfer vector lengths through proved callable effects.
    # Element values remain live reads; this never reuses their old contents.
    def transfer_array_shapes_through_call?(record,ins,registers,shapes,argument_values:nil)
      closure=if %w[SEND SEND0].include?(ins['op']) && symbol(record,ins['args'][1])=='call'
        return false if instance_method_lookup('Proc','call')
        proc_api_static_closure(record,ins['args'][0],ins['pc'])
      elsif %w[SSEND SSEND0].include?(ins['op']) && (id=@methods["App##{symbol(record,ins['args'][1])}"])
        {'irep'=>id,'strict'=>true,'method'=>true}
      end
      return false unless closure
      callee=@ireps.fetch(closure.fetch('irep'))
      return false if ins['args'][2].to_i>=15 && !argument_values
      return false if proc_entry_spec(callee).values_at(:keywords,:keyword_rest).any?{|count|count!=0}
      rebound=nil;active_path=nil;reset_vectors=Set.new
      entry=ClosureValues::PositionalEntry.bind(instructions(callee).first['args'][0],
        argument_values || (1..proc_argc(ins)).map{|index|registers[ins['args'][0]+index]},strict:closure['strict'],
        array_elements:->(identity){Array.new(shapes[identity]) if shapes[identity].is_a?(Integer)},
        make_array:->(_values){nil})
      bindings=Array(entry[:values]).each_with_index.to_h{|value,index|[index+1,value]}
      receiver_identity=lambda do |register,pc|
        definition=proc_api_unique_definition(callee,register,pc)
        if definition && definition['op']=='GETUPVAR' && definition['args'][2]==0 && record['children'].include?(callee['id'])
          next rebound[definition['args'][1]]
        end
        next nil unless active_path
        current=register;cursor=pc;seen=Set.new
        loop do
          break nil unless seen.add?([current,cursor])
          definition=last_register_def(active_path,current,cursor)
          break bindings[current] unless definition
          break nil unless definition['op']=='MOVE'
          current=definition['args'][1];cursor=definition['pc']
        end
      end
      pure=%w[ENTER NOP DEBUG MOVE LOADNIL LOADTRUE LOADFALSE LOADI8 LOADINEG LOADI__1 LOADI_0 LOADI_1 LOADI_2 LOADI_3 LOADI_4 LOADI_5 LOADI_6 LOADI_7 LOADI16 LOADI32 LOADL LOADSYM STRING GETUPVAR GETIV RETURN RETURN_BLK RETSELF RETNIL RETTRUE RETFALSE JMP JMPUW JMPIF JMPNOT JMPNIL]
      spec=proc_entry_spec(callee);argc=argument_values ? argument_values.length : proc_argc(ins)
      if ClosureValues::PositionalEntry.arity_error(spec,argc,strict:closure['strict'])
        return !closure['method']
      end
      handled=!callee.fetch('catch_handlers',[]).empty?
      return false if callee.fetch('catch_handlers',[]).any?{|handler|catch_field(handler,'type')!=0}
      paths=finite_callable_paths(callee)
      straight=!!paths
      return false if handled && !paths
      paths ||= [instructions(callee)]
      states=[{}]
      shapes.each do |identity,length|
        choices=Array(length)
        return false if states.length*choices.length*paths.length>64
        states=states.flat_map{|state|choices.map{|value|state.merge(identity=>value)}}
      end
      outcomes=[]
      proved=paths.product(states).all? do |path,initial_shapes|
        active_path=path
        revised=initial_shapes.dup;rebound=registers.dup;may_raise=false
        valid=path.all? do |op|
          name=op['op']
          next true if pure.include?(name) || (handled && %w[GETCONST EXCEPT RESCUE RAISEIF].include?(name))
          next true if handled && name=='SSEND' && symbol(callee,op['args'][1])=='raise' && !@snapshot.fetch('methods').keys.any?{|key|key.end_with?('#raise')}
          if name=='SETIDX'
            next false if instance_method_lookup('Array','[]=')
            key_definition=proc_api_unique_definition(callee,op['args'][0]+1,op['pc'])
            key=app_integer_definition(key_definition)
            identity=receiver_identity.call(op['args'][0],op['pc'])
            length=identity && revised[identity]
            next false unless key.is_a?(Integer) && length.is_a?(Integer) && key>=-length
            if key>=length
              next false unless straight && (!may_raise || handled)
              revised[identity]=key+1
            end
            next true
          end
          if %w[ARRAY ARRAY2].include?(name)
            next !op['array_runtime'] && !op['array_dynamic_fill'] && !op['array_initialize_target']
          end
          if name=='SETUPVAR'
            definition=proc_api_unique_definition(callee,op['args'][0],op['pc'])
            next false unless straight && (!may_raise || handled) && op['args'][2]==0 && record['children'].include?(callee['id']) && definition && %w[ARRAY ARRAY2].include?(definition['op'])
            identity=[:proc_rebind,record['id'],ins['pc'],op['args'][1]]
            rebound[op['args'][1]]=identity
            revised[identity]=definition['args'][definition['op']=='ARRAY' ? 1 : 2]
            next true
          end
          if %w[SEND SEND0].include?(name)
            method=symbol(callee,op['args'][1])
            if %w[clear push <<].include?(method)
              identity=receiver_identity.call(op['args'][0],op['pc'])
              count=op['op']=='SEND0' ? 0 : op['args'][2]
              next false unless straight && (!may_raise || handled) && identity && revised[identity].is_a?(Integer) && !instance_method_lookup('Array',method) && count<15 && (method!='clear' || count==0) && (method!='<<' || count==1)
              op['array_proved_push']=count if method=='push' && count>1 && !@snapshot.fetch('methods').keys.any?{|key|key.end_with?('#push')}
              reset_vectors.add(identity) if method=='clear'
              revised[identity]=method=='clear' ? 0 : revised[identity]+count
              next true
            end
            contracts=Components::CORE_CONTRACTS.select{|entry|entry[:method]==(method=='size' ? 'length' : method)}
            may_raise ||= contracts.empty? || contracts.any?{|entry|!Array(entry[:effects][:ruby_raises]).empty?}
            next %w[to_s length size].include?(method) && !@snapshot.fetch('methods').keys.any?{|key|key.end_with?("##{method}") || (method=='to_s' && key.end_with?('#inspect'))}
          end
          if %w[ADD SUB MUL DIV ADDI SUBI ADDILV SUBILV EQ LT LE GT GE].include?(name)
            contracts=Components::CORE_CONTRACTS.select{|entry|Array(entry[:opcodes]).include?(name)}
            may_raise ||= contracts.empty? || contracts.any?{|entry|!Array(entry[:effects][:ruby_raises]).empty?}
            method=GenericReachability::IMPLICIT[name]
            next method && !@snapshot.fetch('methods').keys.any?{|key|key.end_with?("##{method}")}
          end
          false
        end
        outcomes << [revised,rebound] if valid
        valid
      end
      if proved && outcomes.uniq.one?
        shapes.replace(outcomes.first[0]);registers.replace(outcomes.first[1])
      elsif proved && outcomes.map(&:last).uniq.one? && outcomes.map{|value|value.first.keys}.uniq.one?
        joined=outcomes.first[0].keys.to_h do |identity|
          lengths=outcomes.flat_map{|value|Array(value[0][identity])}.uniq.sort
          break nil unless lengths.all?{|length|length.is_a?(Integer) && (0..14).cover?(length)} && lengths.length<=4
          break nil if lengths.length>1 && identity.first==:saved
          [identity,lengths.one? ? lengths.first : lengths]
        end
        proved=!!joined
        if proved
          shapes.replace(joined);registers.replace(outcomes.first[1])
        end
      else
        proved=false
      end
      (@array_shape_reset_vectors ||= Set.new).merge(reset_vectors) if proved
      proved
    end

    # Reuse the RITE CFG. Finite alternatives may join only when their
    # receiver identities and lengths agree; cycles retain the old proof.
    def array_shape_rescue_class(record,handler)
      list=instructions(record);start=list.index{|op|op['pc']==catch_field(handler,'target')}
      rescue_index=(start...list.length).find{|index|list[index]['op']=='RESCUE'}
      return nil unless rescue_index
      rescue_op=list[rescue_index]
      load=list[start...rescue_index].reverse.find{|op|op['op']=='GETCONST' && op['args'][0]==rescue_op['args'][1]}
      load && symbol(record,load['args'][1])
    end

    def array_shape_exception_matches?(name,expected)
      classes=@snapshot.fetch('classes');seen=Set.new
      while name && seen.add?(name)
        return true if name==expected
        parent=classes.dig(name,'super')
        name=parent && classes.find{|_,value|value['id']==parent}&.first
      end
      false
    end

    def finite_callable_paths(record)
      list=instructions(record);by_pc=list.each_with_index.to_h{|op,index|[op['pc'],index]}
      handled=!record.fetch('catch_handlers',[]).empty?
      return nil if handled && record.fetch('catch_handlers').any?{|handler|catch_field(handler,'type')!=0}
      paths=[];queue=[[0,[],Set.new,nil,{}]]
      until queue.empty?
        index,path,seen,pending,known=queue.pop
        return nil if seen.include?(index) || paths.length+queue.length>=64
        op=list[index];return nil unless op
        path=path+[op];seen=seen.dup.add(index);known=known.dup
        a,b=op['args'];name=op['op']
        if %w[RETURN RETSELF RETNIL RETTRUE RETFALSE].include?(name)
          paths << path;next
        end
        return nil if %w[RETURN_BLK BREAK RAISE].include?(name)
        following=list[index+1]&.fetch('pc') || record['ilen']
        exception_names=[];raise_only=false
        if handled
          if name=='DIV'
            exception_names=['ZeroDivisionError']
          elsif name=='SSEND' && symbol(record,b)=='raise'
            return nil if @snapshot.fetch('methods').keys.any?{|key|key.end_with?('#raise')}
            argument=last_register_def(path,a+1,op['pc'])
            return nil unless argument
            if argument['op']=='STRING'
              exception_names=['RuntimeError']
            elsif argument['op']=='GETCONST' && @snapshot.fetch('classes').key?(symbol(record,argument['args'][1]))
              exception_names=[symbol(record,argument['args'][1])]
            else
              return nil
            end
            raise_only=true
          end
          exception_names.each do |exception|
            handler=exception_handler_for(record,op['pc'])
            next unless handler && catch_field(handler,'type')==0 && array_shape_exception_matches?(exception,array_shape_rescue_class(record,handler))
            target=by_pc[catch_field(handler,'target')];return nil unless target
            queue << [target,path,seen,exception,known]
          end
          next if raise_only
          case name
          when 'EXCEPT' then known[a]=[:exception,pending]
          when 'GETCONST' then known[a]=@snapshot.fetch('classes').key?(symbol(record,b)) ? [:class,symbol(record,b)] : nil
          when 'MOVE' then known[a]=known[b]
          when 'LOADNIL' then known[a]=nil
          when 'RESCUE'
            exception=known[a];klass=known[b]
            return nil unless exception&.first==:exception && exception.last && klass&.first==:class
            known[b]=array_shape_exception_matches?(exception.last,klass.last)
          when 'RAISEIF'
            # An unmatched rescue resumes the exceptional exit; it supplies
            # no normal post-call shape. The caller's rescue CFG handles it.
            next if known[a]&.is_a?(Array) && known[a].first==:exception && known[a].last
          else
            known.delete(a) unless %w[JMP JMPUW JMPIF JMPNOT JMPNIL ENTER NOP DEBUG].include?(name)
          end
        end
        targets=case name
        when 'ENTER'
          ClosureValues::PositionalEntry.decode(op['args'][0])[:optional]>0 ? proc_entry_destinations(record) : [following]
        when 'JMP','JMPUW' then [jump_target(op,following)]
        when 'JMPIF','JMPNOT','JMPNIL'
          value=known[a]
          if handled && (value==true || value==false)
            jump=name=='JMPIF' ? value : (name=='JMPNOT' ? !value : false)
            [jump ? jump_target(op,following) : following]
          else
            [following,jump_target(op,following)]
          end
        else [following]
        end
        targets.uniq.each do |target|
          destination=by_pc[target];return nil unless destination
          queue << [destination,path,seen,pending,known]
        end
      end
      paths.empty? ? nil : paths
    end


    # Expand a finite count union before the shared method/Proc binding pass.
    # Every arm reads current elements and calls with a concrete argument count.
    def lower_finite_argument_call!(record,ins,array_register,lengths,steps,fresh,emit,read)
      raise Unsupported,'finite argument count exceeds positional ABI' unless lengths.all?{|count|count.is_a?(Integer) && (0..14).cover?(count)}
      raise Unsupported,'finite argument guard requires sealed Array#length and Integer#==' if lengths.length>1 && (instance_method_lookup('Array','length') || instance_method_lookup('Integer','=='))
      channel=AppKeywordEntry.decode_call(ins['args'][2])
      raise Unsupported,'packed keyword Hash requires a separate channel proof' if channel[:packed_keywords]
      keyword_count=channel[:keyword_count]
      explicit_block=%w[SENDB SSENDB].include?(ins['op'])
      source=fresh.call;emit.call('MOVE',[source,array_register])
      receiver=fresh.call
      if %w[SSEND SSENDB].include?(ins['op']) && !last_register_def(instructions(record),ins['args'][0],ins['pc'])
        emit.call('LOADSELF',[receiver])
      else
        emit.call('MOVE',[receiver,ins['args'][0]])
      end
      if explicit_block
        block=fresh.call;emit.call('MOVE',[block,(ins['dynamic_block_register'] || ins['args'][0]+2+keyword_count*2)])
      end
      keyword_registers=(keyword_count*2).times.map do |index|
        slot=fresh.call;emit.call('MOVE',[slot,ins['args'][0]+2+index]);slot
      end
      branches=[]
      if lengths.length>1
        length=fresh.call;emit.call('MOVE',[length,source])
        symbol=record['symbols'].index('length') || record['symbols'].length.tap{record['symbols'] << 'length'}
        emit.call('SEND0',[length,symbol])
        lengths.drop(1).each do |count|
          test=fresh.call;operand=fresh.call
          emit.call('MOVE',[test,length]);emit.call('LOADI16',[operand,count]);emit.call('EQ',[test])
          emit.call('JMPIF',[test,0]);branches << [steps.last,count]
        end
      end
      finishes=[]
      ([lengths.first]+lengths.drop(1)).each_with_index do |count,index|
        branches[index-1][0]['splat_jump']=steps.length if index>0
        call=fresh.call;(count+keyword_count*2).times{fresh.call};fresh.call if explicit_block
        emit.call('MOVE',[call,receiver])
        count.times do |offset|
          element=read.call(source,offset)
          steps.last['finite_argument_read']={'count'=>count,'index'=>offset,'source_register'=>source} if lengths.length>1 || ins['argument_snapshot_runtime']
          emit.call('MOVE',[call+offset+1,element])
        end
        keyword_registers.each_with_index{|slot,index|emit.call('MOVE',[call+count+1+index,slot])}
        emit.call('MOVE',[call+count+1+keyword_count*2,block]) if explicit_block
        copy=Marshal.load(Marshal.dump(ins))
        %w[proc_argument_array_register proc_argument_array_length curry_extra_by_context].each{|key|copy.delete(key)}
        copy['args']=[call,ins['args'][1],count+(keyword_count<<4)]
        copy['dynamic_block_register']=call+count+1 if explicit_block && copy['dynamic_keyword_register']
        copy['finite_argument_arm']={'counts'=>lengths,'count'=>count,'source_register'=>source}
        steps << copy;emit.call('MOVE',[ins['args'][0],call]);emit.call('JMP',[0]);finishes << steps.last
      end
      finishes.each{|jump|jump['splat_jump']=steps.length}
      emit.call('NOP',[])
    end

    # Expand finite shape operations into the established Array allocation,
    # element read/write and push transfers. Every new register is private.
    def prune_proved_array_coercions!(record)
      list=instructions(record)
      list.each_with_index do |ins,index|
        next unless ins['splat_coercion'] && ins['op']=='MOVE'
        definition,_=trace_move_def(list,ins['args'][1],ins['pc'])
        next unless definition && %w[ARRAY ARRAY2].include?(definition['op'])
        next if list.any?{|i| i['pc']>definition['pc'] && i['pc']<ins['pc'] && %w[JMP JMPIF JMPNOT JMPNIL JMPUW SEND SEND0 SSEND SSENDB SENDB BLKCALL].include?(i['op'])}
        branch=list[index+2]
        next unless branch && branch['op']=='JMPIF' && branch.dig('splat_class_test','class')=='Array'
        target=branch['aot_jump_target']
        next unless target && list.any?{|i|i['pc']==target}
        list[index..].take_while{|i|i['pc']<target}.each{|i|i.replace({'op'=>'NOP','args'=>[],'pc'=>i['pc']})}
      end
    end

    def lower_array_opcodes!(records:nil)
      lower_literal_packed_keywords!(records:records)
      prepare_splat_scalar_methods!
      @array_opcode_sites=[];@array_state_sites=[] unless records
      array_source_records=Marshal.load(Marshal.dump(@ireps))
      (records || @ireps).each do |record|
        prune_proved_array_coercions!(record) if records
        list=instructions(record)
        next unless list.any?{|i|ARRAY_EXPANSION_OPS.include?(i['op']) || (%w[SEND SSEND SENDB SSENDB].include?(i['op']) && (i['args'][2].to_i&15)==15) || i['op']=='SETIDX' || (%w[SEND SEND0].include?(i['op']) && %w[<< push []=].include?(symbol(record,i['args'][1])))}
        registers={};shapes={};constants={};private_vectors=Set.new;request_shapes=Set.new;changed_vectors=Set.new;contents={};expanded=[];scale=10000;jumps={}
        temp=record['nregs'];maximum=temp
        owner=@snapshot.fetch('methods').find{|_,id|id==record['id']}&.first&.split('#',2)&.first
        leaders=list.each_with_index.filter_map{|i,j|jump_target(i,list[j+1]&.fetch('pc') || record['ilen']) if %w[JMP JMPUW JMPIF JMPNOT JMPNIL].include?(i['op'])}.to_set
        receivers=@objects.select{|o|o['kind']=='Instance' && o['class']==owner}
        list.each_with_index do |ins,index|
          a,b,c=ins['args'];op=ins['op'];pc=ins['pc'];steps=[];cursor=temp
          if leaders.include?(pc) then registers.clear;shapes.clear;constants.clear;request_shapes.clear end
          emit=lambda{|name,args|steps<<{'op'=>name,'args'=>args}}
          fresh=lambda{r=cursor;cursor+=1;r}
          read=lambda do |source,offset|
            dest=fresh.call
            if registers[source].is_a?(Array) && registers[source].first==:scalar
              emit.call(offset==0 ? 'MOVE' : 'LOADNIL',offset==0 ? [dest,source] : [dest])
            else
              emit.call('MOVE',[dest,source]);emit.call('LOADI16',[dest+1,offset & 65535]);cursor=[cursor,dest+2].max
              emit.call('GETIDX',[dest])
              steps.last['finite_argument_read']={'count'=>shapes[registers[source]],'index'=>offset,'source_register'=>source,'current_positions'=>request_shapes.include?(registers[source])} if registers[source] && ((registers[source].first==:saved && request_shapes.include?(registers[source])) || changed_vectors.include?(registers[source]))
            end
            dest
          end
          length=lambda do |reg|
            identity=registers[reg];n=identity && shapes[identity]
            next nil unless n.is_a?(Integer)
            if identity.is_a?(Array) && identity.first==:saved && !request_shapes.include?(identity)
              # A captured length is valid only if request code cannot mutate
              # that saved object's length. Unknown receiver calls are not
              # assumed to preserve it.
              writers=array_source_records.any? do |r|
                next false if r['id']==@snapshot.fetch('methods')['App#initialize'] && !array_source_records.any?{|entry|instructions(entry).any?{|call|%w[SEND SEND0 SSEND SSEND0].include?(call['op']) && symbol(entry,call['args'][1])=='initialize'}}
                instructions(r).any? do |i|
                  if i['op']=='SETIV'
                    next @objects.any?{|o|o['kind']=='Instance' && (v=o.fetch('ivars',{})[symbol(r,i['args'][1])]).is_a?(Hash) && identity.last.include?(v['ref'])}
                  end
                  write=%w[ARYCAT ARYPUSH ASET SETIDX].include?(i['op']) || (%w[SEND SEND0 SSEND SSEND0].include?(i['op']) && %w[push << []= concat replace clear pop shift unshift initialize send __send__].include?(symbol(r,i['args'][1])))
                  next false unless write
                  target=i['op']=='ASET' ? i['args'][1] : i['args'][0]
                  origin=last_register_def(instructions(r),target,i['pc'])
                  seen=Set.new
                  while origin && %w[MOVE ARYCAT ARYPUSH].include?(origin['op']) && seen.add?([origin['pc'],target])
                    target=origin['op']=='MOVE' ? origin['args'][1] : origin['args'][0]
                    origin=last_register_def(instructions(r),target,origin['pc'])
                  end
                  next false if origin && %w[ARRAY ARRAY2 ARYSPLAT APOST LOADNIL].include?(origin['op'])
                  if origin && origin['op']=='GETIV'
                    aliases_saved=@objects.any?{|o|o['kind']=='Instance' && (v=o.fetch('ivars',{})[symbol(r,origin['args'][1])]).is_a?(Hash) && identity.last.include?(v['ref'])}
                    # An in-bounds builtin element replacement preserves length.
                    if aliases_saved && !instance_method_lookup('Array','[]=') && (i['op']=='SETIDX' || i['op']=='ASET' || (%w[SEND SEND0].include?(i['op']) && symbol(r,i['args'][1])=='[]='))
                      key=i['op']=='ASET' ? i['args'][2] : app_integer_definition(last_register_def(instructions(r),i['args'][0]+1,i['pc']) || {})
                      next false if key.is_a?(Integer) && key>=-n && key<n
                    end
                    next aliases_saved
                  end
                  true
                end
              end
              next nil if writers
            end
            n
          end
          array=lambda do |destination,values|
            base=fresh.call;cursor=[cursor,base+values.length].max
            values.each_with_index{|v,i|emit.call('MOVE',[base+i,v])}
            emit.call('ARRAY',[base,values.length]);emit.call('MOVE',[destination,base])
            identity=[:new,record['id'],pc,destination];registers[destination]=identity;shapes[identity]=values.length;contents[identity]=values.map{|slot|registers[slot]}
          end
          protected_shapes=shapes.select{|identity,_|private_vectors.include?(identity)}
          before_shapes=shapes.dup
          prior_identity=registers[a]
          case op
          when /\ALOADI/, 'STRING','LOADNIL','LOADTRUE','LOADFALSE'
            registers[a]=[:scalar,op=='LOADNIL' ? 'NilClass' : (op=='STRING' ? 'String' : (%w[LOADTRUE LOADFALSE].include?(op) ? (op=='LOADTRUE' ? 'TrueClass' : 'FalseClass') : 'Integer'))]
            shapes[registers[a]]=1
            constants[a]=app_integer_definition(ins)
          when 'MOVE'
            registers[a]=registers[b];constants[a]=constants[b]
          when 'ARRAY','ARRAY2'
            elements=(op=='ARRAY' ? b : c).times.map{|offset|registers[(op=='ARRAY' ? a : b)+offset]}
            registers[a]=[:new,record['id'],pc,a];shapes[registers[a]]=op=='ARRAY' ? b : c unless ins['array_dynamic_fill'] || ins['array_initialize_target']
            contents[registers[a]]=elements
          when 'GETIV'
            values=receivers.map{|o|o.fetch('ivars',{})[symbol(record,b)]}
            arrays=values.filter_map{|v|v.is_a?(Hash) && @object_by_id[v['ref']]}.select{|o|o['kind']=='Array'}
            if !values.empty? && arrays.length==values.length
              registers[a]=[:saved,arrays.map{|o|o['id']}.sort];shapes[registers[a]] ||= arrays.first['elements'].length if arrays.map{|o|o['elements'].length}.uniq.one?
            elsif !values.empty? && values.all?{|v| !v.is_a?(Hash) || (@object_by_id[v['ref']] && @object_by_id[v['ref']]['kind']=='String')}
              kinds=values.map{|v|v.nil? ? 'NilClass' : (v==true ? 'TrueClass' : (v==false ? 'FalseClass' : (v.is_a?(Integer) ? 'Integer' : 'String')))}.uniq
              registers[a]=[:scalar,kinds.first] if kinds.one?;shapes[registers[a]]=1 if kinds.one?
            else
              registers.delete(a)
            end
          when 'ARYPUSH'
            contents[registers[a]]+=b.times.map{|offset|registers[a+1+offset]} if contents[registers[a]]
            symbol_index=record['symbols'].index('push') || record['symbols'].length.tap{record['symbols']<<'push'}
            b.times do |i|
              call=fresh.call;emit.call('MOVE',[call,a]);emit.call('MOVE',[call+1,a+1+i]);cursor=[cursor,call+2].max
              emit.call('SEND',[call,symbol_index,1])
              steps.last['array_opcode_index']=shapes[registers[a]]+i if registers[a] && shapes[registers[a]].is_a?(Integer) && registers[a].first==:new
            end
            shapes[registers[a]]+=b if registers[a] && shapes[registers[a]].is_a?(Integer)
            if registers[a] && shapes[registers[a]].is_a?(Array)
              shapes[registers[a]]=shapes[registers[a]].map{|value|value+b}.uniq.sort
            end
          when 'ARYCAT'
            # mrbc uses nil as the empty destination of a packed argument list.
            # Materialize that destination before reading and appending the RHS.
            nil_destination=registers[a]==[:scalar,'NilClass']
            next_call=list[index+1]
            # Borrow across block preparation only when no user code can run.
            # Effectful block expressions must keep the earlier splat snapshot.
            unless next_call && %w[SEND SSEND SENDB SSENDB].include?(next_call['op'])
              next_call=list.drop(index+1).first(8).find do |entry|
                if %w[SEND SSEND SENDB SSENDB].include?(entry['op'])
                  break entry if entry['args'][0]+1==a && entry['args'][2]==15
                  break nil
                end
                break nil unless %w[MOVE GETIV LOADNIL BLOCK LAMBDA].include?(entry['op']) && entry['args'][0]!=a
                false
              end
            end
            packed_destination=next_call && next_call['proc_argument_array_register']==a && registers[a]&.first==:new && shapes[registers[a]].is_a?(Integer)
            identity=registers[a+1]
            if identity&.first==:scalar && scalar_splat_method_defined?(identity.last)
              coerce_splat_steps!(record,steps,a+1,fresh,emit)
              registers.delete(a+1)
            end
            n=identity==[:scalar,'NilClass'] && !scalar_splat_method_defined?('NilClass') ? 0 : length.call(a+1)
            n=nil if n && temp+n*4>255
            finite=identity && shapes[identity]
            finite=nil if identity&.first==:saved && n.nil?
            packed_call=next_call && (next_call['proc_argument_array_register']==a || (%w[SEND SSEND SENDB SSENDB].include?(next_call['op']) && next_call['args'][0]+1==a && next_call['args'][2]==15))
            constant_packed=n.is_a?(Integer) && identity&.first==:new && next_call && next_call['args'][2]==15
            if nil_destination && packed_call && (finite.is_a?(Array) || constant_packed)
              emit.call('MOVE',[a,a+1]);registers[a]=identity
            elsif n.nil?
              array.call(a,[]) if nil_destination
              coerce_splat_steps!(record,steps,a+1,fresh,emit) unless steps.any?{|step|step['splat_coercion']} || %i[saved new].include?(identity&.first)
              emit.call('SETIDX',[a])
              steps.last['array_runtime_concat']={'source_register'=>a+1,'receiver_register'=>a,'empty_destination'=>!!(registers[a] && shapes[registers[a]]==0),'destination_length'=>(shapes[registers[a]] if registers[a]&.first==:new)}
              destination=registers[a];source_lengths=Array(finite);prefix_length=shapes[destination]
              counts=prefix_length.is_a?(Integer) && source_lengths.all?{|value|value.is_a?(Integer)} ? source_lengths.map{|value|value+prefix_length}.uniq.sort : []
              if !counts.empty? && counts.length<=4 && counts.all?{|value|(0..14).cover?(value)}
                shapes[destination]=counts.one? ? counts.first : counts
              else
                shapes.delete(destination)
              end
            else
            prefix=packed_destination ? shapes[registers[a]].times.map{|i|read.call(a,i)} : []
            values=n.times.map{|i|read.call(a+1,i)} # snapshot RHS before mutation, including self concatenation
            if nil_destination || packed_destination
              array.call(a,prefix+values)
            else
            symbol_index=record['symbols'].index('push') || record['symbols'].length.tap{record['symbols']<<'push'}
            values.each_with_index do |v,i|
              call=fresh.call;emit.call('MOVE',[call,a]);emit.call('MOVE',[call+1,v]);cursor=[cursor,call+2].max;emit.call('SEND',[call,symbol_index,1])
              steps.last['array_opcode_index']=shapes[registers[a]]+i if registers[a] && shapes[registers[a]].is_a?(Integer) && registers[a].first==:new
            end
            shapes[registers[a]]+=n if registers[a] && shapes[registers[a]].is_a?(Integer)
            end
            end
            # A packed vector in a VM temporary has no Ruby-visible alias.
            # Prove its remaining uses before retaining its shape across a call.
            if registers[a]==[:new,record['id'],pc,a] && a>=record['nlocals']
              future=list.drop(index+1)
              final=future.index{|entry|%w[SEND SSEND SENDB SSENDB].include?(entry['op']) && entry['args'][0]+1==a && (entry['args'][2]&15)==15}
              if final && future.first(final).all? do |entry|
                  slots=entry['args'];name=entry['op']
                  if %w[SEND SSEND SENDB SSENDB SEND0 SSEND0].include?(name)
                    count=slots[2].to_i
                    (count&15)<15 && ((slots[0]..(slots[0]+(count&15)+2*((count>>4)&15)+(name.end_with?('B') ? 1 : 0))).to_a & [a]).empty?
                  elsif name=='MOVE'
                    slots[0]!=a && slots[1]!=a
                  elsif %w[SETIV SETUPVAR RETURN RETURN_BLK].include?(name)
                    slots[0]!=a
                  else
                    %w[LOADSYM LOADI8 LOADINEG LOADI__1 LOADI_0 LOADI_1 LOADI_2 LOADI_3 LOADI_4 LOADI_5 LOADI_6 LOADI_7 LOADI16 LOADI32 STRING GETIV LOADNIL BLOCK LAMBDA].include?(name) && slots[0]!=a
                  end
                end
                private_vectors.add(registers[a])
              end
            end
          when 'ARYSPLAT'
            if registers[a]&.first==:scalar
              klass=registers[a].last
              if scalar_splat_method_defined?(klass)
                coerce_splat_steps!(record,steps,a,fresh,emit)
                source=fresh.call;emit.call('MOVE',[source,a]);emit.call('ARRAY',[a,0]);steps.last['array_runtime']={'source_register'=>source,'start'=>0,'suffix'=>0}
                registers[a]=[:new,record['id'],pc,a]
              else
                values=klass=='NilClass' ? [] : [a];array.call(a,values)
              end
            else
              n=length.call(a);n=nil if n && temp+n*3>=255
              if n
                values=n.times.map{|i|read.call(a,i)};array.call(a,values)
              else
                coerce_splat_steps!(record,steps,a,fresh,emit) unless %i[saved new].include?(registers[a]&.first)
                source=fresh.call;emit.call('MOVE',[source,a]);emit.call('ARRAY',[a,0]);steps.last['array_runtime']={'source_register'=>source,'start'=>0,'suffix'=>0}
                registers[a]=[:new,record['id'],pc,a]
              end
            end
          when 'AREF'
            value=read.call(b,c);emit.call('MOVE',[a,value]);registers.delete(a)
          when 'ASET'
            contents.delete(registers[b])
            call=fresh.call;emit.call('MOVE',[call,b]);emit.call('LOADI16',[call+1,c]);emit.call('MOVE',[call+2,a]);cursor=[cursor,call+3].max;emit.call('SETIDX',[call])
            shapes[registers[b]]=[shapes[registers[b]],c+1].max if registers[b] && shapes[registers[b]].is_a?(Integer)
          when 'APOST'
            n=length.call(a);n=nil if n && temp+3*[n-b-c,0].max+2*c+1>255
            if n.nil?
              source=a;dest=fresh.call if c>0;fresh.call if c>0
              c.times do |i|
                emit.call('MOVE',[dest,source]);emit.call('LOADI16',[dest+1,0]);cursor=[cursor,dest+2].max;emit.call('GETIDX',[dest]);steps.last['array_runtime_suffix']={'source_register'=>source,'pre'=>b,'post'=>c,'offset'=>i}
                emit.call('MOVE',[a+1+i,dest]);registers.delete(a+1+i)
              end
              emit.call('ARRAY',[a,0]);steps.last['array_runtime']={'source_register'=>source,'start'=>b,'suffix'=>c}
              registers[a]=[:new,record['id'],pc,a]
            else
            rest=[n-b-c,0].max;values=rest.times.map{|i|read.call(a,b+i)}
            suffix=c.times.map{|i|read.call(a,n-b>=c ? n-c+i : b+i)}
            array.call(a,values);suffix.each_with_index{|v,i|emit.call('MOVE',[a+1+i,v]);registers.delete(a+1+i)}
            end
          when 'JMP','JMPUW','JMPIF','JMPNOT','JMPNIL'
            # Different control paths cannot share an invented vector length.
            registers.clear;shapes.clear;constants.clear;request_shapes.clear
          when 'SETIDX'
            if ins['array_runtime_concat']
              source_identity=registers[ins['array_runtime_concat']['source_register']]
              destination=registers[a];prefix=shapes[destination];source_count=shapes[source_identity]
              shapes[destination]=prefix+source_count if prefix.is_a?(Integer) && source_count.is_a?(Integer)
              steps << Marshal.load(Marshal.dump(ins))
            else
            contents.delete(registers[a])
            emit.call('SETIDX',[a]);emit.call('MOVE',[a,a+2])
            identity=registers[a];offset=constants[a+1]
            if identity && shapes[identity].is_a?(Array) && offset.is_a?(Integer) && offset>=-shapes[identity].min
              counts=shapes[identity].map{|length|offset>=0 ? [length,offset+1].max : length}.uniq.sort
              shapes[identity]=counts.one? ? counts.first : counts
            elsif identity && shapes[identity].is_a?(Integer) && offset.is_a?(Integer)
              shapes[identity]=[shapes[identity],offset+1].max if offset>=0
            else
              shapes.delete(identity)
            end
            registers[a]=registers[a+2]
            end
          when 'SEND','SEND0','SSEND','SSEND0','SENDB','SSENDB'
            argument_register=ins['proc_argument_array_register'] || (a+1 if (c.to_i&15)==15)
            argument_identity=argument_register && registers[argument_register]
            finite=argument_identity && shapes[argument_identity]
            constant_packed=finite.is_a?(Integer) && argument_identity&.first==:new && (c.to_i&15)==15
            if finite.is_a?(Array) || constant_packed
              outcomes=Array(finite).map do |count|
                revised=shapes.dup;rebound=registers.dup
                actuals=contents[argument_identity]
                actuals=Array.new(count) unless actuals && actuals.length==count
                proved=transfer_array_shapes_through_call?(record,ins,rebound,revised,argument_values:actuals)
                proved ? [revised,rebound] : nil
              end
              lower_finite_argument_call!(record,ins,argument_register,Array(finite),steps,fresh,emit,read)
              if outcomes.none?(&:nil?) && outcomes.map(&:last).uniq.one? && outcomes.map{|value|value.first.keys}.uniq.one?
                joined=outcomes.first[0].keys.to_h{|key|values=outcomes.flat_map{|value|Array(value[0][key])}.uniq.sort;[key,values.one? ? values.first : values]}
                if joined.values.all?{|values|Array(values).length<=4 && Array(values).all?{|value|value.is_a?(Integer) && (0..14).cover?(value)}}
                  shapes.replace(joined);registers.replace(outcomes.first[1])
                else
                  shapes.clear;request_shapes.clear
                end
              else
                shapes.clear;request_shapes.clear
              end
              registers.delete(a);contents.clear
              next_shape_call=true
            elsif argument_identity&.first==:new && (c.to_i&15)==15 && (c.to_i>>4)<15 && %w[SSEND SEND SSENDB SENDB].include?(op) && (method_id=ins.dig('super_call_origin','target') || ins.dig('missing_method_origin','target') || @methods["App##{symbol(record,b)}"])
              spec=ClosureValues::PositionalEntry.decode(instructions(@ireps.fetch(method_id)).first['args'][0])
              if (c.to_i>>4)==0 || spec[:keyword_rest]==0 || ins['dynamic_keyword_register']
                # ARYCAT owns a fresh vector. A rest-only entry may bind this
                # vector directly; every element and its current count remain
                # in the existing Array/Heap domain, without finite unrolling.
                ins['packed_rest_call']=true;ins['args'][2]=1+(c.to_i&240)
                registers.delete(a);shapes.clear;request_shapes.clear;contents.clear
                next_shape_call=true
              end
            elsif ins['proc_argument_array_register']
              if !finite.is_a?(Integer)
                closure=proc_api_static_closure(record,a,pc)
                callee=closure && @ireps.fetch(closure['irep'])
                entry=callee && ClosureValues::PositionalEntry.decode(instructions(callee).first['args'][0])
                raise Unsupported,'runtime loose Proc post arguments require a separate adapter' unless closure && (closure['strict'] || entry[:post]==0)
                (@runtime_proc_entry_ids ||= Set.new).add(closure['irep'])
                (@runtime_proc_loose_ids ||= Set.new).add(closure['irep']) unless closure['strict']
                ins['runtime_proc_packed']=true
              else
                ins['proc_argument_array_length']=finite
              end
            end
            if next_shape_call
              next_shape_call=false
            else
            # An arbitrary Ruby call can mutate an alias, including via self.
            # Keep finite vectors only across sealed read-only scalar calls.
            name=symbol(record,b)
            identity=registers[a]
            builtin_array=identity && identity.first!=:scalar && !instance_method_lookup('Array',name)
            push_count=op=='SEND0' ? 0 : c
            if builtin_array && name=='clear' && %w[SEND SEND0].include?(op) && c.to_i==0
              shapes[identity]=0;request_shapes.add(identity);contents[identity]=[];changed_vectors.add(identity)
            elsif (builtin_array || ins['array_proved_push']) && name=='push' && %w[SEND SEND0].include?(op) && push_count.is_a?(Integer) && (0..14).cover?(push_count) && push_count!=1
              if push_count==0
                emit.call('MOVE',[a,a])
              else
                push_count.times do |i|
                  call=fresh.call;emit.call('MOVE',[call,a]);emit.call('MOVE',[call+1,a+1+i]);cursor=[cursor,call+2].max
                  emit.call('SEND',[call,b,1])
                  steps.last['array_opcode_index']=shapes[identity]+i if identity && identity.first==:new && shapes[identity].is_a?(Integer)
                  steps.last['array_native_send_source']={'class'=>'Array','method'=>'push','input_rite_op'=>'SEND','argument_count'=>push_count}
                end
              end
              shapes[identity]+=push_count if shapes[identity].is_a?(Integer)
            elsif builtin_array && %w[<< push].include?(name) && op=='SEND' && c==1
              if shapes[identity].is_a?(Integer)
                ins['array_opcode_index']=shapes[identity] if identity.first==:new || request_shapes.include?(identity)
                shapes[identity]+=1
              end
              # Native push/<< returns this same Array, not a new identity.
            elsif builtin_array && name=='[]=' && op=='SEND' && c==2
              contents.delete(identity)
              offset=constants[a+1]
              if shapes[identity].is_a?(Integer) && offset.is_a?(Integer)
                shapes[identity]=[shapes[identity],offset+1].max if offset>=0
              else
                shapes.delete(identity)
              end
              registers.delete(a)
            else
              readonly=%w[to_s length size []].include?(name) && !@snapshot.fetch('methods').keys.any?{|key|key.end_with?("##{name}")}
              unless readonly || request_proc_constructor?(record,ins) || transfer_array_shapes_through_call?(record,ins,registers,shapes)
                shapes.clear;request_shapes.clear
              end
              protected_shapes.each{|vector,lengths|shapes[vector]=lengths if registers.value?(vector)}
              contents.clear unless readonly || request_proc_constructor?(record,ins)
              registers.delete(a)
            end
            end
          else
            registers.delete(a) unless %w[ENTER NOP DEBUG SETIV RETURN RETSELF RETNIL RETTRUE RETFALSE].include?(op)
          end
          changed_vectors.merge(@array_shape_reset_vectors || [])
          if prior_identity && before_shapes[prior_identity]!=shapes[prior_identity]
            ins['array_state_transfer']={'identity'=>prior_identity,'length_before'=>before_shapes[prior_identity],'length_after'=>shapes[prior_identity],'input_rite_op'=>op}
            @array_state_sites<<ins['array_state_transfer'].merge('irep'=>record['id'],'source_pc'=>pc)
          end
          constants.delete(a) unless op=='MOVE' || op.start_with?('LOADI')
          if ARRAY_EXPANSION_OPS.include?(op)
            site={'irep'=>record['id'],'source_pc'=>pc,'input_rite_op'=>op,'expanded_operations'=>steps.map{|s|s['op']}}
            site['expansion_mode']=steps.any?{|step|step['array_runtime'] || step['array_runtime_concat'] || step['array_runtime_suffix']} ? 'runtime' : 'static'
            @array_opcode_sites<<site
            steps.each{|s|s['array_opcode_source']=site;s['missing_arguments_append']=true if ins['missing_arguments_append']}
          elsif steps.empty?
            steps=[Marshal.load(Marshal.dump(ins))]
          end
          raise Unsupported,'Array opcode expansion exceeds register ABI' if cursor>255
          maximum=[maximum,cursor].max
          steps.each_with_index{|step,j|step['pc']=pc*scale+j;step['aot_jump_target']=pc*scale+step.delete('splat_jump') if step.key?('splat_jump');expanded<<step}
          if %w[JMP JMPUW JMPIF JMPNOT JMPNIL].include?(op)
            next_pc=list[index+1]&.fetch('pc') || record['ilen'];jumps[pc*scale]=jump_target(ins,next_pc)*scale
          end
        end
        expanded.each{|i|i['aot_jump_target']=jumps[i['pc']] if jumps.key?(i['pc'])}
        record['instructions']=expanded;record['ilen']*=scale;record['nregs']=maximum
        @objects.each do |object|
          Array(object['constructor_chain']).each{|site|site['pc']*=scale if site['irep']==record['id']}
        end
        record.fetch('catch_handlers').each{|h|%w[begin end target].each{|key|h[key]*=scale if h[key]}}
      end
      lower_runtime_proc_entries! unless records
      @snapshot['ireps']=Marshal.load(Marshal.dump(@ireps)) unless records
    end
  end
end
