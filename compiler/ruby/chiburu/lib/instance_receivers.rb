# frozen_string_literal: true
module ChiburuPrototype
  class WatGenerator
    # A closed lookup is about the original method world, even when a
    # reachability bridge narrowed the executable method catalog.
    def closed_instance_method_lookup(klass,method)
      catalog=@snapshot.fetch('aot_lookup_methods',@snapshot.fetch('methods'))
      visited=Set.new
      while klass
        raise Unsupported,'cyclic closed method lookup' unless visited.add?(klass)
        id=catalog["#{klass}##{method}"]
        return [klass,id] if id
        parent=@snapshot.fetch('classes').fetch(klass).fetch('super')
        klass=@snapshot.fetch('classes').find{|_name,meta|meta['id']==parent}&.first
      end
      nil
    end

    # Closed receiver descriptors are shared by normalization and the manifest.
    # Owner lookup and receiver identity are distinct: inherited code is still
    # executed with the concrete object's self and shape. No root shape swap.
    def instance_method_lookup(klass, method)
      seen=Set.new
      while klass
        raise Unsupported,'cyclic instance method ancestry' unless seen.add?(klass)
        id=@snapshot.fetch('methods')["#{klass}##{method}"]
        return [klass,id] if id
        parent=@snapshot.fetch('classes').fetch(klass)['super']
        klass=@snapshot.fetch('classes').find{|_,c|c['id']==parent}&.first
      end
      nil
    end

    # Recheck the closed proof against the original sealed catalog. Identity
    # sets describe possible values; the parameter profile passes actual self.
    def closed_ruby_receiver_candidates(record,ins)
      proof=ins['ruby_receiver_proof'];return nil unless proof
      method=symbol(record,ins['args'][1])
      arms=proof['arms'] || [{'class'=>proof['class'],'object_ids'=>proof['object_ids'] || [proof['object_id']],'target_ireps'=>[proof['target_irep']]}]
      ids=arms.flat_map{|arm|arm.fetch('object_ids')}
      valid=!ids.empty? && ids.uniq==ids && proof['method']==method && arms.all? do |arm|
        arm.fetch('object_ids').all? do |oid|
          object=@object_by_id[oid];found=object && instance_method_lookup(object['class'],method)
          object && object['kind']=='Instance' && object['class']==arm['class'] && found && arm.fetch('target_ireps').include?(found.last)
        end
      end
      raise Unsupported,"IREP #{record['id']} PC #{ins['pc']}: invalid closed Ruby receiver binding" unless valid
      ids.map{|oid|@object_by_id.fetch(oid)}
    end

    def closed_ruby_self_ids(record)
      proof=record['ruby_self_receiver_proof'];return nil unless proof
      ids=proof.map{|value|value.fetch('object_id')}
      context=@instance_receivers[record['id']]
      unless !ids.empty? && ids.uniq==ids && proof.all?{|value|object=@object_by_id[value['object_id']];object && object['kind']=='Instance' && object['class']==value['class']} && context && (Array(context['object_ids'] || context['object_id'])-ids).empty?
        raise Unsupported,"IREP #{record['id']}: invalid closed Ruby self input"
      end
      ids
    end

    def prepare_instance_receivers!
      return unless @snapshot['schema_version']==4
      @ireps=Marshal.load(Marshal.dump(@ireps))
      @graph_values=[]
      @instance_receivers={};@instance_dispatch=[];@instance_dependencies=Set.new
      queue=[[@methods.fetch('App#call'),@app,'call']]; seen={}; aliases={}
      originals=@snapshot.fetch('methods')
      while (item=queue.shift)
        id,receiver,public_name=item
        previous=@instance_receivers[id]
        if previous && previous['object_id']!=receiver['id']
          raise Unsupported,"IREP #{id}: multiple instance receiver identities unsupported"
        end
        next if seen[id]
        seen[id]=true
        slots=receiver.fetch('ivars').keys.sort
        @instance_receivers[id]={'object_id'=>receiver['id'],'class'=>receiver['class'],'slots'=>slots,'shape_id'=>receiver['shape_id'],'method'=>public_name}
        record=@ireps.fetch(id)
        original=Marshal.load(Marshal.dump(record))
        instructions(record).each do |ins|
          op=ins['op']; a,b,c=ins['args']
          @instance_stateful=true if op=='SETIV' && !receiver['ivars'].key?(symbol(record,b))
          if receiver['id']!=@app['id']
            @instance_stateful=true if op=='SETIV'
            raise Unsupported,"IREP #{id} PC #{ins['pc']}: nonroot closure/control profile unsupported" if %w[BLOCK LAMBDA BLKPUSH BLKCALL RETURN_BLK BREAK GETUPVAR SETUPVAR].include?(op)
            if op=='GETIV'
              ivar=symbol(record,b);value=receiver.fetch('ivars').fetch(ivar,nil)
              @instance_dependencies << [receiver['id'],ivar]
              index=@graph_values.length;@graph_values << value
              ins['op']='LOADGRAPHVALUE';ins['args']=[a,index]
              # Absent ivars are Ruby nil, and have no runtime slot.
              ins['instance_ivar']={'object_id'=>receiver['id'],'name'=>ivar}
              ins['instance_ivar']['offset']=32+slots.index(ivar)*8 if slots.include?(ivar)
            elsif op=='LOADSELF'
              ins['op']='LOADGRAPHREF';ins['args']=[a,receiver['id']]
            end
          end
          next unless %w[SEND SEND0 SSEND SSEND0].include?(op)
          method=symbol(original,b)
          candidates=closed_ruby_receiver_candidates(record,ins)
          raise Unsupported,"IREP #{id}: multiple instance receiver identities unsupported" if candidates && candidates.length!=1
          candidate=candidates ? candidates.fetch(0) : (op.start_with?('SSEND') ? receiver : instance_receiver_definition(original,a,ins['pc'],receiver))
          next unless candidate && candidate['kind']=='Instance'
          found=instance_method_lookup(candidate['class'],method)
          next unless found
          owner,target_id=found
          next if candidate['id']==@app['id'] && receiver['id']==@app['id'] && op.start_with?('SSEND') # legacy exact root path
          alias_name=aliases[target_id] ||= (candidate['id']==@app['id'] ? method : "instance_#{target_id}_#{method}")
          existing=@methods["App##{alias_name}"]
          raise Unsupported,"instance method projection name collision #{alias_name}" if existing && existing!=target_id
          @methods["App##{alias_name}"]=target_id
          index=record['symbols'].index(alias_name) || record['symbols'].length.tap{record['symbols'] << alias_name}
          ins['op']=%w[SEND0 SSEND0].include?(op) ? 'SSEND0' : 'SSEND';ins['args']=[a,index,c].compact
          ins['instance_receiver_id']=candidate['id']
          @instance_dispatch << {'caller_irep'=>id,'pc'=>ins['pc'],'receiver_id'=>candidate['id'],'receiver_class'=>candidate['class'],'owner'=>owner,'method'=>method,'target_irep'=>target_id,'alias'=>alias_name}
          queue << [target_id,candidate,method]
        end
        # Root helpers retain their old names but participate in reachability.
        instructions(original).each do |ins|
          next unless %w[SSEND SSEND0 SSENDB].include?(ins['op'])
          target=instance_method_lookup(receiver['class'],symbol(original,ins['args'][1]))
          queue << [target[1],receiver,symbol(original,ins['args'][1])] if target
        end
      end
      @instance_stateful ||= !@instance_dispatch.empty? && seen.keys.any?{|id|instructions(@ireps.fetch(id)).any?{|ins|ins['op']=='SETIV'}}
      prepare_instance_layouts!(seen) if @instance_stateful
      return if @instance_dispatch.empty? && !@instance_stateful
      # Snapshot-based read facts may not survive a reached alias write.
      seen.each_key do |id|
        instructions(@ireps.fetch(id)).each do |ins|
          if %w[BLOCK LAMBDA BLKPUSH BLKCALL GETUPVAR SETUPVAR].include?(ins['op'])
            raise Unsupported,"IREP #{id} PC #{ins['pc']}: Closure execution composition in instance receiver profile unsupported"
          end
          if %w[SEND SEND0].include?(ins['op']) && symbol(@ireps.fetch(id),ins['args'][1])=='call'
            raise Unsupported,"IREP #{id} PC #{ins['pc']}: Proc execution composition in instance receiver profile unsupported"
          end
          if ins['op']=='GETIDX'
            @objects.select{|object|object['kind']=='Hash' && object['default_mode']=='proc'}.each do |_object|
              raise Unsupported,"IREP #{id} PC #{ins['pc']}: Hash Proc callback composition in instance receiver profile unsupported"
            end
          end
          if ins['op']=='SETIV'
            descriptor=@instance_receivers.fetch(id)
            key=[descriptor['object_id'],symbol(@ireps.fetch(id),ins['args'][1])]
            raise Unsupported,"IREP #{id} PC #{ins['pc']}: instance receiver read dependency may be replaced" if @instance_dependencies.include?(key) && (!@instance_stateful || saved_kind(@object_by_id.fetch(key[0])['ivars'][key[1]])==:instance)
          end
          raise Unsupported,"IREP #{id} PC #{ins['pc']}: collection alias writes in instance receiver profile unsupported" if ins['op']=='SETIDX' || (%w[SEND SEND0 SSEND SSEND0].include?(ins['op']) && %w[[]= concat << replace].include?(symbol(@ireps.fetch(id),ins['args'][1])))
        end
      end
    end

    def prepare_instance_layouts!(seen)
      @instance_layouts={}
      seen.each_key do |id|
        descriptor=@instance_receivers.fetch(id);object=@object_by_id.fetch(descriptor['object_id'])
        layout=(@instance_layouts[object['id']] ||= {'slots'=>object['ivars'].keys.sort,'saved_shape_id'=>object['shape_id'],'defined'=>object['ivars'].keys.sort})
        instructions(@ireps.fetch(id)).each do |ins|
          name=ins['instance_ivar'] && ins['instance_ivar']['name']
          name ||= symbol(@ireps.fetch(id),ins['args'][1]) if %w[GETIV SETIV].include?(ins['op'])
          layout['slots'] |= [name] if name
        end
      end
      next_shape=@snapshot.fetch('shapes').map{|shape|shape.fetch('id')}.max.to_i+1
      compiled_shapes={}
      @instance_layouts.transform_values! do |layout|
        shape=compiled_shapes[layout['slots'].sort] ||= (next_shape+=1)-1
        ObjectGraph.instance_runtime_layout(slots:layout['slots'],defined:layout['defined'],saved_shape_id:layout['saved_shape_id'],runtime_shape_id:shape)
      end
      @instance_type_keys={};@instance_type_entries={};@instance_type_exits={}
      @instance_layouts.each do |oid,layout|
        layout['slots'].each{|slot|@instance_type_keys[[oid,slot]]=-1000-@instance_type_keys.length}
      end
      @instance_type_entries['App_call']=@instance_type_keys.to_h{|(oid,slot),key|[key,[TypeSet.new([saved_kind(@object_by_id.fetch(oid)['ivars'][slot])]),"instance-entry:#{oid}:#{slot}"]]}
      seen.each_key do |id|
        descriptor=@instance_receivers.fetch(id);oid=descriptor['object_id'];layout=@instance_layouts.fetch(oid)
        instructions(@ireps.fetch(id)).each do |ins|
          name=ins['instance_ivar'] && ins['instance_ivar']['name']
          name ||= symbol(@ireps.fetch(id),ins['args'][1]) if %w[GETIV SETIV].include?(ins['op'])
          next unless name
          ins['instance_ivar']={'object_id'=>oid,'name'=>name,'offset'=>layout.fetch('fields').fetch(name).fetch('value_offset'),'type_key'=>@instance_type_keys.fetch([oid,name])}
          if ins['op']=='SETIV'
            raise Unsupported,"IREP #{id} PC #{ins['pc']}: instance receiver identity replacement unsupported" if @instance_dependencies.include?([oid,name]) && saved_kind(@object_by_id.fetch(oid)['ivars'][name])==:instance
            ins['op']='INSTANCESETIV'
          else
            ins['op']='INSTANCEGETIV'
          end
        end
      end
      @instance_heap_entries=Hash.new{|h,k|h[k]={}}
      @closure_snapshot=ClosureSnapshot.new(@snapshot,instance_layouts: @instance_layouts)
    end

    def instance_location(ins)
      field=ins.fetch('instance_ivar')
      {'kind'=>'Instance.ivar','object_id'=>field.fetch('object_id'),'object_ids'=>[field.fetch('object_id')],'selector'=>field.fetch('name'),
       'candidate_locations'=>[{'kind'=>'Instance.ivar','object_id'=>field.fetch('object_id'),'selector'=>field.fetch('name')}],'update_strength'=>'strong','certainty'=>'must'}
    end

    def instance_formal_origin(record,register,pc)
      32.times do
        definition=last_register_def(instructions(record),register,pc)
        return register if !definition && (1..method_arity(record)).cover?(register)
        return nil unless definition && definition['op']=='MOVE'
        register=definition['args'][1];pc=definition['pc']
      end
      nil
    end

    def instance_literal(record,register,pc)
      definition=graph_local_definition(record,register,pc)
      return nil unless definition
      op=definition['op'];a,b=definition['args']
      case op
      when 'STRING' then {'kind'=>'string','value'=>[pool(record,b)].pack('H*')}
      when 'LOADI8' then {'kind'=>'integer','value'=>b}
      when /\ALOADI_([0-7])\z/ then {'kind'=>'integer','value'=>Regexp.last_match(1).to_i}
      when 'LOADTRUE' then {'kind'=>'bool','value'=>true}
      when 'LOADFALSE' then {'kind'=>'bool','value'=>false}
      when 'LOADNIL' then {'kind'=>'nil','value'=>nil}
      end
    end

    def instance_branch_condition(record,last,truth)
      return nil if truth.nil? || !%w[JMPIF JMPNOT].include?(last['op'])
      compare=last_register_def(instructions(record),last['args'][0],last['pc'])
      return nil unless compare && compare['op']=='EQ'
      register=compare['args'][0]
      [[register,register+1],[register+1,register]].each do |formal_reg,literal_reg|
        formal=instance_formal_origin(record,formal_reg,compare['pc']);literal=instance_literal(record,literal_reg,compare['pc'])
        return {'formal_param'=>formal,'literal'=>literal,'equals'=>truth} if formal && literal
      end
      nil
    end

    def instance_guard_symbolic(record,last,edge,post)
      return post unless @instance_stateful
      condition=instance_branch_condition(record,last,edge[:predicate_truth])
      return post unless condition
      symbolic=post.fetch(:symbolic).transform_values(&:dup)
      symbolic.each do |key,tokens|
        next unless key[0]=='Instance.ivar' || @app_collection_profile
        symbolic[key]=tokens.map{|token|token.merge('conditions'=>(Array(token['conditions'])+[condition]).uniq)}
      end
      post.merge(symbolic:symbolic)
    end

    def instance_selected_transformer(record,ins,transformer)
      return transformer unless transformer['location_kind']=='Instance.ivar' || @app_collection_profile
      alternatives=transformer.fetch('alternatives').filter_map do |alternative|
        conditions=Array(alternative['conditions']);remaining=[];possible=true
        conditions.each do |condition|
          register=ins['args'][0]+condition.fetch('formal_param')
          actual=instance_literal(record,register,ins['pc'])
          if actual
            possible=false if (actual==condition.fetch('literal'))!=condition.fetch('equals')
          elsif (formal=instance_formal_origin(record,register,ins['pc']))
            remaining<<condition.merge('formal_param'=>formal)
          end
        end
        alternative.merge('conditions'=>remaining) if possible
      end
      # An impossible outcome is not a NORMAL effect. Keep conservative
      # alternatives until outcome feasibility is represented by the graph.
      return transformer.merge('alternatives'=>transformer.fetch('alternatives').map{|a|a.merge('conditions'=>[])}) if alternatives.empty?
      transformer.merge('alternatives'=>alternatives,'certainty'=>(alternatives.any?{|a|a['entry']} ? 'may':'must'))
    end

    def instance_exit_transformers(keys,states)
      return [] if states.empty?
      keys.filter_map do |key|
        alternatives=states.flat_map{|state|state.fetch(key)}.uniq
        next if alternatives.all?{|alternative|alternative['entry']}
        serialized=symbolic_alternatives_manifest(alternatives,guarded:true)
        {'object_id'=>key[1],'location_kind'=>key[0],'selector'=>key[2],'certainty'=>(serialized.any?{|alternative|alternative['entry']} ? 'may':'must'),'alternatives'=>serialized.uniq}
      end
    end

    def concrete_heap_binding(operation,item)
      return {'object_ids'=>[item.fetch('object_id')]} if item['location_kind']=='Instance.ivar' || item['kind']=='Instance.ivar'
      Array(operation['heap_argument_bindings']).find{|binding|binding['formal_param']==item['formal_param']} || raise(Unsupported,'heap formal binding missing')
    end

    def instance_heap_entry_key(_callee,requirement,oid)
      [requirement['kind'],oid,requirement['selector']]
    end

    def instance_type_entry(record,entry)
      return unless @instance_stateful
      name=@methods.find{|name,id|name.start_with?('App#') && id==record['id']}.first.sub('App#','App_')
      entry.merge!(@instance_type_entries.fetch(name,{}))
    end

    def instance_type_call(record,ins,state)
      return unless @instance_stateful && %w[SSEND SSEND0].include?(ins['op'])
      name="App_#{symbol(record,ins['args'][1])}"
      return unless @methods.key?(name.sub('App_','App#'))
      input=state.select{|key,_|@instance_type_keys.value?(key)}.to_h{|key,(types,_id)|[key,[types,"instance-entry:#{name}:#{key}"]]}
      prior=@instance_type_entries[name]
      joined=prior ? join_register_facts(prior,input,ins['pc']) : input.transform_values(&:dup)
      if prior!=joined
        @instance_type_entries[name]=joined;@instance_type_changed=true
      end
    end

    def instance_type_apply(record,ins,state,kind)
      return unless @instance_stateful && %w[SSEND SSEND0].include?(ins['op'])
      name="App_#{symbol(record,ins['args'][1])}"
      summary=@method_summaries[name];payload=summary && summary.fetch('exits')[kind]
      if payload
        Array(payload['heap_transformers']).each do |transformer|
          next unless transformer['location_kind']=='Instance.ivar'
          selected=instance_selected_transformer(record,ins,transformer)
          key=@instance_type_keys.fetch([transformer.fetch('object_id'),transformer.fetch('selector')])
          old=state.fetch(key)
          types=selected.fetch('alternatives').map{|alternative|alternative['entry'] ? old.first : TypeSet.new(alternative.fetch('type').split('|'))}.reduce{|l,r|l.union(r)}
          state[key]=[types,"instance-call:#{ins['pc']}:#{key}"]
        end
      else
        result=@instance_type_exits.dig(name,kind)
        state.merge!(result) if result
      end
    end

    def instance_receiver_definition(record,register,pc,self_object)
      definition=graph_local_definition(record,register,pc)
      return nil unless definition
      case definition['op']
      when 'LOADSELF' then self_object
      when 'GETIV'
        ivar=symbol(record,definition['args'][1]);@instance_dependencies << [self_object['id'],ivar]
        value=self_object['ivars'][ivar]
        value.is_a?(Hash) && @object_by_id[value['ref']]
      when 'LOADGRAPHREF' then @object_by_id[definition['args'][1]]
      end
    end

    alias_method :generate_without_instance_manifest, :generate
    def generate
      wat=generate_without_instance_manifest
      if @instance_stateful || (@instance_dispatch && !@instance_dispatch.empty?)
        @manifest['instance_receiver_analysis']={'profile'=>(@instance_stateful ? 'finite-saved-stateful-v1' : 'finite-saved-readonly-v1'),'runtime_layouts'=>(@app_physical_instance_layouts || @instance_layouts),'receivers'=>@instance_receivers,'callsites'=>@instance_dispatch,'dependencies'=>@instance_dependencies.to_a,'code_projection'=>'one IREP/one WAT; multiple receiver identities reject'}
      end
      wat
    end
  end
end
