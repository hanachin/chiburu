# frozen_string_literal: true
require_relative 'app_iteration_runtime'
module ChiburuPrototype
  class WatGenerator
    include AppIterationRuntime
    alias_method :snapshot_before_iteration_elements, :snapshot_heap_facts
    def snapshot_heap_facts
      facts=snapshot_before_iteration_elements
      Array(@app_iteration_sites&.values).flat_map{|site|site['object_ids']}.uniq.each do |id|
        object=@object_by_id.fetch(id);next unless object['kind']=='Array';next if object['shape_identity_only']
        elements=object.fetch('elements').map{|value|heap_fact_for_snapshot_value(value)}
        facts[['Array.slot',id,'*']]=elements.reduce{|left,right|left.join(right)} || HeapFact.new(type:'',literals:[],points_to:[],versions:['empty-elements'])
        facts[['Array.length',id,'length']]=app_saved_array_length_fact(object)
      end
      facts
    end
    # The same positional binder maps reference arguments for methods and
    # Proc invocations. Scalar/missing values carry an empty candidate set.
    def app_bind_callable_reference_arguments!(record,ins,receiver,id,strict:)
      argc=%w[SEND0 SSEND0].include?(ins['op']) ? 0 : AppKeywordEntry.decode_call(ins['args'][2])[:positional_count]
      return false if argc>=15
      callee=@ireps.fetch(id)
      actuals=(1..argc).map{|index|app_receiver_candidates(record,ins['args'][0]+index,ins['pc'],receiver)}
      expanded=lambda do |objects|
        arrays=objects.select{|object|object['kind']=='Array'}
        next nil if arrays.empty?
        # A loose Proc's single Array argument may destructure. Its elements
        # are not the original Array itself; never bind that identity instead.
        next [] unless arrays.length==objects.length && arrays.none?{|object|object['shape_identity_only']} && arrays.map{|object|object['elements'].length}.uniq.one?
        arrays.first['elements'].each_index.map do |index|
          arrays.filter_map{|object|value=object['elements'][index];@object_by_id[value['ref']] if value.is_a?(Hash) && value['ref']}.uniq{|object|object['id']}
        end
      end
      result=ClosureValues::PositionalEntry.bind(instructions(callee).first['args'][0] & ~((31 << 2) | (1 << 1)),actuals,
        strict:strict,array_elements:expanded,make_array:->(_values){[]},missing_value:[])
      return false if result[:error]
      changed=false
      result[:values].each_with_index do |actual,index|
        slot=index+1;prior=@app_parameter_objects[id][slot];joined=(prior+actual).uniq{|object|object['id']}
        next if joined==prior
        @app_parameter_objects[id][slot]=joined;changed=true
      end
      if ins['dynamic_keyword_register']
        slot=AppKeywordEntry.decode(instructions(callee).first['args'][0])[:keyword_slot]
        if slot
          objects=app_receiver_candidates(record,ins['dynamic_keyword_register'],ins['pc'],receiver)
          return changed if objects.empty?
          raise Unsupported,'packed keyword source requires a proven Hash' if objects.any?{|o|o['kind']!='Hash'}
          prior=@app_parameter_objects[id][slot];joined=(prior+objects).uniq{|o|o['id']}
          if joined!=prior then @app_parameter_objects[id][slot]=joined;changed=true end
        end
      end
      changed
    end

    def app_discover_proc_arguments!(record,ins,receiver)
      return false if instance_method_lookup('Proc','call')
      closures=[]
      closures.concat(app_receiver_candidates(record,ins['args'][0],ins['pc'],receiver).select{|object|object['kind']=='Closure'})
      closure=proc_api_static_closure(record,ins['args'][0],ins['pc'])
      closures << closure if closure
      source=app_reference_definition(record,ins['args'][0],ins['pc'])
      if source && source['op']=='GETIV'
        field=symbol(record,source['args'][1])
        value=receiver.fetch('ivars',{})[field];object=value.is_a?(Hash) && @object_by_id[value['ref']]
        closures << object if object && object['kind']=='Closure'
        @snapshot['methods'].select{|name,_|name.start_with?(receiver['class']+'#')}.each_value do |id|
          writer=@snapshot['ireps'][id]
          instructions(writer).select{|write|write['op']=='SETIV' && symbol(writer,write['args'][1])==field}.each do |write|
            constructor=app_reference_definition(writer,write['args'][0],write['pc'])
            next unless constructor && %w[SSENDB SENDB].include?(constructor['op']) && %w[proc lambda new].include?(symbol(writer,constructor['args'][1]))
            block=app_reference_definition(writer,constructor['args'][0]+constructor['args'][2]+1,constructor['pc'])
            closures << {'irep'=>writer['children'][block['args'][1]],'strict'=>symbol(writer,constructor['args'][1])=='lambda'} if block && block['op']=='BLOCK'
          end
        end
      end
      changed=false
      closures.uniq.each do |entry|
        updated=app_bind_callable_reference_arguments!(record,ins,receiver,entry.fetch('irep'),strict:entry['strict'])
        changed ||= updated
      end
      changed
    end
    def app_iteration_current_input!(record,ins,operation,state)
      return unless (data=ins['app_iteration'])
      location=ins['iteration_collection_location'] || data
      ids=location['location_object_ids'] || data['object_ids']
      facts=ids.filter_map{|oid|state[['Array.slot',oid,'*']]}
      current=facts.reduce{|left,right|left.join(right)}
      if ins['op']=='APPITEREMPTY'
        lengths=data['object_ids'].filter_map{|oid|state[['Array.length',oid,'length']]}
        operation['iteration_empty_proof']={'lengths'=>lengths.map(&:manifest),'callback_invoked'=>false}
        operation['iteration_empty_proof']['unproved']=true unless lengths.length==data['object_ids'].length && lengths.all?{|length|length.type=='integer' && length.literals==[0]}
        return
      end
      proof={'phase'=>'current HeapFact at native callback boundary','object_ids'=>ids,'element'=>current&.manifest}
      operation['resolved_location']={'kind'=>'Array.slot','object_ids'=>ids,'object_id'=>ids.first,'selector'=>'*'}
      operation['abstract_heap_read']={'locations'=>ids.map{|id|{'kind'=>'Array.slot','object_id'=>id,'selector'=>'*'}},'fact'=>current&.manifest}
      seed=data.fetch('element_seed')
      proof['codegen_mismatch']={'bound_type'=>seed.type,'current_type'=>current&.type,'bound_points'=>seed.points_to,'current_points'=>current&.points_to} unless current && current.type==seed.type && app_iteration_identity_points(current.points_to)==app_iteration_identity_points(seed.points_to)
      operation['iteration_input_proof']=proof
    end
    # This marker records a runtime String value, not a snapshot object ID.
    # Keep every concrete identity in the callback proof.
    def app_iteration_identity_points(points)
      points.reject{|point|point=='dynamic:string'}.sort_by(&:to_s)
    end
    def app_discover_iteration!(record,ins,receiver)
      return unless ins['op']=='SENDB' && %w[reduce each].include?(symbol(record,ins['args'][1]))
      name=symbol(record,ins['args'][1]);a,_b,c=ins['args'];expected=name=='reduce' ? 1 : 0
      raise Unsupported,'Array iteration requires explicit initial accumulator/direct block' unless c==expected
      collections=app_receiver_candidates(record,a,ins['pc'],receiver)
      return if collections.empty? || collections.any?{|object|object['kind']!='Array'}
      definition=app_reference_definition(record,a+c+1,ins['pc'])
      raise Unsupported,'Array iteration requires a directly constructed block' unless definition && definition['op']=='BLOCK'
      block=record['children'][definition['args'][1]]
      values=collections.flat_map do |object|
        if !object['shape_identity_only']
          elements=object.fetch('elements').map{|value|heap_fact_for_snapshot_value(value)}
        else
        site=@app_collection_allocation_sites.fetch(object.fetch('allocation_site'))
        origin=@snapshot['ireps'][site['source_irep']]
        creation=instructions(origin).find{|i|i['pc']==site['pc']}
        elements=if (fill=creation && creation['array_dynamic_fill'])
          [app_iteration_seed_value(origin,fill['fill_register'],site['pc'],receiver)]
        elsif (data=site['array_runtime'] || instructions(origin).find{|i|i['pc']==site['pc']}&.fetch('array_runtime',nil))
          array_runtime_seed_elements(origin,data,site['pc'],receiver)
        else
          site.fetch('element_registers').map{|reg|app_iteration_seed_value(origin,reg,site['pc'],receiver)}
        end
        end
        @app_receiver_contexts.each do |id,context|
          writer=@snapshot['ireps'][id]
          instructions(writer).each do |write|
            if (data=write['array_runtime_concat'])
              context['object_ids'].each do |oid|
                self_object=@object_by_id.fetch(oid)
                next unless app_receiver_candidates(writer,data['receiver_register'],write['pc'],self_object).any?{|container|container['id']==object['id']}
                elements+=array_runtime_seed_elements(writer,data,write['pc'],self_object)
              end
              next
            end
            next unless %w[SEND SSEND].include?(write['op']) && %w[<< push].include?(symbol(writer,write['args'][1]))
            context['object_ids'].each do |oid|
              self_object=@object_by_id.fetch(oid)
              next unless app_receiver_candidates(writer,write['args'][0],write['pc'],self_object).any?{|container|container['id']==object['id']}
              elements << app_iteration_seed_value(writer,write['args'][0]+1,write['pc'],self_object)
            end
          end
        end
        elements
      end
      element=values.reduce{|left,right|left.join(right)} || HeapFact.new(type:'',literals:[],points_to:[],versions:['empty-element-bottom'])
      if element.type.empty?
        empty=values.empty? && collections.all? do |object|
          if object['shape_identity_only']
            site=@app_collection_allocation_sites.fetch(object['allocation_site'])
            origin=@snapshot['ireps'].fetch(site['source_irep'])
            creation=instructions(origin).find{|item|item['pc']==site['pc']}
            site['element_registers'].empty? && !site['array_runtime'] && !creation&.fetch('array_runtime',nil)
          else
            object['elements'].empty?
          end
        end
        raise Unsupported,'native callback element type is uncomputed; empty seed is not a zero-length proof' unless empty
      end
      (@app_iteration_sites ||= {})[[record['id'],ins['pc']]]={'mode'=>name=='reduce' ? 0 : 1,'object_ids'=>collections.map{|object|object['id']},'block_pc'=>definition['pc'],'block_irep'=>block,'block_register'=>a+c+1,'element_seed'=>element}
      parameter=name=='reduce' ? 2 : 1
      @app_parameter_objects[block][parameter]|=element.points_to.filter_map{|oid|@object_by_id[oid]}
    end
    def app_iteration_seed_value(record,register,pc,receiver)
      objects=app_receiver_candidates(record,register,pc,receiver)
      unless objects.empty?
        types=objects.map{|object|object['kind']=='Instance' ? 'instance' : saved_kind({'ref'=>object['id']}).to_s}.uniq.join('|')
        return HeapFact.new(type:types,literals:[],points_to:objects.map{|object|object['id']},versions:['provisional-reachability-only'])
      end
      definition=app_reference_definition(record,register,pc)
      if definition && %w[GETIV INSTANCEGETIV].include?(definition['op'])
        field=definition['instance_ivar'] ? definition['instance_ivar']['name'] : symbol(record,definition['args'][1])
        return heap_fact_for_snapshot_value(receiver.fetch('ivars',{})[field])
      end
      if definition && %w[GETIDX GETIDX0 APPGETIDX].include?(definition['op']) && !definition['finite_argument_read']
        indices=common_literal_indices(record,definition['args'][0]+1,definition['pc']);index=indices&.one? ? indices.first : nil
        if index.is_a?(Integer) && index>=0
          elements=array_runtime_seed_elements(record,{'source_register'=>definition['args'][0],'start'=>index},definition['pc'],receiver)
          return elements.reduce{|left,right|left.join(right)} unless elements.empty?
        end
      end
      if definition && (argument=definition['finite_argument_read'])
        elements=array_runtime_seed_elements(record,{'source_register'=>argument['source_register'],'start'=>argument['index']},definition['pc'],receiver)
        return elements.reduce{|left,right|left.join(right)} unless elements.empty?
      end
      unless definition
        cursor=pc;slot=register;visited=Set.new
        while visited.add?([slot,cursor])
          prior=last_register_def(instructions(record),slot,cursor)
          break unless prior && prior['op']=='MOVE'
          slot=prior['args'][1];cursor=prior['pc']
        end
        token=[record['id'],slot]
        @iteration_formal_seed_stack ||= Set.new
        if slot>0 && @iteration_formal_seed_stack.add?(token)
          begin
            incoming=(@app_call_bindings || {}).filter_map do |(caller,call_pc),binding|
              next unless binding['target_irep']==record['id']
              origin=@snapshot['ireps'][caller];call=instructions(origin).find{|item|item['pc']==call_pc}
              next unless call && (call['args'][2].to_i & 15)<15 && slot<=(call['args'][2].to_i & 15)
              owners=Array(@app_receiver_contexts.dig(caller,'object_ids')).map{|oid|@object_by_id.fetch(oid)}
              owners.map{|owner|app_iteration_seed_value(origin,call['args'][0]+slot,call_pc,owner)}
            end.flatten
            return incoming.reduce{|left,right|left.join(right)} unless incoming.empty? || incoming.any?{|fact|fact.type.empty?}
          ensure
            @iteration_formal_seed_stack.delete(token)
          end
        end
      end
      type=definition && case definition['op'];when /\ALOADI/ then 'integer';when 'STRING' then 'string';when 'LOADNIL' then 'nil';when 'LOADTRUE','LOADFALSE' then 'bool';end
      HeapFact.new(type:type || '',literals:[],points_to:[],versions:['provisional-reachability-only'])
    end
    def app_iteration_arguments(record,ins,facts,values)
      data=ins.fetch('app_iteration');seed=data.fetch('element_seed')
      raise Unsupported,'Array callback current element type remains uncomputed' if seed.type.empty?
      element=CellFact.new(types:TypeSet.new(seed.type.split('|')),points_to:seed.points_to,expressions:[{'iteration_element'=>[record['id'],ins['pc']]}])
      return {1=>element} if data['mode']==1
      accumulator=values.fetch(ins['args'][0]+1){capture_fact_from_types(facts.fetch(ins['args'][0]+1).first,record,ins)}
      {1=>accumulator,2=>element}
    end
    alias_method :proc_bindings_before_app_iteration, :proc_transfer_bindings
    def proc_transfer_bindings(record,ins,context=capture_analysis_context)
      return [] if ins && ins['op']=='APPITEREMPTY'
      return proc_bindings_before_app_iteration(record,ins,context) unless ins && ins['app_iteration'] && saved_closure_profile?
      return [@selected_proc_binding] if @selected_proc_binding && @selected_proc_binding['site']==[record['id'],ins['pc']]
      return @proc_call_bindings.values.select{|binding|binding['site']==[record['id'],ins['pc']]} unless context
      creation=instructions(record).find{|instruction|instruction['pc']==ins['app_iteration']['block_pc']}
      closure=request_proc_descriptor(record,creation,context);admit_proc_root_self!(closure)
      closure['native_acceptance_target']={kind:'BlockAcceptance',native_site:[record['id'],ins['pc']],block_irep:ins['app_iteration']['block_irep']}
      key=[record['id'],ins['pc'],closure['id'],capture_context_key(context)]
      [@proc_call_bindings[key] ||= {'closure_id'=>closure['id'],'irep_id'=>closure['irep'],'helper'=>false,'iteration'=>true,'site'=>[record['id'],ins['pc']]}]
    end
    alias_method :capture_before_empty_iteration, :capture_type_before
    def capture_type_before(record,ins,facts,domain,phase,last:)
      return capture_before_empty_iteration(record,ins,facts,domain,phase,last:last) unless ins['op']=='APPITEREMPTY'
      source=ins['app_iteration']['mode']==0 ? ins['args'][0]+1 : ins['args'][0]
      facts[ins['args'][0]]=facts.fetch(source).dup
      domain[:capture_values][ins['args'][0]]=domain[:capture_values].fetch(source)
      true
    end
    alias_method :proc_argc_before_app_iteration, :proc_argc
    def proc_argc(ins)
      ins['app_iteration'] ? (ins['app_iteration']['mode']==0 ? 2 : 1) : proc_argc_before_app_iteration(ins)
    end
    alias_method :emit_proc_before_app_iteration, :emit_saved_proc_call
    def emit_saved_proc_call(record,ins,binding)
      return emit_proc_before_app_iteration(record,ins,binding) unless ins['app_iteration']
      summaries=capture_summary_candidates(record,ins).map(&:last)
      raise Unsupported,'iteration callback finalized producer missing' if summaries.empty?
      normals=summaries.filter_map{|summary|normal_outcome_if_present!(summary,irep:record['id'],pc:ins['pc'])}
      type=normals.map{|payload|TypeSet.new(payload.fetch('return_type').split('|'))}.reduce{|left,right|left.union(right)}
      data=ins['app_iteration'];a=ins['args'][0]
      if data['mode']==1 && normals.any?
        type=TypeSet.new([app_collection_creation_type({'app_collection_site'=>{'site_id'=>data['object_ids'].first}})])
      end
      summaries.filter_map{|summary|summary.dig('exits','BREAK_TO','value_type')}.each{|value|type=type ? type.union(TypeSet.new(value.split('|'))) : TypeSet.new(value.split('|'))}
      effects=Components.merge_effects(summaries.flat_map{|summary|summary.fetch('exits').values.map{|payload|normalize_control_effects(payload.fetch('effects'))}}).transform_keys(&:to_s)
      effects['allocs']=Array(effects['allocs'])|['internal.iterator.argv']
      initial=data['mode']==0 ? get(a+1) : '(i64.const 0)'
      call="(call $app_array_iterate (local.get $ctx) #{get(a)} #{initial} #{get(data['block_register'])} (i32.const #{data['mode']}))"
      code=[native_acceptance_entry_wat(get(data['block_register'])),call,'(local.set $target) (local.set $value) (local.set $status)',
        "(if (i32.and (i32.eq (local.get $status) (i32.const 3)) (i64.eq (local.get $target) (local.get $native_acceptance))) (then (call $app_native_accept_validate (local.get $native_acceptance) (local.get $native_owner) #{get(data['block_register'])}) (local.set $status (i32.const 0)) (local.set $target (i64.const 0))))",
        native_acceptance_exit_wat(get(data['block_register'])),emit_raise_result_dispatch(record,ins['pc'],{'provenances'=>summaries.flat_map{|summary|summary.dig('exits','RAISE','provenances') || []}.uniq}),emit_return_result_dispatch(record,ins['pc']),emit_nonzero_result_exit(record),set(a,'(local.get $value)')].join("\n")
      [type ? normalize_typeset_kind(type) : :bottom,effects,code]
    end
    alias_method :capture_arguments_before_app_iteration, :capture_call_arguments
    def capture_call_arguments(record,ins,domain,bind:true)
      return capture_arguments_before_app_iteration(record,ins,domain,bind:bind) unless ins['app_iteration']
      args=app_iteration_arguments(record,ins,{},domain.fetch(:capture_values))
      bind ? bind_capture_arguments(record,ins,args) : args
    end
    alias_method :prune_before_app_iteration, :prune_runtime
    def prune_runtime(wat)
      wat=prune_before_app_iteration(wat)
      wat.insert(wat.rindex(')'),app_iteration_runtime_wat) unless !@app_iteration_sites || @app_iteration_sites.empty?
      wat
    end
    alias_method :generate_before_app_iteration, :generate
    def generate
      wat=generate_before_app_iteration
      @manifest['methods'].each_value do |method|
        method['operations'].each do |operation|
          raise Unsupported,'empty native iteration has no actual zero-length proof' if operation.dig('iteration_empty_proof','unproved')
        end
        method['operations'].select{|operation|operation['rite_op']=='APPITERATION'}.each do |operation|
          ins=instructions(@ireps.fetch(method['irep_id'])).find{|instruction|instruction['pc']==operation['pc']}
          final=method.dig('abstract_heap_analysis','reads',operation['pc'].to_s) || method.dig('abstract_heap_analysis','reads',operation['pc'])
          if final && final['fact'] && operation.dig('resolved_location','kind')=='Array.slot' && !ins['array_initialize_loop']
            seed=ins.fetch('app_iteration').fetch('element_seed');fact=final['fact']
            proof={'phase'=>'finalized current HeapFact at native callback boundary','object_ids'=>final['locations'].map{|location|location['object_id']}.uniq,'element'=>fact}
            proof['codegen_mismatch']={'bound_type'=>seed.type,'current_type'=>fact['type'],'bound_points'=>seed.points_to,'current_points'=>fact['points_to']} unless fact['type']==seed.type && app_iteration_identity_points(fact['points_to'])==app_iteration_identity_points(seed.points_to)
            operation['iteration_input_proof']=proof;operation['abstract_heap_read']=final
          end
          proof=operation['iteration_input_proof']
          raise Unsupported,"IREP #{method['irep_id']} PC #{operation['pc']}: native callback provisional element lacks matching finalized current HeapFact" unless proof && !proof['codegen_mismatch']
        end
      end
      wat
    end
  end
end
