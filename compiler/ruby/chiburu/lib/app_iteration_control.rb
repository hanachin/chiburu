# frozen_string_literal: true
require_relative 'app_native_acceptance_runtime'
require_relative 'app_iteration_effect_closure'
require_relative 'app_iteration_heap_effects'
module ChiburuPrototype
  class WatGenerator
    include AppIterationEffectClosure
    include AppIterationHeapEffects
    include AppNativeAcceptanceRuntime
    def native_acceptance_entry_wat(closure)
      "(local.set $native_owner (if (result i64) (i64.ne (global.get $current_proc_token) (i64.const 0)) (then (global.get $current_proc_token)) (else (global.get $current_method_token)))) (local.set $native_previous (i64.load offset=72 (i32.wrap_i64 #{closure}))) (local.set $native_flags (i32.load offset=84 (i32.wrap_i64 #{closure}))) (local.set $native_acceptance (call $app_native_accept_begin #{closure} (local.get $native_owner)))"
    end
    def native_acceptance_exit_wat(closure)
      "(call $app_native_accept_end (local.get $native_acceptance) (local.get $native_owner) #{closure} (local.get $native_previous) (local.get $native_flags))"
    end
    alias_method :prune_before_native_acceptance, :prune_runtime
    def prune_runtime(wat)
      wat=prune_before_native_acceptance(wat)
      wat.insert(wat.rindex(')'),app_native_acceptance_runtime_wat) if (@app_iteration_sites && !@app_iteration_sites.empty?) || (@common_block_acceptance_sites && !@common_block_acceptance_sites.empty?)
      wat
    end
    alias_method :proc_events_before_native_acceptance, :proc_control_events
    def proc_control_events(record,instruction)
      return proc_events_before_native_acceptance(record,instruction) unless instruction['op']=='BREAK'
      old=proc_events_before_native_acceptance(record,instruction)
      proc_control_contexts(record).each_with_index.map do |context,index|
        closure=@saved_closures.fetch(context.fetch(:proc_object))
        target=closure['native_acceptance_target']
        target && !closure['strict'] ? control_event(record,'BREAK_TO',origins:[instruction['pc']],target:target) : old.fetch(index)
      end
    end
    alias_method :proc_wat_before_native_acceptance, :proc_control_wat
    def proc_control_wat(record,instruction,value)
      contexts=proc_control_contexts(record)
      native=instruction['op']=='BREAK' && contexts.any?{|context|@saved_closures.fetch(context.fetch(:proc_object))['native_acceptance_target']}
      return proc_wat_before_native_acceptance(record,instruction,value) unless native
      raise Unsupported,'native BREAK body has mixed native/unbound producer contexts' unless contexts.all?{|context|@saved_closures.fetch(context.fetch(:proc_object))['native_acceptance_target']}
      closure='(local.get $block)';target='(i64.load offset=72 (i32.wrap_i64 (local.get $block)))'
      "(call $validate_proc_invocation (local.get $method_token) #{closure} (i32.const #{record['id']})) (call $app_native_accept_validate #{target} (i64.load offset=24 (call $find_activation #{target})) #{closure}) #{emit_pending_break(record,instruction['pc'],value,target)}"
    end
    alias_method :exit_before_native_acceptance, :emit_control_exit
    def emit_control_exit(record,status,value,target)
      ordinary=exit_before_native_acceptance(record,status,value,target)
      return ordinary unless proc_function?(record['id']) && proc_control_contexts(record).any?{|context|@saved_closures.fetch(context.fetch(:proc_object))['native_acceptance_target']}
      "(if (i32.eq #{status} (i32.const 3)) (then (call $validate_proc_invocation (local.get $method_token) (local.get $block) (i32.const #{record['id']})) (call $app_native_accept_validate #{target} (i64.load offset=24 (call $find_activation #{target})) (local.get $block)) (local.set $value #{value}) (call $capture_close_env (local.get $capture_env)) #{method_retirement_wat(record)} (return (i32.const 3) (local.get $value) #{target}))) #{ordinary}"
    end
    def native_break_summary?(summary)
      summary && summary['native_acceptance_profile']
    end
    def validate_native_break_summary!(summary)
      key=summary['capture_context_key']
      context=capture_analysis_context
      if key && (!context || capture_context_key(context)!=key)
        return with_capture_producer(summary){validate_native_break_summary!(summary)}
      end
      profile=summary.fetch('native_acceptance_profile');id=profile.fetch('irep');record=@ireps.fetch(id)
      flow=reachable_outcome_blocks(record,blocks_for(record,split_returns:true),instructions(record))
      payload=summary.fetch('exits').fetch('BREAK_TO')
      targets=flow['outcome_exits'].values.flatten.select{|exit|exit[:outcome].kind=='BREAK_TO'}.map{|exit|exit[:outcome].target}.uniq
      unless targets==[payload.fetch('target_binding').transform_keys(&:to_sym)] && payload['value_type']==control_value_type(record,flow,'BREAK_TO')
        raise Unsupported,'native BREAK summary target/value differs from exact producer Outcome'
      end
      ir=@method_ir.fetch(@methods.key(id)&.sub('App#','App_') || "App_block_#{id}")
      raise Unsupported,'native BREAK summary effects differ from producer' unless payload['effects']==control_outcome_effects(record,ir['operations'],flow,'BREAK_TO')
      raise Unsupported,'native BREAK heap effects differ from producer' unless payload['heap_effects']==ir['abstract_heap_analysis']['break_flat_effects']
      summary
    end
    def native_normal_adapter(summary)
      validate_native_break_summary!(summary)
      copy=Marshal.load(Marshal.dump(summary));copy['exits'].delete('BREAK_TO');copy.delete('native_acceptance_profile');copy
    end
    alias_method :normal_before_native_break!, :normal_outcome!
    def normal_outcome!(summary,**options)
      normal_before_native_break!(native_break_summary?(summary) ? native_normal_adapter(summary) : summary,**options)
    end
    alias_method :presence_before_native_break!, :normal_outcome_if_present!
    def normal_outcome_if_present!(summary,**options)
      if native_break_summary?(summary) && !summary.fetch('exits').key?('NORMAL')
        validate_native_break_summary!(summary)
        return nil
      end
      presence_before_native_break!(native_break_summary?(summary) ? native_normal_adapter(summary) : summary,**options)
    end
    alias_method :raise_before_native_break!, :raise_outcome!
    def raise_outcome!(summary,**options)
      raise_before_native_break!(native_break_summary?(summary) ? native_normal_adapter(summary) : summary,**options)
    end
    alias_method :method_before_native_break, :method_wat
    def method_wat(name,id)
      previous_arguments=@capture_input_arguments
      wat=method_before_native_break(name,id)
      return wat unless proc_function?(id) || (saved_block_helper?(id) && common_native_block_target(@ireps.fetch(id)))
      unless capture_analysis_context
        inputs=capture_body_inputs(id)
        @capture_input_arguments=inputs.map{|entry|entry[:arguments]}.reduce{|left,right|left.merge(right){|_register,a,b|a.join(b)}}
      end
      record=@ireps.fetch(id);flow=reachable_outcome_blocks(record,blocks_for(record,split_returns:true),instructions(record))
      breaks=flow['outcome_exits'].values.flatten.select{|exit|exit[:outcome].kind=='BREAK_TO'}
      return wat if breaks.empty?
      targets=breaks.map{|exit|exit[:outcome].target}.uniq
      raise Unsupported,'native BREAK producer needs distinct target projection' unless targets.one? && targets.first[:native_site]
      ir=@method_ir.fetch(name);summary=@method_summaries.fetch(name)
      summary['exits']['BREAK_TO']={'version'=>'native-acceptance-break-v1','target_binding'=>targets.first.transform_keys(&:to_s),
        'value_type'=>control_value_type(record,flow,'BREAK_TO'),'source_pcs'=>breaks.flat_map{|exit|exit[:outcome].state[:origins].to_a}.uniq,
        'effects'=>control_outcome_effects(record,ir['operations'],flow,'BREAK_TO'),
        'ivar_facts'=>control_ivar_facts(record,ir['operations'],flow,'BREAK_TO'),
        'heap_effects'=>ir['abstract_heap_analysis']['break_flat_effects'],'heap_transformers'=>[],
        'heap_read_requirements'=>ir['abstract_heap_analysis']['read_requirements']}
      summary['native_acceptance_profile']={'irep'=>id,'targets'=>targets}
      ir['outcome_summary']['exits']=summary['exits']
      wat
    ensure
      @capture_input_arguments=previous_arguments
    end
    def consume_native_break_variants(record,ins,variants)
      return variants unless (ins['app_iteration'] || ins['common_block_acceptance']) && !variants.equal?(UNCOMPUTED_SUMMARY)
      acceptance=ins['app_iteration'] || ins['common_block_acceptance']
      expected={kind:'BlockAcceptance',native_site:(acceptance['acceptance_site'] || [record['id'],ins['pc']]),block_irep:acceptance['block_irep']}
      variants.map do |variant|
        if variant[:kind]=='NORMAL' && ins['app_iteration'] && ins['app_iteration']['mode']==1
          ids=ins['app_iteration']['object_ids'];types=TypeSet.new(ids.map{|id|saved_kind({'ref'=>id})})
          receiver=CellFact.new(types:types,points_to:ids,expressions:[{'iteration_receiver'=>[record['id'],ins['pc']]}])
          next variant.merge(payload:variant[:payload].merge('return_type'=>types.to_s,'capture_value'=>receiver))
        end
        next variant unless variant[:kind]=='BREAK_TO'
        raise Unsupported,'native BREAK belongs to a different acceptance site' unless variant[:target]==expected
        variant.merge(kind:'NORMAL',target:nil,payload:variant[:payload].merge('return_type'=>variant[:payload]['value_type'],'native_consumed_target'=>expected))
      end
    end
    alias_method :transfers_before_native_acceptance, :capture_call_transfers
    def capture_call_transfers(record,ins,*args)
      result=transfers_before_native_acceptance(record,ins,*args)
      result && consume_native_break_variants(record,ins,result)
    end
    alias_method :variants_before_native_acceptance, :control_payload_variants
    def control_payload_variants(record,ins,phase: :finalized)
      consume_native_break_variants(record,ins,variants_before_native_acceptance(record,ins,phase:phase))
    end
  end
end
