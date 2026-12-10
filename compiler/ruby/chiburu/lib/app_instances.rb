# frozen_string_literal: true
require_relative 'request_reference_flow'
require_relative 'app_call_context'
module ChiburuPrototype
  class WatGenerator
    alias_method :prepare_exact_saved_receivers!, :prepare_instance_receivers!
    def prepare_instance_receivers!
      if @snapshot['native_missing_fields_profile']
        @app_allocation_requested=true;@app_collection_requested=true;@app_returned_reference_requested=true
        prepare_singleton_catalog!
        return prepare_app_instance_contexts!
      end
      methods_before = @methods.dup
      prepare_singleton_catalog!
      positional_methods=@snapshot.fetch('methods').values.uniq.any?{|id|ClosureValues::PositionalEntry.decode(instructions(@ireps.fetch(id)).first['args'][0]).values_at(:optional,:rest,:post).any?{|count|count!=0}}
      method_entries=@snapshot.fetch('methods').group_by{|name,_id|name.split('#',2).last}
      invalid_call=@ireps.any? do |record|
        instructions(record).any? do |ins|
          next false unless %w[SEND SEND0 SSEND SSEND0].include?(ins['op'])
          unless ins['op'].start_with?('SSEND')
            source=graph_local_definition(record,ins['args'][0],ins['pc'])
            next false unless source && source['op']=='LOADSELF'
          end
          argc=ins['op'].end_with?('0') ? 0 : AppKeywordEntry.decode_call(ins['args'][2])[:positional_count]
          next false if argc>=15
          Array(method_entries[symbol(record,ins['args'][1])]).any? do |_name,id|
            spec=ClosureValues::PositionalEntry.decode(instructions(@ireps.fetch(id)).first['args'][0])
            spec.values_at(:keywords,:keyword_rest,:block).all?(&:zero?) && ClosureValues::PositionalEntry.arity_error(spec,argc,strict:true)
          end
        end
      end
      proc_channels=@objects.any?{|object|object['kind']=='Closure' && ClosureValues::PositionalEntry.decode(instructions(@ireps.fetch(object['irep'])).first['args'][0]).values_at(:keywords,:keyword_rest,:block).any?{|value|value!=0}}
      if @snapshot['schema_version']==4 && (@snapshot['missing_method_aot_active'] || positional_methods || invalid_call || proc_channels || @ireps.any?{|record|record['super_original_aspec'] && AppKeywordEntry.decode(record['super_original_aspec']).values_at(:keywords,:keyword_rest).any?{|value|value>0}})
        @app_allocation_requested=true;@app_collection_requested=true;@app_returned_reference_requested=true
        return prepare_app_instance_contexts!
      end
      if @snapshot['schema_version']==4 && @ireps.any?{|record|record['method_proc']}
        @app_allocation_requested=true;@app_collection_requested=true
        return prepare_app_instance_contexts!
      end
      if @snapshot['schema_version']==4 && @ireps.any?{|record|instructions(record).any?{|ins|ins['saved_method_call']}}
        @app_allocation_requested=true;@app_collection_requested=true
        return prepare_app_instance_contexts!
      end

      if @singleton_definitions && !@singleton_definitions.empty?
        @app_allocation_requested=true;@app_collection_requested=true
        return prepare_app_instance_contexts!
      end
      if @snapshot['schema_version']==4 && RequestReferenceFlow.needed?(@ireps,@methods,@snapshot.fetch('classes'))
        @app_allocation_requested=true;@app_collection_requested=true
        return prepare_app_instance_contexts!
      end
      if @snapshot['schema_version']==4 && @ireps.any?{|record|instructions(record).any?{|ins|ins.dig('ruby_receiver_proof','arms') || ins.dig('ruby_receiver_proof','object_ids')&.length.to_i>1}}
        return prepare_app_instance_contexts!
      end
      prepare_exact_saved_receivers!
      if @snapshot['schema_version']==4 && (app_requires_returned_method_dispatch? || @instance_receivers.keys.any?{|id|instructions(@snapshot.fetch('ireps').fetch(id)).any?{|ins|(ins['op']=='ENTER' && (ins['args'][0]&0xf8)!=0) || (ins['op']=='SENDB' && %w[reduce each].include?(symbol(@snapshot.fetch('ireps').fetch(id),ins['args'][1]))) || (%w[SEND SSEND SENDB SSENDB].include?(ins['op']) && (ins['args'][2]>>4)>0) || ins['op']=='GETCONST' && @snapshot.fetch('classes').key?(symbol(@snapshot.fetch('ireps').fetch(id),ins['args'][1])) && !%w[Host Integer Proc RuntimeError ArgumentError LocalJumpError StandardError Exception].include?(symbol(@snapshot.fetch('ireps').fetch(id),ins['args'][1]))}})
        @methods=methods_before;@ireps=Marshal.load(Marshal.dump(@snapshot.fetch('ireps')))
        @app_allocation_requested=true;@app_collection_requested=true
        prepare_app_instance_contexts!
      end
    rescue Unsupported => error
      native_iteration_boundary=error.message.include?('Closure execution composition in instance receiver profile') &&
        app_native_iteration_capability?(error.message[/IREP (\d+)/,1]&.to_i)
      raise unless @snapshot['schema_version'] == 4 && (native_iteration_boundary || error.message.match?(/multiple instance receiver identities|instance receiver (identity replacement|read dependency may be replaced)|collection alias writes in instance receiver profile|nonroot closure\/control profile|Proc execution composition in instance receiver profile/))
      @app_collection_requested=error.message.include?('collection alias writes')
      @methods = methods_before
      @ireps = Marshal.load(Marshal.dump(@snapshot.fetch('ireps')))
      prepare_app_instance_contexts!
    end
    def app_native_iteration_capability?(id)
      return false unless id && (record=@snapshot['ireps'][id])
      instructions(record).any? do |ins|
        next false unless ins['op']=='SENDB' && %w[each reduce].include?(symbol(record,ins['args'][1]))
        source=app_reference_definition(record,ins['args'][0],ins['pc'])
        next true if source && %w[ARRAY ARRAY2].include?(source['op'])
        next false unless source && source['op']=='GETIV'
        descriptor=@instance_receivers[id];next false unless descriptor
        ids=Array(descriptor['object_ids'] || descriptor['object_id']);next false if ids.empty?
        ids.all? do |oid|
          object=@object_by_id[oid];value=object && object.fetch('ivars',{})[symbol(record,source['args'][1])]
          value.is_a?(Hash) && @object_by_id[value['ref']]&.fetch('kind')=='Array'
        end
      end
    end

    # Class layouts are storage geometry. Negative analysis IDs denote a
    # receiver parameter, never an allocated object or a runtime identity.
    def prepare_app_instance_contexts!
      @codec_scalar_contexts=[]
      @snapshot.fetch('methods').each do |key,id|
        next unless key.start_with?('String#') && @ireps[id]['aot_codec_method']
        object={'id'=>4_600_000+id,'kind'=>'Scalar','class'=>'String','ivars'=>{},'frozen'=>false}
        @object_by_id[object['id']]=object
        @codec_scalar_contexts<<[id,object,key.split('#',2).last]
      end
      @ireps=Marshal.load(Marshal.dump(@ireps))
      raise Unsupported,'snapshot object ID overlaps reserved analysis namespaces' if @objects.any?{|object|object['id']>=1_000_000}
      @app_instance_profile = true
      @instance_stateful = true
      @graph_values = []
      @instance_receivers = {}; @instance_dispatch = []; @instance_dependencies = Set.new
      @app_receiver_contexts = {}; @app_call_bindings = {}
      @app_parameter_objects=Hash.new{|hash,id|hash[id]=Hash.new{|slots,slot|slots[slot]=[]}}
      @app_new_sites={};@app_allocated_objects={}
      initialize_app_collection_allocations!
      originals = Marshal.load(Marshal.dump(@ireps))
      initialize_app_call_contexts!(originals)
      queue = [[@methods.fetch('App#call'), @app, 'call']] + Array(@codec_scalar_contexts) + Array(@splat_scalar_contexts).map{|id,obj|[id,obj,'to_a']}
      seen = Set.new; aliases = {}
      while (item = queue.shift)
        id, receiver, method = item
        signature=[@app_receiver_contexts.map{|known,context|[known,context['object_ids'].sort]}.sort,@app_parameter_objects.flat_map{|irep,slots|slots.map{|slot,objects|[irep,slot,objects.map{|object|object['id']}.sort]}}.sort]
        next unless seen.add?([id, receiver['id'],signature])
        context = (@app_receiver_contexts[id] ||= {'class'=>receiver['class'], 'object_ids'=>[], 'method'=>method, 'receiver_kind'=>receiver['kind']})
        if context['class']!=receiver['class'] && !originals.fetch(id)['ruby_self_receiver_proof']
          raise Unsupported,"IREP #{id}: receiver classes require guarded method dispatch"
        end
        context['classes'] ||= [context['class']]
        context['classes'] |= [receiver['class']]
        new_receiver=!context['object_ids'].include?(receiver['id'])
        context['object_ids'] |= [receiver['id']]
        if new_receiver
          @app_receiver_contexts.each{|known,entry|entry['object_ids'].each{|oid|queue << [known,@object_by_id.fetch(oid),entry['method']]}}
        end
        record = originals.fetch(id)
        raise Unsupported,'unspecialized missing-method template requires ordinary dynamic execution' if record['aot_missing_template']
        app_lower_array_self_sends!(record,receiver)
        app_lower_arithmetic_receivers!(record,receiver)
        app_lower_array_index_reads!(record,receiver)
        instructions(record).each do |definition|
          if (proof=definition['missing_lookup_proof'])
            objects=proof['receiver_register'] ? app_receiver_candidates(record,proof['receiver_register'],definition['pc'],receiver) : [receiver]
            raise Unsupported,'missing-method receiver class proof changed during current-value analysis' if objects.empty? || objects.any?{|object|!proof['receiver_classes'].include?(object['class'])}
          end
          if (saved=definition['saved_method_bind'])
            candidates=app_receiver_candidates(record,definition['args'][1],definition['pc'],receiver)
            raise Unsupported,'saved Method bind requires a proved owner class' if !candidates.empty? && !saved_method_owner_candidates?(candidates,saved['owner'])
          end
          app_discover_singleton_definition!(record,definition,receiver,queue)
          app_collection_allocation_site(record,definition)
          app_discover_iteration!(record,definition,receiver)
          if definition['op']=='GETUPVAR'
            @objects.select{|object|object['kind']=='Closure' && object['irep']==id}.each do |saved|
              env=@object_by_id.fetch(saved.fetch('env').fetch('ref'))
              definition['args'][2].times{env=@object_by_id.fetch(env.fetch('parent').fetch('ref'))}
              cell=env.fetch('cells').find{|entry|entry.first==definition['args'][1]}
              value=cell && @object_by_id.fetch(cell.last.fetch('ref'))['value']
              captured=value.is_a?(Hash) && value['ref'] && @object_by_id[value['ref']]
              if captured && captured['kind']=='Closure'
                lexical=@object_by_id.fetch(captured.fetch('self').fetch('ref'))
                queue << [captured.fetch('irep'),lexical,'(proc)']
              end
            end
          end
          if definition.dig('hash_api','name')=='default_proc'
            hash_default_proc_objects(definition['hash_api']).each do |closure|
              lexical=@object_by_id.fetch(closure.fetch('self').fetch('ref'))
              queue << [closure.fetch('irep'),lexical,'(proc)']
            end
          end
          if definition['op']=='GETIV' && (value=receiver['ivars'][symbol(record,definition['args'][1])]).is_a?(Hash) && (container=@object_by_id[value['ref']]) && %w[Array Hash].include?(container['kind'])
            objects=[container];visited=Set.new
            until objects.empty?
              object=objects.shift;next unless visited.add?(object['id'])
              if object['kind']=='Closure'
                lexical=@object_by_id.fetch(object.fetch('self').fetch('ref'))
                queue << [object.fetch('irep'),lexical,'(proc)']
              else
                values=object['kind']=='Array' ? object.fetch('elements') : (object['kind']=='Hash' ? object.fetch('entries').flatten(1)+[object['default'],object['default_proc']] : [])
                values.each{|entry|objects << @object_by_id.fetch(entry['ref']) if entry.is_a?(Hash) && entry.key?('ref')}
              end
            end
          elsif definition['op']=='GETIV' && (value=receiver['ivars'][symbol(record,definition['args'][1])]).is_a?(Hash) && (closure=@object_by_id[value['ref']]) && closure['kind']=='Closure' 
            lexical=@object_by_id.fetch(closure.fetch('self').fetch('ref'))
            queue << [closure.fetch('irep'),lexical,'(proc)']
          elsif definition['op']=='LOADGRAPHREF' && (closure=@object_by_id[definition['args'][1]]) && closure['kind']=='Closure'
            lexical=@object_by_id.fetch(closure.fetch('self').fetch('ref'))
            queue << [closure.fetch('irep'),lexical,'(proc)']
          elsif %w[BLOCK LAMBDA].include?(definition['op'])
            queue << [record.fetch('children').fetch(definition['args'][1]),receiver,'(block)']
          end
        end
        instructions(record).each do |ins|
          next unless %w[SEND SEND0 SENDB SSEND SSEND0 SSENDB].include?(ins['op'])
          next if app_collection_allocation_site(record,ins)
          next if ins['keyword_merge']
          name = symbol(record, ins['args'][1])
          if name=='call' && app_discover_proc_arguments!(record,ins,receiver)
            @app_receiver_contexts.each{|known,context|context['object_ids'].each{|oid|queue << [known,@object_by_id.fetch(oid),context['method']]}}
          end
          constructor=name=='new' ? app_constructor_site(record,ins) : nil
          if constructor
            @app_allocation_requested=true;@app_collection_requested=true
            target=constructor.fetch('object');target_id=constructor['initialize_irep']
            raise Unsupported,'request constructor requires known initialize' unless target_id
            name='initialize'
            targets=[target]
          else
            targets = (ins['arithmetic_receiver_ids'] && ins['arithmetic_receiver_ids'].map{|oid|@object_by_id.fetch(oid)}) || closed_ruby_receiver_candidates(record,ins) || (ins['op'].start_with?('SSEND') ? [receiver] : app_receiver_candidates(record, ins['args'][0], ins['pc'], receiver))
          end
          targets=targets.select{|object|object['kind']=='Instance' && object['class']==ins['splat_instance_class']} if ins['splat_instance_class']
          if (saved=ins['saved_method_call'])
            raise Unsupported,'saved Method receiver requires a proved owner class' if !targets.empty? && !saved_method_owner_candidates?(targets,saved['owner'])
          end
          singleton=constructor ? nil : app_singleton_call_plan(record,ins,targets)
          targets=singleton.delete('targets') if singleton
          duck=singleton || (constructor ? nil : app_prepare_duck_binding(record,ins,targets))
          if duck && duck['general'] && !duck['singleton']
            duck['arms'].each do |arm|
              object=targets.find{|candidate|candidate['class']==arm['class']}
              arm['target_irep']=app_context_target(record,ins,object,name).last
            end
          end
          @app_duck_sites ||= {}
          @app_duck_sites[[id,ins['pc']]]=duck if duck
          targets.each do |target|
            next unless target['kind']=='Instance' || (%w[Array Hash].include?(target['kind']) && !ins['array_opcode_source'] && !ins['array_native_send_source'])
            found = app_context_target(record,ins,target,name)
            next unless found
            owner, target_id = found
            binding = (@app_call_bindings[[id, ins['pc']]] ||= {'object_ids'=>[], 'target_irep'=>target_id, 'owner'=>owner, 'method'=>name, 'receiver_register'=>(ins['op'].start_with?('SSEND') ? nil : ins['args'][0]),'receiver_kind'=>target['kind']})
            raise Unsupported, "IREP #{id} PC #{ins['pc']}: receiver union requires guarded method dispatch" unless duck || binding['target_irep'] == target_id
            binding['object_ids'] |= [target['id']]
            if app_bind_callable_reference_arguments!(record,ins,receiver,target_id,strict:true)
              @app_receiver_contexts.each{|known,context|context['object_ids'].each{|oid|queue << [known,@object_by_id.fetch(oid),context['method']]}}
            end
            unless ins['op'].start_with?('SSEND')
              source = app_reference_definition(record,ins['args'][0],ins['pc'])
              binding['receiver_read_pc'] = source['pc'] if source && %w[GETIV GETIDX GETIDX0].include?(source['op'])
              origins=app_reaching_reference_definitions(record,ins['args'][0],ins['pc'])
              if (ins['ruby_receiver_proof'] || ins['arithmetic_source_opcode']) && binding['receiver_read_pc'] && origins.length>1
                binding['receiver_read_pcs']=origins.map{|origin|origin && %w[GETIV GETIDX GETIDX0].include?(origin['op']) ? origin['pc'] : nil}
                binding['receiver_candidate_ids']=targets.map{|object|object['id']}.uniq.sort
              end
            end
            alias_name = aliases[target_id] ||= (target['kind']=='Array' ? "array_#{target_id}" : (@methods.find{|key,value|key.start_with?('App#') && value==target_id}&.first&.split('#',2)&.last || (target['id'] == @app['id'] && !originals.fetch(target_id)['context_origin_irep'] ? name : "instance_#{target_id}_#{name}")))
            @methods["App##{alias_name}"] = target_id
            binding['alias'] = alias_name
            binding['new_site']=constructor['site_id'] if constructor
            queue << [target_id, @object_by_id.fetch(target['id']), name]
          end
        end
      end
      @app_receiver_contexts.each do |id,context|
        record=originals.fetch(id)
        instructions(record).each do |ins|
          saved=ins['saved_method_bind'] || ins['saved_method_call'];next unless saved
          register=ins['saved_method_bind'] ? ins['args'][1] : ins['args'][0]
          candidates=context['object_ids'].flat_map{|oid|app_receiver_candidates(record,register,ins['pc'],@object_by_id.fetch(oid))}
          raise Unsupported,"saved Method receiver has no finalized owner-class proof (IREP #{id}, PC #{ins['pc']}, register #{register})" unless saved_method_owner_candidates?(candidates,saved['owner'])
        end
      end
      prepare_app_receiver_storage_groups!
      @app_receiver_contexts.each do |id, context|
        oid = id == @methods.fetch('App#call') ? @app['id'] : @app_class_context_ids.fetch(context['class'])
        @instance_receivers[id] = context.merge('object_id'=>oid)
      end
      prepare_app_class_layouts!
      @app_receiver_contexts.each do |id, context|
        record = @ireps.fetch(id); descriptor = @instance_receivers.fetch(id)
        layout = @instance_layouts.fetch(descriptor['object_id'])
        instructions(record).each do |ins|
          if ins['op']=='SDEF'
            ins['singleton_definition']=@singleton_sites.fetch([id,ins['pc']])
            ins['op']='APPSDEF'
          end
          if (iteration=@app_iteration_sites && @app_iteration_sites[[id,ins['pc']]])
            ins['app_iteration']=iteration
            ins['op']=iteration['element_seed'].type.empty? ? 'APPITEREMPTY' : 'APPITERATION'
          end
          if (site=@app_collection_allocation_sites[[id,ins['pc']]])
            ins['app_collection_site']=site
            ins['op']='APPNEWCOLLECTION' if %w[SEND SEND0].include?(ins['op'])
            @app_collection_requested=true
          end
          if %w[GETIV SETIV].include?(ins['op'])
            raise Unsupported,'Array Ruby method ivar storage requires an Array field layout' if %w[Array Hash Scalar].include?(context['receiver_kind'])
            if ins['op']=='SETIV' && context.fetch('object_ids').any?{|oid|@object_by_id.fetch(oid)['frozen']}
              raise Unsupported,"IREP #{id} PC #{ins['pc']}: write to frozen Instance receiver"
            end
            name = symbol(record,ins['args'][1]); geometry = layout.fetch('fields').fetch(name)
            ins['instance_ivar'] = {'object_id'=>descriptor['object_id'],'name'=>name,'offset'=>geometry.fetch('value_offset'),'type_key'=>@instance_type_keys.fetch([descriptor['object_id'],name]),'receiver_bound'=>descriptor['object_id']<0}
            geometries=Array(context['classes'] || context['class']).to_h do |klass|
              objects=context['object_ids'].map{|oid|@object_by_id.fetch(oid)}.select{|object|object['class']==klass}
              geometry=@app_physical_instance_layouts.fetch(objects.first.fetch('id')).fetch('fields').fetch(name)
              raise Unsupported,'receiver class has inconsistent physical field layouts' unless objects.all?{|object|@app_physical_instance_layouts.fetch(object['id']).fetch('fields').fetch(name)==geometry}
              [klass,geometry]
            end
            ins['instance_ivar']['runtime_geometries']=geometries if geometries.values.any?{|geometry|geometry!=layout.fetch('fields').fetch(name)}
            ins['op'] = ins['op'] == 'GETIV' ? 'INSTANCEGETIV' : 'INSTANCESETIV' 
          end
          if (duck=@app_duck_sites && @app_duck_sites[[id,ins['pc']]])
            if duck['general']
              ins['app_general_dispatch']=duck
              next
            end
            ins['app_duck_dispatch']=duck
            ins['op']='APPDUCKCALL'
            next
          end
          next unless (binding = @app_call_bindings[[id,ins['pc']]])
          alias_name = binding.fetch('alias')
          index = record['symbols'].index(alias_name) || record['symbols'].length.tap{record['symbols'] << alias_name}
          ins['app_receiver_binding'] = binding
          if binding['receiver_kind']=='Array'
            ins['array_method_lookup']={'class'=>'Array','owner'=>binding['owner'],'method'=>binding['method'],'target_irep'=>binding['target_irep'],'source_irep'=>@ireps.fetch(binding['target_irep'])['context_origin_irep'],'input_rite_op'=>(ins['array_self_send_source'] || ins['op'])}
          end
          ins['app_new_site']=@app_new_sites[[id,ins['pc']]] if binding['new_site']
          ins['op'] = %w[SENDB SSENDB].include?(ins['op']) ? 'SSENDB' : (%w[SEND0 SSEND0].include?(ins['op']) ? 'SSEND0' : 'SSEND')
          ins['args'][1] = index
          @instance_dispatch << binding.merge('caller_irep'=>id,'pc'=>ins['pc'])
        end
      end
      app_expand_general_dispatch!(originals)
      @methods=@methods.select{|name,_|name.start_with?('App#')}
      if @snapshot['missing_method_aot_active']
        hook_ids=@snapshot.fetch('methods').filter_map{|name,target|target if %w[method_missing respond_to_missing?].include?(name.split('#',2).last)}
        hook_ids |= @snapshot['ireps'].filter_map{|record|record['id'] if record['missing_method_specialization']}
        @methods.reject!{|_name,target|hook_ids.include?(target) && !@app_receiver_contexts.key?(target)}
      end
      if @snapshot['saved_method_lowering']
        @methods.reject!{|name,id|name!='App#initialize' && !@app_receiver_contexts.key?(id)}
      end
      specialized_sources=@app_context_clones.map{|entry|entry['source_irep']}.to_set
      @methods.reject!{|_,id|specialized_sources.include?(id) && !@app_receiver_contexts.key?(id)}
      duck_ids=Array(@app_duck_sites&.values&.reject{|s|s['general']}).flat_map{|site|site['arms'].map{|arm|arm['target_irep']}}
      static_ids=@app_call_bindings.reject{|site,_|(@app_duck_sites&.key?(site) && !@app_duck_sites[site]['general'])}.values.map{|binding|binding['target_irep']}
      @methods.reject!{|name,id|duck_ids.include?(id) && !static_ids.include?(id) && name!='App#call'}

      @instance_heap_entries = Hash.new{|h,k|h[k]={}}
      @closure_snapshot = ClosureSnapshot.new(@snapshot,instance_layouts: (@app_physical_instance_layouts || @instance_layouts).reject{|oid,_|oid<0 || @app_allocated_objects.key?(oid)})
      prepare_app_scalar_operations!
      prepare_app_keywords!(originals)
      prepare_app_collection_operations!(originals) if @app_collection_requested
      prepare_app_collection_facts! if @app_collection_profile
    end

    def saved_method_owner_candidates?(objects,owner)
      !objects.empty? && objects.all? do |object|
        klass=object['class'];seen=Set.new
        until klass==owner || !klass || !seen.add?(klass)
          parent=@snapshot.fetch('classes').fetch(klass)['super'];klass=@snapshot['classes'].find{|_,entry|entry['id']==parent}&.first
        end
        object['kind']=='Instance' && klass==owner
      end
    end

    # A positional points-to query follows owned copies and concatenation
    # offsets without merging references from unrelated array positions.
    def app_array_slot_references(object,index,receiver,seen)
      key=[:array_slot,object['id'],index];return [] if seen.include?(key)
      seen=seen.dup.add(key)
      runtime_refs=lambda do |origin,data,pc,owner,offset|
        containers=data['seed_object_ids'] ? data['seed_object_ids'].filter_map{|oid|@object_by_id[oid]} : app_receiver_candidates(origin,data['source_register'],pc,owner,seen)
        containers.flat_map{|container|app_array_slot_references(container,offset+(data['start'] || 0),owner,seen)}
      end
      initial=Array(object['elements']);initial_length=initial.length
      saved=[initial[index]].compact.filter_map{|value|value.is_a?(Hash) && @object_by_id[value['ref']]}
      if (site=@app_collection_allocation_sites[object['allocation_site']])
        origin=@snapshot['ireps'].fetch(site['source_irep']);creation=instructions(origin).find{|op|op['pc']==site['pc']}
        owners=Array(@app_receiver_contexts.dig(origin['id'],'object_ids')).filter_map{|oid|@object_by_id[oid]};owners=[receiver] if owners.empty?
        runtime=site['array_runtime'] || creation&.fetch('array_runtime',nil)
        initial_length=runtime ? nil : site.fetch('element_registers',[]).length
        saved+=owners.flat_map do |owner|
          if runtime
            runtime_refs.call(origin,runtime,site['pc'],owner,index)
          elsif creation && creation['array_dynamic_fill']
            app_receiver_candidates(origin,creation['array_dynamic_fill']['fill_register'],site['pc'],owner,seen)
          elsif (register=site.fetch('element_registers',[])[index])
            app_receiver_candidates(origin,register,site['pc'],owner,seen)
          else [] end
        end
      end
      @app_receiver_contexts.each do |writer_id,context|
        writer=@snapshot['ireps'].fetch(writer_id)
        instructions(writer).each do |write|
          runtime=write['array_runtime_concat']
          push=write['op']=='APPPUSH' || (%w[SEND SSEND].include?(write['op']) && %w[<< push].include?(symbol(writer,write['args'][1])))
          index_write=%w[SETIDX APPSETIDX].include?(write['op']) || (%w[SEND SSEND].include?(write['op']) && symbol(writer,write['args'][1])=='[]=')
          next unless runtime || push || index_write
          if !runtime && index_write
            key_indices=common_literal_indices(writer,write['args'][0]+1,write['pc'])
            next if key_indices && key_indices.all?{|value|value>=0 && value!=index}
          end
          if !runtime && push
            at=write['array_opcode_index']
            next if at.is_a?(Integer) && at!=index
            next if !at && initial_length && index<initial_length
          end
          context['object_ids'].each do |oid|
            owner=@object_by_id.fetch(oid);target=runtime ? runtime['receiver_register'] : write['args'][0]
            containers=app_receiver_candidates(writer,target,write['pc'],owner,seen)
            next unless containers.any?{|candidate|candidate['id']==object['id']}
            if runtime
              offset=runtime['destination_length'] || (runtime['empty_destination'] ? 0 : nil)
              if offset
                saved+=runtime_refs.call(writer,runtime,write['pc'],owner,index-offset) if index>=offset
              else
                saved+=array_runtime_seed_elements(writer,runtime,write['pc'],owner).flat_map{|fact|fact.points_to.filter_map{|id|@object_by_id[id]}}
              end
            else
              saved+=app_receiver_candidates(writer,write['args'][0]+(push ? 1 : 2),write['pc'],owner,seen)
            end
          end
        end
      end
      saved.uniq{|value|value['id']}
    end

    def app_receiver_candidates(record, register, pc, receiver, seen=Set.new)
      return [receiver] if register==0 && %w[Array Hash].include?(receiver['kind'])
      key=[record['id'],register,pc,receiver['id']]
      return [] if seen.include?(key)
      seen=seen.dup.add(key)
      definition = app_reference_definition(record,register,pc)
      unless definition
        reached=app_reaching_reference_definitions(record,register,pc,parameters:true)
        if !reached.compact.empty?
          return reached.compact.flat_map{|origin|origin['op']=='APPPARAMETER' ? @app_parameter_objects[record['id']][origin['args'][0]] : app_receiver_candidates(record,origin['args'][0],origin['pc']+1,receiver,seen)}.uniq{|object|object['id']}
        end
        cursor=pc;parameter=register;visited=Set.new
        while visited.add?([parameter,cursor])
          prior=last_register_def(instructions(record),parameter,cursor)
          break unless prior
          return [] unless prior['op']=='MOVE' && !instructions(record).any?{|branch|branch['pc']>prior['pc'] && branch['pc']<cursor && %w[JMP JMPUW JMPIF JMPNOT JMPNIL].include?(branch['op'])}
          parameter=prior['args'][1];cursor=prior['pc']
        end
        return @app_parameter_objects[record['id']][parameter]
      end
      case definition['op']
      when 'GETUPVAR'
        @objects.select{|object|object['kind']=='Closure' && object['irep']==record['id']}.filter_map do |saved|
          env=@object_by_id.fetch(saved.fetch('env').fetch('ref'))
          definition['args'][2].times{env=@object_by_id.fetch(env.fetch('parent').fetch('ref'))}
          cell=env.fetch('cells').find{|entry|entry.first==definition['args'][1]}
          value=cell && @object_by_id.fetch(cell.last.fetch('ref'))['value']
          value.is_a?(Hash) && value['ref'] && @object_by_id[value['ref']]
        end.uniq{|object|object['id']}
      when 'APPPARAMETER' then @app_parameter_objects[record['id']][definition['args'][0]]
      when 'ARRAY','ARRAY2','HASH' then [app_collection_allocation_site(record,definition).fetch('object')]
      when 'LOADSELF' then [receiver]
      when 'GETIDX','GETIDX0','APPGETIDX'
        receiver_register=definition['op']!='GETIDX0' ? definition['args'][0] : definition['args'][1]
        collections=app_receiver_candidates(record,receiver_register,definition['pc'],receiver,seen)
        operands=definition['op']=='APPGETIDX' ? {receiver:receiver_register,key_register:receiver_register+1} : index_read_operands(definition)
        index=operands[:key_constant]
        if operands[:key_register]
          indices=common_literal_indices(record,operands[:key_register],definition['pc'])
          index=indices.first if indices&.one?
        end
        # A fixed nonnegative slot retains its own points-to set. Structural
        # mutation can move other slots here, so retain the union in that case.
        stable=index.is_a?(Integer) && index>=0 && @app_receiver_contexts.keys.none? do |id|
          writer=@snapshot.fetch('ireps').fetch(id)
          instructions(writer).any?{|op|%w[SEND SEND0 SSEND SSEND0 SENDB SSENDB].include?(op['op']) && %w[initialize initialize_copy slice! shift unshift pop clear replace delete delete_at insert reverse! rotate! sort! sort_by! shuffle! compact! flatten! reject! select! filter! keep_if delete_if fill map! collect!].include?(symbol(writer,op['args'][1]))}
        end
        objects=collections.flat_map do |collection|
          slot=stable && collection['kind']=='Array' ? index : nil
          if slot
            precise=app_array_slot_references(collection,slot,receiver,seen)
            # Proc selection has its own code/environment join. Keep its full
            # candidate catalog here; narrowing that catalog loses channel facts.
            next precise unless precise.empty? || precise.any?{|value|value['kind']=='Closure'}
          end
          saved_values=collection['kind']=='Hash' ? Array(collection['entries']).map(&:last) : Array(collection['elements'])
          saved=saved_values.filter_map{|value|value.is_a?(Hash) && @object_by_id[value['ref']]}
          if (allocation=collection['allocation_site']) && (site=@app_collection_allocation_sites[allocation])
            origin=@snapshot.fetch('ireps').fetch(site['source_irep'])
            owner_context=@app_receiver_contexts[site['source_irep']]
            saved+=Array(owner_context && owner_context['object_ids']).flat_map do |oid|
              if (runtime=site['array_runtime'] || instructions(origin).find{|i|i['pc']==site['pc']}&.fetch('array_runtime',nil))
                array_runtime_seed_elements(origin,runtime,site['pc'],@object_by_id.fetch(oid)).flat_map{|fact|fact.points_to.filter_map{|point|@object_by_id[point]}}
              else
                registers=site['kind']=='Hash' ? Array(site['pair_registers']).map(&:last) : site.fetch('element_registers',[])
                registers.flat_map{|register|app_receiver_candidates(origin,register,site['pc'],@object_by_id.fetch(oid),seen)}
              end
            end
          end
          writes=@app_receiver_contexts.flat_map do |writer_id,context|
            writer=@snapshot.fetch('ireps').fetch(writer_id)
            instructions(writer).flat_map do |write|
              if (runtime=write['array_runtime_concat'])
                next context['object_ids'].flat_map do |oid|
                  writer_self=@object_by_id.fetch(oid)
                  containers=app_receiver_candidates(writer,runtime['receiver_register'],write['pc'],writer_self,seen)
                  next [] unless containers.any?{|candidate|candidate['id']==collection['id']}
                  array_runtime_seed_elements(writer,runtime,write['pc'],writer_self).flat_map{|fact|fact.points_to.filter_map{|point|@object_by_id[point]}}
                end
              end
              push=write['op']=='APPPUSH' || (%w[SEND SSEND].include?(write['op']) && %w[<< push].include?(symbol(writer,write['args'][1])))
              index_write=%w[SETIDX APPSETIDX].include?(write['op']) || (%w[SEND SSEND].include?(write['op']) && symbol(writer,write['args'][1])=='[]=')
              next [] unless push || index_write
              context['object_ids'].flat_map do |oid|
                writer_self=@object_by_id.fetch(oid)
                containers=app_receiver_candidates(writer,write['args'][0],write['pc'],writer_self,seen)
                next [] unless containers.any?{|candidate|candidate['id']==collection['id']}
                app_receiver_candidates(writer,write['args'][0]+(push ? 1 : 2),write['pc'],writer_self,seen)
              end
            end
          end
          saved+writes
        end
        objects.uniq{|object|object['id']}
      when 'SEND','SEND0','SSEND','SSEND0','SSENDB'
        if definition['op']=='SEND' && definition['args'][2]==1 && %w[<< push].include?(symbol(record,definition['args'][1])) && !instance_method_lookup('Array',symbol(record,definition['args'][1]))
          arrays=app_receiver_candidates(record,definition['args'][0],definition['pc'],receiver,seen)
          return arrays if !arrays.empty? && arrays.all?{|object|object['kind']=='Array'}
        end
        collection=app_collection_allocation_site(record,definition)
        return [collection['object']] if collection
        site=app_constructor_site(record,definition)
        if site
          [site['object']]
        else
          returned=app_return_objects(record,definition,receiver,seen)
          @app_returned_reference_requested=true if returned.any?{|object|object['kind']=='Instance'}
          returned
        end
      when 'GETIV'
        name = symbol(record,definition['args'][1])
        raise Unsupported,'instance-variable receiver storage is not proved for full AOT' unless receiver['ivars'].is_a?(Hash)
        values = [receiver['ivars'][name]]
        writer_records=@snapshot.fetch('methods').select{|method,_|method.start_with?(receiver['class']+'#') && (method.split('#',2).last!='initialize' || @app_receiver_contexts.key?(@snapshot.fetch('methods')[method]))}.values.uniq.map{|id|@snapshot.fetch('ireps').fetch(id)}
        writer_records += @app_context_clones.filter_map do |entry|
          context=@app_receiver_contexts[entry['irep']]
          @snapshot.fetch('ireps').fetch(entry['irep']) if context && context['object_ids'].include?(receiver['id'])
        end
        writer_records.each do |writer_record|
          instructions(writer_record).select{|ins|ins['op']=='SETIV' && symbol(writer_record,ins['args'][1])==name}.each do |write|
            values.concat(app_receiver_candidates(writer_record,write['args'][0],write['pc'],receiver,seen).map{|obj|{'ref'=>obj['id']}})
          end
        end
        values.filter_map{|value|value.is_a?(Hash) && @object_by_id[value['ref']]}.uniq{|obj|obj['id']}
      else []
      end
    end

    # A shared inherited IREP remains one function. Connected classes share
    # logical analysis locations, not their physical runtime field storage.
    def prepare_app_receiver_storage_groups!
      if @app_receiver_contexts.values.any?{|context|Array(context['classes'] || context['class']).any?(&:nil?)}
        raise Unsupported,'AOT receiver storage requires an ordinary instance class; captured class/module self requires VM execution'
      end
      groups=@app_receiver_contexts.values.flat_map{|context|Array(context['classes'] || context['class'])}.uniq.sort.map{|klass|[klass]}
      @app_receiver_contexts.each_value do |context|
        classes=Array(context['classes'] || context['class'])
        connected=groups.select{|group|!(group & classes).empty?}
        groups-=connected;groups << connected.flatten.uniq.sort
      end
      @app_class_context_ids={}
      groups.sort_by(&:first).each_with_index{|group,index|group.each{|klass|@app_class_context_ids[klass]=-index-1}}
    end

    def prepare_app_class_layouts!
      @instance_layouts = {}; @app_virtual_receivers = {}
      next_shape = @snapshot.fetch('shapes').map{|shape|shape.fetch('id')}.max.to_i+1
      @app_class_context_ids.group_by{|_,id|id}.each do |virtual_id,members|
        classes=members.map(&:first);klass=classes.first
        objects = (@objects+@app_allocated_objects.values).select{|obj|obj['kind']=='Instance' && classes.include?(obj['class'])}
        slots = objects.flat_map{|obj|obj.fetch('ivars').keys}
        @app_receiver_contexts.select{|_,context|!(Array(context['classes'] || context['class']) & classes).empty?}.each_key do |id|
          instructions(@ireps.fetch(id)).each{|ins|slots << symbol(@ireps.fetch(id),ins['args'][1]) if %w[GETIV SETIV].include?(ins['op'])}
        end
        slots = slots.uniq.sort
        objects.each do |object|
          @instance_layouts[object['id']] = ObjectGraph.instance_runtime_layout(slots:slots,defined:object['ivars'].keys,saved_shape_id:object['shape_id'],runtime_shape_id:next_shape)
        end
        @instance_layouts[virtual_id] = ObjectGraph.instance_runtime_layout(slots:slots,defined:[],saved_shape_id:nil,runtime_shape_id:next_shape)
        @app_virtual_receivers[virtual_id] = {'id'=>virtual_id,'kind'=>'Instance','class'=>klass,'classes'=>classes,'ivars'=>{},'frozen'=>false}
        next_shape += 1
      end
      # Logical unions remain analysis locations. Runtime objects keep only
      # their class fields and fields accessed by methods reached on that class.
      @app_physical_instance_layouts=@instance_layouts.dup
      @app_class_context_ids.each_key do |klass|
        group=@app_virtual_receivers.fetch(@app_class_context_ids.fetch(klass))
        next if group.fetch('classes').length==1
        objects=(@objects+@app_allocated_objects.values).select{|object|object['kind']=='Instance' && object['class']==klass}
        slots=objects.flat_map{|object|object.fetch('ivars').keys}
        @app_receiver_contexts.each do |id,context|
          next unless Array(context['classes'] || context['class']).include?(klass)
          instructions(@ireps.fetch(id)).each{|ins|slots << symbol(@ireps.fetch(id),ins['args'][1]) if %w[GETIV SETIV].include?(ins['op'])}
        end
        objects.each do |object|
          @app_physical_instance_layouts[object['id']]=ObjectGraph.instance_runtime_layout(slots:slots,defined:object['ivars'].keys,saved_shape_id:object['shape_id'],runtime_shape_id:next_shape)
        end
        next_shape+=1
      end
      @object_by_id.merge!(@app_virtual_receivers)
      @instance_type_keys = {}; @instance_type_entries = {}; @instance_type_exits = {}
      @instance_layouts.each{|oid,layout|layout['slots'].each{|slot|@instance_type_keys[[oid,slot]]=-1000-@instance_type_keys.length}}
      entries = @instance_type_keys.to_h do |(oid,slot),key|
        objects = oid<0 ? (@objects+@app_allocated_objects.values).select{|obj|obj['kind']=='Instance' && @app_virtual_receivers.fetch(oid).fetch('classes').include?(obj['class'])} : [@object_by_id.fetch(oid)]
        types = objects.map{|obj|@app_allocated_objects.key?(oid) ? TypeSet.new([]) : TypeSet.new([saved_kind(obj['ivars'][slot])])}.reduce{|left,right|left.union(right)}
        [key,[types,"instance-entry:#{oid}:#{slot}"]]
      end
      @app_actual_type_entries=Set.new
      @instance_type_entries['App_call'] = entries
      @instance_receivers.each do |id,_|
        name = @methods.find{|method,target|method.start_with?('App#') && target==id}&.first
        @instance_type_entries[name ? name.sub('App#','App_') : "App_block_#{id}"] = entries
      end
    end

    def app_instance_field_access(field, result:, &emit)
      geometries=field['runtime_geometries']
      return yield(@instance_layouts.fetch(field.fetch('object_id')).fetch('fields').fetch(field.fetch('name'))) unless geometries
      arms=geometries.group_by{|_,geometry|geometry}.map do |geometry,members|
        tests=members.map{|klass,_|"(i32.eq (i32.load offset=8 (i32.wrap_i64 (local.get $self))) (i32.const #{@snapshot.fetch('classes').fetch(klass).fetch('id')}))"}
        condition=tests.reduce{|left,right|"(i32.or #{left} #{right})"}
        [condition,emit.call(geometry)]
      end
      return arms.first.last if arms.length==1
      arms.reverse.reduce('unreachable') do |tail,(condition,body)|
        "(if#{result ? ' (result '+result+')' : ''} #{condition} (then #{body}) (else #{tail}))"
      end
    end

    def app_operation_receiver_binding(record,ins)
      binding = ins.fetch('app_receiver_binding').dup
      descriptor = @instance_receivers.fetch(record['id'])
      binding['object_ids'] = [descriptor['object_id']] unless binding['receiver_register'] || binding['new_site']
      binding
    end

    def app_bind_current_receiver(operation,read_facts,finalized:false)
      binding=operation['receiver_binding']
      return unless binding && binding['receiver_read_pc']
      if binding['receiver_read_pcs']
        # Keep the entire closed candidate set during Heap iteration. The
        # worklist may reach the call before visiting every predecessor read.
        return unless finalized
        pcs=binding.fetch('receiver_read_pcs')
        raise Unsupported,'joined receiver has a non-Heap-read definition' if pcs.include?(nil)
        facts=pcs.map{|pc|read_facts[pc]}
        raise Unsupported,'joined receiver definition HeapFact remains uncomputed' if facts.any?(&:nil?)
        fact=facts.reduce{|left,right|left.join(right)}
        raise Unsupported,'joined receiver requires Instance-only type' unless fact.type=='instance'
        raise Unsupported,'joined receiver is outside closed candidates' unless (fact.points_to-binding.fetch('receiver_candidate_ids')).empty?
        operation['joined_receiver_proof']={'read_pcs'=>pcs,'fact'=>fact.manifest,'candidate_ids'=>binding['receiver_candidate_ids'],'phase'=>'after ordinary Heap worklist convergence'}
      else
        fact=read_facts[binding['receiver_read_pc']]
      end
      raise Unsupported,'receiver call has no current definition fact' unless fact
      ids=fact.points_to
      if (fact.type.empty? && (@capture_finalizing_context || @heap_probe)) || (ids.empty? && fact.versions==[0] && (@capture_finalizing_context || @heap_probe))
        binding['unresolved_current_receiver']=true
        return
      end
      if ids.empty? || ids.any?{|oid|!oid.is_a?(Integer) || !@object_by_id.key?(oid)}
        raise Unsupported,"receiver call #{binding['owner']}##{binding['method']} read PC #{binding['receiver_read_pc']} has unproved current identity: #{fact.to_h.inspect}"
      end
      owner=binding.fetch('owner');method=binding.fetch('method');target=binding.fetch('target_irep')
      raise Unsupported,'current receiver requires guarded method dispatch' unless binding['singleton_guarded'] || ids.all?{|oid|instance_method_lookup(@object_by_id.fetch(oid)['class'],method)==[owner,(@ireps.fetch(target)['context_origin_irep'] || target)]}
      binding['object_ids']=ids.uniq
      binding.delete('unresolved_current_receiver')
      binding['proof']=binding['receiver_read_pcs'] ? 'union of HeapFacts for all reaching receiver register definitions' : 'current receiver register definition HeapFact.points_to'
    end

    alias_method :exact_instance_type_call, :instance_type_call
    def instance_type_call(record,ins,state)
      return exact_instance_type_call(record,ins,state) unless @app_instance_profile && ins['app_receiver_binding']
      binding=app_operation_receiver_binding(record,ins)
      name="App_#{symbol(record,ins['args'][1])}"
      target=@instance_receivers.fetch(binding['target_irep'])['object_id']
      input=state.select{|key,_|app_type_location_key?(key)}.to_h{|key,(types,_id)|[key,[types,"instance-entry:#{name}:#{key}"]]}
      @instance_layouts.fetch(target)['slots'].each do |slot|
        types=binding['object_ids'].map{|oid|binding['new_site'] ? TypeSet.new([:nil]) : state.fetch(@instance_type_keys.fetch([oid,slot])).first}.reduce{|left,right|left.union(right)}
        key=@instance_type_keys.fetch([target,slot])
        input[key]=[types,"instance-entry:#{name}:#{key}"]
      end
      prior=@app_actual_type_entries.include?(name) ? @instance_type_entries[name] : nil
      @app_actual_type_entries << name
      joined=prior ? join_register_facts(prior,input,ins['pc']) : input
      if prior!=joined
        @instance_type_entries[name]=joined;@instance_type_changed=true
      end
    end

    alias_method :exact_instance_type_apply, :instance_type_apply
    def instance_type_apply(record,ins,state,kind)
      return exact_instance_type_apply(record,ins,state,kind) unless @app_instance_profile && ins['app_receiver_binding']
      binding=app_operation_receiver_binding(record,ins)
      name="App_#{symbol(record,ins['args'][1])}"
      payload=@method_summaries.dig(name,'exits',kind)
      if payload
        Array(payload['heap_transformers']).each do |transformer|
          next unless transformer['location_kind']=='Instance.ivar'
          selected=instance_selected_transformer(record,ins,transformer)
          ids=transformer['object_id']<0 ? binding['object_ids'] : [transformer['object_id']]
          ids.each do |oid|
            unless @instance_type_keys.key?([oid,transformer['selector']])
              File.write('generated/app-heap-owner-obstacle.json',JSON.pretty_generate({'caller_irep'=>record['id'],'pc'=>ins['pc'],'callee'=>name,'binding'=>binding,'transformer'=>transformer,'payload'=>payload}))
              raise Unsupported,"IREP #{record['id']} PC #{ins['pc']}: instance effect owner does not have #{transformer['selector']} at #{oid}"
            end
            key=@instance_type_keys.fetch([oid,transformer['selector']]);old=state.fetch(key)
            types=selected['alternatives'].map{|a|a['entry'] ? old.first : TypeSet.new(a.fetch('type').split('|'))}.reduce{|left,right|left.union(right)}
            types=old.first.union(types) unless ids.length==1 && !ids.any?{|oid|app_allocation_many?(oid)} && selected['certainty']=='must'
            state[key]=[types,"receiver-call:#{ins['pc']}:#{key}"]
          end
        end
      elsif (result=@instance_type_exits.dig(name,kind))
        target=@instance_receivers.fetch(binding['target_irep'])['object_id']
        @instance_layouts.fetch(target)['slots'].each do |slot|
          value=result[@instance_type_keys.fetch([target,slot])]
          next unless value
          binding['object_ids'].each do |oid|
            key=@instance_type_keys.fetch([oid,slot]);old=state.fetch(key)
            types=binding['object_ids'].one? ? value.first : old.first.union(value.first)
            state[key]=[types,"receiver-provisional:#{ins['pc']}:#{key}"]
          end
        end
      end
      if (result=@instance_type_exits.dig(name,kind)) && @app_collection_fact_keys
        @app_collection_fact_keys.each do |(_location_kind,oid,_selector),key|
          value=result[key];next unless value && !value.first.atoms.empty?
          old=state[key]&.first || TypeSet.new([])
          types=app_allocation_many?(oid) ? old.union(value.first) : value.first
          state[key]=[types,"content-call:#{ins['pc']}:#{key}"]
        end
      end
    end

    alias_method :exact_concrete_heap_binding, :concrete_heap_binding
    def concrete_heap_binding(operation,item)
      if @app_instance_profile && item['object_id'].is_a?(Integer) && item['object_id']<0
        binding = operation['receiver_binding']
        raise Unsupported,'receiver-bound heap effect has no callsite binding' unless binding
        owner=@instance_receivers[binding['target_irep']]&.fetch('object_id')
        unless owner==item['object_id']
          raise Unsupported,'receiver-bound heap effect belongs to a different method owner'
        end
        return binding
      end
      if @app_collection_profile && item['formal_param'].nil? && item['object_id']
        return {'object_ids'=>[item['object_id']]}
      end
      exact_concrete_heap_binding(operation,item)
    end

    alias_method :exact_instance_heap_entry_key, :instance_heap_entry_key
    def instance_heap_entry_key(callee,requirement,oid)
      if @app_instance_profile && requirement['object_id'].is_a?(Integer) && requirement['object_id']<0
        [requirement['kind'],requirement['object_id'],requirement['selector']]
      else
        exact_instance_heap_entry_key(callee,requirement,oid)
      end
    end

    alias_method :exact_snapshot_heap_facts, :snapshot_heap_facts
    def snapshot_heap_facts
      facts = exact_snapshot_heap_facts
      return facts unless @app_instance_profile
      @app_virtual_receivers.each do |oid,descriptor|
        objects = (@objects+@app_allocated_objects.values).select{|obj|obj['kind']=='Instance' && descriptor.fetch('classes').include?(obj['class'])}
        @instance_layouts.fetch(oid)['slots'].each do |slot|
          facts[['Instance.ivar',oid,slot]] = objects.map{|obj|heap_fact_for_snapshot_value(obj['ivars'][slot])}.reduce{|left,right|left.join(right)}
        end
      end
      @app_allocated_objects.each do |oid,object|
        @instance_layouts.fetch(oid)['slots'].each{|slot|facts[['Instance.ivar',oid,slot]]=HeapFact.new(type:'',literals:[],points_to:[],versions:['unallocated-site'])}
      end
      facts
    end

    def app_assigned_heap_fact(record,ins,operation,state,fallback)
      return fallback unless ins['op']=='INSTANCESETIV'
      definition=graph_local_definition(record,ins['args'][0],ins['pc'])
      if definition && definition['op']=='INSTANCEGETIV'
        field=definition.fetch('instance_ivar')
        source=state.fetch(['Instance.ivar',field['object_id'],field['name']])
        return HeapFact.new(type:source.type,literals:source.literals.dup,points_to:source.points_to.dup,versions:["write:#{ins['pc']}"])
      end
      definition=app_reference_definition(record,ins['args'][0],ins['pc'])
      if definition && definition['app_receiver_binding'] && !definition['app_new_site']
        original=@snapshot.fetch('ireps').fetch(record['id']);call=instructions(original).find{|candidate|candidate['pc']==definition['pc']}
        objects=app_return_objects(original,call,@object_by_id.fetch(@instance_receivers.fetch(record['id'])['object_ids'].first))
        unless objects.empty?
          ids=objects.map{|object|object['id']}
          target_name="App_#{symbol(record,definition['args'][1])}"
          (@app_return_identity_obligations ||= Set.new) << [target_name,ids.sort]
          return HeapFact.new(type:'instance',literals:[],points_to:ids,versions:["return:#{definition['pc']}"])
        end
      end
      if definition && definition['app_new_site']
        return HeapFact.new(type:'instance',literals:[],points_to:[definition['app_new_site']['site_id']],versions:["write:#{ins['pc']}"])
      end
      fallback
    end

    alias_method :exact_symbolic_alternatives_manifest, :symbolic_alternatives_manifest
    def symbolic_alternatives_manifest(alternatives,guarded:false)
      return exact_symbolic_alternatives_manifest(alternatives,guarded:guarded) unless @app_instance_profile
      alternatives.flat_map do |alternative|
        exact_symbolic_alternatives_manifest([alternative],guarded:guarded).map do |serialized|
          alternative['entry'] ? serialized : serialized.merge('points_to'=>alternative.fetch('fact').points_to)
        end
      end.uniq
    end

    alias_method :generate_with_exact_instance_manifest, :generate
    def generate
      wat=generate_with_exact_instance_manifest
      if @app_instance_profile
        @manifest['methods'].each_value do |method|
          bad=method['operations'].find{|operation|operation.dig('receiver_binding','unresolved_current_receiver')}
          raise Unsupported,"IREP #{method['irep_id']} PC #{bad['pc']}: finalized receiver current identity remains bottom" if bad
        end
        @manifest['instance_receiver_analysis']['profile']='receiver-bound-class-layout-v1'
        @manifest['instance_receiver_analysis']['code_projection']='one IREP/one WAT; actual runtime self; class storage geometry; receiver-bound analysis locations'
        @manifest['instance_receiver_analysis']['analysis_contexts']=@app_receiver_contexts
        @manifest['instance_receiver_analysis']['virtual_receiver_ids']=@app_class_context_ids
      end
      wat
    end
  end
end
