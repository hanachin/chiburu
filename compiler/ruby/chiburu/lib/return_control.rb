# frozen_string_literal: true
require_relative 'return_control_ir'
module ChiburuPrototype
  class WatGenerator
    alias_method :prepare_without_return_bindings!, :prepare_block_activation!

    def return_enabled? = !!@return_enabled
    def activation_record_bytes = return_enabled? ? 64 : 56

    def prepare_block_activation!
      @return_enabled=@ireps.any?{|record|instructions(record).any?{|ins|ins['op']=='RETURN_BLK'}}
      @lexical_parent_ids=Hash.new{|hash,id|hash[id]=[]}
      @ireps.each{|record|record.fetch('children').each{|child|@lexical_parent_ids[child]<<record['id']}}
      prepare_without_return_bindings!
      return unless return_enabled?
      raise Unsupported,'RETURN_BLK requires a static literal block profile' unless @block_profiles
      bind_lexical_return_profiles!
      @ireps.each do |record|
        instructions(record).each do |ins|
          next unless ins['op']=='RETURN_BLK'
          raise Unsupported,"IREP #{record['id']} PC #{ins['pc']}: RETURN_BLK outside a literal block" unless @block_function_ids.include?(record['id'])
        end
      end
    end

    def bind_lexical_return_profiles!
      @return_owner_ids=Set.new
      @block_profiles.each do |profile|
        current=profile.fetch('caller_irep');visited=Set.new
        until @methods.value?(current) || proc_function?(current)
          raise Unsupported,"IREP #{current}: cyclic lexical ancestry" if visited.include?(current)
          visited<<current;parents=@lexical_parent_ids.fetch(current,[])
          raise Unsupported,"IREP #{current}: ambiguous/missing lexical method owner" unless parents.one?
          current=parents.first
        end
        raise Unsupported,'RETURN_BLK cannot target initialization' if @methods['App#initialize']==current
        # This is the literal activation's lexical owner, not necessarily its
        # RETURN destination. A non-strict enclosing Proc inherits a separate
        # return_home; the shared event producer resolves that target.
        profile['return_owner_irep']=current;profile['return_owner_kind']=proc_function?(current) ? 'ProcInvocation' : 'LexicalMethodActivation';@return_owner_ids<<current
      end
    end

    def lexical_return_target(record)
      profile=@block_profiles.find{|candidate|candidate['block_irep']==record['id']}
      raise Unsupported,"IREP #{record['id']}: missing lexical return binding" unless profile && profile['return_owner_irep']
      profile['return_owner_kind']=='ProcInvocation' ? {kind:'ProcInvocation',irep:profile.fetch('return_owner_irep')} : {kind: 'LexicalMethodActivation',method_irep: profile.fetch('return_owner_irep')}
    end
    # One adapter for every kind. RETURN's catalog is expanded before any
    # keyed join; domain passes never inspect the catalog representation.
    def control_payload_variants(record,ins,phase: :finalized)
      families=static_call_payloads(record,ins,phase: phase)
      return UNCOMPUTED_SUMMARY if families.equal?(UNCOMPUTED_SUMMARY)
      allowed_owners=nil
      if ins['op']=='SSENDB' && return_enabled? && !saved_block_call_binding(record,ins) && !request_proc_constructor?(record,ins)
        profile=site_profile(record['id'],ins['pc']);block=@method_summaries["App_block_#{profile.fetch('block_irep')}"]
        unless block
          return UNCOMPUTED_SUMMARY if phase==:provisional
          raise Unsupported,"IREP #{record['id']} PC #{ins['pc']}: finalized literal return binding unavailable"
        end
        catalog=block.fetch('exits')['RETURN_TO']
        allowed_owners=catalog ? catalog.fetch('targets').map{|entry|entry.fetch('target_binding').values_at('method_irep','irep').compact.first} : []
        expected_owner=literal_proc_return?(@ireps.fetch(profile.fetch('block_irep'))) ? lexical_return_target(@ireps.fetch(profile.fetch('block_irep'))).values_at(:method_irep,:irep).compact.first : profile.fetch('return_owner_irep')
        raise Unsupported,'literal RETURN_TO owner disagrees with lexical ancestry' unless (allowed_owners-[expected_owner]).empty?
      end
      families.flat_map do |exits|
        exits.flat_map do |kind,payload|
          if kind=='RETURN_TO'
            unless return_enabled? && payload.is_a?(Hash) && payload['version']==(saved_closure_profile? ? 'lexical-return-targets-v2' : 'lexical-method-return-targets-v1') && payload['targets'].is_a?(Array) && !payload['targets'].empty?
              raise Unsupported,"IREP #{record['id']} PC #{ins['pc']}: missing/unknown RETURN_TO target entries"
            end
            payload['targets'].filter_map do |entry|
              target=entry.fetch('target_binding')
              next if allowed_owners && !allowed_owners.include?(target['method_irep'] || target['irep'])
              {kind: kind,target: target.transform_keys(&:to_sym),payload: entry}
            end
          elsif kind=='BREAK_TO' && payload['version']=='native-acceptance-break-v1'
            [{kind: kind,target: payload.fetch('target_binding').transform_keys(&:to_sym),payload: payload}]
          else
            [{kind: kind,target: nil,payload: payload}]
          end
        end
      end
    end
    def selected_control_payloads(record,ins,kind,target: nil,phase: :finalized)
      variants=control_payload_variants(record,ins,phase: phase)
      return UNCOMPUTED_SUMMARY if variants.equal?(UNCOMPUTED_SUMMARY)
      selected=variants.select{|variant|variant[:kind]==kind && (kind!='RETURN_TO' || variant[:target]==target)}
      if kind=='RETURN_TO' && selected.empty? && variants.any?{|variant|variant[:kind]=='RETURN_TO'}
        raise Unsupported,"IREP #{record['id']} PC #{ins['pc']}: RETURN_TO selector lacks exact target"
      end
      selected.map{|variant|variant[:payload]}
    end
    alias_method :normal_before_return!, :normal_outcome!
    alias_method :raise_before_return!, :raise_outcome!
    alias_method :normal_presence_before_return!, :normal_outcome_if_present!
    alias_method :block_outcomes_before_return!, :block_control_outcomes!
    alias_method :yield_before_return!, :yield_outcomes!
    alias_method :finalize_block_before_return!, :finalize_block_control_summary
    alias_method :finalize_method_before_return!, :finalize_control_method_summary

    def return_summary_record(summary,irep:,pc:)
      profile=summary && summary['return_control_profile']
      id=profile && profile['irep_id'];record=id.is_a?(Integer) && @ireps[id]
      unless return_enabled? && record && profile=={'version'=>'static-lexical-return-v1','irep_id'=>id}
        raise Unsupported,"IREP #{irep} PC #{pc}: missing/mismatched RETURN_TO capability"
      end
      record
    end
    def computed_return_catalog(record,flow,ir,analysis: nil)
      analysis ||= analyze_union(record,flow.fetch('blocks'),param_type: TypeSet.new([record['id']==@methods['App#call'] ? :env_hash : :string]),force:true,return_types:@type_return_types,include_ensure:true,allow_cyclic:true)
      values=analysis.fetch(:exit_values).select{|exit|exit.fetch(:outcome).kind=='RETURN_TO'}
      targets=values.group_by{|exit|exit.fetch(:outcome).target}.map do |target,entries|
        owner=target && target[:method_irep]
        unless (target=={kind: 'LexicalMethodActivation',method_irep: owner} && @return_owner_ids.include?(owner)) || (saved_closure_profile? && target[:kind]=='ProcInvocation' && proc_function?(target[:irep]))
          raise Unsupported,"IREP #{record['id']}: unknown RETURN_TO lexical target"
        end
        types=entries.map do |entry|
          value=entry.fetch(:outcome).value_types
          raise Unsupported,"IREP #{record['id']} PC #{entry[:pc]}: unknown RETURN_TO value" unless value && (value.atoms & [:unknown,:bottom,:self,:block,:builtin_integer_class]).empty?
          value
        end.reduce{|left,right|left.union(right)}
        producers=flow.fetch('outcome_exits').values.flatten.select{|exit|exit.fetch(:outcome).kind=='RETURN_TO' && exit.fetch(:outcome).target==target}.flat_map{|exit|exit.fetch(:outcome).state.fetch(:return_sites).to_a}.uniq.sort
        raise Unsupported,"IREP #{record['id']}: missing RETURN_TO producer proof" if producers.empty?
        producers.each do |source_id,pc|
          source=@ireps[source_id];ins=source && instructions(source).find{|candidate|candidate['pc']==pc}
          unless ins && ins['op']=='RETURN_BLK' && lexical_return_target(source)==target
            raise Unsupported,"IREP #{record['id']}: wrong RETURN_TO lexical producer proof"
          end
        end
        heap=ir.fetch('abstract_heap_analysis').fetch('return_heap_payloads').find{|payload|payload[:target]==target}
        raise Unsupported,"IREP #{record['id']}: missing RETURN_TO heap lane" unless heap
        {'target_binding'=>target.transform_keys(&:to_s),'value_type'=>types.to_s,
          'source_producers'=>producers.map{|source_id,pc|{'irep_id'=>source_id,'pc'=>pc}},
          'effects'=>control_outcome_effects(record,ir.fetch('operations'),flow,'RETURN_TO',target: target),
          'ivar_facts'=>control_ivar_facts(record,ir.fetch('operations'),flow,'RETURN_TO',target: target),
          'heap_effects'=>heap.fetch(:effects),'heap_transformers'=>[],
          'heap_read_requirements'=>@method_summaries.fetch(@methods.key(record['id'])&.sub('App#','App_') || "App_block_#{record['id']}").fetch('abstract_heap_read_requirements')}
      end
      return nil if targets.empty?
      {'version'=>saved_closure_profile? ? 'lexical-return-targets-v2' : 'lexical-method-return-targets-v1','targets'=>targets.sort_by{|target|binding=target.fetch('target_binding');[binding['kind'],binding['method_irep'] || binding.fetch('irep')]},
        'effects'=>Components.merge_effects(targets.map{|target|normalize_control_effects(target.fetch('effects'))}).transform_keys(&:to_s).merge('control'=>['RETURN_TO'])}
    end
    def validate_return_summary!(summary,irep:,pc:)
      record=return_summary_record(summary,irep:irep,pc:pc)
      name=@methods.key(record['id'])&.sub('App#','App_') || "App_block_#{record['id']}"
      ir=@method_ir.fetch(name);flow=reachable_outcome_blocks(record,blocks_for(record,split_returns:true),instructions(record))
      expected=computed_return_catalog(record,flow,ir)
      unless expected && summary.fetch('exits')['RETURN_TO']==expected
        raise Unsupported,"IREP #{irep} PC #{pc}: RETURN_TO targets/value/state/effect/producers disagree with producer"
      end
      unless summary.fetch('exits').keys.sort==flow.fetch('exit_states').map{|exit|exit['outcome']}.uniq.sort
        raise Unsupported,"IREP #{irep} PC #{pc}: RETURN_TO summary control exits disagree"
      end
      if !summary.fetch('exits').key?('NORMAL') && (summary['normal_absent_reason']!='proven-return-control-unreachable' || summary['normal_absence_proof']!=block_absence_proof(flow).merge('kind'=>'lexical-return-control-worklist-v1'))
        raise Unsupported,"IREP #{irep} PC #{pc}: unknown/false RETURN_TO NORMAL absence"
      end
      summary.fetch('exits')
    end
    def normal_outcome!(summary,irep: nil,pc: nil)
      return normal_before_return!(summary,irep:irep,pc:pc) unless summary&.dig('exits','RETURN_TO')
      exits=validate_return_summary!(summary,irep:irep,pc:pc)
      normal_before_return!(summary.merge('exits'=>exits.reject{|kind,_|kind=='RETURN_TO'}),irep:irep,pc:pc)
    end
    def raise_outcome!(summary,irep: nil,pc: nil)
      return raise_before_return!(summary,irep:irep,pc:pc) unless summary&.dig('exits','RETURN_TO')
      exits=validate_return_summary!(summary,irep:irep,pc:pc)
      raise_before_return!(summary.merge('exits'=>exits.reject{|kind,_|kind=='RETURN_TO'}),irep:irep,pc:pc)
    end
    def normal_outcome_if_present!(summary,irep: nil,pc: nil)
      return normal_presence_before_return!(summary,irep:irep,pc:pc) unless summary&.dig('exits','RETURN_TO')
      exits=validate_return_summary!(summary,irep:irep,pc:pc)
      return nil unless exits.key?('NORMAL')
      normal_before_return!(summary.merge('exits'=>{'NORMAL'=>exits['NORMAL']}),irep:irep,pc:pc)
    end
    def block_control_outcomes!(summary,irep:,pc:)
      return block_outcomes_before_return!(summary,irep:irep,pc:pc) unless summary&.dig('exits','RETURN_TO')
      exits=validate_return_summary!(summary,irep:irep,pc:pc)
      record=return_summary_record(summary,irep:irep,pc:pc);profile=@block_profiles.find{|candidate|candidate['block_irep']==record['id']}
      raise Unsupported,"IREP #{irep} PC #{pc}: RETURN_TO block profile unavailable" unless profile
      expected={'version'=>'static-literal-block-control-v2','block_irep'=>record['id'],'caller_irep'=>profile['caller_irep'],'callee_irep'=>profile['callee_irep']}
      raise Unsupported,"IREP #{irep} PC #{pc}: RETURN_TO block binding mismatch" unless summary['block_control_profile']==expected
      flow=reachable_outcome_blocks(record,blocks_for(record,split_returns:true),instructions(record))
      ir=@method_ir.fetch("App_block_#{record['id']}")
      exits.each do |kind,payload|
        next if kind=='RETURN_TO'
        if kind=='NORMAL'
          normal_before_return!(summary.merge('exits'=>{'NORMAL'=>payload}),irep:irep,pc:pc)
          raise Unsupported,"IREP #{irep} PC #{pc}: mixed RETURN_TO NORMAL value disagrees with producer" unless payload['return_type']==control_value_type(record,flow,'NORMAL')
        end
        raise_before_return!(summary.merge('exits'=>{'RAISE'=>payload}),irep:irep,pc:pc) if kind=='RAISE'
        if kind=='BREAK_TO'
          binding={'kind'=>'BlockAcceptance','caller_irep'=>profile['caller_irep'],'callee_irep'=>profile['callee_irep'],'block_irep'=>record['id']}
          sources=flow.fetch('exit_states').select{|exit|exit['outcome']=='BREAK_TO'}.flat_map{|exit|exit['origins']}.uniq.sort
          unless payload['version']=='block-acceptance-break-v2' && payload['target_binding']==binding && payload['source_pcs']==sources && payload['value_type']==control_value_type(record,flow,'BREAK_TO') && payload['heap_effects']==ir.fetch('abstract_heap_analysis').fetch('break_flat_effects') && payload['heap_transformers']==[]
            raise Unsupported,"IREP #{irep} PC #{pc}: mixed RETURN_TO BREAK_TO producer proof mismatch"
          end
        end
        unless payload['effects']==control_outcome_effects(record,ir.fetch('operations'),flow,kind) && payload['ivar_facts']==control_ivar_facts(record,ir.fetch('operations'),flow,kind)
          raise Unsupported,"IREP #{irep} PC #{pc}: mixed RETURN_TO #{kind} state/effect mismatch"
        end
      end
      if (normal=exits['NORMAL'])
        normal_before_return!(summary.merge('exits'=>{'NORMAL'=>normal}),irep:irep,pc:pc)
      end
      exits
    end
    def yield_outcomes!(record,pc:)
      existing=yield_before_return!(record,pc:pc)
      return existing unless return_enabled?
      profiles=yield_profiles_for(record)
      catalogs=profiles.filter_map{|profile|yield_summary_for(profile,record,pc).fetch('exits')['RETURN_TO']}
      return existing if catalogs.empty?
      targets=catalogs.flat_map{|catalog|catalog.fetch('targets')}
      existing.merge('RETURN_TO'=>{'version'=>'lexical-method-return-targets-v1','targets'=>targets,
        'effects'=>Components.merge_effects(targets.map{|entry|normalize_control_effects(entry.fetch('effects'))}).transform_keys(&:to_s).merge('control'=>['RETURN_TO'])})
    end
    def finalize_block_control_summary(name,record)
      return finalize_block_before_return!(name,record) unless return_enabled?
      finalize_return_control_summary(name,record,block: true)
    end
    def finalize_control_method_summary(name,record)
      return finalize_method_before_return!(name,record) unless return_enabled?
      finalize_return_control_summary(name,record,block: false)
    end
    def finalize_return_control_summary(name,record,block:)
      summary=@method_summaries.fetch(name);ir=@method_ir.fetch(name)
      flow=reachable_outcome_blocks(record,blocks_for(record,split_returns:true),instructions(record));exits=summary.fetch('exits')
      actual=flow.fetch('exit_states').map{|exit|exit['outcome']}.uniq
      exits.delete_if{|kind,_|!actual.include?(kind)}
      if (catalog=computed_return_catalog(record,flow,ir))
        exits['RETURN_TO']=catalog;summary['return_control_profile']={'version'=>'static-lexical-return-v1','irep_id'=>record['id']}
      end
      exits.each do |kind,payload|
        next if kind=='RETURN_TO'
        payload['effects']=control_outcome_effects(record,ir.fetch('operations'),flow,kind)
        payload['ivar_facts']=control_ivar_facts(record,ir.fetch('operations'),flow,kind)
        payload['heap_effects']=ir.fetch('abstract_heap_analysis').fetch('break_flat_effects') if kind=='BREAK_TO'
        if kind=='BREAK_TO'
          payload['version']='block-acceptance-break-v2';payload['heap_transformers']=[];payload['heap_read_requirements']=summary.fetch('abstract_heap_read_requirements')
        end
      end
      if block
        profile=@block_profiles.find{|candidate|candidate['block_irep']==record['id']}
        summary['block_control_profile']={'version'=>'static-literal-block-control-v2','block_irep'=>record['id'],'caller_irep'=>profile['caller_irep'],'callee_irep'=>profile['callee_irep']}
      end
      if (normal=exits['NORMAL'])
        normal['ambiguous_ivars']=normal.fetch('ivar_facts').select{|_ivar,types|types.split('|').length>1}.keys
        summary['ambiguous_exit_ivars']=normal['ambiguous_ivars'];ir['mutation_summary']['ambiguous_exit_ivars']=normal['ambiguous_ivars']
        summary['return_type']=normal['return_type'];summary['normal_exit_ivar_facts']=normal['ivar_facts'];ir['mutation_summary']['normal_exit_ivar_facts']=normal['ivar_facts']
        summary.delete('normal_absence_proof');summary.delete('normal_absent_reason')
      else
        summary['return_type']='bottom';ir['type_summary']['return_type']='bottom'
        summary['normal_absent_reason']=exits.key?('RETURN_TO') ? 'proven-return-control-unreachable' : (block ? 'proven-block-control-unreachable' : 'proven-method-control-unreachable')
        summary['normal_absence_proof']=block_absence_proof(flow)
        summary['normal_absence_proof']['kind']=exits.key?('RETURN_TO') ? 'lexical-return-control-worklist-v1' : 'method-pending-control-worklist-v2' unless block && !exits.key?('RETURN_TO')
        summary['method_control_profile']={'version'=>'static-method-control-v2','irep_id'=>record['id']} unless block || exits.key?('RETURN_TO')
      end
      ir['outcome_summary']={'schema_version'=>OUTCOME_SCHEMA_VERSION,'exits'=>exits}
      %w[return_control_profile block_control_profile method_control_profile normal_absence_proof normal_absent_reason].each{|key|ir['outcome_summary'][key]=summary[key] if summary[key]}
      ir['control_flow']={'states'=>flow['reachable_states'],'exits'=>flow['exit_states'],'transfers'=>flow['control_transfers'].flat_map{|source,transfers|transfers.map{|transfer|transfer.merge('source'=>source)}}}
    end
    alias_method :activation_runtime_before_return, :activation_record_runtime_wat
    alias_method :control_exit_before_return, :emit_control_exit
    alias_method :acceptance_retirement_before_return, :acceptance_retirement_wat

    def acceptance_retirement_wat
      code=acceptance_retirement_before_return
      return code unless return_enabled?
      code+"\n        (global.set $block_return_owner (i64.const 0))"
    end
    def activation_record_runtime_wat
      code=activation_runtime_before_return
      return code unless return_enabled?
      fields=<<~WAT
        (global $current_method_token (export "_gate35_current_method_token") (mut i64) (i64.const 0))
        (global $method_active_count (export "_gate35_method_active_count") (mut i32) (i32.const 0))
        (global $block_return_owner (export "_gate35_lexical_owner_token") (mut i64) (i64.const 0))
        (global $return_consumed_count (export "_gate35_consumed_count") (mut i32) (i32.const 0))
        (global $return_last_consumed_target (export "_gate35_last_consumed_target") (mut i64) (i64.const 0))
      WAT
      code + fields + ModuleIR::ReturnControl.runtime_fields(literal_return:saved_closure_profile?)

























    end
    def method_activation_entry_wat(record)
      id=record.fetch('id')
      if @block_function_ids.include?(id)
        owner=literal_proc_return?(record) ? @block_profiles.find{|profile|profile['block_irep']==id}.fetch('return_owner_irep') : lexical_return_target(record).values_at(:method_irep,:irep).compact.first
        "(local.set $lexical_owner_token (i64.load offset=24 (call $find_activation (local.get $block)))) (if (i64.ne (local.get $lexical_owner_token) (global.get $block_return_owner)) (then unreachable)) (call $validate_closure_return_owner (local.get $block) (local.get $lexical_owner_token) (i32.const #{owner}) (local.get $self))"
      else
        allocate=if block_receiver?(id)
          '(local.set $method_token (local.get $owner_token))'
        else
          '(local.set $method_token (global.get $block_next_token)) (global.set $block_next_token (i64.add (local.get $method_token) (i64.const 1))) (global.set $block_token_count (i32.add (global.get $block_token_count) (i32.const 1))) (call $record_activation (local.get $method_token) (i32.const 1) (i64.const 0) (local.get $method_token) (i32.const 0) (local.get $self))'
        end
        "(local.set $method_parent_token (global.get $current_method_token)) #{allocate} (call $bind_method_activation (local.get $method_token) (i32.const #{id}) (local.get $method_parent_token)) (global.set $current_method_token (local.get $method_token)) (global.set $method_active_count (i32.add (global.get $method_active_count) (i32.const 1)))"
      end
    end
    def closure_return_binding_wat(record,profile)
      owner=@block_function_ids.include?(record['id']) ? '(local.get $lexical_owner_token)' : '(local.get $method_token)'
      "(global.set $block_return_owner #{owner}) #{saved_closure_profile? ? "(call $validate_literal_return_owner #{owner} (i32.const #{profile.fetch('return_owner_irep')}) (local.get $self))" : "(call $validate_return_owner #{owner} (i32.const #{profile.fetch('return_owner_irep')}) (local.get $self))"} "
    end
    def method_retirement_wat(record)
      return '' if @block_function_ids.include?(record['id'])
      retirement=block_receiver?(record['id']) ? '' : '(call $retire_activation (local.get $method_token))'
      "(if (i64.ne (global.get $current_method_token) (local.get $method_token)) (then unreachable)) #{retirement} (global.set $current_method_token (local.get $method_parent_token)) (global.set $method_active_count (i32.sub (global.get $method_active_count) (i32.const 1)))"
    end
    def emit_control_exit(record,status,value,target)
      return control_exit_before_return(record,status,value,target) unless return_enabled?
      block=@block_function_ids.include?(record['id'])
      cleanup=block ? activation_retirement_wat('(global.get $break_acceptance_token)') : (block_receiver?(record['id']) ? acceptance_retirement_wat : '')
      cleanup+="\n        #{method_retirement_wat(record)}"
      # The target is validated while its dynamic ancestors are still live.
      validate="(if (i32.eq #{status} (i32.const 2)) (then (call $#{saved_closure_profile? ? 'validate_saved_proc_return_target' : 'validate_return_target'} #{target} (local.get $self))))"
      consume_return=block ? '' : "(if (i32.and (i32.eq #{status} (i32.const 2)) (i64.eq #{target} (local.get $method_token))) (then (call $validate_return_owner #{target} (i32.const #{record['id']}) (local.get $self)) (global.set $return_last_consumed_target #{target}) (global.set $return_consumed_count (i32.add (global.get $return_consumed_count) (i32.const 1))) #{cleanup} (return (i32.const 0) #{value} (i64.const 0))))"
      consume_break=block_receiver?(record['id']) ? "(if (i32.eq #{status} (i32.const 3)) (then (call $validate_break_acceptance #{target} (local.get $owner_token) (local.get $block) (i32.const 2)) (global.set $break_last_consumed_target #{target}) (global.set $break_consumed_count (i32.add (global.get $break_consumed_count) (i32.const 1))) #{cleanup} (return (i32.const 0) #{value} (i64.const 0))))" : ''
      "#{validate} #{consume_return} #{consume_break} #{cleanup} (return #{status} #{value} #{target})"
    end
    # Shared fallback for result-bearing call sites. RETURN programs must
    # retire their method activation even when no catch/ensure handles failure.
    def emit_direct_result_exit(record,status,value,target)
      return "(return #{status} #{value} #{target})" unless return_enabled?
      emit_control_exit(record,status,value,target)
    end
    def emit_nonzero_result_exit(record)
      "(if (i32.ne (local.get $status) (i32.const 0)) (then #{emit_direct_result_exit(record,'(local.get $status)','(local.get $value)','(local.get $target)')}))"
    end
    def emit_pending_return(record,pc,value,target)
      if (handler=ensure_handler_for(record,pc))
        "(local.set $pending_status (i32.const 2)) (local.set $pending_value #{value}) (local.set $pending_target #{target}) (local.set $pc (i32.const #{catch_field(handler,'target')})) (br $dispatch)"
      else
        emit_control_exit(record,'(i32.const 2)',value,target)
      end
    end
    def emit_return_result_dispatch(record,pc)
      "(if (i32.eq (local.get $status) (i32.const 2)) (then #{emit_pending_return(record,pc,'(local.get $value)','(local.get $target)')}))"
    end
  end
end
