# frozen_string_literal: true
require_relative 'app_instance_runtime'
module ChiburuPrototype
  class WatGenerator
    include AppInstanceRuntime
    def app_reference_definition(record,register,pc)
      proven=graph_local_definition(record,register,pc)
      return proven if proven
      reached=app_reaching_reference_definitions(record,register,pc)
      return reached.first if reached.one? && reached.first
      seen=Set.new
      loop do
        return nil unless seen.add?([register,pc])
        definition=last_register_def(instructions(record),register,pc)
        return nil unless definition
        return nil if instructions(record).any?{|ins|ins['pc']>definition['pc'] && ins['pc']<pc && %w[JMP JMPUW JMPIF JMPNOT JMPNIL].include?(ins['op'])}
        return definition unless definition['op']=='MOVE'
        register=definition['args'][1];pc=definition['pc']
      end
    end
    def app_allocation_many?(oid)
      object=@app_allocated_objects&.[](oid) || @app_collection_allocations&.[](oid)
      object && object['allocation_many']
    end
    def app_return_objects(record,ins,receiver,seen=Set.new)
      name=symbol(record,ins['args'][1])
      targets=ins['op'].start_with?('SSEND') ? [receiver] : app_receiver_candidates(record,ins['args'][0],ins['pc'],receiver,seen)
      targets.flat_map do |object|
        found=app_context_target(record,ins,object,name)
        next [] unless found
        callee=@snapshot.fetch('ireps').fetch(found.last)
        instructions(callee).select{|ret|%w[RETURN RETSELF].include?(ret['op'])}.flat_map{|ret|ret['op']=='RETSELF' ? [object] : app_receiver_candidates(callee,ret['args'][0],ret['pc'],object,seen)}
      end.uniq{|object|object['id']}
    end
    def app_call_update_strength(binding,certainty)
      binding.fetch('object_ids').uniq.length==1 && !binding.fetch('object_ids').any?{|oid|app_allocation_many?(oid)} ? certainty : 'may'
    end
    def app_constructor_site(record,ins)
      return nil unless %w[SEND SEND0].include?(ins['op']) && symbol(record,ins['args'][1])=='new'
      source=app_reference_definition(record,ins['args'][0],ins['pc'])
      return nil unless source && source['op']=='GETCONST'
      klass=symbol(record,source['args'][1]);return nil unless @snapshot.fetch('classes').key?(klass)
      return nil if %w[Array Hash Proc Integer String RuntimeError ArgumentError LocalJumpError StandardError Exception].include?(klass)
      key=[record['id'],ins['pc']]
      @app_new_sites[key] ||= begin
        raise Unsupported,'Instance analysis site namespace exhausted' if @app_new_sites.length>=1_000_000
        oid=2_000_000+@app_new_sites.length
        object={'id'=>oid,'kind'=>'Instance','class'=>klass,'ivars'=>{},'frozen'=>false,'shape_id'=>nil,'allocation_site'=>key,'allocation_many'=>record['id']!=@methods.fetch('App#call') || instructions(record).each_with_index.any?{|branch,index|%w[JMP JMPUW JMPIF JMPNOT JMPNIL].include?(branch['op']) && (target=jump_target(branch,instructions(record)[index+1]&.fetch('pc') || record['ilen']))<=ins['pc'] && branch['pc']>=ins['pc']}}
        @app_allocated_objects[oid]=object;@object_by_id[oid]=object
        initializer=instance_method_lookup(klass,'initialize')
        if initializer
          init_record=@snapshot.fetch('ireps').fetch(initializer.last)
          instructions(init_record).each do |operation|
            raise Unsupported,'constructor lexical/global self escape is unsupported' if %w[SETGV SETCV SETCONST SETUPVAR].include?(operation['op'])
            next unless %w[SEND SSEND SENDB SSENDB].include?(operation['op'])
            call=AppKeywordEntry.decode_call(operation['args'][2])
            registers=(1..call[:positional_count]).map{|index|operation['args'][0]+index}
            registers.concat(call[:keyword_count].times.map{|index|operation['args'][0]+call[:positional_count]+2+index*2})
            raise Unsupported,'constructor passes self before initialization completes' if registers.any?{|register|app_reference_definition(init_record,register,operation['pc'])&.fetch('op')=='LOADSELF'}
          end
        end
        {'site_id'=>oid,'analysis_identity'=>{'kind'=>'InstanceAllocation','site'=>key},'source_irep'=>record['id'],'pc'=>ins['pc'],'class'=>klass,'initialize_irep'=>initializer&.last,'object'=>object,'cardinality'=>(object['allocation_many'] ? 'many':'one')}
      end
    end
    def app_new_instance_expression(ins)
      site=ins.fetch('app_new_site');layout=(@app_physical_instance_layouts || @instance_layouts).fetch(site.fetch('site_id'))
      class_id=@snapshot.fetch('classes').fetch(site.fetch('class')).fetch('id')
      "(local.tee $tmp (call $app_instance_new (i32.const #{class_id}) (i32.const #{layout.fetch('runtime_shape_id')}) (i32.const #{layout.fetch('payload_bytes')})))"
    end
    alias_method :method_wat_before_app_alloc_returns, :method_wat
    def method_wat(name,id)
      wat=method_wat_before_app_alloc_returns(name,id)
      if @app_allocation_requested && (normal=@method_summaries.dig(name,'exits','NORMAL')) && normal['return_type']=='instance'
        record=@snapshot.fetch('ireps').fetch(id)
        context=@instance_receivers.fetch(id)
        receiver=@object_by_id.fetch(context.fetch('object_ids').first)
        reachable=@method_ir.fetch(name).fetch('operations').select{|operation|operation['rite_op']=='RETURN'}.map{|operation|operation['pc']}
        ids=instructions(record).select{|ins|ins['op']=='RETURN' && reachable.include?(ins['pc'])}.flat_map{|ins|app_receiver_candidates(record,ins['args'][0],ins['pc'],receiver)}.map{|object|object['id']}.uniq
        raise Unsupported,'NORMAL instance return has no identity proof' if ids.empty?
        normal['return_points_to']=ids
        normal['return_identity_proof']='reached NORMAL RETURN constructor/receiver sites; runtime value remains actual pointer'
        @method_ir.fetch(name).fetch('outcome_summary').fetch('exits').fetch('NORMAL')['return_points_to']=ids
      end
      wat
    end
    alias_method :generate_before_app_alloc_manifest, :generate
    def generate
      wat=generate_before_app_alloc_manifest
      if @app_allocation_requested
        @manifest['request_allocation_analysis']={'analysis_site_namespace'=>'Instance IDs >= 2000000; Proc IDs >= 1000000; never runtime IDs or snapshot offsets',
          'namespace_bounds'=>{'snapshot'=>'1..999999','ProcAnalysis'=>'1000000..1999999','InstanceAnalysis'=>'2000000..2999999','overflow'=>'explicit Unsupported'},
          'site_initial_state'=>'unallocated bottom; fresh constructor receiver nil with false presence',
          'runtime_identity'=>'common alloc/init_header monotonic stream after restored snapshot IDs',
          'call_contexts'=>@app_context_clones,
          'sites'=>@app_new_sites.values.map{|site|site.reject{|key,_|key=='object'}},
          'many_update'=>'fresh constructor effects join site set weakly; older runtime instances keep independent payload/presence'}
        Array(@app_return_identity_obligations&.to_a).each do |name,ids|
          normal=@method_summaries.dig(name,'exits','NORMAL')
          raise Unsupported,'helper return identity seed disagrees with final NORMAL proof' unless normal && normal['return_type']=='instance' && normal.fetch('return_points_to',[]).sort==ids
        end
        raise Unsupported,'analysis allocation site leaked to snapshot offsets' unless (@closure_snapshot.offsets.keys & @app_allocated_objects.keys).empty?
      end
      wat
    end
    alias_method :prune_before_app_allocation, :prune_runtime
    def prune_runtime(wat)
      wat=prune_before_app_allocation(wat)
      if @app_allocation_requested
        index=wat.rindex(')');wat.insert(index,"\n#{app_instance_runtime_wat}\n")
      end
      wat
    end
  end
end
