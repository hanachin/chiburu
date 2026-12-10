# frozen_string_literal: true
require_relative 'rack_env_types'
require 'json'
require_relative 'argument_facts'
require_relative 'closure_values'
require_relative 'closure_snapshot'
require 'set'
require 'digest'
require_relative 'components'
require_relative 'type_domain'; require_relative 'string_numeric_native_ir'; require_relative 'wat_base_runtime_ir'; require_relative 'wat_app_call_wrapper_ir'

module ChiburuPrototype
  # Consumes a deserialized snapshot only. Its output never inspects the VM
  # instance used during initialization.
  class WatGenerator
    OUTCOME_SCHEMA_VERSION = 'method-outcomes-v1'
    OUTCOME_KINDS = %w[NORMAL RAISE RETURN_TO BREAK_TO THROW_TO].freeze
    A0_METHOD_OUTCOMES = %w[NORMAL RAISE].freeze

    def break_profile? = !!(@block_activation && @block_activation['break_capability'])
    def break_block?(record) = break_profile? && record['id']==@block_activation['block_irep']
    def accepted_break_call?(record, ins)
      break_profile? && record['id']==@block_activation['callee_irep'] && ins && ins['op']=='BLKCALL'
    end
    def block_call_has_normal?
      summary=@method_summaries["App_block_#{@block_activation['block_irep']}"]
      summary ? summary.fetch('exits').key?('NORMAL') : @block_activation.fetch('block_has_normal')
    end

    def raise_site?(record, ins)
      ins && ins['op']=='SSEND' && symbol(record,ins['args'][1])=='raise'
    end

    def guest_raise_call?(record, ins)
      return false unless ins && %w[SSEND SSEND0 SSENDB].include?(ins['op'])
      summary=@method_summaries["App_#{symbol(record,ins['args'][1])}"]
      summary && summary.dig('exits','RAISE').is_a?(Hash)
    end

    def host_read_site?(record, ins)
      return false unless ins && %w[SEND SEND0].include?(ins['op']) && symbol(record,ins['args'][1])=='read'
      receiver, = trace_move_def(instructions(record),ins['args'][0],ins['pc'])
      receiver && receiver['op']=='GETCONST' && symbol(record,receiver['args'][1])=='Host'
    end

    def guest_argument_error_profile?
      saved_closure_profile? || @app_positional_error_requested || (@app_keyword_specs && !@app_keyword_specs.empty?)
    end
    def sealed_rescue_class?(name)
      name=='RuntimeError' || (guest_argument_error_profile? && %w[ArgumentError LocalJumpError StandardError Exception].include?(name))
    end
    def rescue_clause_class(record,handler)
      insns=instructions(record);start=insns.index{|ins|ins['pc']==catch_field(handler,'target')}
      rescue_index=(start...insns.length).find{|index|insns[index]['op']=='RESCUE'}
      load=insns[start...rescue_index].reverse.find{|ins|ins['op']=='GETCONST' && sealed_rescue_class?(symbol(record,ins['args'][1]))}
      raise Unsupported,'rescue class contract is uncomputed' unless load
      symbol(record,load['args'][1])
    end
    def sealed_exception_matches?(name,expected)
      return name==expected unless guest_argument_error_profile?
      classes=@snapshot.fetch('classes');visited=Set.new
      while name
        return true if name==expected
        raise Unsupported,'cyclic sealed exception ancestry' unless visited.add?(name)
        parent=classes.fetch(name).fetch('super')
        name=classes.find{|_key,value|value['id']==parent}&.first
      end
      false
    end
    def sealed_exception_message_site?(record,ins,kind)
      return false unless guest_argument_error_profile? && %w[SEND SEND0].include?(ins['op']) && symbol(record,ins['args'][1])=='message' && (ins['op']=='SEND0' || ins['args'][2]==0)
      atoms=kind.is_a?(TypeSet) ? kind.atoms : [kind]
      !atoms.empty? && (atoms-[:argument_error,:local_jump_error,:runtime_error]).empty?
    end

    def raise_provenance_route(record, pc, provenances)
      handlers=record.fetch('catch_handlers',[]).reverse.select do |handler|
        index=instructions(record).index{|ins|ins['pc']==pc};next_pc=instructions(record)[index+1]&.fetch('pc')||record.fetch('ilen')
        next_pc>catch_field(handler,'begin') && next_pc<=catch_field(handler,'end')
      end
      runtime=handlers.find do |handler|
        catch_field(handler,'type')==0 && provenances.any?{|origin|name=guest_exception_provenance_classes[origin];name && sealed_exception_matches?(name,rescue_clause_class(record,handler))}
      end
      ensure_handler=handlers.find{|handler|catch_field(handler,'type')==1}
      {runtime_rescue:runtime,ensure:ensure_handler}
    end


    def raise_transfer_site?(record, ins) = raise_site?(record,ins) || guest_raise_call?(record,ins) || host_read_site?(record,ins) || (return_enabled? && ins && %w[SSEND SSEND0 SSENDB].include?(ins['op']) && @methods.key?("App##{symbol(record,ins['args'][1])}"))

    def exception_handler_for(record, pc, types: [0,1])
      insns=instructions(record);index=insns.index{|ins|ins['pc']==pc}
      return nil unless index
      next_pc=insns[index+1]&.fetch('pc')||record.fetch('ilen')
      record.fetch('catch_handlers',[]).reverse.find do |handler|
        types.include?(catch_field(handler,'type')) && next_pc>catch_field(handler,'begin') && next_pc<=catch_field(handler,'end')
      end
    end

    def rescue_handler_for(record, pc)
      handler=exception_handler_for(record,pc)
      handler if handler && catch_field(handler,'type')==0
    end

    def ensure_handler_for(record, pc)
      insns=instructions(record);index=insns.index{|ins|ins['pc']==pc}
      return nil unless index
      next_pc=insns[index+1]&.fetch('pc')||record.fetch('ilen')
      record.fetch('catch_handlers',[]).reverse.find do |handler|
        catch_field(handler,'type')==1 && next_pc>catch_field(handler,'begin') && next_pc<=catch_field(handler,'end')
      end
    end

    def ensure_slice?(record) = record.fetch('catch_handlers',[]).any?{|handler|catch_field(handler,'type')==1}

    def ensure_code_pc?(record, pc)
      record.fetch('catch_handlers',[]).any? do |handler|
        next false unless catch_field(handler,'type')==1
        target=catch_field(handler,'target');insns=instructions(record);index=insns.index{|ins|ins['pc']==target}
        except=insns[index];finish=insns[(index+1)..].to_a.find{|ins|ins['op']=='RAISEIF'&&ins['args'][0]==except['args'][0]}
        finish && pc>=target && pc<=finish['pc']
      end
    end

    def catch_field(handler, key) = handler.fetch(key.to_s,handler[key.to_sym])

    def validate_rescue_handlers!(record, id)
      handlers=record.fetch('catch_handlers',[])
      return if handlers.empty?
      pcs=instructions(record).map{|ins|ins['pc']}
      unless handlers.length<=2 && handlers.all?{|handler|[0,1].include?(catch_field(handler,'type'))} &&
          handlers.count{|handler|catch_field(handler,'type')==0}<=1 && handlers.count{|handler|catch_field(handler,'type')==1}<=1
        raise Unsupported,"IREP #{id}: supports at most one RuntimeError rescue and one ensure catch entry"
      end
      insns=instructions(record)
      handlers.each do |handler|
        range_begin=catch_field(handler,'begin');range_end=catch_field(handler,'end');target=catch_field(handler,'target')
        unless range_begin<range_end && pcs.include?(range_begin) && (pcs.include?(range_end)||range_end==record.fetch('ilen')) && pcs.include?(target) && target>=range_end
          raise Unsupported,"IREP #{id}: malformed exception catch range"
        end
      end
      rescue_handler=handlers.find{|handler|catch_field(handler,'type')==0}
      if rescue_handler
        target=catch_field(rescue_handler,'target');target_index=insns.index{|ins|ins['pc']==target}
        rescue_op=insns[target_index..].find{|ins|ins['op']=='RESCUE'}
        rescue_ops=insns[target_index..].select{|ins|ins['op']=='RESCUE'}
        rescue_index=rescue_op&&insns.index(rescue_op)
        class_load=rescue_op&&insns[0...rescue_index].reverse.find{|ins|ins['op']=='GETCONST'&&sealed_rescue_class?(symbol(record,ins['args'][1]))}
        except_ops=insns[target_index...rescue_index].to_a.select{|ins|ins['op']=='EXCEPT'} if rescue_op
        match_branch=rescue_op&&insns[rescue_index+1]
        unless insns[target_index]&.fetch('op')=='EXCEPT' && rescue_op && rescue_ops.length==1 && class_load && class_load['args'][0]==rescue_op['args'][1] &&
            except_ops&.length==1 && except_ops.first['args'][0]==rescue_op['args'][0] &&
            match_branch&.fetch('op')=='JMPIF' && match_branch['args'][0]==rescue_op['args'][1] &&
            insns[rescue_index+1..].any?{|ins|ins['op']=='RAISEIF'}
          raise Unsupported,"IREP #{id} PC #{target}: rescue slice requires EXCEPT and RuntimeError RESCUE"
        end
        unsupported=insns.find{|ins|ins['op']=='RESCUE' && ins['pc']>=target && (ins['args'][0]!=rescue_op['args'][0] || ins['args'][1]!=rescue_op['args'][1])}
        raise Unsupported,"IREP #{id} PC #{unsupported['pc']}: only one RuntimeError rescue clause is supported" if unsupported
      elsif insns.any?{|ins|ins['op']=='RESCUE'}
        raise Unsupported,"IREP #{id}: RESCUE requires a validated RuntimeError catch entry"
      end
      ensure_handler=handlers.find{|handler|catch_field(handler,'type')==1}
      if ensure_handler
        target=catch_field(ensure_handler,'target');ending=catch_field(ensure_handler,'end');target_index=insns.index{|ins|ins['pc']==target}
        ensure_ops=insns[target_index..].to_a
        except=ensure_ops.first;raiseifs=ensure_ops.select{|ins|ins['op']=='RAISEIF'}
        unless target==ending && except&.fetch('op')=='EXCEPT' && except['args'].length==1 && raiseifs.length==1 && raiseifs.first['args'][0]==except['args'][0]
          raise Unsupported,"IREP #{id} PC #{target}: ensure slice requires target=end and one EXCEPT/body/RAISEIF register flow"
        end
        finish_index=insns.index(raiseifs.first)
        handler_return=insns[target_index..finish_index].to_a.find{|ins|%w[RETURN RETSELF RETNIL RETTRUE RETFALSE].include?(ins['op'])}
        if handlers.length==2
          unless rescue_handler && handlers.map{|handler|catch_field(handler,'type')}==[1,0] &&
              catch_field(ensure_handler,'begin')<=catch_field(rescue_handler,'begin') &&
              catch_field(ensure_handler,'end')>catch_field(rescue_handler,'end') &&
              catch_field(rescue_handler,'target')<catch_field(ensure_handler,'end')
            raise Unsupported,"IREP #{id}: combined rescue+ensure requires one enclosing ensure after one RuntimeError rescue"
          end
        end
      elsif handlers.length>1
        raise Unsupported,"IREP #{id}: multiple exception handlers require one ensure entry"
      end
    end

    def rescue_match_branch?(record, ins)
      return false unless ins && ins['op']=='JMPIF'
      insns=instructions(record);index=insns.index(ins)
      prior=insns[[index-3,0].max...index]
      rescue_op=prior.reverse.find{|candidate|candidate['op']=='RESCUE'}
      return false unless rescue_op && rescue_op['args'][1]==ins['args'][0]
      prior.any?{|candidate|candidate['op']=='GETCONST'&&sealed_rescue_class?(symbol(record,candidate['args'][1]))}
    end

    def cfg_successors(record, blocks, include_ensure: true, phase: :finalized)
      graph=shared_control_graph(record,blocks,instructions(record),phase: phase)
      blocks.to_h do |start,_list,_finish|
        targets=graph['outcome_transitions'].select{|(pc,_key),_|pc==start}.values.flatten.filter_map do |transfer|
          next if transfer[:domain_visible]==false
          next if !include_ensure && transfer[:handler] && transfer[:handler][1]==1 && transfer[:source_outcome]!='NORMAL'
          transfer[:destination][0]
        end
        [start,targets.uniq]
      end
    end

    def reachable_outcome_blocks(record,blocks,insns,phase: :finalized)
      shared_control_graph(record,blocks,insns,phase: phase)
    end

    def verify_kernel_raise!(id, pc)
      classes=@snapshot.fetch('classes')
      owners = %w[Kernel Exception RuntimeError Object]
      owners << 'StandardError' if saved_closure_profile? || @snapshot['schema_version']==4
      owners.each do |owner|
        klass=classes[owner]
        unless @snapshot['builtin_semantics']=='sealed-core-v1' && klass&.fetch('builtin',false) && !klass['reopened']
          raise Unsupported,"IREP #{id} PC #{pc} SSEND raise: sealed #{owner} binding not proven"
        end
      end
      parent = (saved_closure_profile? || @snapshot['schema_version']==4) ? 'StandardError' : 'Exception'
      if @methods.keys.any?{|name|name.end_with?('#raise')} || classes['RuntimeError']['super']!=classes[parent]['id'] ||
          ((saved_closure_profile? || @snapshot['schema_version']==4) && classes['StandardError']['super']!=classes['Exception']['id'])
        raise Unsupported,"IREP #{id} PC #{pc} SSEND raise: builtin lookup overridden"
      end
      class_id=classes['RuntimeError'].fetch('id')
      raise Unsupported,"IREP #{id} PC #{pc} SSEND raise: RuntimeError class ID outside guest-runtime-error-v1 ABI" unless class_id==Components::RUNTIME_ERROR_CLASS_ID
      @runtime_error_class_id=class_id
    end

    def validate_heap_transformers!(payload, prefix)
      transformers=payload['heap_transformers']
      unless transformers.is_a?(Array) && transformers.all? do |transformer|
          alternatives=transformer['alternatives']
          alternatives.is_a?(Array) && alternatives.any? && %w[may must].include?(transformer['certainty']) &&
            (!alternatives.any?{|alternative|alternative['entry']} || transformer['certainty']=='may')
        end
        raise Unsupported,"#{prefix}: malformed outcome heap transformer alternatives/certainty"
      end
    end

    def guest_exception_provenance_classes
      mapping={'guest-runtime-error-v1'=>'RuntimeError'}
      mapping.merge!('guest-argument-error-v1'=>'ArgumentError') if guest_argument_error_profile?
      mapping.merge!('guest-local-jump-error-v1'=>'LocalJumpError') if saved_closure_profile?
      mapping
    end
    def raise_payload_identity(provenances)
      names=provenances.map{|origin|origin=='opaque-host-error-v1' ? 'HostError' : guest_exception_provenance_classes.fetch(origin)}.sort
      single=provenances.one?
      {'version'=>single ? provenances.first : 'method-raise-provenance-set-v1',
        'exception_type'=>names.join('|'),
        'class_id'=>single && names.first!='HostError' ? @snapshot.fetch('classes').fetch(names.first).fetch('id') : nil}
    end

    def raise_outcome!(summary, irep: nil, pc: nil)
      prefix=[irep && "IREP #{irep}",pc && "PC #{pc}"].compact.join(' ')
      raise Unsupported,"#{prefix}: method outcome schema mismatch" unless summary['outcome_schema_version']==OUTCOME_SCHEMA_VERSION
      exits=summary['exits'];raise Unsupported,"#{prefix}: method outcome summary missing exits" unless exits.is_a?(Hash)
      raise Unsupported,"#{prefix}: unknown method outcome #{(exits.keys-OUTCOME_KINDS).first}" unless (exits.keys-OUTCOME_KINDS).empty?
      raise Unsupported,"#{prefix}: method outcome capability pending" unless (exits.keys-A0_METHOD_OUTCOMES).empty?
      payload=exits['RAISE'];return nil unless payload
      required=%w[version exception_type class_id provenances source_pcs ivar_facts ordered_writes heap_effects heap_transformers heap_read_requirements heap_cfg_profile heap_exit_facts formal_write_model]
      missing=required-payload.keys
      raise Unsupported,"#{prefix}: malformed RAISE outcome missing #{missing.first}" unless missing.empty?
      provenances=payload['provenances']
      allowed_provenances=guest_exception_provenance_classes.keys+['opaque-host-error-v1']
      unless provenances.is_a?(Array) && provenances.any? && provenances.uniq==provenances && (provenances-allowed_provenances).empty?
        raise Unsupported,"#{prefix}: malformed RAISE outcome provenance set"
      end
      expected=raise_payload_identity(provenances)
      unless expected.all?{|key,value|payload[key]==value}
        raise Unsupported,"#{prefix}: malformed RAISE outcome provenance"
      end
      unless payload['source_pcs'].is_a?(Array)
        raise Unsupported,"#{prefix}: malformed RAISE outcome provenance"
      end
      unless payload['formal_write_model']=='transformers-only-v1' && payload['heap_exit_facts'].is_a?(Array) && payload['heap_effects'].is_a?(Array) && payload['ordered_writes'].is_a?(Array)
        raise Unsupported,"#{prefix}: malformed RAISE outcome heap model"
      end
      validate_heap_transformers!(payload,prefix)
      payload
    end

    def normal_outcome!(summary, irep: nil, pc: nil)
      prefix = [irep && "IREP #{irep}", pc && "PC #{pc}"].compact.join(' ')
      unless summary['outcome_schema_version']==OUTCOME_SCHEMA_VERSION
        raise Unsupported,"#{prefix}: method outcome schema #{summary['outcome_schema_version'].inspect} != #{OUTCOME_SCHEMA_VERSION}"
      end
      exits = summary['exits']
      raise Unsupported, "#{prefix}: method outcome summary missing exits" unless exits.is_a?(Hash)
      unknown = exits.keys - OUTCOME_KINDS
      raise Unsupported, "#{prefix}: unknown method outcome #{unknown.first}" unless unknown.empty?
      unsupported = exits.keys - A0_METHOD_OUTCOMES
      raise Unsupported, "#{prefix}: method outcome #{unsupported.first} capability pending" unless unsupported.empty?
      normal = exits['NORMAL']
      if normal.nil? && exits['RAISE'].is_a?(Hash) && summary['normal_absent_reason']=='proven-unreachable'
        raise Unsupported, "#{prefix}: NORMAL continuation proven unreachable"
      end
      raise Unsupported, "#{prefix}: returning method outcome missing NORMAL" unless normal.is_a?(Hash)
      required = %w[return_type ivar_facts ambiguous_ivars ordered_writes heap_effects heap_transformers heap_read_requirements heap_cfg_profile]
      missing = required - normal.keys
      raise Unsupported, "#{prefix}: malformed NORMAL outcome missing #{missing.first}" unless missing.empty?
      validate_heap_transformers!(normal,prefix)
      normal
    end

    # Return nil only for a validated proof that the method has no reachable
    # NORMAL outcome. Missing/unanalysed summaries never count as that proof.
    def normal_outcome_if_present!(summary, irep: nil, pc: nil)
      prefix=[irep && "IREP #{irep}",pc && "PC #{pc}"].compact.join(' ')
      raise Unsupported,"#{prefix}: method outcome summary unavailable/unanalysed" unless summary.is_a?(Hash)
      exits=summary.is_a?(Hash) ? summary['exits'] : nil
      return normal_outcome!(summary,irep:irep,pc:pc) if exits.is_a?(Hash) && exits['NORMAL'].is_a?(Hash)
      proof=summary['normal_absence_proof']
      valid_absence=exits.is_a?(Hash) && exits['NORMAL'].nil? && summary['normal_absent_reason']=='proven-unreachable' &&
        proof.is_a?(Hash) && proof['kind']=='finite-pending-outcome-cfg-v1' &&
        proof['normal_return_reachable']==false && proof['raise_exit_reachable']==true &&
        proof['cyclic_cfg']==false && proof['reachable_states'].is_a?(Array) && !proof['reachable_states'].empty? &&
        exits['RAISE'].is_a?(Hash)
      normal_outcome!(summary,irep:irep,pc:pc) unless valid_absence
      raise_outcome!(summary,irep:irep,pc:pc)
      nil
    end

    def normal_outcome(return_type:, ivar_facts:, ambiguous_ivars:, ordered_writes:, abstract_heap:, effects: nil)
      {'return_type'=>return_type, 'ivar_facts'=>ivar_facts, 'ambiguous_ivars'=>ambiguous_ivars,
       'ordered_writes'=>ordered_writes, 'heap_effects'=>abstract_heap.fetch('effects'),
       'heap_transformers'=>abstract_heap.fetch('exit_transformers'),
       'heap_read_requirements'=>abstract_heap.fetch('read_requirements'),
       'heap_cfg_profile'=>abstract_heap.fetch('cfg_profile')}.tap do |payload|
         payload['effects']=effects if effects
       end
    end

    def block_normal_outcome!(summary, irep:, pc:)
      normal=normal_outcome_if_present!(summary,irep:irep,pc:pc)
      effects=normal && normal['effects']
      arrays=%w[reads writes allocs ruby_raises traps control]
      unless normal && summary.fetch('exits').keys==['NORMAL'] && normal['return_type']=='string' && effects.is_a?(Hash) &&
          arrays.all?{|key|effects[key].is_a?(Array) && effects[key].all?{|item|item.is_a?(String)}} &&
          effects['suspend']==false && effects['ruby_raises'].empty? && effects['control']==['NORMAL']
        raise Unsupported,"IREP #{irep} PC #{pc}: Gate33 requires a validated NORMAL-only String/effect summary"
      end
      normal
    end

    # BREAK_TO is a capability of the admitted literal block only. It does not
    # enlarge the general method-outcome validator or permit arbitrary targets.
    def block_control_outcomes!(summary, irep:, pc:)
      return {'NORMAL'=>block_normal_outcome!(summary,irep:irep,pc:pc)} unless break_profile?
      prefix="IREP #{irep} PC #{pc}"
      profile=summary && summary['block_control_profile']
      expected={'version'=>'literal-block-break-v1','block_irep'=>@block_activation['block_irep'],
        'caller_irep'=>@block_activation['caller_irep'],'callee_irep'=>@block_activation['callee_irep']}
      unless summary.is_a?(Hash) && summary['outcome_schema_version']==OUTCOME_SCHEMA_VERSION && profile==expected && summary['exits'].is_a?(Hash)
        raise Unsupported,"#{prefix}: missing or mismatched block BREAK_TO profile"
      end
      exits=summary.fetch('exits')
      raise Unsupported,"#{prefix}: unsupported block outcome" if exits.empty? || (exits.keys-%w[NORMAL BREAK_TO]).any?
      record=@ireps.fetch(@block_activation.fetch('block_irep'))
      actual_blocks,reached=validate_block_cfg!(record,'block outcome proof',allow_break:true)
      actual_break_pcs=actual_blocks.select{|start,_list,_finish|reached.include?(start)}.flat_map{|_start,list,_finish|list.select{|ins|ins['op']=='BREAK'}.map{|ins|ins['pc']}}
      actual_return_pcs=actual_blocks.select{|start,_list,_finish|reached.include?(start)}.flat_map{|_start,list,_finish|list.select{|ins|ins['op']=='RETURN'}.map{|ins|ins['pc']}}
      unless exits.key?('NORMAL')==actual_return_pcs.any? && exits.key?('BREAK_TO')==actual_break_pcs.any?
        raise Unsupported,"#{prefix}: block outcomes disagree with actual reachable RETURN/BREAK"
      end
      exits.each do |kind,payload|
        raise Unsupported,"#{prefix}: malformed #{kind} block payload" unless payload.is_a?(Hash)
        normal_outcome!(summary.merge('exits'=>{'NORMAL'=>payload}),irep:irep,pc:pc) if kind=='NORMAL'
        value_type=kind=='NORMAL' ? payload['return_type'] : payload['value_type']
        effects=payload['effects'];keys=%w[reads writes allocs ruby_raises traps control]
        unless value_type.is_a?(String) && !value_type.empty? && (value_type.split('|') & %w[unknown block self builtin_integer_class bottom]).empty? && effects.is_a?(Hash) && keys.all?{|key|effects[key].is_a?(Array)&&effects[key].all?{|v|v.is_a?(String)}} && effects['suspend']==false && effects['ruby_raises'].empty? && effects['control']==[kind]
          raise Unsupported,"#{prefix}: #{kind} requires producer-proven String/effect payload"
        end
        if kind=='BREAK_TO'
          binding={'kind'=>'BlockAcceptance','caller_irep'=>@block_activation['caller_irep'],'callee_irep'=>@block_activation['callee_irep'],'block_irep'=>@block_activation['block_irep']}
          unless payload['version']=='block-acceptance-break-v1' && payload['target_binding']==binding && payload['source_pcs']==actual_break_pcs
            raise Unsupported,"#{prefix}: malformed BREAK_TO target/source proof"
          end
        end
        if (ir=@method_ir["App_block_#{@block_activation['block_irep']}"])
          expected_effects=outcome_effects_for(record,actual_blocks.select{|start,_list,_finish|reached.include?(start)},ir.fetch('operations'),kind)
          raise Unsupported,"#{prefix}: #{kind} effects disagree with reachable producer operations" unless effects==expected_effects
        end
      end
      unless exits.key?('NORMAL')
        proof=summary['normal_absence_proof']
        actual_states=reachable_outcome_blocks(record,actual_blocks,instructions(record)).fetch('reachable_states')
        expected_proof={'kind'=>'finite-block-break-cfg-v1','normal_return_reachable'=>false,'break_exit_reachable'=>true,'cyclic_cfg'=>false,'reachable_states'=>actual_states}
        unless summary['normal_absent_reason']=='proven-block-control-unreachable' && actual_return_pcs.empty? && actual_break_pcs.any? && proof==expected_proof
          raise Unsupported,"#{prefix}: unproven block NORMAL absence"
        end
      end
      exits
    end

    def block_outcome_effects(exits, consumed: false)
      effects=exits.values.map{|payload|payload.fetch('effects').transform_keys(&:to_sym)}
      merged=Components.merge_effects(effects).transform_keys(&:to_s)
      merged['control']=['NORMAL'] if consumed
      merged
    end

    def activation_retirement_wat(parent)
      "(if (i32.or (i32.ne (global.get $block_active_count) (i32.const 1)) (i64.ne (global.get $block_active_token) (local.get $caller_token))) (then unreachable))\n        (if (i64.ne (global.get $block_parent_token) #{parent}) (then unreachable))\n        (global.set $block_active_count (i32.const 0))\n        (global.set $block_active_token (i64.const 0))\n        (global.set $block_parent_token (i64.const 0))#{@block_profiles ? ' (call $retire_activation (local.get $caller_token))' : ''}"
    end

    def acceptance_retirement_wat
      "(if (i32.ne (global.get $block_active_count) (i32.const 0)) (then unreachable))\n        #{@block_profiles ? '(call $retire_activation (global.get $break_acceptance_token)) (call $retire_activation (global.get $break_owner_token)) (call $retire_activation (global.get $live_block_token))' : ''}\n        (global.set $accepted_block_token (i64.const 0))\n        (global.set $live_block_token (i64.const 0))\n        (global.set $block_lexical_self (i64.const 0))\n        (global.set $break_acceptance_token (i64.const 0))\n        (global.set $break_acceptance_kind (i32.const 0))\n        (global.set $break_acceptance_closure (i64.const 0))\n        (global.set $break_acceptance_owner (i64.const 0))\n        (global.set $break_owner_token (i64.const 0))\n        (global.set $break_owner_kind (i32.const 0))"
    end

    def outcome_effects_for(record, blocks, operations, kind)
      graph=cfg_successors(record,blocks,include_ensure:false)
      seeds=blocks.select{|_start,list,_finish|list.last['op']==(kind=='NORMAL' ? 'RETURN' : 'BREAK')}.map(&:first)
      selected=seeds.to_set;queue=seeds.dup
      until queue.empty?
        dest=queue.shift
        graph.each{|start,edges|queue<<start if edges.include?(dest)&&selected.add?(start)}
      end
      pcs=blocks.select{|start,_list,_finish|selected.include?(start)}.flat_map{|_start,list,_finish|list.map{|ins|ins['pc']}}.to_set
      inputs=operations.select{|op|pcs.include?(op['pc'])}.flat_map{|op|[op['effects'],op['callee_effects']]}.compact.map do |effect|
        {reads:Array(effect['reads']),writes:Array(effect['writes']),allocs:Array(effect['allocs']),ruby_raises:Array(effect['ruby_raises']||effect['raises']),traps:Array(effect['traps']),suspend:!!(effect['suspend']||effect['may_suspend']),control:[]}
      end
      Components.merge_effects(inputs).transform_keys(&:to_s).merge('control'=>[kind])
    end

    def break_runtime_wat
      return '' unless break_profile? || saved_closure_profile?
      globals={break_acceptance_token:['_gate34_acceptance_token','i64'],break_acceptance_kind:['_gate34_acceptance_kind','i32'],
        break_acceptance_closure:['_gate34_acceptance_closure','i64'],break_acceptance_owner:['_gate34_acceptance_owner','i64'],
        break_owner_token:['_gate34_owner_token','i64'],break_owner_kind:['_gate34_owner_kind','i32'],
        break_last_owner_token:['_gate34_last_owner_token','i64'],break_last_acceptance_token:['_gate34_last_acceptance_token','i64'],
        break_last_closure_token:['_gate34_last_closure_token','i64'],break_last_consumed_target:['_gate34_last_consumed_target','i64'],break_consumed_count:['_gate34_consumed_count','i32']}
      lines=globals.map{|name,(export,type)|"(global $#{name} (export \"#{export}\") (mut #{type}) (#{type}.const 0))"}
      lines << <<~WAT
        (func $validate_break_acceptance (export "_gate34_target_probe") (param $target i64) (param $owner i64) (param $closure i64) (param $kind i32)
          (if (i64.eq (local.get $target) (i64.const 0)) (then unreachable))
          (if (i32.ne (local.get $kind) (i32.const 2)) (then unreachable))
          (if (i32.ne (global.get $break_acceptance_kind) (i32.const 2)) (then unreachable))
          (if (i64.ne (local.get $target) (global.get $break_acceptance_token)) (then unreachable))
          (if (i64.eq (local.get $owner) (i64.const 0)) (then unreachable))
          (if (i32.ne (global.get $break_owner_kind) (i32.const 1)) (then unreachable))
          (if (i64.ne (local.get $owner) (global.get $break_owner_token)) (then unreachable))
          (if (i64.ne (local.get $owner) (global.get $break_acceptance_owner)) (then unreachable))
          (if (i64.eq (local.get $closure) (i64.const 0)) (then unreachable))
          (if (i64.ne (local.get $closure) (global.get $live_block_token)) (then unreachable))
          (if (i64.ne (local.get $closure) (global.get $break_acceptance_closure)) (then unreachable))
          #{@block_profiles ? '(call $validate_activation_record (local.get $target) (i32.const 2) (local.get $closure) (local.get $owner) (global.get $block_code))' : ''})
      WAT
      lines.join("\n          ")
    end

    def emit_handler_jump(record, handler)
      target=catch_field(handler,'target')
      statements=['(local.set $pending_exception (local.get $value))']
      if ensure_slice?(record)
        statements.concat(['(local.set $pending_status (local.get $status))','(local.set $pending_value (local.get $value))','(local.set $pending_target (local.get $target))'])
      end
      statements.concat(["(local.set $pc (i32.const #{target}))",'(br $dispatch)'])
      "(then #{statements.join(' ')})"
    end

    def emit_raise_result_dispatch(record, pc, raised)
      provenances=raised.fetch('provenances')
      if saved_closure_profile? || general_control?(record)
        branches=provenances.filter_map do |origin|
          route=raise_provenance_route(record,pc,[origin])
          handler=route[:runtime_rescue]||route[:ensure]
          next unless handler
          name=guest_exception_provenance_classes[origin]
          condition=if name
            "(i32.and (i32.eq (i32.load (i32.wrap_i64 (local.get $value))) (i32.const 7)) (i32.eq (i32.load offset=8 (i32.wrap_i64 (local.get $value))) (i32.const #{@snapshot.fetch('classes').fetch(name).fetch('id')})))"
          elsif origin=='opaque-host-error-v1'
            '(i32.eq (i32.load (i32.wrap_i64 (local.get $value))) (i32.const 6))'
          else
            raise Unsupported,'unknown exception provenance in runtime dispatch'
          end
          "(if #{condition} #{emit_handler_jump(record,handler)})"
        end
        return "(if (i32.eq (local.get $status) (i32.const 1)) (then #{branches.join(' ')} #{emit_control_exit(record,'(local.get $status)','(local.get $value)','(local.get $target)')}))"
      end
      route=raise_provenance_route(record,pc,provenances)
      guest=provenances.any?{|origin|guest_exception_provenance_classes.key?(origin)}
      host=provenances.include?('opaque-host-error-v1')
      runtime_handler=route[:runtime_rescue]||route[:ensure]
      host_handler=raise_provenance_route(record,pc,['opaque-host-error-v1'])[:ensure]
      guest_branch=''
      if guest && runtime_handler
        class_checks=provenances.filter_map{|origin|name=guest_exception_provenance_classes[origin];name=nil if name && route[:runtime_rescue] && !sealed_exception_matches?(name,rescue_clause_class(record,route[:runtime_rescue]));"(i32.eq (i32.load offset=8 (i32.wrap_i64 (local.get $value))) (i32.const #{@snapshot.fetch('classes').fetch(name).fetch('id')}))" if name}
        class_check=class_checks.reduce{|left,right|"(i32.or #{left} #{right})"}
        guest_condition="(i32.and (i32.eq (i32.load (i32.wrap_i64 (local.get $value))) (i32.const 7)) #{class_check})"
        guest_branch="(if #{guest_condition} #{emit_handler_jump(record,runtime_handler)})"
      end
      host_branch=''
      if host && host_handler
        host_condition='(i32.eq (i32.load (i32.wrap_i64 (local.get $value))) (i32.const 6))'
        host_branch="(if #{host_condition} #{emit_handler_jump(record,host_handler)})"
      end
      "(if (i32.ne (local.get $status) (i32.const 0)) (then (if (i32.eq (local.get $status) (i32.const 1)) (then #{guest_branch} #{host_branch})) #{@block_profiles ? emit_control_exit(record,'(local.get $status)','(local.get $value)','(local.get $target)') : '(return (local.get $status) (local.get $value) (local.get $target))'}))"
    end
    class TypeSet
      attr_reader :atoms
      def initialize(atoms) = @atoms = TypeDomain.normalize(atoms)
      def union(other) = TypeSet.new(@atoms | other.atoms)
      def refine(predicate, truth) = TypeSet.new(TypeDomain.refine(@atoms, predicate, truth))
      def intersect(atom) = refine({kind: atom}, true)
      def subtract(atom) = refine({kind: atom}, false)
      def one? = @atoms.length == 1
      def to_s = @atoms.join('|')
      def ==(other) = other.is_a?(TypeSet) && @atoms == other.atoms
      alias eql? ==
      def hash = @atoms.hash
    end
    AbsValue = Struct.new(:types, :points_to, :proof, keyword_init: true) do
      def manifest
        {'types'=>types.to_s, 'points_to'=>points_to.sort,
         'points_to_cardinality'=>points_to.length, 'proof'=>proof}
      end
    end
    HeapNode = Struct.new(:site, :object_cardinality, :version, keyword_init: true) do
      def manifest = {'site'=>site, 'object_cardinality'=>object_cardinality.to_s, 'version'=>version}
    end
    HeapFact = Struct.new(:type, :literals, :points_to, :versions, keyword_init: true) do
      def join(other)
        return other if type.empty?
        return self if other.type.empty?
        joined_type=TypeSet.new(type.split('|')).union(TypeSet.new(other.type.split('|'))).to_s
        HeapFact.new(type:joined_type,
          literals:((literals.empty? || other.literals.empty? || (literals|other.literals).length>16) ? [] : (literals|other.literals)), points_to:(points_to|other.points_to), versions:(versions|other.versions))
      end
      def manifest
        {'type'=>type,'literal'=>(literals.one? ? literals.first : 'unknown'),
         'possible_literals'=>literals.sort_by(&:to_s),'points_to'=>points_to.sort_by(&:to_s),
         'versions'=>versions.sort_by(&:to_s)}
      end
    end
    attr_reader :manifest
    def initialize(snapshot)
      @snapshot = snapshot
      @closure_snapshot = ClosureSnapshot.new(snapshot) if [3,4].include?(snapshot['schema_version'])
      raise ArgumentError, 'snapshot schema' unless [2,3,4].include?(snapshot.fetch('schema_version')) &&
        snapshot.fetch('value_codec') == 'tagged-i64-v1' && snapshot.fetch('heap_codec') == 'header32-v1'
      @ireps = snapshot.fetch('ireps')
      @methods = snapshot.fetch('methods')
      root_object = snapshot.fetch('objects').find{|o|o['id']==snapshot['root_app_id']}
      if snapshot['schema_version']==4
        owners=[];klass=root_object.fetch('class')
        while klass
          owners << klass
          parent=snapshot.fetch('classes').fetch(klass)['super']
          klass=snapshot['classes'].find{|_,c|c['id']==parent}&.first
        end
        effective={}
        owners.reverse_each do |owner|
          @methods.each{|name,id|effective['App#'+name.split('#',2).last]=id if name.start_with?(owner+'#')}
        end
        @methods=@methods.reject{|name,_|owners.include?(name.split('#',2).first)}.merge(effective)
      end
      @app = snapshot.fetch('objects').find { |o| o.fetch('id') == snapshot.fetch('root_app_id') }
      raise ArgumentError, 'root must be an App instance' unless @app && @app['kind'] == 'Instance' && (snapshot['schema_version']==4 || @app['class'] == 'App')
      @slots = @app.fetch('ivars').keys.sort
      @objects = @snapshot.fetch('objects')
      @object_by_id = @objects.to_h { |o| [o.fetch('id'), o] }
      @host_object_id = @objects.map { |o| o.fetch('id') }.max + 1
      @first_dynamic_id = @host_object_id + 1
      @literals = {}
      @literal_next = 8192
      @component_roots = Set.new(Components::HOST_BOUNDARY)
      @component_roots << 'hash.typed_comparison' if snapshot['schema_version']==4
      @method_ir = {}
      @method_calls = {}
      @method_summaries = {}
      @method_param_types = {}
      @method_argument_types = {}
      @param_callsites = Hash.new { |h, k| h[k] = [] }
      @type_fixpoint = nil
      @type_return_types = {}
      @global_type_facts = @snapshot.fetch('global_variables', {}).to_h { |name, value| [name, global_value_types(TypeSet.new([saved_kind(value)]))] }
      @global_type_writes = []
      @global_type_reached_names = Set.new
      @global_type_iteration = false
      @global_tracking_active = false
      @global_type_tracking = {'scope'=>'snapshot plus records reached by the active type worklist', 'untracked'=>'dynamic dispatch or definitions invalidate finite global proofs'}
      @heap_param_types = {}
      @heap_param_callsites = Hash.new { |h,k| h[k]=[] }
      @heap_read_overrides = Hash.new { |h,k| h[k]={} }
      @heap_entry_overrides = Hash.new { |h,k| h[k]={} }
      @heap_entry_changed = false
      @block_activation = nil
      @block_method_ids = {}
      @block_function_ids = Set.new
      prepare_instance_receivers!
      lower_graph_defaults!
    end

    def index_read_operands(ins)
      ClosureValues.index_read_operands(ins.fetch('op'),ins.fetch('args'))
    end
    def instructions(record) = record.fetch('instructions')
    def method_arity(record) = (instructions(record).first.fetch('args').first >> 18) & 0x1f
    def bind_capture_arguments(record,ins,arguments) = arguments
    def positional_entry_count(record) = method_arity(record)
    def saved_closure_profile? = false
    def proc_function?(id) = false
    def proc_call_binding(record,ins) = nil
    def capture_local_key(record,slot) = [record['id'],slot]
    def capture_lexical_key(record,binding) = binding.values_at('owner_irep','local_slot')
    def exact_positional_arity?(record, count)
      enter=instructions(record).first
      return false unless enter && enter['op']=='ENTER'
      # MRB_ARGS_REQ occupies bits 18..22. Reject optional, rest, post,
      # keyword and block parameters rather than silently treating them as
      # part of the fixed positional signature.
      enter.fetch('args').first == (count << 18)
    end

    def validate_block_cfg!(record, role, require_yield: false, allow_break: false)
      blocks=blocks_for(record, split_returns:true)
      id=record.fetch('id')
      graph=cfg_successors(record,blocks,include_ensure:false)
      colors={};reachable=Set.new;sinks=[];visit=nil
      visit=lambda do |start|
        raise Unsupported,"IREP #{id} PC #{start} #{role}: cyclic block CFG unsupported" if colors[start]==:visiting
        return if colors[start]==:done
        colors[start]=:visiting;reachable<<start
        edges=graph.fetch(start)
        if edges.empty?
          terminal=blocks.find{|block|block[0]==start}.fetch(1).last
          admitted_sink=terminal['op']=='RETURN' || (allow_break && terminal['op']=='BREAK') || accepted_break_call?(record,terminal)
          raise Unsupported,"IREP #{id} PC #{terminal.fetch('pc')} #{terminal.fetch('op')} #{role}: every sink must be explicit RETURN or admitted BREAK" unless admitted_sink
          sinks<<start
        else
          edges.each{|dest|visit.call(dest)}
        end
        colors[start]=:done
      end
      visit.call(blocks.first.fetch(0))
      raise Unsupported,"IREP #{id} #{role}: block CFG exceeds 32 reachable blocks" if reachable.length>32
      if require_yield
        yielded=Set.new([[blocks.first.fetch(0),false]]);queue=[[blocks.first.fetch(0),false]]
        until queue.empty?
          start,seen=queue.shift;list=blocks.find{|block|block[0]==start}.fetch(1)
          seen ||= list.any?{|ins|ins['op']=='BLKCALL'}
          if graph.fetch(start).empty?
            raise Unsupported,"IREP #{id} PC #{list.last.fetch('pc')} BLKCALL: every NORMAL path must yield at least once" unless seen
          else
            graph.fetch(start).each do |dest|
              key=[dest,seen];next if yielded.include?(key);yielded<<key;queue<<key
            end
          end
        end
      end
      [blocks,reachable]
    end

    def validate_literal_block_uses!(caller, block_ins, send_ins)
      blocks,reachable=validate_block_cfg!(caller,'block caller')
      graph=cfg_successors(caller,blocks,include_ensure:false)
      # Separate states preserve the path on which creation has not happened.
      # Tokens are retained after consumption until their register is redefined.
      queue=[[blocks.first[0],false,false]];seen=Set.new
      until queue.empty?
        start,created,stale=queue.shift
        next unless seen.add?([start,created,stale])
        blocks.find{|b|b[0]==start}[1].each do |ins|
          op=ins['op'];a,b,c=ins['args'];register=block_ins['args'][0]
          if ins.equal?(block_ins)
            created=true;stale=true;next
          elsif ins.equal?(send_ins)
            raise Unsupported,"IREP #{caller['id']} PC #{ins['pc']} SSENDB: literal token not created on every call path" unless created && stale
            next
          end
          reads=case op
            when 'MOVE' then [b]
            when 'ADD' then [a,a+1]
            when 'GETIDX','GETIDX0' then operands=index_read_operands(ins);[operands[:receiver],operands[:key_register]].compact
            when 'ARRAY' then (a...(a+b)).to_a
            when 'HASH' then (a...(a+b*2)).to_a
            when 'RETURN','JMPIF','JMPNOT' then [a]
            else []
          end
          if stale && reads.include?(register)
            raise Unsupported,"IREP #{caller['id']} PC #{ins['pc']} #{op}: literal block token cannot escape or be aliased"
          end
          stale=false if a==register && !%w[ENTER NOP DEBUG JMP JMPIF JMPNOT RETURN].include?(op)
        end
        graph.fetch(start).each{|dest|queue<<[dest,created,stale]}
      end
    end

    # Gate 33 accepts one noncapturing literal block passed directly to one
    # exact-self App method. The closed shape is discovered before summaries
    # so every later pass consumes the same block/callee relation.
    def prepare_block_activation!
      block_sites = @methods.flat_map do |ruby_name, id|
        record=@ireps.fetch(id)
        instructions(record).filter_map do |ins|
          [ruby_name,id,ins] if ins['op']=='BLOCK'
        end
      end
      other_block_ops=@ireps.flat_map do |record|
        instructions(record).filter_map do |ins|
          [record.fetch('id'),ins] if %w[SENDB SSENDB BLKPUSH BLKCALL BREAK RETURN_BLK].include?(ins['op'])
        end
      end
      if block_sites.empty?
        raise Unsupported, "IREP #{other_block_ops.first[0]} PC #{other_block_ops.first[1]['pc']}: block invocation without a literal block is unsupported" unless other_block_ops.empty?
        return
      end
      unless block_sites.one? && block_sites.first[0]=='App#call'
        name,id,ins=block_sites.first
        raise Unsupported,"IREP #{id} PC #{ins['pc']} BLOCK: profile requires one literal block in App#call"
      end
      caller_name,caller_id,block_ins=block_sites.first
      caller=@ireps.fetch(caller_id);a,child_index=block_ins.fetch('args')
      block_id=caller.fetch('children').fetch(child_index)
      instructions_for_caller=instructions(caller)
      block_index=instructions_for_caller.index(block_ins)
      send_ins=instructions_for_caller[block_index+1]
      unless send_ins && send_ins['op']=='SSENDB' && send_ins['args'][0]+send_ins['args'][2]+1==a
        raise Unsupported,"IREP #{caller_id} PC #{block_ins['pc']} BLOCK: requires an immediately following SSENDB of this block"
      end
      send_base,send_symbol,send_argc=send_ins.fetch('args')
      callee_method=symbol(caller,send_symbol)
      callee_name="App##{callee_method}"
      callee_id=@methods[callee_name]
      unless callee_id && callee_name=='App#invoke' && send_argc.zero?
        raise Unsupported,"IREP #{caller_id} PC #{send_ins['pc']} SSENDB: only zero-argument direct App#invoke is supported"
      end
      unless @methods.count{|_name,id|id==caller_id}==1 && caller.fetch('children').include?(block_id)
        raise Unsupported,"IREP #{caller_id} PC #{block_ins['pc']} BLOCK: ambiguous lexical parent IREP"
      end
      block_record=@ireps.fetch(block_id);callee=@ireps.fetch(callee_id)
      unless caller.fetch('children')==[block_id] && block_record.fetch('children').empty? && callee.fetch('children').empty? && exact_positional_arity?(caller,1) && exact_positional_arity?(block_record,1) && exact_positional_arity?(callee,0)
        raise Unsupported,"IREP #{block_id} PC 0 BLOCK: block requires one positional argument and no nested block IREP"
      end
      # Check producers before reachability pruning. An unsupported operation
      # inside this profile is unanalysed, even if normal lowering would skip it.
      # This deliberately does not change Gate32's proven NORMAL-absence DCE.
      break_capability=instructions(block_record).any?{|ins|ins['op']=='BREAK'}
      local_ops=%w[ENTER NOP DEBUG MOVE STRING LOADNIL LOADTRUE LOADFALSE LOADI__1 LOADI_0 LOADI_1 LOADI_2 LOADI_3 LOADI_4 LOADI_5 LOADI_6 LOADI_7 LOADI8 LOADINEG LOADI16 LOADI32 ADD JMP JMPIF JMPNOT RETURN]
      [caller,callee,block_record].each do |record|
        allowed=local_ops + (record.equal?(caller) ? %w[ARRAY HASH GETIDX] : (record.equal?(callee) ? %w[GETIV BLKPUSH BLKCALL] : (break_capability ? %w[BREAK EQ] : [])))
        invalid=instructions(record).find do |ins|
          !allowed.include?(ins['op']) && !(record.equal?(caller) && (ins.equal?(block_ins) || ins.equal?(send_ins)))
        end
        if invalid
          raise Unsupported,"IREP #{record['id']} PC #{invalid['pc']} #{invalid['op']}: outside Gate 33 block profile"
        end
        unless record.fetch('catch_handlers',[]).empty?
          raise Unsupported,"IREP #{record['id']}: block activation cannot compose with rescue/ensure"
        end
      end
      validate_literal_block_uses!(caller,block_ins,send_ins)
      yields=instructions(callee).select{|ins|ins['op']=='BLKCALL'}
      pushes=instructions(callee).select{|ins|ins['op']=='BLKPUSH'}
      unless yields.any? && pushes.length==yields.length && pushes.all? do |push|
        next_ins=instructions(callee)[instructions(callee).index(push)+1]
        push['args'][1]==0 && next_ins && next_ins['op']=='BLKCALL' && next_ins['args'][0]==push['args'][0] && next_ins['args'][1]==1
      end
        bad=(yields+pushes).first
        raise Unsupported,"IREP #{callee_id} PC #{bad&.fetch('pc',0)} BLKCALL: each yield requires one immediate block call with one argument"
      end
      [caller,callee,block_record].each{|record|validate_block_cfg!(record,record['id']==callee_id ? 'yield callee' : 'block activation',allow_break:record.equal?(block_record)&&break_capability)}
      validate_block_cfg!(callee,'yield callee',require_yield:true)
      unless instructions(callee).all?{|ins|!%w[SEND SEND0 SSEND SSEND0 SENDB SSENDB].include?(ins['op'])}
        bad=instructions(callee).find{|ins|%w[SEND SEND0 SSEND SSEND0 SENDB SSENDB].include?(ins['op'])}
        raise Unsupported,"IREP #{callee_id} PC #{bad['pc']} #{bad['op']}: block slice contains an unmodeled call"
      end
      @methods.each do |ruby_name,id|
        record=@ireps.fetch(id)
        next if id==caller_id || id==callee_id
        bad=record.fetch('instructions').find{|ins|%w[BLOCK SENDB SSENDB BLKPUSH BLKCALL].include?(ins['op'])}
        raise Unsupported,"IREP #{id} PC #{bad['pc']} #{bad['op']}: block operation outside admitted call graph" if bad
      end
      @block_activation={'caller'=>'App_call','callee'=>'App_invoke','caller_irep'=>caller_id,
        'callee_irep'=>callee_id,'block_irep'=>block_id,'block_register'=>a,
        'create_pc'=>block_ins['pc'],'send_pc'=>send_ins['pc'],'yield_pcs'=>yields.map{|ins|ins['pc']},
        'token'=>block_id+1,'break_capability'=>break_capability,
        'block_has_normal'=>validate_block_cfg!(block_record,'block activation',allow_break:break_capability).then{|blocks,reached|blocks.any?{|start,list,_finish|reached.include?(start)&&list.last['op']=='RETURN'}}}
      @block_method_ids['App_invoke']=block_id
      @block_function_ids<<block_id
    end
    def pool(record, index)
      entry = record.fetch('pool').fetch(index)
      raise Unsupported, "IREP #{record['id']} pool #{index} unsupported" unless [0, 2].include?(entry.fetch('type'))
      entry.fetch('bytes')
    end
    def symbol(record, index) = record.fetch('symbols').fetch(index)
    def local(index) = "$r#{index}"
    def get(index) = "(local.get #{local(index)})"
    def set(index, expr) = "(local.set #{local(index)} #{expr})"
    def encoded_int(value)
      raise Unsupported, "integer #{value} out of signed 61-bit ABI" unless (-2**60...2**60).cover?(value)
      "(i64.const #{value * 8 + 1})"
    end
    def header32(kind, flags, class_id, payload_bytes, object_id, shape_id = 0)
      [kind, flags, class_id, payload_bytes].pack('V4') +
        [object_id].pack('Q<') + [shape_id, 1].pack('V2')
    end
    def legacy_hash_set_wat
      <<~WAT
          (func $hash_set_existing (param $hash i64) (param $key i64) (param $value i64) (result i64)
            (local $h i32) (local $k i32) (local $i i32) (local $n i32) (local $candidate i32)
            (local.set $h (i32.wrap_i64 (local.get $hash)))
            (local.set $k (i32.wrap_i64 (local.get $key)))
            (if (i32.or (i32.ne (i32.load (local.get $h)) (i32.const 3))
                        (i32.ne (i32.and (i32.load offset=4 (local.get $h)) (i32.const 1)) (i32.const 0))) (then unreachable))
            (if (i32.or (i64.eqz (local.get $key))
                        (i64.ne (i64.and (local.get $key) (i64.const 7)) (i64.const 0))) (then unreachable))
            (if (i32.ne (i32.load (local.get $k)) (i32.const 1)) (then unreachable))
            (local.set $n (i32.load offset=32 (local.get $h)))
            (block $missing (loop $find
              (br_if $missing (i32.ge_u (local.get $i) (local.get $n)))
              (local.set $candidate (i32.wrap_i64 (i64.load offset=40 (i32.add (local.get $h) (i32.mul (local.get $i) (i32.const 16))))))
              (if (i32.and
                    (i32.eq (i32.load offset=32 (local.get $candidate)) (i32.load offset=32 (local.get $k)))
                    (call $bytes_equal (i32.add (local.get $candidate) (i32.const 48))
                      (i32.add (local.get $k) (i32.const 48)) (i32.load offset=32 (local.get $k))))
                (then
                  (i64.store offset=48 (i32.add (local.get $h) (i32.mul (local.get $i) (i32.const 16))) (local.get $value))
                  (return (local.get $value))))
              (local.set $i (i32.add (local.get $i) (i32.const 1)))
              (br $find)))
            unreachable)
      WAT
    end

    def legacy_hash_get_wat
      <<~WAT
          (func $hash_get (param $hash i64) (param $key i64) (result i64)
            (local $h i32) (local $k i32) (local $i i32) (local $n i32) (local $candidate i32)
            (local.set $h (i32.wrap_i64 (local.get $hash)))
            (local.set $k (i32.wrap_i64 (local.get $key)))
            (if (i32.ne (i32.load (local.get $h)) (i32.const 3)) (then unreachable))
            (local.set $n (i32.load offset=32 (local.get $h)))
            (block $done (loop $loop
              (br_if $done (i32.ge_u (local.get $i) (local.get $n)))
              (local.set $candidate (i32.wrap_i64 (i64.load offset=40 (i32.add (local.get $h) (i32.mul (local.get $i) (i32.const 16))))))
              (if (i32.and
                    (i32.eq (i32.load offset=32 (local.get $candidate)) (i32.load offset=32 (local.get $k)))
                    (call $bytes_equal (i32.add (local.get $candidate) (i32.const 48))
                      (i32.add (local.get $k) (i32.const 48)) (i32.load offset=32 (local.get $k))))
                (then (return (i64.load offset=48 (i32.add (local.get $h) (i32.mul (local.get $i) (i32.const 16)))))))
              (local.set $i (i32.add (local.get $i) (i32.const 1)))
              (br $loop)))
            (i64.const 0))
      WAT
    end

    def object_graph_hash_get_wat
      <<~WAT
      (func $hash_get (param $hash i64) (param $key i64) (result i64)
        (local $h i32) (local $i i32) (local $n i32) (local $trailer i32)
        (local.set $h (i32.wrap_i64 (local.get $hash)))
        (if (i32.ne (i32.load (local.get $h)) (i32.const 3)) (then unreachable))
        (local.set $n (i32.load offset=32 (local.get $h)))
        (local.set $trailer (i32.add (local.get $h) (i32.add (i32.const 40) (i32.mul (local.get $n) (i32.const 16)))))
        (block $done (loop $loop
          (br_if $done (i32.ge_u (local.get $i) (local.get $n)))
          (if (i64.eq (call $value_eq (i64.load offset=40 (i32.add (local.get $h) (i32.mul (local.get $i) (i32.const 16)))) (local.get $key)) (i64.const 6))
            (then (return (i64.load offset=48 (i32.add (local.get $h) (i32.mul (local.get $i) (i32.const 16)))))))
          (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $loop)))
        (if (i32.ne (i32.load offset=16 (local.get $trailer)) (i32.const 0)) (then unreachable))
        (i64.load (local.get $trailer)))
      WAT
    end

    def type_of(value)
      return :nil if value.nil?
      return :bool if value == true || value == false
      return :integer if value.is_a?(Integer)
      return :symbol if value.is_a?(Hash) && value.keys == ['symbol']
      @object_by_id.fetch(value.fetch('ref')).fetch('kind').downcase.to_sym
    end
    def saved_kind(value)
      kind = type_of(value)
      return kind unless value.is_a?(Hash) && value.key?('ref')
      return :"saved_array_#{value.fetch('ref')}" if kind == :array
      return :"saved_hash_#{value.fetch('ref')}" if kind == :hash
      kind
    end
    # A global stores a Ruby value, not a proof that its mutable heap shape is unchanged.
    # Keep reference serialization separate, and erase saved heap identity from global type facts.
    def global_value_types(types)
      TypeSet.new(types.atoms.map { |kind| saved_array_kind?(kind) ? :array : (saved_hash_kind?(kind) ? :hash : kind) })
    end
    def saved_array_kind?(kind) = kind.to_s.start_with?('saved_array_')
    def saved_hash_kind?(kind) = kind.to_s.start_with?('saved_hash_')
    def saved_object_ids(kind)
      kind.to_s.scan(/\d+/).map(&:to_i)
    end
    def abstract_saved_value(kind, proof: 'snapshot')
      ids=saved_object_ids(kind)
      base = saved_array_kind?(kind) ? :array : (saved_hash_kind?(kind) ? :hash : kind)
      AbsValue.new(types:TypeSet.new([base]),points_to:ids,proof:proof)
    end
    def global_slot_map
      names=(@global_type_reached_names || Set.new).to_a.sort
      names.each_with_index.to_h{|name,index|[name,index]}
    end
    def global_initial_number(name)
      value=@snapshot.fetch('global_variables',{}).fetch(name,nil)
      return 0 if value.nil?
      return 2 if value==false
      return 6 if value==true
      if value.is_a?(Integer)
        raise Unsupported,"global #{name} initial integer exceeds tagged i61" unless (-2**60...2**60).cover?(value)
        return (value*8+1)&(2**64-1)
      end
      if value.is_a?(Hash) && value.keys==['ref']
        raise Unsupported,"global #{name} initial reference has no static serializer" unless @closure_snapshot
        return @closure_snapshot.value_number(value)
      end
      raise Unsupported,"global #{name} initial value is unsupported: #{value.inspect}"
    end
    def global_runtime_wat
      slots=global_slot_map
      slots.map do |name,index|
        types=@global_type_facts[name]
        unless types && !types.atoms.empty? && !types.atoms.include?(:unknown)
          raise Unsupported,"global #{name} has no finite reached type proof"
        end
        "(global $ruby_gv_#{index} (mut i64) (i64.const #{global_initial_number(name)}))"
      end.join("\n          ")
    end
    def normalize_typeset_kind(types)
      return types.atoms.first if types.one?
      atoms=types.atoms
      return types if atoms.empty?
      if atoms.all?{|kind|saved_array_kind?(kind)}
        return "saved_array_union_#{atoms.flat_map{|kind|saved_object_ids(kind)}.uniq.sort.join('_')}".to_sym
      end
      if atoms.all?{|kind|saved_hash_kind?(kind)}
        return "saved_hash_union_#{atoms.flat_map{|kind|saved_object_ids(kind)}.uniq.sort.join('_')}".to_sym
      end
      types
    end
    def saved_object_for(kind)
      ids=saved_object_ids(kind)
      raise Unsupported,"ambiguous saved object #{kind}" unless ids.one?
      @object_by_id.fetch(ids.first)
    end
    def saved_hash_value_type(kind, key)
      values=saved_object_ids(kind).map do |object_id|
        item=@object_by_id.fetch(object_id)
        matching = item.fetch('entries').select do |key_edge, _value|
            if @snapshot['schema_version']==4
              next graph_key_selector(key_edge)==key
            end
            next false unless key_edge.is_a?(Hash) && key_edge.key?('ref')
            stored_key = @object_by_id.fetch(key_edge.fetch('ref'))
            stored_key['kind'] == 'String' && [stored_key.fetch('bytes')].pack('H*') == key
        end
        raise Unsupported, "saved Hash key #{key.inspect} missing or duplicate in object #{object_id}" unless matching.length == 1
        matching.first[1]
      end
      kinds=values.map{|value|saved_kind(value)}.uniq
      return kinds.first if kinds.one?
      if kinds.all?{|candidate|saved_hash_kind?(candidate)}
        return "saved_hash_union_#{kinds.flat_map{|candidate|saved_object_ids(candidate)}.uniq.sort.join('_')}".to_sym
      end
      raise Unsupported,"saved Hash candidate result types #{kinds.join('|')} are ambiguous"
    end
    def saved_array_value_type(kind, index)
      object = saved_object_for(kind)
      elements = object.fetch('elements')
      raise Unsupported, "saved Array index #{index} outside fixed capacity" unless index >= 0 && index < elements.length
      saved_kind(elements[index])
    end
    def saved_array_candidate_value_type(kind,index)
      kinds=saved_object_ids(kind).map do |object_id|
        elements=@object_by_id.fetch(object_id).fetch('elements')
        raise Unsupported,"saved Array index #{index} outside fixed capacity in object #{object_id}" unless index>=0&&index<elements.length
        saved_kind(elements[index])
      end
      join_saved_candidate_kinds(kinds)
    end
    def join_saved_candidate_kinds(candidates)
      kinds=candidates.uniq
      return kinds.first if kinds.one?
      if kinds.all?{|candidate|saved_hash_kind?(candidate)}
        return "saved_hash_union_#{kinds.flat_map{|candidate|saved_object_ids(candidate)}.uniq.sort.join('_')}".to_sym
      end
      if kinds.all?{|candidate|saved_array_kind?(candidate)}
        return "saved_array_union_#{kinds.flat_map{|candidate|saved_object_ids(candidate)}.uniq.sort.join('_')}".to_sym
      end
      raise Unsupported,"candidate result types #{kinds.join('|')} are ambiguous"
    end
    def jump_target(ins, next_pc)
      return ins['aot_jump_target'] if ins.key?('aot_jump_target')
      raw = %w[JMP JMPUW].include?(ins.fetch('op')) ? ins.fetch('args')[0] : ins.fetch('args')[1]
      next_pc + (raw >= 32_768 ? raw - 65_536 : raw)
    end
    def last_register_def(insns, register, before_pc)
      nondefs=%w[APPMETHODGUARD APPCLASSGUARD ENTER NOP DEBUG SETIV INSTANCESETIV SETIDX JMP JMPUW JMPIF JMPNOT JMPNIL RETURN RETSELF RETNIL RETTRUE RETFALSE]
      insns.reverse.find{|candidate|candidate['pc']<before_pc && !nondefs.include?(candidate['op']) && candidate['args'][0]==register}
    end
    def trace_move_def(insns, register, before_pc)
      chain=[]; current=register; cursor=before_pc
      16.times do
        definition=last_register_def(insns,current,cursor)
        return [nil,chain] unless definition
        chain<<definition['pc']
        return [definition,chain] unless definition['op']=='MOVE'
        current=definition['args'][1];cursor=definition['pc']
      end
      [nil,chain]
    end
    def bounded_array_loop_proof(record, insns, blocks, getidx, index_origin, array_ivar)
      positions=insns.map{|candidate|candidate['pc']}
      lt=insns.select{|candidate|candidate['pc']<getidx['pc'] && candidate['op']=='LT'}.reverse.find do |candidate|
        left,_=trace_move_def(insns,candidate['args'][0],candidate['pc']);left&&left['args'][0]==index_origin
      end
      return nil unless lt
      header_index=blocks.index{|start,list,finish|lt['pc']>=start&&lt['pc']<finish}
      getidx_index=blocks.index{|start,list,finish|getidx['pc']>=start&&getidx['pc']<finish}
      return nil unless header_index&&getidx_index==header_index+1
      header_start,header_list,_header_finish=blocks[header_index]
      body_start=blocks[getidx_index][0]
      guard=header_list.last
      return nil unless guard&&guard['op']=='JMPNOT'&&header_list[-2]==lt&&guard['args'][0]==lt['args'][0]
      guard_next=insns[positions.index(guard['pc'])+1]&.fetch('pc')||record.fetch('ilen')
      exit_start=jump_target(guard,guard_next)
      return nil unless body_start==guard_next&&exit_start!=body_start
      successors=cfg_successors(record,blocks,include_ensure:false);predecessors=Hash.new{|h,k|h[k]=[]}
      successors.each{|start,edges|edges.each{|dest|predecessors[dest]<<start}}
      return nil unless predecessors[body_start]==[header_start]
      backedge_blocks=successors.select{|start,edges|start>=body_start&&edges.include?(header_start)}.keys
      return nil unless backedge_blocks.one?
      backedge_start=backedge_blocks.first
      return nil unless predecessors[header_start].sort==[blocks[header_index-1]&.fetch(0),backedge_start].compact.sort
      backedge_block=blocks.find{|block|block[0]==backedge_start}[1]
      backedge=backedge_block.last
      return nil unless backedge['op']=='JMP'
      _left,left_chain=trace_move_def(insns,lt['args'][0],lt['pc'])
      right_move=last_register_def(insns,lt['args'][0]+1,lt['pc'])
      return nil unless right_move&&right_move['op']=='MOVE'
      bound_register=right_move['args'][1]
      bound_defs=insns.select{|candidate|candidate['pc']<right_move['pc']&&candidate['args'][0]==bound_register&&!%w[ENTER NOP DEBUG].include?(candidate['op'])}
      bound_evidence=[];length_source_pcs=[]
      return nil if bound_defs.empty?
      bound_defs.each do |definition|
        if definition['op']=='LOADI_0'
          bound_evidence<<definition['pc'];next
        end
        unless definition['op']=='MOVE';return nil;end
        source,chain=trace_move_def(insns,definition['args'][1],definition['pc'])
        return nil unless source&&%w[SEND0 SSEND0].include?(source['op'])&&symbol(record,source['args'][1])=='length'
        length_receiver,_=trace_move_def(insns,source['args'][0],source['pc'])
        return nil unless length_receiver&&length_receiver['op']=='GETIV'&&symbol(record,length_receiver['args'][1])==array_ivar
        length_source_pcs<<length_receiver['pc']
        bound_evidence.concat(chain)<<definition['pc']
      end
      init=insns.find{|candidate|candidate['pc']<lt['pc']&&candidate['args'][0]==index_origin&&candidate['op']=='LOADI_0'}
      return nil unless init==last_register_def(insns,index_origin,header_start)
      increment=backedge_block.find{|candidate|candidate['op']=='ADDILV'&&candidate['args'][0]==index_origin&&candidate['args'][2]==1}
      return nil unless init&&increment&&backedge
      return nil if length_source_pcs.empty?
      proof_region=insns.select{|candidate|candidate['pc']>length_source_pcs.min&&candidate['pc']<backedge['pc']}
      return nil if proof_region.any?{|candidate|candidate['op']=='SETIV'&&symbol(record,candidate['args'][1])==array_ivar}
      return nil if proof_region.any?{|candidate|candidate['op']=='SETIDX'}
      return nil if proof_region.any? do |candidate|
        %w[SEND SSEND SEND0 SSEND0].include?(candidate['op']) && symbol(record,candidate['args'][1])!='length' && @methods.key?("App##{symbol(record,candidate['args'][1])}")
      end
      writes_in_loop=insns.select{|candidate|candidate['pc']>=header_start&&candidate['pc']<=backedge['pc']&&candidate['args'][0]==index_origin&&!%w[ENTER NOP DEBUG SETIV SETIDX JMP JMPUW JMPIF JMPNOT JMPNIL RETURN RETSELF RETNIL RETTRUE RETFALSE].include?(candidate['op'])}
      return nil unless writes_in_loop==[increment]
      index_move=last_register_def(insns,getidx['args'][0]+1,getidx['pc'])
      return nil unless index_move&&index_move['op']=='MOVE'&&index_move['args'][1]==index_origin
      return nil unless successors[backedge_start]==[header_start]
      {'kind'=>'bounded-array-loop-v1','init_pc'=>init['pc'],'lt_pc'=>lt['pc'],'getidx_pc'=>getidx['pc'],'increment_pc'=>increment['pc'],'backedge_pc'=>backedge['pc'],'bound_definition_pcs'=>bound_evidence.uniq.sort,'trace_pcs'=>left_chain.uniq.sort}
    end
    def literal(hex)
      @literals[hex] ||= begin
        offset = @literal_next
        @literal_next += hex.length / 2
        @literal_next = (@literal_next + 7) & ~7
        raise Unsupported, 'literal data exceeds reserved area' if @literal_next > 16_384
        offset
      end
    end
    def verify_builtin_integer_guard!(id, pc)
      classes = @snapshot.fetch('classes')
      integer = classes['Integer']
      object = classes['Object']
      string = classes['String']
      numeric = classes['Numeric']
      scalar_classes = %w[NilClass TrueClass FalseClass].filter_map { |name| classes[name] }
      bad_scalar_class = scalar_classes.any? { |klass| !klass['builtin'] || klass['reopened'] }
      bad_method = @methods.keys.find { |name| name.end_with?('#is_a?') }
      unless @snapshot['builtin_semantics'] == 'sealed-core-v1' && integer&.fetch('builtin', false) &&
          !integer['reopened'] && string&.fetch('builtin', false) && !string['reopened'] &&
          numeric&.fetch('builtin', false) && !numeric['reopened'] &&
          object&.fetch('builtin', false) && !object['reopened'] && !bad_method && !bad_scalar_class
        raise Unsupported, "IREP #{id} PC #{pc} is_a?: sealed builtin Integer semantics not proven"
      end
    end
    def validate_string_array_join!(state,a)
      raise Unsupported,'Array#join: binary String profile needs encoding composition' if @objects.any?{|object|object['kind']=='String' && object['string_mode']=='binary'}
      kinds=state[a]&.first&.atoms
      raise Unsupported,'Array#join: current Array identity required' unless kinds && !kinds.empty? && kinds.all?{|kind|saved_array_kind?(kind)}
      kinds.flat_map{|kind|saved_object_ids(kind)}.uniq.each do |oid|
        object=@object_by_id.fetch(oid)
        raise Unsupported,'Array#join: overridden receiver' if instance_method_lookup(object['class'] || 'Array','join')
        key=@app_collection_fact_keys[['Array.slot',oid,'*']]
        values=key && state[key]&.first
        site=object['allocation_site'] && @app_collection_allocation_sites[object['allocation_site']]
        empty_codec=site && @ireps[site['source_irep']]['aot_codec_method']=='String#unpack' && Array(@snapshot.dig('pack_format_specialization','changes')).any?{|c|c['method']=='String#unpack' && c['specs']==[]}
        next if values && values.atoms.empty? && empty_codec
        raise Unsupported,'Array#join: complete current String element facts required' unless values && !values.atoms.empty? && values.atoms.all?{|atom|[:string,:integer,:nil].include?(atom) || atom.to_s.start_with?('saved_string_')}
        if values.atoms.include?(:integer)
          raise Unsupported,'Array#join: Integer#to_s overridden' if instance_method_lookup('Integer','to_s')
          @app_scalar_requested=true;@scalar_array_join=true
        end
        @app_scalar_requested=true;@scalar_array_join=true if values.atoms.include?(:nil)
      end
    end
    def proven_tagged_value_type?(kind)
      atoms=kind.to_s.split('|')
      !atoms.empty? && atoms.all?{|atom|%w[nil bool integer symbol string array hash].include?(atom) || atom.start_with?('saved_string_','saved_array_','saved_hash_')}
    end
    def scalar_constant_type(name)
      value=@snapshot.fetch('scalar_constants',{}).fetch(name)
      return :nil if value.nil?
      return :bool if value.equal?(true) || value.equal?(false)
      raise Unsupported,'invalid captured scalar constant'
    end
    def scalar_constant_bits(name)
      scalar_constant_type(name)
      value=@snapshot.fetch('scalar_constants').fetch(name)
      value.nil? ? 0 : value ? 6 : 2
    end
    def verify_core_contract!(contract, id, pc)
      return if contract.fetch(:proof)=='rite_numeric_opcode'
      if contract.fetch(:proof)=='sealed_split_array'
        unless @snapshot.dig('classes','Array','builtin') && !closed_instance_method_lookup('Array',contract.fetch(:method))
          raise Unsupported,"IREP #{id} PC #{pc}: split Array method lookup is not sealed"
        end
        return
      end
      if contract.fetch(:proof)=='sealed_nil_predicate'
        owners=%w[NilClass TrueClass FalseClass Integer Symbol String Array Hash Object]
        unless @snapshot['builtin_semantics']=='sealed-core-v1' && owners.all?{|owner|@snapshot.dig('classes',owner,'builtin') && !closed_instance_method_lookup(owner,'nil?')}
          raise Unsupported,"IREP #{id} PC #{pc}: nil? lookup is not sealed"
        end
        return
      end

      if contract.fetch(:proof)=='sealed_singleton_equality'
        owners=%w[NilClass TrueClass FalseClass Object]
        unless @snapshot['builtin_semantics']=='sealed-core-v1' && owners.all?{|owner|@snapshot.dig('classes',owner,'builtin') && !@snapshot.dig('classes',owner,'reopened') && !closed_instance_method_lookup(owner,contract.fetch(:method))}
          raise Unsupported,"IREP #{id} PC #{pc}: singleton method lookup is not sealed"
        end
        return
      end
      if %w[sealed_integer_nil_equality sealed_string_nil_equality].include?(contract.fetch(:proof))
        owners=contract.fetch(:proof)=='sealed_string_nil_equality' ? %w[String NilClass Object] : %w[Integer NilClass Object]
        unless @snapshot['builtin_semantics']=='sealed-core-v1' && owners.all?{|owner|@snapshot.dig('classes',owner,'builtin') && !@snapshot.dig('classes',owner,'reopened') && !closed_instance_method_lookup(owner,'==')}
          raise Unsupported,"IREP #{id} PC #{pc}: #{owners.first}/nil equality lookup is not sealed"
        end
        return
      end
      if contract.fetch(:proof) == 'sealed_builtin_integer_guard'
        verify_builtin_integer_guard!(id, pc)
        if contract[:id]=='core.object.is_a_integer_array_guard.v1'
          array=@snapshot.fetch('classes')['Array']
          raise Unsupported,'is_a? Array receiver lookup is unsealed' unless array && array['builtin'] && !array['reopened'] && !@snapshot.fetch('methods').key?('Array#is_a?')
        end
        return
      end
      owner = contract.fetch(:receiver).capitalize
      override = @snapshot.fetch('classes').key?(owner) && closed_instance_method_lookup(owner,contract.fetch(:method))
      if %w[sealed_builtin snapshot_fixed_builtin_location].include?(contract.fetch(:proof))
        klass = @snapshot.fetch('classes')[owner]
        unless @snapshot['builtin_semantics'] == 'sealed-core-v1' && klass&.fetch('builtin', false) && !override
          raise Unsupported, "IREP #{id} PC #{pc} core contract #{contract[:id]}: sealed #{owner} lookup not proven"
        end
      elsif override
        raise Unsupported, "IREP #{id} PC #{pc} core contract #{contract[:id]}: builtin lookup overridden"
      end
    end

    # Strip owned template sections using the explicit component closure.
    # The scan only locates section boundaries; it does not infer dependencies.
    def prune_runtime(wat)
      helpers = Components::REGISTRY.values.flat_map { |component| component.fetch(:provides) }
        .grep(/^\$/).map { |symbol| symbol.delete_prefix('$') }
      spans = {}
      wat.to_enum(:scan, /^\s*\(func \$(\w+)/).each do
        match = Regexp.last_match
        name = match[1]
        next unless helpers.include?(name)
        start = match.begin(0)
        depth = 0
        quoted = false
        escaped = false
        finish = nil
        (match.begin(0)...wat.length).each do |i|
          ch = wat[i]
          if quoted
            if escaped then escaped = false
            elsif ch == '\\' then escaped = true
            elsif ch == '"' then quoted = false
            end
          elsif ch == '"' then quoted = true
          elsif ch == '(' then depth += 1
          elsif ch == ')'
            depth -= 1
            if depth.zero?
              finish = i + 1
              break
            end
          end
        end
        raise Unsupported, "unbalanced WAT helper #{name}" unless finish
        spans[name] = [start, finish, wat[start...finish]]
      end
      selected_symbols = @selected.flat_map { |id| Components::REGISTRY.fetch(id).fetch(:provides) }
      spans.select { |name, _| !selected_symbols.include?("$#{name}") }.sort_by { |_name, (start, _finish, _body)| -start }.each do |name, (start, finish, _body)|
        # The A1-only helper contributes no whitespace to pre-A1 artifacts.
        finish += 1 if name=='new_runtime_error' && wat[finish]=="\n"
        wat[start...finish] = ''
      end
      unless @selected.include?('host.read')
        wat.sub!(/^\s*\(import "tiny_host" "call".*\n/, '')
        wat.sub!(/^\s*\(data \(i32.const 4096\).*\n/, '')
      end
      wat
    end

    def semantic_for(op, receiver_kind, target, explicit_contract = nil)
      if explicit_contract
        effective = Components.merge_effects([explicit_contract[:effects], Components.effective_component_effects(explicit_contract[:component])])
        return [explicit_contract[:semantic_op], explicit_contract[:component], effective.transform_keys(&:to_s), explicit_contract]
      end
      case op
      when 'APPHASHAPI' then ['HashAPI','string.copy',{'reads'=>['current.Hash.entries','current.Hash.default'],'writes'=>['current.Hash.entries'],'allocs'=>['Hash','Array'],'traps'=>['ContractViolation','OOM']}]
      when 'APPSPLATERROR' then ['SplatTypeError','string.copy',{'allocs'=>['TypeError','String'],'raises'=>['TypeError'],'control_exits'=>['RAISE'],'traps'=>['OOM']}]
      when 'STRING' then ['AllocString', 'string.copy', { 'allocs' => ['String'], 'traps' => ['OOM'] }]
      when 'LOADL' then ['LiteralNumber', nil, {'reads'=>['literal.Float.bits']}]
      when 'APPFLOATTOINT' then ['ConvertFloatSize', nil, {'reads'=>['literal.Float.bits']}]
      when 'APPNEWCOLLECTION' then ['AllocCollection','heap.header32',{'allocs'=>['Array','Hash'],'traps'=>['OOM']}]
      when 'ARRAY', 'ARRAY2' then ['AllocArray', 'array.new', { 'allocs' => ['Array'], 'traps' => ['OOM'] }]
      when 'HASH' then ['AllocHash', 'hash.new', { 'allocs' => ['Hash'], 'traps' => ['OOM'] }]
      when 'APPARRAYFREEZE' then ['FreezeArray',nil,{'writes'=>['current.Array.frozen']}]
      when 'APPARRAYCLEAR' then ['ClearArray',nil,{'writes'=>['current.Array.length','current.Array.element']}]
      when 'APPARRAYFROZEN' then ['ReadFrozenArray',nil,{'reads'=>['current.Array.frozen']}]
      when 'APPNAMEIS','APPNAMEGUARD' then ['SymbolNameGuard',nil,{'traps'=>['UnexpectedMethodName']}]
      when 'APPSDEF' then ['DefineSingletonMethod','heap.header32',{'writes'=>['Instance.method'],'allocs'=>['internal.MethodEntry'],'traps'=>['InvalidReceiver','FrozenReceiver','OOM']}]
      when 'APPMETHODIS','APPMETHODGUARD' then ['MethodStateGuard',nil,{'reads'=>['Instance.method'],'traps'=>['InvalidReceiver','UnexpectedMethod']}]
      when 'APPNOBLOCK' then ['NoBlockError','string.copy',{'allocs'=>['LocalJumpError','String'],'raises'=>['LocalJumpError'],'control_exits'=>['RAISE'],'traps'=>['OOM']}]
      when 'APPBLOCKGIVEN' then ['BlockGiven',nil,{}]
      when 'PROCAPIERROR' then ['ProcApiError',nil,{'raises'=>['ArgumentError'],'control_exits'=>['RAISE']}]
      when 'PROCCOPY' then ['CopyCurriedProc',nil,{'allocs'=>['Proc'],'traps'=>['OOM']}]
      when 'PROCCURRYLIMIT' then ['CheckCurriedArity',nil,{}]
      when 'APPCLASSIS','APPCLASSGUARD' then ['ClassGuard',nil,{'traps'=>['InvalidReceiver','UnexpectedClass']}]
      when 'APPDUCKCALL' then ['CallFinitePureInteger',nil,{'reads'=>['Instance.ivar'],'traps'=>['invalid-receiver','TypeMismatch','IntegerOverflow']} ]
      when 'APPUNPACKINTEGER' then ['UnpackInteger',nil,{'reads'=>['fresh.String.bytes']}]
      when 'APPCODECBINARY' then ['CodecBinaryCopy','string.web_data',{'allocs'=>['String'],'reads'=>['String.bytes'],'traps'=>['OOM']}]
      when 'APPCODECSLICE' then ['CodecSlice','string.copy',{'allocs'=>['String'],'reads'=>['String.bytes'],'traps'=>['OOM']}]
      when 'APPCODECBYTE' then ['CodecByte',nil,{'reads'=>['String.bytes']}]
      when 'APPBASE64' then ['Base64Encode','string.copy',{'allocs'=>['String'],'traps'=>['OOM']}]
      when 'APPPACKFLOAT' then ['PackFloat','string.copy',{'allocs'=>['String'],'traps'=>['OOM']}]
      when 'APPUNPACKFLOAT' then ['UnpackFloat',nil,{'allocs'=>['Float'],'traps'=>['OOM']}]
      when 'APPPACKINTEGER' then ['PackInteger','string.copy',{'allocs'=>['String'],'traps'=>['OOM']}]
      when 'APPTOSTRING' then ['ToString','string.copy',{'allocs'=>['String'],'traps'=>['OOM']}]
      when 'INSTANCEGETIV' then ['ReadField',nil,{'reads'=>['Instance.ivar']}]
      when 'INSTANCESETIV' then ['WriteField',nil,{'writes'=>['Instance.ivar']}]
      when 'APPGETIDX' then ['ReadIndex',nil,{'reads'=>['current.Collection.element']}]
      when 'APPSETIDX','APPPUSH' then ['WriteIndex',nil,{'writes'=>['current.Collection.element'],'allocs'=>['arena.Collection.payload']}]
      when 'LOADGRAPHVALUE' then ['ReadSavedValue',nil,{'reads'=>['snapshot.graph.Value']}]
      when 'LOADGRAPHREF' then ['ReadSavedValue',nil,{'reads'=>['snapshot.graph.Value']}]
      when 'LOADSYM' then ['InternedSymbol',nil,{}]
      when 'GETIV' then ['ReadField', nil, { 'reads' => ['App.ivar'] }]
      when 'SETIV' then ['WriteField', nil, { 'writes' => ['App.ivar'] }]
      when 'GETIDX','GETIDX0'
        return ['ReadHostEnv', 'index.get', { 'reads' => ['Host.env'] }] if receiver_kind == :env_hash
      when 'JMPNIL' then ['BranchNil', nil, {}]
      when 'NOT' then ['BooleanNot', 'control.truthy', {}]
      when 'JMPIF', 'JMPNOT' then ['BranchTruthiness', 'control.truthy', {}]
      when 'SEND', 'SEND0', 'SSEND', 'SSEND0'
        case target
        when '$host_read' then ['HostCall', 'host.read', { 'host_calls' => ['Host.read'], 'may_suspend' => true, 'raises' => ['HostError'] }]
        when '$index_get' then ['ReadIndex', 'index.get', { 'reads' => [receiver_kind.to_s] }]
        else
          return ['CallStatic', nil, { 'calls' => [target] }] if target&.start_with?('$App_')
        end
      when 'SSENDB', 'BLKCALL'
        return ['CallStatic', nil, { 'calls' => [target] }] if target&.start_with?('$App_') || target&.start_with?('$dispatch_literal_')
      when 'RETURN', 'RETSELF', 'RETNIL', 'RETTRUE', 'RETFALSE' then ['Return', nil, { 'control_exits' => ['NORMAL'] }]
      when 'JMP','JMPUW' then ['Jump', nil, {}]
      end
    end

    def analyze_union(record, blocks, param_type: nil, param_types: nil, force: false, return_types: nil, heap_read_overrides: {}, allow_cyclic: false, stop_pc: nil, discovery: false, include_ensure: true, phase: :finalized)
      raise Unsupported,'type routing cannot omit ensure edges' unless include_ensure
      allow_cyclic=true if general_control?(record)
      block_slice = @block_function_ids.include?(record.fetch('id')) || (@block_activation && [@block_activation['caller_irep'],@block_activation['callee_irep']].include?(record.fetch('id')))
      return nil unless force || block_slice || record.fetch('symbols').include?('is_a?') || instructions(record).any? { |ins| ins['op'] == 'ADDI' }
      insns = instructions(record); positions = insns.map { |i| i.fetch('pc') }
      successors=cfg_successors(record,blocks,include_ensure:include_ensure,phase: phase);backedges=[]
      control_flow=reachable_outcome_blocks(record,blocks,insns,phase: phase)
      successors.each{|start,edges|edges.each{|dest|backedges<<[start,dest] if dest<=start}}
      return nil if backedges.any? && !record.fetch('symbols').include?('is_a?') && !allow_cyclic && !@block_profiles
      seed = param_type || TypeSet.new([:env_hash])
      entry={0=>[TypeSet.new([:self]),'arg:self']}
      (param_types || [seed]).each_with_index{|type,index|entry[index+1]=[type,"arg:param#{index+1}"]}
      instance_type_entry(record,entry)
      capture_entry=capture_type_entry(record,entry,phase)
      entry_name=@methods.key(record['id'])&.sub('App#','App_') || "App_block_#{record['id']}"
      @slots.each_with_index{|slot,index|entry[-index-1]=[(@capture_input_ivars&.dig(-index-1,0) || @control_ivar_entries&.dig(entry_name,slot) || TypeSet.new([saved_kind(@app['ivars'][slot])])),"ivar-entry:#{slot}"]} if @block_profiles
      inputs={blocks.first[0]=>entry}
      outputs={}; facts={}; capture_lane_states={}; refinements=[]; joins=[]; queue=[blocks.first[0]]; updates=0; limit=[blocks.length*64,64].max
      type_algebra=type_outcome_algebra;entry_source=control_flow.fetch('entry_source')
        type_inputs={entry_source=>control_flow.fetch('outcome_inputs').fetch(entry_source).with(state: {pc: entry_source[0],facts: entry,**capture_entry})}
      type_outputs={};type_exits={};exit_values=[];queue=[entry_source]
      until queue.empty?
        source=queue.shift;start=source[0]
        list=blocks.find{|b|b[0]==start}[1]
        input_outcome=type_algebra.snapshot(type_inputs.fetch(source))
        state=input_outcome.state[:facts].transform_values(&:dup);predicates={};literals={}
        capture_state=capture_type_snapshot(input_outcome.state)
        capture_source_enter(source)
        suspended = false
        list.each_with_index do |ins,ix|
          break if stop_pc && ins['pc'] > stop_pc
          current_facts=state.transform_values{|ts,vid|[ts,vid]}
          if ins['op']=='APPSETIDX' && (data=ins['collection_operation']) && data['kind']=='Hash.entry' && data['key_register']
            atoms=state[data['key_register']]&.first&.atoms || [:unknown]
            ins['keyword_key_atoms']=((ins['keyword_key_atoms'] || [])+atoms.map(&:to_s)).uniq
          end
          facts[ins['pc']]=facts.key?(ins['pc']) ? join_register_facts(facts[ins['pc']],current_facts,ins['pc']) : current_facts
          resolve_scalar_send!(record,ins,state)
          op=ins['op'];a,b,c=ins['args'];old=state[a]
          literals.delete(a)
          handled=capture_type_before(record,ins,state,capture_state,phase,last: ins==list.last)
          unless handled
          case op
          when 'APPGETIDX'
            type=app_collection_type_read(ins,state,heap_read_overrides)
            state[a]=[TypeSet.new(type.split('|')),"collection-read:#{ins['pc']}"]
          when 'APPSETIDX','APPPUSH'
            app_collection_type_write!(ins,state)
          when 'SUPER','ARGARY'
            raise Unsupported,"IREP #{record['id']} PC #{ins['pc']} #{op}: superclass call frame lowering is unavailable"
          when 'LOADSELF' then state[a]=state.fetch(0)
          when 'LOADL' then state[a]=[TypeSet.new([record.fetch('pool')[b].key?('float_bits') ? :float : :integer]),"number-pool:#{ins['pc']}"]
          when 'APPFLOATTOINT' then state[a]=[TypeSet.new([:integer]),"float-size:#{ins['pc']}"]
          when 'MOVE' then state[a]=state.fetch(b); literals[a]=literals[b] if literals.key?(b)
          when 'BLOCK' then state[a]=[TypeSet.new([:block]),"block:#{record['id']}:#{ins['pc']}"]
          when 'SSENDB'
            profile=site_profile(record['id'],ins['pc']);raise Unsupported,"IREP #{record['id']} PC #{ins['pc']} SSENDB: dynamic &value to_proc conversion lacks a finite target" unless profile;summary=@method_summaries[profile['callee']]
            record_control_ivar_entry(profile['callee'],state,record['id'],ins['pc']) if @block_profiles
            normal=normal_outcome_if_present!(summary,irep:record['id'],pc:ins['pc'])
            state[a]=[TypeSet.new(normal.fetch('return_type').split('|')),"call-result:#{profile['callee']}:#{ins['pc']}"] if normal
            @slots.each_with_index{|slot,index|state[-index-1]=[TypeSet.new(normal['ivar_facts'][slot].split('|')),"call-ivar:#{ins['pc']}:#{slot}"] if normal && normal['ivar_facts'].key?(slot)} if @block_profiles
          when 'BLKPUSH' then state[a]=[TypeSet.new([:block]),"accepted-block:#{record['id']}:#{ins['pc']}"]
          when 'BLKCALL'
            block_name="App_block_#{@block_activation.fetch('block_irep')}"
            summary=@method_summaries[block_name]
            @block_profiles.select{|p|p['callee_irep']==record['id']}.each{|p|record_control_ivar_entry("App_block_#{p['block_irep']}",state,record['id'],ins['pc'])} if @block_profiles
            normal=yield_outcomes!(record,pc:ins['pc'])['NORMAL']
            state[a]=[TypeSet.new(normal.fetch('return_type').split('|')),"block-result:#{block_name}:#{ins['pc']}"] if normal
            @slots.each_with_index{|slot,index|state[-index-1]=[TypeSet.new(normal['ivar_facts'][slot].split('|')),"yield-ivar:#{ins['pc']}:#{slot}"] if normal && normal['ivar_facts'].key?(slot)} if @block_profiles
          when 'INSTANCEGETIV'
            key=ins.fetch('instance_ivar').fetch('type_key')
            state[a]=state.fetch(key){[TypeSet.new([:unknown]),"instance-uncomputed:#{key}"]}
            state[a]=[TypeSet.new(heap_read_overrides[ins['pc']].split('|')),"instance-read:#{ins['pc']}"] if heap_read_overrides[ins['pc']]
          when 'INSTANCESETIV'
            state[ins.fetch('instance_ivar').fetch('type_key')]=state.fetch(a)
          when 'KARG'
            app_keyword_consumed_types!(record,ins,state)
            state[a]=[@app_keyword_types[record['id']].fetch(symbol(record,b),TypeSet.new([:unknown])),"keyword:#{ins['pc']}"]
          when 'KEY_P' then state[a]=[TypeSet.new([:bool]),"keyword-presence:#{ins['pc']}"]
          when 'APPNAMEIS' then state[a]=[TypeSet.new([:bool]),"name-test:#{ins['pc']}"]
          when 'APPNAMEGUARD' then nil
          when 'APPSDEF' then state[a]=[TypeSet.new([:symbol]),"singleton-name:#{ins['pc']}"]
          when 'APPMETHODIS' then state[a]=[TypeSet.new([:bool]),"method-test:#{ins['pc']}"]
          when 'APPMETHODGUARD' then nil
          when 'APPNOBLOCK' then state[a]=[TypeSet.new([:local_jump_error]),"no-block:#{ins['pc']}"]
          when 'PROCAPIERROR' then state[a]=[TypeSet.new([:argument_error]),"proc-api-error:#{ins['pc']}"]
          when 'PROCCURRYLIMIT' then nil
          when 'PROCCOPY' then state[a]=[TypeSet.new([:unknown]),"curried-copy:#{ins['pc']}"]
          when 'APPBLOCKGIVEN' then state[a]=[TypeSet.new([:bool]),"block-given:#{ins['pc']}"]
          when 'APPSPLATERROR' then state[a]=[TypeSet.new([:type_error]),"splat-error:#{ins['pc']}"]
          when 'APPCLASSIS' then state[a]=[TypeSet.new([:bool]),"class-test:#{ins['pc']}"]
          when 'APPCLASSGUARD' then nil
          when 'APPDUCKCALL' then state[a]=[TypeSet.new([:integer]),"duck-result:#{ins['pc']}"]
          when 'APPUNPACKINTEGER' then state[a]=[TypeSet.new([:integer]),"unpack-integer:#{ins['pc']}"]
          when 'APPCODECBINARY' then state[a]=[TypeSet.new([:string]),"codec-binary:#{ins['pc']}"]
          when 'APPCODECSLICE' then state[a]=[TypeSet.new([:string]),"codec-slice:#{ins['pc']}"]
          when 'APPCODECBYTE' then state[a]=[TypeSet.new([:integer]),"codec-byte:#{ins['pc']}"]
          when 'APPBASE64' then state[a]=[TypeSet.new([ins['base64_mode']=='end' ? :integer : :string]),"base64:#{ins['pc']}"]
          when 'APPPACKFLOAT' then state[a]=[TypeSet.new([:string]),"pack-float:#{ins['pc']}"]
          when 'APPUNPACKFLOAT' then state[a]=[TypeSet.new([:float]),"unpack-float:#{ins['pc']}"]
          when 'APPPACKINTEGER' then state[a]=[TypeSet.new([:string]),"pack-integer:#{ins['pc']}"]
          when 'APPTOSTRING' then state[a]=[TypeSet.new([:string]),"to-string:#{ins['pc']}"]
          when 'KEYEND' then nil
          when 'EXCEPT'
            state[a]=[general_control?(record) ? general_exception_types(record,ins,input_outcome) : (input_outcome.value_types || TypeSet.new([:runtime_error])),"exception:#{ins['pc']}"]
          when 'RESCUE' then state[b]=[TypeSet.new([:bool]),"rescue:#{ins['pc']}"]
          when 'LOADGRAPHVALUE' then state[a]=[TypeSet.new([saved_kind(@graph_values.fetch(b))]),"graph-value:#{b}"]
          when 'LOADGRAPHREF' then state[a]=[TypeSet.new([saved_kind({'ref'=>b})]),"graph-ref:#{b}"]
          when 'LOADSYM' then state[a]=[TypeSet.new([:symbol]),"symbol:#{symbol(record,b)}"]; literals[a]=[:symbol,graph_symbol_id(symbol(record,b))]
          when 'STRING' then state[a]=[TypeSet.new([:string]),"def:#{ins['pc']}:r#{a}"]; literals[a]=[:string,[pool(record,b)].pack('H*')]
          when 'LOADI__1' then state[a]=[TypeSet.new([:integer]),"def:#{ins['pc']}:r#{a}"]; literals[a]=[:integer,-1]
          when /\ALOADI_([0-7])\z/ then state[a]=[TypeSet.new([:integer]),"def:#{ins['pc']}:r#{a}"]; literals[a]=[:integer,Regexp.last_match(1).to_i]
          when 'LOADI8' then state[a]=[TypeSet.new([:integer]),"def:#{ins['pc']}:r#{a}"]; literals[a]=[:integer,b]
          when 'LOADINEG' then state[a]=[TypeSet.new([:integer]),"def:#{ins['pc']}:r#{a}"]; literals[a]=[:integer,-b]
          when 'LOADI16' then state[a]=[TypeSet.new([:integer]),"def:#{ins['pc']}:r#{a}"]; literals[a]=[:integer,(b>=32768 ? b-65536 : b)]
          when 'LOADI32' then state[a]=[TypeSet.new([:integer]),"def:#{ins['pc']}:r#{a}"]; n=(b<<16)|c; literals[a]=[:integer,(n>=2**31 ? n-2**32 : n)]
          when 'LOADNIL' then state[a]=[TypeSet.new([:nil]),"def:#{ins['pc']}:r#{a}"]
          when 'LOADTRUE','LOADFALSE','NOT' then state[a]=[TypeSet.new([:bool]),"def:#{ins['pc']}:r#{a}"]
          when 'GETIDX','GETIDX0'
            if (override=heap_read_overrides[ins['pc']])
              state[a]=[TypeSet.new(override.split('|')),"def:#{ins['pc']}:r#{a}"]
              next
            end
            operands=index_read_operands(ins)
            source_fact=state[operands.fetch(:receiver)]
            receiver=source_fact&.first&.one? ? source_fact.first.atoms.first : nil
            result=:string
            if !receiver && source_fact && !source_fact.first.atoms.empty? && source_fact.first.atoms.all?{|kind|saved_array_kind?(kind)}
              index=operands.key?(:key_constant) ? operands.fetch(:key_constant) : literals[operands.fetch(:key_register)]&.last
              if index.is_a?(Integer)
                result=TypeSet.new(source_fact.first.atoms.map{|kind|saved_array_value_type(kind,index)})
              end
            elsif !receiver && source_fact && !source_fact.first.atoms.empty? && source_fact.first.atoms.all?{|kind|saved_hash_kind?(kind)}
              key=@snapshot['schema_version']==4 ? graph_request_selector(record,a+1,ins['pc']) : literals[a+1]&.last
              result=TypeSet.new(source_fact.first.atoms.map{|kind|saved_hash_value_type(kind,key)})
            elsif receiver==:string_array
              result=TypeSet.new([:string,:nil])
            elsif receiver==:env_hash
              key=operands.key?(:key_register) ? literals[operands.fetch(:key_register)]&.last : nil
              result=TypeSet.new(RackEnvTypes.lookup(key))
            elsif saved_array_kind?(receiver)
              index=operands.key?(:key_constant) ? operands.fetch(:key_constant) : literals[operands.fetch(:key_register)]&.last
              if index.is_a?(Integer)
                result=saved_array_kind?(receiver) && saved_object_ids(receiver).length>1 ? saved_array_candidate_value_type(receiver,index) : saved_array_value_type(receiver,index)
              else
                candidates=saved_object_for(receiver).fetch('elements').map{|value|saved_kind(value)}
                result=join_saved_candidate_kinds(candidates)
              end
            elsif saved_hash_kind?(receiver)
              key=@snapshot['schema_version']==4 ? graph_request_selector(record,a+1,ins['pc']) : literals[a+1]&.last
              if @snapshot['schema_version']==4 || key.is_a?(String)
                result=saved_hash_value_type(receiver,key)
              else
                candidates=saved_object_ids(receiver).flat_map{|object_id|@object_by_id.fetch(object_id).fetch('entries').map{|_key,value|saved_kind(value)}}
                result=join_saved_candidate_kinds(candidates)
              end
            end
            state[a]=[result.is_a?(TypeSet) ? result : TypeSet.new([result]),"def:#{ins['pc']}:r#{a}"]
          when 'GETGV'
            name=symbol(record,b)
            # Missing globals are Ruby nil until written. Reached writes are
            # joined by the interprocedural global fixed point.
            state[a]=[@global_type_facts.fetch(name, TypeSet.new([@global_tracking_active ? :nil : :unknown])),"global-read:#{name}:#{ins['pc']}:r#{a}"]
          when 'GETIV'
            ivar = symbol(record,b)
            saved = @app.fetch('ivars').fetch(ivar)
            state[a]=@block_profiles && state[-@slots.index(ivar)-1] ? state[-@slots.index(ivar)-1] : [TypeSet.new([saved_kind(saved)]),"def:#{ins['pc']}:r#{a}"]
          when 'SETIV'
            state[-@slots.index(symbol(record,b))-1]=state.fetch(a) if @block_profiles
          when 'LT','LE','GT','GE'
            kind=old&.first&.one? ? old.first.atoms.first : nil
            contract=kind&&Components.resolve_core_opcode(kind,op)
            raise Unsupported,"IREP #{record['id']} PC #{ins['pc']} LT requires refined Integer, got #{old&.first || :unknown}; core contract unavailable" unless contract
            state[a]=[TypeSet.new([contract ? contract[:result] : :unknown]),"def:#{ins['pc']}:r#{a}"]
          when 'EQ'
            kind=old&.first
            contract=kind&&Components.resolve_core_opcode(kind,op)
            state[a]=[TypeSet.new([native_array_equality_types?(kind,state[a+1]&.first) ? :bool : (contract ? contract[:result] : :unknown)]),"def:#{ins['pc']}:r#{a}"]
          when 'GETCONST'
            constant = symbol(record,b)
            atom = @snapshot.fetch('scalar_constants',{}).key?(constant) ? scalar_constant_type(constant) : constant == 'Integer' ? :builtin_integer_class : (constant == 'Host' ? :host : :unknown)
            state[a]=[TypeSet.new([atom]),"def:#{ins['pc']}:r#{a}"]
          when 'SEND', 'SSEND', 'SEND0', 'SSEND0'
            instance_type_call(record,ins,state)
            analysis_kind = old&.first
            record_control_ivar_entry("App_#{symbol(record,b)}",state,record['id'],ins['pc']) if @block_profiles && %w[SSEND SSEND0].include?(op) && @methods.key?("App##{symbol(record,b)}")
            analysis_argc = %w[SEND0 SSEND0].include?(op) ? 0 : c
            if discovery && symbol(record,b)=='is_a?' && analysis_kind&.atoms==[:unknown]
              analysis_kind=TypeSet.new([:integer,:string]);state[a]=[analysis_kind,old.last];old=state[a]
            end
            contract = analysis_kind && Components.resolve_core(analysis_kind, symbol(record,b), analysis_argc)
            if contract && contract[:semantic_op] == 'CheckNil'
              boolvid="def:#{ins['pc']}:r#{a}";predicates[boolvid]={tested:old,kind: :nil,pc:ins['pc'],contract:contract[:id]};state[a]=[TypeSet.new([:bool]),boolvid]
            elsif contract && contract[:semantic_op] == 'CheckType'
              raise Unsupported,"IREP #{record['id']} PC #{ins['pc']} core contract #{contract[:id]} requires builtin Integer class token" unless state[a+1]&.first&.atoms==[:builtin_integer_class]
              boolvid="def:#{ins['pc']}:r#{a}";predicates[boolvid]={tested:old,pc:ins['pc'],contract:contract[:id]};state[a]=[TypeSet.new([:bool]),boolvid]
              nxt=list[ix+1];raise Unsupported,"IREP #{record['id']} PC #{ins['pc']} is_a? predicate must feed immediate branch (core contract #{contract[:id]})" unless nxt&&%w[JMPIF JMPNOT].include?(nxt['op'])&&nxt['args'][0]==a
            elsif contract
              state[a]=[TypeSet.new([contract[:result]]),"def:#{ins['pc']}:r#{a}"]
            elsif symbol(record,b)=='[]' && analysis_kind&.atoms==[:env_hash] && analysis_argc==1
              state[a]=[TypeSet.new(RackEnvTypes.lookup(literals[a+1]&.last)),"def:#{ins['pc']}:r#{a}"]
            elsif symbol(record,b)=='is_a?'
              raise Unsupported,"IREP #{record['id']} PC #{ins['pc']} is_a?: core contract unavailable for #{old&.first || :unknown}"
            elsif return_types && (type_call=static_type_call(record,ins)) && !@heap_param_types.key?(type_call[:target])
              rt=return_types[type_call[:target]]
              unless rt
                summary=@method_summaries["App_#{symbol(record,b)}"]
                if @instance_stateful && summary && normal_outcome_if_present!(summary,irep:record['id'],pc:ins['pc']).nil?
                  # This block ends at the proven non-NORMAL call. The shared
                  # graph selects RAISE/handler successors; no return is invented.
                  break
                end
                suspended=true
                break
              end
              instance_type_apply(record,ins,state,'NORMAL')
              state[a]=[ins['app_new_site'] ? TypeSet.new([:instance]) : rt,"def:#{ins['pc']}:r#{a}"]
            elsif (summary=@method_summaries["App_#{symbol(record,b)}"])
              normal=normal_outcome_if_present!(summary,irep:record['id'],pc:ins['pc'])
              if normal
                instance_type_apply(record,ins,state,'NORMAL')
                rt=TypeSet.new(normal.fetch('return_type').split('|')); state[a]=[ins['app_new_site'] ? TypeSet.new([:instance]) : rt,"def:#{ins['pc']}:r#{a}"]
              end
            elsif symbol(record,b) == 'read' && old&.first&.atoms == [:host]
              state[a]=[TypeSet.new([:string]),"def:#{ins['pc']}:r#{a}"]
            elsif symbol(record,b) == '+' && old&.first&.atoms == [:string]
              state[a]=[TypeSet.new([:string]),"def:#{ins['pc']}:r#{a}"]
            elsif symbol(record,b) == '__to_str' && analysis_argc == 0 && analysis_kind&.atoms == [:string] && record['aot_codec_method'].to_s.start_with?('App#__chiburu_internal_base64_')
              state[a]=[TypeSet.new([:string]),"def:#{ins['pc']}:r#{a}"]
            elsif symbol(record,b) == 'getbyte' && analysis_argc == 1 && analysis_kind&.atoms == [:string] && record['aot_codec_method'].to_s.start_with?('App#__chiburu_internal_base64_')
              state[a]=[TypeSet.new([:integer]),"def:#{ins['pc']}:r#{a}"]
            elsif symbol(record,b) == 'length'
              state[a]=[TypeSet.new([:integer]),"def:#{ins['pc']}:r#{a}"]
            elsif op == 'SSEND'
              atom = discovery && @methods.key?("App##{symbol(record,b)}") ? TypeSet.new([:integer,:string]) : TypeSet.new([:unknown])
              state[a]=[atom,"def:#{ins['pc']}:r#{a}"]
            end
          when 'ADDI','ADDILV','SUBI','SUBILV'
            kind=old&.first&.one? ? old.first.atoms.first : nil
            contract=kind&&Components.resolve_core_opcode(kind,op)
            if !contract && !(@global_type_iteration && phase==:provisional)
              raise Unsupported,"IREP #{record['id']} PC #{ins['pc']} #{op} requires refined Integer, got #{old&.first || :unknown}; core contract unavailable"
            end
            state[a]=[TypeSet.new([contract ? contract[:result] : :unknown]),"def:#{ins['pc']}:r#{a}"]
          when 'ADD','STRCAT','SUB','MUL','DIV'
            kind=old&.first&.one? ? old.first.atoms.first : nil
            contract=kind&&Components.resolve_core_opcode(kind,op)
            state[a]=[TypeSet.new([contract ? contract[:result] : :unknown]),"def:#{ins['pc']}:r#{a}"]
          when 'HASH' then state[a]=[TypeSet.new([ins['app_collection_site'] ? app_collection_creation_type(ins) : :hash]),"def:#{ins['pc']}:r#{a}"]
          when 'ARRAY', 'ARRAY2','APPNEWCOLLECTION' then state[a]=[TypeSet.new([ins['app_collection_site'] ? app_collection_creation_type(ins) : :array]),"def:#{ins['pc']}:r#{a}"]
          end
          end
          app_collection_created_types!(record,ins,current_facts,state) if @app_collection_profile
          capture_type_after(record,ins,state,capture_state,literals)
          capture_lane_states[[ins['pc'],source[1]]]=capture_type_snapshot(capture_state) if capture_enabled?
        end
        next if suspended
        body=input_outcome.with(state: {pc: start,facts: state,**capture_state,**control_type_snapshot(input_outcome.state)})
        next if type_outputs[source]==body
        type_outputs[source]=type_algebra.snapshot(body)
        outputs=projected_type_inputs(type_outputs)
        updates+=1;raise Unsupported,"IREP #{record['id']} PC #{start}: union worklist convergence limit #{limit} exceeded" if updates>limit
        last=list.last
        transfers=control_flow.fetch('outcome_transitions').fetch(source,[]).select{|transfer|transfer[:domain_visible]!=false && successors[start].include?(transfer[:destination][0])}
        transfers.each do |transfer|
          dest=transfer[:destination][0]
          edge=state.transform_values(&:dup); reachable=true
          capture_edge=capture_type_snapshot(body.state).merge(control_type_snapshot(body.state))
          # The type pass projects pending contexts, but joins only the
            # payloads of events that actually selected this destination.
            kinds=[transfer.fetch(:source_outcome)]
            available=selected_control_payloads(record,last,transfer.fetch(:source_outcome),target: transfer[:source_target],phase: phase)
            payloads=available.equal?(UNCOMPUTED_SUMMARY) ? nil : available
            instance_type_apply(record,last,edge,transfer.fetch(:source_outcome))
            reachable=capture_type_edge(record,last,transfer,edge,capture_edge,payloads,phase)
            @slots.each_with_index do |slot,index|
              types=payloads&.filter_map{|payload|payload.fetch('ivar_facts',{})[slot] && TypeSet.new(payload.fetch('ivar_facts')[slot].split('|'))}&.reduce{|a,b|a.union(b)}
              edge[-index-1]=[types,"control-edge-ivar:#{last['pc']}:#{slot}"] if types
            end
          reachable=false if refine_nil_edge!(last,transfer[:predicate_nil],edge,capture_edge)==false
          truth=transfer[:predicate_truth]
          reachable=false if capture_truth_refine(last,truth,edge,capture_edge)==false
          if !truth.nil? && (pred=predicates[edge[last['args'][0]]&.last])
             tested_ts,tested_vid=pred[:tested]
            edge.each do |r,(ts,vid)|
              next unless vid==tested_vid;narrowed=ts.refine({kind: pred.fetch(:kind,:integer)},truth)
              if narrowed.atoms.empty? then reachable=false; break end
              refinements<<{'branch_pc'=>last['pc'],'predicate_pc'=>pred[:pc],'value_id'=>vid,'register'=>r,'edge'=>truth ? 'true':'false','before'=>ts.to_s,'after'=>narrowed.to_s};edge[r]=[narrowed,vid]
            end
          end
          next unless reachable
          capture_type_refine(record,state,edge,capture_edge)
          previous_facts=type_inputs[transfer.fetch(:destination)]&.state&.fetch(:facts)
          edge.each do |register,(types,value_id)|
            prior=previous_facts && previous_facts[register]
            next unless prior && prior.first!=types
            joined_types=prior.first.union(types)
            joined_id=prior.last==value_id ? value_id : "phi:#{dest}:r#{register}"
            joins<<{'block'=>dest,'register'=>register,'type'=>joined_types.to_s,'value_id'=>joined_id}
          end
            destination=transfer.fetch(:destination)
            value_types=control_transfer_value_types(record,last,input_outcome,state,transfer,phase: phase,domain:capture_edge)
            outcome=transfer.fetch(:outcome).with(state: {pc: dest,facts: edge,**capture_edge},value_types: value_types)
            previous=type_inputs[destination]
            joined=previous ? type_algebra.join_payload(previous,outcome) : type_algebra.snapshot(outcome)
            if previous!=joined
              type_inputs[destination]=joined;inputs=projected_type_inputs(type_inputs)
              queue<<destination unless queue.include?(destination)
            end

        end
      end
      control_flow.fetch('outcome_exits').each do |source,exits|
          next unless type_outputs.key?(source)
          last=blocks.find{|block|block[0]==source[0]}[1].last
          capture_source_enter(source)
          type_exits[source]=exits.map do |exit|
            types=control_transfer_value_types(record,last,type_inputs.fetch(source),type_outputs.fetch(source).state[:facts],exit,phase: phase,domain:type_outputs.fetch(source).state)
            exit_state=capture_exit_state(record,last,source,type_outputs.fetch(source).state,exit,phase)
            next unless exit_state
            outcome=exit.fetch(:outcome).with(state: exit_state,value_types: types)
            exit_values<<exit.merge(source: source,control_outcome: exit.fetch(:outcome),pc: last['pc'],outcome: outcome)
            outcome
          end.compact
        end
      encode=lambda{|h|h.transform_keys(&:to_s).transform_values{|st|st.transform_keys(&:to_s).transform_values{|ts,v|{'type'=>ts.to_s,'value_id'=>v}}}}
      {phase: phase,facts:facts,outcomes: type_exits&.values&.flatten,exit_values: exit_values,capture_sources:type_outputs.keys,capture_lane_states: capture_lane_states,capture_reads:capture_collected_reads(record),manifest:{'joins'=>joins.uniq,'edge_refinements'=>refinements.uniq,'block_inputs'=>encode.call(inputs),'block_outputs'=>encode.call(outputs),'backedges'=>backedges,'updates'=>updates,'limit'=>limit}}
    end

    def blocks_for(record, split_returns: false, phase: :finalized)
      insns=instructions(record);positions=insns.map{|i|i.fetch('pc')};leaders=[positions.first]
      leaders.concat(proc_entry_destinations(record)) if proc_function?(record['id'])
      split_outcomes=@app_positional_error_requested || app_keyword_method?(record['id']) || split_returns || saved_closure_profile? || (@block_activation && [@block_activation['caller_irep'],@block_activation['callee_irep'],@block_activation['block_irep']].include?(record['id'])) || record.fetch('symbols').include?('raise')||insns.any?{|ins|guest_raise_call?(record,ins)||host_read_site?(record,ins)||arithmetic_division_site?(record,ins)||hash_missing_key_site?(record,ins)}||ensure_slice?(record)
      record.fetch('catch_handlers',[]).each{|handler|target=catch_field(handler,'target');leaders<<target if positions.include?(target)}
      insns.each_with_index do |ins,i|
        if split_outcomes && ((general_control?(record) && ins['op']=='EXCEPT') || %w[RETURN RETURN_BLK RETSELF RETNIL RETTRUE RETFALSE RAISEIF BREAK].include?(ins['op']) || raise_transfer_site?(record,ins) || accepted_break_call?(record,ins))
          next_pc=insns[i+1]&.fetch('pc');leaders<<next_pc if next_pc
        end
        next unless %w[JMP JMPUW JMPIF JMPNOT JMPNIL].include?(ins['op']); npc=insns[i+1]&.fetch('pc')||record.fetch('ilen');target=jump_target(ins,npc)
        leaders<<target;leaders<<npc if positions.include?(npc)
      end
      ordered=leaders.uniq.sort
      blocks=partition_instruction_blocks(record,ordered)
      reachable_raise_blocks(record,blocks,insns,phase: phase)
    end

    def partition_instruction_blocks(record,leaders)
      ordered=leaders.uniq.sort;insns=instructions(record)
      ordered.each_with_index.map{|start,i|finish=ordered[i+1]||record.fetch('ilen');[start,insns.select{|ins|ins['pc']>=start&&ins['pc']<finish},finish]}
    end

    def reachable_raise_blocks(record,blocks,insns,phase: :finalized)
      return blocks unless record.fetch('symbols').include?('raise')||insns.any?{|ins|guest_raise_call?(record,ins)||host_read_site?(record,ins)||arithmetic_division_site?(record,ins)||hash_missing_key_site?(record,ins)}
      graph=shared_control_graph(record,blocks,insns,phase: phase)
      reached=Set.new;queue=[graph.fetch('entry_source')]
      until queue.empty?
        source=queue.shift;next if reached.include?(source)
        reached<<source
        queue.concat(graph.fetch('outcome_transitions').fetch(source,[]).filter_map{|edge|edge[:destination] unless edge[:domain_visible]==false})
      end
      pcs=reached.map(&:first).to_set
      blocks.select{|start,_list,_|pcs.include?(start)}
    end

    def snapshot_heap_facts
      facts={}
      @objects.each do |object|
        case object['kind']
        when 'Array'
          object.fetch('elements').each_with_index do |value,index|
            facts[['Array.slot',object['id'],index]]=heap_fact_for_snapshot_value(value)
          end
        when 'Instance'
          if @instance_stateful && @instance_layouts.key?(object['id'])
            @instance_layouts.fetch(object['id']).fetch('slots').each{|slot|facts[['Instance.ivar',object['id'],slot]]=heap_fact_for_snapshot_value(object['ivars'][slot])}
          end
        when 'Hash'
          object.fetch('entries').each do |key,value|
            next unless @snapshot['schema_version']==4 || (key.is_a?(Hash) && key.key?('ref'))
            if @snapshot['schema_version']==4
              begin;selector=graph_key_selector(key);rescue Unsupported;next;end
            else
              stored=@object_by_id.fetch(key.fetch('ref'))
              next unless stored['kind']=='String'
              selector=[stored.fetch('bytes')].pack('H*')
            end
            facts[['Hash.entry',object['id'],selector]]=heap_fact_for_snapshot_value(value)
          end
        end
      end
      facts
    end

    def heap_fact_for_snapshot_value(value)
      kind=saved_kind(value); literal=[]; points=[]
      if value.is_a?(Hash)&&value.key?('ref')
        points=[value.fetch('ref')]
        object=@object_by_id.fetch(value.fetch('ref'))
        literal=[[object.fetch('bytes')].pack('H*')] if object['kind']=='String'
      elsif value.is_a?(String)||value.is_a?(Integer)||value==true||value==false||value.nil? then literal=[value]
      end
      HeapFact.new(type:kind.to_s,literals:literal,points_to:points,versions:[0])
    end

    def symbolic_alternatives_manifest(alternatives, guarded: false)
      alternatives.map do |alternative|
        result=if alternative['entry']
          {'entry'=>true}
        else
          {'source_pc'=>alternative.fetch('source_pc'),'type'=>alternative.fetch('fact').type,'literals'=>alternative.fetch('fact').literals}
        end
        chain=Array(alternative['via_chain']);result['via_chain']=chain unless chain.empty?
        conditions=Array(alternative['conditions']).uniq
        result['conditions']=conditions if guarded && !conditions.empty?
        result
      end.uniq
    end

    def assigned_heap_fact(record,ins,operation)
      reg=ins.fetch('args')[0]+(ins['op']=='INSTANCESETIV' ? 0 : (ins['op']=='APPPUSH' ? 1 : 2))
      definition,_=trace_move_def(instructions(record),reg,ins.fetch('pc'))
      literals=[]
      if definition
        a,b,_c=definition.fetch('args')
        literals=[[pool(record,b)].pack('H*')] if definition['op']=='STRING'
        literals=[b] if definition['op']=='LOADI8'
        literals=[Regexp.last_match(1).to_i] if definition['op']=~/\ALOADI_([0-7])\z/
      end
      points=operation.fetch('result_type')=='string' ? ['dynamic:string'] : []
      HeapFact.new(type:operation.fetch('result_type'),literals:literals,points_to:points,versions:["write:#{ins['pc']}"])
    end

    def analyze_abstract_heap(record,blocks,operations,name)
      initial=snapshot_heap_facts
      if @instance_stateful
        @instance_type_keys.each do |(oid,slot),type_key|
          next if name=='App_call'
          types=@instance_type_entries.dig(name,type_key,0)
          points=(@app_instance_profile && initial[['Instance.ivar',oid,slot]]) ? initial[['Instance.ivar',oid,slot]].points_to : []
          initial[['Instance.ivar',oid,slot]]=HeapFact.new(type: types ? types.to_s : 'unknown',literals: [],points_to: points,versions: [0])
        end
        @instance_heap_entries[name].each{|key,fact|initial[key]=fact}
      end
      @heap_entry_overrides[name].each do |(formal,kind,selector),fact|
        param_kind=reference_parameter_kinds(name).fetch(formal-1)
        saved_object_ids(param_kind).each do |oid|
          key=[kind,oid,selector]; initial.fetch(key)
          initial[key]=HeapFact.new(type:fact.type,literals:fact.literals.dup,points_to:fact.points_to.dup,versions:fact.versions.dup)
        end
      end
      by_pc=operations.to_h{|operation|[operation.fetch('pc'),operation]}
      ins_by_pc=instructions(record).to_h{|ins|[ins.fetch('pc'),ins]}
      successors=cfg_successors(record,blocks)
      entry_token={'entry'=>true}
      symbolic_initial=initial.keys.to_h{|key|[key,[entry_token]]}
      outputs={};symbolic_outputs={}
      raised_outputs={};raised_symbolic_outputs={}
      break_outputs={};break_symbolic_outputs={};break_exits=[];return_outputs={};return_symbolic_outputs={};return_exits=[]
      jump_outputs={};jump_symbolic_outputs={}
      reads={};read_facts={};read_lanes=Hash.new{|h,k|h[k]=Set.new};writes={};applied_calls=[];composed_formal_locations={};forwarded_view_reads=[];raise_exits=[];updates=0;limit=[blocks.length*128,128].max
      control_graph=reachable_outcome_blocks(record,blocks,instructions(record))
      heap_algebra=heap_outcome_algebra;entry=control_graph.fetch('entry_source')
      heap_inputs={entry=>control_graph.fetch('outcome_inputs').fetch(entry).with(state: {heap: initial,symbolic: symbolic_initial,**capture_heap_entry(record)})}
      heap_outputs={};normal_control_exits=[];queue=[entry]
      if capture_enabled?
        @capture_phase_heaps ||= {}
        @capture_phase_heaps[[record['id'],capture_analysis_context && capture_context_key(capture_analysis_context)]]={}
      end
      until queue.empty?
        source=queue.shift;start,key=source;lane=control_lane(key.kind)
        next unless capture_heap_source_reachable?(record,source)
        lane_outputs=lane==:normal ? outputs : (lane==:break ? break_outputs : (lane==:jump ? jump_outputs : (lane==:returned ? return_outputs : raised_outputs)))
        lane_symbolic_outputs=lane==:normal ? symbolic_outputs : (lane==:break ? break_symbolic_outputs : (lane==:jump ? jump_symbolic_outputs : (lane==:returned ? return_symbolic_outputs : raised_symbolic_outputs)))
        input_outcome=heap_algebra.snapshot(heap_inputs.fetch(source))
        state=input_outcome.state.fetch(:heap);symbolic=input_outcome.state.fetch(:symbolic)
        capture_heap=capture_type_snapshot(input_outcome.state)
        event_states={}
        blocks.find{|block|block[0]==start}[1].each do |ins|
          capture_before=capture_heap
          array_runtime_current_heap_sources!(ins,capture_before) if @app_collection_profile
          capture_heap=capture_heap_instruction(record,ins,source,capture_heap)
          operation=by_pc[ins['pc']]
          next unless operation
          app_collection_created!(record,ins,operation,state,symbolic,capture_before) if @app_collection_profile
          if ins['op']=='KARG'
            app_keyword_consumed_objects(record,ins).each do |oid|
              fact=state[['Hash.default',oid,'value']]
              forwarded_view_reads << {'object_id'=>oid,'kind'=>'Hash.default','selector'=>'value','type'=>fact&.type || '', 'source_pc'=>ins['pc']}
            end
            app_keyword_consumed_heap!(record,ins,state,symbolic)
          end
          if ins['array_runtime'] && (record['runtime_proc_entry'] || ins['array_runtime']['start']>0)
            array_runtime_active_heap_sources(ins['array_runtime'])['object_ids'].each do |oid|
              fact=state[['Array.slot',oid,'*']]
              forwarded_view_reads << {'object_id'=>oid,'kind'=>'Array.slot','selector'=>'*','type'=>fact&.type || '', 'source_pc'=>ins['pc']}
            end
          end
          if ins['hash_api'] && %w[dup clone].include?(ins['hash_api']['name'])
            Array(ins['hash_api']['object_ids']).each do |oid|
              state.keys.each do |key|
                next unless key[1]==oid && %w[Hash.entry Hash.default Hash.presence Hash.size].include?(key[0])
                next unless symbolic[key]&.any?{|alternative|alternative['entry']}
                fact=state[key]
                forwarded_view_reads << {'object_id'=>oid,'kind'=>key[0],'selector'=>key[2],'type'=>fact&.type || '', 'source_pc'=>ins['pc']}
              end
            end
          end
          if (runtime_source=ins['array_runtime_concat'] || ins['array_runtime'])
            array_runtime_active_heap_sources(runtime_source)['object_ids'].each do |oid|
              locations=[['Array.slot','*'],['Array.length','length']] + state.keys.select{|kind,source,selector|kind=='Array.slot' && source==oid && selector.is_a?(Integer)}.map{|kind,_source,selector|[kind,selector]}
              locations.uniq.each do |kind,selector|
                key=[kind,oid,selector]
                next unless symbolic[key]&.any?{|alternative|alternative['entry']}
                fact=state[key]
                forwarded_view_reads << {'object_id'=>oid,'kind'=>kind,'selector'=>selector,'type'=>fact&.type || '', 'source_pc'=>ins['pc']}
              end
            end
          end
          if ins['op']=='APPITEREMPTY'
            ins['app_iteration']['object_ids'].each do |oid|
              fact=state[['Array.length',oid,'length']]
              forwarded_view_reads << {'object_id'=>oid,'kind'=>'Array.length','selector'=>'length','type'=>fact&.type || '', 'source_pc'=>ins['pc']}
            end
          end
          app_iteration_current_input!(record,ins,operation,state) if @app_iteration_sites
          if ins['app_iteration'] && (iteration_read=operation['abstract_heap_read']) && iteration_read['fact']
            reads[ins['pc']]=iteration_read
          end
          app_collection_capture_views!(record,ins,operation,state,symbolic) if @app_collection_views
          app_general_dispatch_heap_proof!(ins,operation,capture_before,source) if ins['general_dispatch_site']
          app_duck_heap_read!(record,ins,operation,state,capture_before,capture_heap,forwarded_view_reads,read_facts) if ins['op']=='APPDUCKCALL'
          location=operation['resolved_location']
          app_collection_seed_locations!(state,symbolic,location) if @app_collection_profile && location && %w[APPGETIDX APPSETIDX APPPUSH].include?(ins['op'])
          if %w[SETIDX INSTANCESETIV APPSETIDX APPPUSH].include?(ins['op'])&&location
            incoming=assigned_heap_fact(record,ins,operation); keys=location.fetch('candidate_locations').map{|loc|[loc['kind'],loc['object_id'],loc['selector']]}
            incoming=app_assigned_heap_fact(record,ins,operation,state,incoming) if @app_instance_profile
            if capture_enabled? && !ins['array_runtime_concat']
              value_reg=ins['args'][0]+(ins['op']=='INSTANCESETIV' ? 0 : (ins['op']=='APPPUSH' ? 1 : 2))
              # Stores consume the pre-instruction value. The type component
              # records post-instruction lanes and may attach an effect-only
              # producer to the same register after INSTANCESETIV.
              value_domain=ins['op']=='INSTANCESETIV' ? capture_before : capture_heap
              value_fact=value_domain.fetch(:capture_values,{} )[value_reg]
              if value_fact && !value_fact.points_to.empty?
                incoming=HeapFact.new(type:incoming.type,literals:incoming.literals,
                  points_to:value_fact.points_to,versions:incoming.versions)
              end
            end
            keys.each do |key|
              old=state.fetch(key); state[key]=location['update_strength']=='strong' ? incoming : old.join(incoming)
              if location['formal_param']
                symbolic[key]=symbolic.fetch(key).map{|prior|{'source_pc'=>ins['pc'],'fact'=>incoming,'conditions'=>prior['conditions']}.compact}
              elsif location['update_strength']=='strong'
                symbolic[key]=symbolic.fetch(key).map{|prior|{'source_pc'=>ins['pc'],'fact'=>incoming,'conditions'=>prior['conditions']}.compact}
              else
                symbolic[key]=(symbolic.fetch(key)|[{'source_pc'=>ins['pc'],'fact'=>incoming}])
              end
            end
            writes[ins['pc']]={'strength'=>location['update_strength'],'certainty'=>location['certainty'],
              'locations'=>keys.map{|key|{'kind'=>key[0],'object_id'=>key[1],'selector'=>key[2],'fact'=>state.fetch(key).manifest}}}
            app_collection_pushed!(ins,incoming,state,symbolic) if @app_collection_profile
          elsif %w[GETIDX GETIDX0 INSTANCEGETIV APPGETIDX].include?(ins['op'])&&location&&location['kind']!='Host.env.PATH_INFO'
            ids=location['object_ids']||(location['object_id']&&[location['object_id']])||[]; selectors=location['selectors']||[location['selector']]
            keys=ids.product(selectors).map{|oid,selector|[location['kind'].sub(/s\z/,''),oid,selector]}
            facts=keys.filter_map{|key|state[key]}; joined=facts.reduce{|left,right|left.join(right)}
            raise Unsupported,"IREP #{record['id']} PC #{ins['pc']} GETIDX: abstract heap location missing" unless joined
            joined=joined.join(heap_fact_for_snapshot_value(nil)) if ins['dynamic_array_read'] || ins['array_runtime_suffix'] || ins.dig('finite_argument_read','loose')
            if location['kind']=='Hash.entry' && selectors.include?('*')
              joined=joined.join(heap_fact_for_snapshot_value(nil))
              ids.each{|oid|joined=joined.join(state[['Hash.default',oid,'value']]) if state[['Hash.default',oid,'value']]}
            end
            capture_heap_read(record,ins,joined,capture_heap)
            expected=operation.fetch('result_type')
            read_facts[ins['pc']]=read_facts[ins['pc']] ? read_facts[ins['pc']].join(joined) : joined
            combined_read=read_facts.fetch(ins['pc'])
            mismatch=combined_read.type==expected ? nil : {'emitted'=>expected,'heap'=>combined_read.type}
            read_lanes[ins['pc']]<<lane.to_s.upcase
            reads[ins['pc']]={'locations'=>keys.map{|key|{'kind'=>key[0],'object_id'=>key[1],'selector'=>key[2]}},'fact'=>combined_read.manifest,'outcome_lanes'=>read_lanes[ins['pc']].to_a.sort}
            operation['abstract_result']=combined_read.manifest.merge('proof'=>'abstract-heap-location-transfer','outcome_lanes'=>read_lanes[ins['pc']].to_a.sort)
            if mismatch then operation['abstract_result']['codegen_mismatch']=mismatch else operation['abstract_result'].delete('codegen_mismatch') end
          elsif host_read_site?(record,ins)
            event_states['RAISE']=heap_algebra.snapshot(input_outcome.with(state: {heap: state,symbolic: symbolic,**capture_heap})).state
          elsif @block_profiles && ins['op']=='BLKCALL'
            variants=control_payload_variants(record,ins)
            variants.group_by{|variant|[variant[:kind],variant[:target]]}.each do |(kind,target),items|
              post=heap_algebra.snapshot(input_outcome.with(state: {heap: state,symbolic: symbolic,**capture_heap})).state
              apply_control_heap_payloads(post[:heap],post[:symbolic],items.map{|variant|variant[:payload]},ins['pc'])
              event_states[[kind,target]]=post
              event_states[kind]=post if kind!='RETURN_TO'
            end
            if (normal_state=event_states['NORMAL'])
              state=normal_state[:heap];symbolic=normal_state[:symbolic]
            end
          # App receiver-bound Proc effects use this ordinary Heap adapter.
          # Legacy Proc/default-Proc effects retain the capture/control path;
          # their operations do not carry ordinary formal Heap bindings.
          elsif %w[SSEND SSEND0 SSENDB].include?(ins['op']) || (@app_instance_profile && proc_call_binding(record,ins))
            next if raise_site?(record,ins)
            app_bind_current_receiver(operation,read_facts) if @app_instance_profile
            app_bind_collection_view_calls!(record,ins,operation,state) if @app_collection_views
            proc_binding=proc_call_binding(record,ins)
            callee=proc_binding ? "App_block_#{proc_binding['irep_id']}" : "App_#{symbol(record,ins['args'][1])}"; summary=static_summary_for(record,ins,callee)
            normal=summary&&normal_outcome_if_present!(summary,irep:record['id'],pc:ins['pc'])
            if summary && (raised=raise_outcome!(summary,irep:record['id'],pc:ins['pc']))
              raised_state=state.transform_values{|fact|HeapFact.new(type:fact.type,literals:fact.literals.dup,points_to:fact.points_to.dup,versions:fact.versions.dup)}
              raised_symbolic=symbolic.transform_values(&:dup)
              apply_bound_heap_payload!(record,ins,operation,raised_state,raised_symbolic,raised,callee:callee,composed_formal_locations:composed_formal_locations,outcome_kind:'RAISE')
              event_states['RAISE']={heap: raised_state,symbolic: raised_symbolic,**capture_heap}
            end
            control_payload_variants(record,ins).select{|variant|variant[:kind]=='RETURN_TO'}.group_by{|variant|variant[:target]}.each do |target,items|
              post=heap_algebra.snapshot(input_outcome.with(state: {heap: state,symbolic: symbolic,**capture_heap})).state
              apply_control_heap_payloads(post[:heap],post[:symbolic],items.map{|variant|variant[:payload]},ins['pc'])
              event_states[['RETURN_TO',target]]=post
            end
            heap_read_requirements=(Array(normal&&normal['heap_read_requirements'])+Array(raised&&raised['heap_read_requirements'])).uniq
            heap_read_requirements.each do |requirement|
              current_self=@instance_receivers&.dig(record['id'],'object_id')
              view=@app_collection_views && @app_collection_views[requirement['object_id']]
              if (view && current_self==view['owner_virtual_self']) ||
                  (requirement['kind']=='Instance.ivar' && current_self==requirement['object_id'])
                forwarded_view_reads << requirement
              end
              binding=concrete_heap_binding(operation,requirement)
              binding.fetch('object_ids').each do |oid|
                key=[requirement['kind'],oid,requirement['selector']]
                if @app_collection_profile && %w[Array.slot Hash.entry Hash.default].include?(requirement['kind']) && requirement['formal_param'].nil? && oid>=0 && symbolic.fetch(key).any?{|alternative|alternative['entry']}
                  forwarded_view_reads << requirement.merge('object_id'=>oid)
                end
                actual_fact=operation.dig('receiver_binding','new_site') ? heap_fact_for_snapshot_value(nil) : state.fetch(key);actual=actual_fact.type
                if ins['runtime_proc_arguments'] && %w[Array.slot Array.length].include?(requirement['kind'])
                  entry_key=instance_heap_entry_key(callee,requirement,oid)
                  previous=@instance_heap_entries[callee][entry_key];joined=previous ? previous.join(actual_fact) : actual_fact
                  if previous!=joined
                    @instance_heap_entries[callee][entry_key]=joined;@heap_entry_changed=true
                  end
                end
                if requirement['kind']=='Instance.ivar' || (@app_collection_profile && requirement['formal_param'].nil?)
                  entry_key=instance_heap_entry_key(callee,requirement,oid)
                  previous=@instance_heap_entries[callee][entry_key];joined=previous ? previous.join(actual_fact) : actual_fact
                  if previous!=joined
                    @instance_heap_entries[callee][entry_key]=joined;@heap_entry_changed=true
                  end
                  next
                end
                override_key=[requirement['formal_param'],requirement['kind'],requirement['selector']]
                previous=@heap_entry_overrides[callee][override_key]
                joined=previous ? previous.join(actual_fact) : actual_fact
                if previous!=joined
                  @heap_entry_overrides[callee][override_key]=joined;@heap_entry_changed=true
                end
                accepted=requirement['type'].split('|'); actual_atoms=actual.split('|')
                unless (actual_atoms-accepted).empty?
                  if requirement['guarded_integer_string'] && ((accepted+actual_atoms).uniq-%w[integer string]).empty?
                    next
                  end
                  raise Unsupported,"IREP #{record['id']} PC #{ins['pc']} #{ins['op']}: #{callee} heap entry param#{requirement['formal_param']} #{requirement['selector'].inspect} requires #{requirement['type']}, got #{actual}"
                end
              end
            end
            entry_facts=heap_read_requirements.map do |requirement|
              binding=concrete_heap_binding(operation,requirement)
              {'formal_param'=>requirement['formal_param'],'selector'=>requirement['selector'],
                'types'=>binding.fetch('object_ids').map{|oid|state.fetch([requirement['kind'],oid,requirement['selector']]).type}.uniq.sort}
            end
            apply_bound_heap_payload!(record,ins,operation,state,symbolic,normal,callee:callee,entry_facts:entry_facts,applied_calls:applied_calls,composed_formal_locations:composed_formal_locations)
          end
        end
        last=blocks.find{|block|block[0]==start}[1].last
        event_states.transform_values!{|post|post.merge(capture_heap)} if capture_enabled?
        event_states['NORMAL']={heap: state,symbolic: symbolic,**capture_heap}
        body_output=input_outcome.with(state: {heap: state,symbolic: symbolic,**capture_heap})
        next if heap_outputs[source]==body_output
        heap_outputs[source]=heap_algebra.snapshot(body_output)
        projected=project_heap_outcomes(heap_outputs,start,lane)
        lane_outputs[start]=projected[:heap];lane_symbolic_outputs[start]=projected[:symbolic]
        updates+=1;raise Unsupported,"IREP #{record['id']} PC #{start}: abstract heap worklist limit #{limit} exceeded" if updates>limit
        transitions=control_graph.fetch('outcome_transitions').fetch(source,[]).reject{|edge|edge[:domain_visible]==false}
        transitions.group_by{|edge|edge[:destination][0]}.each do |_pc,edges|
          alternatives=edges.map do |edge|
            ->(snapshot) do
              post=event_states.fetch([edge[:source_outcome],edge[:source_target]]){event_states.fetch(edge[:source_outcome],snapshot.state)}
              post=capture_heap_route(record,last,post,edge)
              post=instance_guard_symbolic(record,last,edge,post)
              heap_algebra.singleton(edge.fetch(:outcome).with(state: post))
            end
          end
          heap_algebra.branch(body_output,alternatives).each do |outcome|
            destination=[edges.first[:destination][0],outcome.key];old=heap_inputs[destination]
            merged=old ? heap_algebra.join_payload(old,outcome) : heap_algebra.snapshot(outcome)
            next if old==merged
            heap_inputs[destination]=merged;queue<<destination unless queue.include?(destination)
          end
        end
        normal_control_exits.reject!{|item|item[:source]==source}
        break_exits.reject!{|item|item[:source]==source}
        raise_exits.reject!{|item|item[:source]==source}
        return_exits.reject!{|item|item[:source]==source}
        control_graph.fetch('outcome_exits').fetch(source,[]).each do |exit|
          post=event_states.fetch([exit[:source_outcome],exit[:source_target]]){event_states.fetch(exit[:source_outcome],body_output.state)}
          post=capture_heap_route(record,last,post,exit)
          capture_record_heap_exit(record,source,exit,post)
          entry={:source=>source,'pc'=>last['pc'],'state'=>post[:heap],'symbolic'=>post[:symbolic],
            'provenances'=>control_graph.fetch('outcome_inputs').fetch(source).state.fetch(:origins).to_a.sort}
          if exit[:source_outcome]=='RAISE' && !exit[:resume] && %w[SSEND SSEND0 SSENDB].include?(last['op']) && !static_call_payloads(record,last).empty?
            entry['via_callee']="App_#{symbol(record,last['args'][1])}"
          end
          case exit.fetch(:outcome).kind
          when 'NORMAL' then normal_control_exits<<{source: source,state: post}
          when 'BREAK_TO' then break_exits<<entry
          when 'RETURN_TO' then entry[:target]=exit.fetch(:outcome).target;return_exits<<entry
          when 'RAISE' then entry['provenances']=exit.fetch(:outcome).state.fetch(:origins).to_a.sort;raise_exits<<entry
          end
        end
      end
      if @app_instance_profile
        operations.each do |operation|
          next unless operation.dig('receiver_binding','receiver_read_pcs')
          app_bind_current_receiver(operation,read_facts,finalized:true)
        end
      end
      effects=writes.map do |pc,event|
        assigned=assigned_heap_fact(record,ins_by_pc.fetch(pc),by_pc.fetch(pc))
        resolved=by_pc.fetch(pc)['resolved_location']
        {'source_pc'=>pc,'strength'=>event['strength'],'certainty'=>event['certainty'],
          'formal_param'=>resolved['formal_param'],'location_kind'=>resolved['kind'],'selector'=>resolved['selector'],
          'assigned_type'=>assigned.type,'assigned_literals'=>assigned.literals,
          'locations'=>event['locations'].map{|loc|loc.slice('kind','object_id','selector').merge('assigned_type'=>assigned.type,'assigned_literals'=>assigned.literals)}}
      end
      operations.each do |operation|
        operation['abstract_heap_read']=reads[operation['pc']] if reads[operation['pc']]
        operation['abstract_heap_write']=writes[operation['pc']] if writes[operation['pc']]
      end
      guarded_reads=instructions(record).filter_map do |ins|
        next unless %w[SEND SSEND].include?(ins['op']) && symbol(record,ins['args'][1])=='is_a?'
        definition,_chain=trace_move_def(instructions(record),ins['args'][0],ins['pc'])
        definition['pc'] if definition&&%w[GETIDX GETIDX0].include?(definition['op'])
      end.to_set
      read_requirements=operations.flat_map do |operation|
        location=operation['resolved_location'];next [] unless %w[GETIDX GETIDX0 INSTANCEGETIV APPGETIDX APPITERATION].include?(operation['rite_op'])&&location&&(location['formal_param'] || location['kind']=='Instance.ivar' || (@app_collection_profile && %w[APPGETIDX APPITERATION].include?(operation['rite_op'])))
        candidates=location['formal_param'] ? [location['object_id']] : (location['object_ids'] || [location['object_id']])
        candidates.map do |oid|
          {'object_id'=>oid,'formal_param'=>location['formal_param'],'kind'=>location['kind'],'selector'=>location['selector'],'type'=>(read_facts[operation['pc']]&.type || operation.fetch('result_type')),'source_pc'=>operation['pc'],
            'guarded_integer_string'=>guarded_reads.include?(operation['pc'])}
        end
      end.uniq{|requirement|[requirement['object_id'],requirement['formal_param'],requirement['kind'],requirement['selector'],requirement['type'],requirement['guarded_integer_string']]}
      read_requirements=(read_requirements+forwarded_view_reads).uniq
      # Preserve existing transformer alternative ordering by source block;
      # keyed queue scheduling must not change the serialized ENTRY model.
      normal_control_exits.sort_by!{|exit|exit[:source][0]}
      exit_blocks=normal_control_exits.map{|entry|entry[:source][0]}.uniq
      formal_writes=operations.select{|operation|operation['rite_op']=='SETIDX'&&operation.dig('resolved_location','formal_param')}
      transformers=[]
      nested_composed_method=operations.any?{|operation|Array(operation['heap_argument_bindings']).any?{|binding|binding['actual_formal_param']}}
      local_targets=(blocks.length>1||nested_composed_method||!raise_exits.empty?) ? formal_writes.map{|operation|location=operation.fetch('resolved_location');[location.fetch('formal_param'),location.fetch('kind'),location.fetch('selector')]}.uniq : []
      targets=(local_targets|composed_formal_locations.keys)
      unless targets.empty?
        targets.each do |formal,kind,selector|
          local=formal_writes.find{|operation|location=operation.fetch('resolved_location');location['formal_param']==formal&&location['kind']==kind&&location['selector']==selector}
          object_ids=local ? local.fetch('resolved_location').fetch('object_ids') : composed_formal_locations.fetch([formal,kind,selector]).uniq
          alternatives=normal_control_exits.flat_map do |entry|
            object_ids.flat_map{|oid|entry[:state][:symbolic].fetch([kind,oid,selector])}
          end.uniq
          next if alternatives.empty?
          serialized=symbolic_alternatives_manifest(alternatives)
          transformers<<{'formal_param'=>formal,'location_kind'=>kind,'selector'=>selector,
            'certainty'=>(serialized.any?{|alternative|alternative['entry']} ? 'may':'must'),'alternatives'=>serialized}
        end
      end
      instance_targets=initial.keys.select{|key|key[0]=='Instance.ivar' || (@app_collection_profile && %w[Array.slot Array.length Hash.entry].include?(key[0]))}
      transformers.concat(instance_exit_transformers(instance_targets,normal_control_exits.map{|entry|entry[:state][:symbolic]})) if @instance_stateful
      reachable=symbolic_outputs.keys.to_set;colors={};cyclic=false;visit=nil
      visit=lambda do |start|
        if colors[start]==:visiting;cyclic=true;next;end
        return if colors[start]==:done
        colors[start]=:visiting;successors.fetch(start).each{|dest|visit.call(dest) if reachable.include?(dest)};colors[start]=:done
      end
      visit.call(blocks.first[0]) if reachable.include?(blocks.first[0])
      transformed_targets=transformers.map{|transformer|[transformer['formal_param'],transformer['location_kind'],transformer['selector']]}.to_set
      effects=effects.reject{|effect|effect['formal_param']&&transformed_targets.include?([effect['formal_param'],effect['location_kind'],effect['selector']])}
      static_tokens=transformers.flat_map{|transformer|transformer['alternatives'].filter_map{|alternative|alternative['source_pc']}}.uniq.sort
      raise_transformers=[]
      targets.each do |formal,kind,selector|
        local=formal_writes.find{|operation|location=operation.fetch('resolved_location');location['formal_param']==formal&&location['kind']==kind&&location['selector']==selector}
        object_ids=local ? local.fetch('resolved_location').fetch('object_ids') : composed_formal_locations.fetch([formal,kind,selector]).uniq
        alternatives=raise_exits.flat_map{|entry|object_ids.flat_map{|oid|entry.fetch('symbolic').fetch([kind,oid,selector])}}.uniq
        next if alternatives.empty?
        serialized=symbolic_alternatives_manifest(alternatives)
        raise_transformers<<{'formal_param'=>formal,'location_kind'=>kind,'selector'=>selector,
          'certainty'=>(serialized.any?{|alternative|alternative['entry']} ? 'may':'must'),'alternatives'=>serialized}
      end
      raise_transformers.concat(instance_exit_transformers(instance_targets,raise_exits.map{|entry|entry.fetch('symbolic')})) if @instance_stateful
      effects=effects.reject{|effect|effect['location_kind']=='Instance.ivar' || (@app_collection_profile && %w[Array.slot Hash.entry].include?(effect['location_kind']))} if @instance_stateful
      raise_versions=raise_exits.flat_map{|entry|entry.fetch('state').values.flat_map(&:versions)}.to_set
      represented=raise_transformers.map{|transformer|[transformer['formal_param'],transformer['location_kind'],transformer['selector']]}.to_set
      raise_flat_effects=effects.select do |effect|
        raise_versions.include?("write:#{effect['source_pc']}") && !represented.include?([effect['formal_param'],effect['location_kind'],effect['selector']])
      end
      break_versions=break_exits.flat_map{|entry|entry.fetch('state').values.flat_map(&:versions)}.to_set
      break_flat_effects=effects.select{|effect|break_versions.include?("write:#{effect['source_pc']}")}
      if @block_profiles
        normal_states=normal_control_exits.map{|entry|entry[:state][:heap]}
        normal_flat=control_heap_deltas(initial,normal_states,exit_blocks.first||0)
        effects=effects.select{|effect|effect['formal_param']}+normal_flat
        break_flat_effects=control_heap_deltas(initial,break_exits.map{|entry|entry['state']},break_exits.first&.fetch('pc')||0)
        raise_flat_effects=raise_flat_effects.select{|effect|effect['formal_param']}+control_heap_deltas(initial,raise_exits.map{|entry|entry['state']},raise_exits.first&.fetch('pc')||0)
      end
      return_heap_payloads=return_exits.group_by{|entry|entry[:target]}.map do |target,entries|
        {target: target,effects: control_heap_deltas(initial,entries.map{|entry|entry['state']},entries.first.fetch('pc')),states: entries.map{|entry|entry['state'].transform_keys{|key|key.join(':')}.transform_values(&:manifest)}}
      end
      {'return_heap_payloads'=>return_heap_payloads,'break_exit_facts'=>break_exits.map{|entry|entry.slice('pc').merge('facts'=>entry['state'].transform_keys{|key|key.join(':')}.transform_values(&:manifest))},'break_flat_effects'=>break_flat_effects,'updates'=>updates,'limit'=>limit,'reads'=>reads.transform_keys(&:to_s),'writes'=>writes.transform_keys(&:to_s),
        'normal_exit_blocks'=>exit_blocks.sort,
        'raise_exits'=>raise_exits.map{|entry|entry.slice('pc','via_callee','provenances').merge('facts'=>entry['state'].transform_keys{|key|key.join(':')}.transform_values(&:manifest))},
        'raise_exit_transformers'=>raise_transformers,
        'raise_flat_effects'=>raise_flat_effects,
        'applied_calls'=>applied_calls.uniq,'read_requirements'=>read_requirements,'effects'=>effects,'exit_transformers'=>transformers,
        'effect_profile'=>{'formal_locations_via_transformer'=>transformed_targets.map{|formal,kind,selector|{'formal_param'=>formal,'kind'=>kind,'selector'=>selector}},
          'flat_formal_effect_count'=>effects.count{|effect|effect['formal_param']}},
        'cfg_profile'=>transformers.empty? ? nil : {'kind'=>(cyclic ? 'bounded-cyclic-normal-exit-v1':'bounded-acyclic-normal-exit-v1'),
          'reachable_blocks'=>symbolic_outputs.keys.sort,'normal_exit_blocks'=>exit_blocks.sort,'block_limit'=>32,
          'token_model'=>'ENTRY plus static SETIDX source PCs','static_write_tokens'=>static_tokens,'runtime_iteration_tokens'=>false}}
    end

    def collect_direct_param_types
      id=@methods['App#call']; return unless id
      record=@ireps.fetch(id); analysis=analyze_union(record,blocks_for(record,phase: :provisional),param_type:TypeSet.new([:env_hash]),force:true,phase: :provisional); return unless analysis
      instructions(record).each do |ins|
        next unless %w[SSEND SEND].include?(ins['op']) && ins['args'][2]==1
        target="App_#{symbol(record,ins['args'][1])}"; next unless @methods.key?(target.sub('_','#'))
        a=ins['args'][0]; fact=analysis[:facts][ins['pc']]&.[](a+1); next unless fact
        ts=fact[0]; @param_callsites[target] << {'caller'=>'App_call','pc'=>ins['pc'],'type'=>ts.to_s}
        @method_param_types[target]=@method_param_types[target] ? @method_param_types[target].union(ts) : ts
      end
    end

    def collect_heap_param_bindings
      id=@methods['App#call'];return unless id
      record=@ireps.fetch(id)
      heap_positions={}
      @methods.each do |ruby_name,method_id|
        heap_positions["App_#{ruby_name.split('#',2).last}"]=heap_parameter_receiver_indices(@ireps.fetch(method_id)).to_set
      end
      position_changed=true
      while position_changed
        position_changed=false
        @methods.each do |ruby_name,method_id|
          caller="App_#{ruby_name.split('#',2).last}";caller_record=@ireps.fetch(method_id);insns=instructions(caller_record)
          insns.each do |ins|
            next unless ins['op']=='SSEND'&&(1..2).cover?(ins['args'][2])
            callee="App_#{symbol(caller_record,ins['args'][1])}";next if heap_positions.fetch(callee,Set.new).empty?
            (1..ins['args'][2]).each do |index|
              register=ins['args'][0]+index;cursor=ins['pc']
              16.times do
                definition=last_register_def(insns,register,cursor);break unless definition&&definition['op']=='MOVE'
                register=definition['args'][1];cursor=definition['pc']
              end
              next unless (1..method_arity(caller_record)).cover?(register)
              unless heap_positions.fetch(caller).include?(register)
                heap_positions[caller]<<register;position_changed=true
              end
            end
          end
        end
      end
      relevant=instructions(record).any? do |ins|
        next false unless ins['op']=='SSEND'&&(1..2).cover?(ins['args'][2])
        method=symbol(record,ins['args'][1]);@methods.key?("App##{method}")&&heap_positions.fetch("App_#{method}",Set.new).any?
      end
      return unless relevant
      instructions(record).each do |ins|
        next unless ins['op']=='SSEND' && (1..2).cover?(ins['args'][2])
        method=symbol(record,ins['args'][1]);target="App_#{method}";next unless @methods.key?("App##{method}")
        callee_record=@ireps.fetch(@methods.fetch("App##{method}"))
        next unless heap_positions.fetch(target,Set.new).any?
        # This pass needs only the actuals at this callsite.  Stop there so a
        # not-yet-generated heap callee return cannot be guessed as String or
        # poison later caller refinement during parameter discovery.
        analysis=analyze_union(record,blocks_for(record,phase: :provisional),phase: :provisional,param_type:TypeSet.new([:env_hash]),force:true,stop_pc:ins['pc'],discovery:true)
        argc=ins['args'][2];actuals=(1..argc).map do |index|
          fact=analysis[:facts][ins['pc']]&.[](ins['args'][0]+index);kind=fact&&normalize_typeset_kind(fact[0])
          raise Unsupported,"IREP #{id} PC #{ins['pc']} SSEND: heap argument #{index} unresolved" unless saved_array_kind?(kind)||saved_hash_kind?(kind)
          kind
        end
        @heap_param_callsites[target]<<{'caller'=>'App_call','pc'=>ins['pc'],'actuals'=>actuals.map(&:to_s)}
        joined=@heap_param_types[target]||Array.new(argc)
        actuals.each_with_index do |kind,index|
          joined[index]=joined[index] ? join_saved_candidate_kinds([joined[index],kind]) : kind
        end
        @heap_param_types[target]=joined
      end
      # Propagate only direct formal forwarding through the nonrecursive App
      # call graph.  Bottom is absence from @heap_param_types; it is never an
      # invented String/unknown actual.
      changed=true;updates=0;limit=[@methods.length*4,16].max
      while changed
        changed=false;updates+=1
        raise Unsupported,"IREP #{id} PC 0: heap parameter forwarding fixed point limit #{limit} exceeded" if updates>limit
        @methods.each do |ruby_name,caller_id|
          caller="App_#{ruby_name.split('#',2).last}";caller_types=@heap_param_types[caller];next unless caller_types
          caller_record=@ireps.fetch(caller_id);insns=instructions(caller_record)
          insns.each do |ins|
            next unless ins['op']=='SSEND'&&(1..2).cover?(ins['args'][2])
            method=symbol(caller_record,ins['args'][1]);callee="App_#{method}";next unless @methods.key?("App##{method}")
            callee_record=@ireps.fetch(@methods.fetch("App##{method}"));next if heap_positions.fetch(callee,Set.new).empty?
            actuals=(1..ins['args'][2]).map do |index|
              register=ins['args'][0]+index;cursor=ins['pc']
              16.times do
                definition=last_register_def(insns,register,cursor)
                break unless definition&&definition['op']=='MOVE'
                register=definition['args'][1];cursor=definition['pc']
              end
              unless (1..caller_types.length).cover?(register)
                raise Unsupported,"IREP #{caller_id} PC #{ins['pc']} SSEND: nested heap actual param#{index} must directly forward a formal"
              end
              caller_types.fetch(register-1)
            end
            joined=@heap_param_types[callee]||Array.new(actuals.length)
            before=joined.dup
            actuals.each_with_index{|kind,index|joined[index]=joined[index] ? join_saved_candidate_kinds([joined[index],kind]):kind}
            @heap_param_types[callee]=joined
            evidence={'caller'=>caller,'pc'=>ins['pc'],'actuals'=>actuals.map(&:to_s),'binding'=>'direct-formal-forward'}
            @heap_param_callsites[callee]<<evidence unless @heap_param_callsites[callee].include?(evidence)
            changed=true if before!=joined
          end
        end
      end
    end

    def heap_parameter_receiver_indices(record)
      arity=method_arity(record);insns=instructions(record)
      insns.filter_map do |ins|
        next unless ins['op']=='SETIDX'
        register=ins['args'][0];cursor=ins['pc']
        16.times do
          definition=last_register_def(insns,register,cursor)
          break unless definition&&definition['op']=='MOVE'
          register=definition['args'][1];cursor=definition['pc']
        end
        register if (1..arity).cover?(register)
      end.uniq
    end

    # The same static self-call identity feeds discovery and return transfer.
    # Packed keyword/block calls retain their separate entry contracts.
    def static_type_call(record, ins)
      argc = case ins['op']
             when 'SSEND0' then 0
             when 'SSEND' then ins['args'][2]
             else return nil
             end
      return nil unless argc.is_a?(Integer) && (0..14).cover?(argc)
      target = "App_#{symbol(record, ins['args'][1])}"
      id=@methods[target.sub('App_', 'App#')]
      return nil unless id
      return nil if argc>1 && !exact_positional_arity?(@ireps.fetch(id),argc)
      {target: target, argc: argc}
    end

    # Read-only reference parameters use the same inferred candidate domain as
    # scalars. Explicit mutation profiles remain authoritative for multi-formals.
    def reference_parameter_kinds(name)
      return @heap_param_types[name] if @heap_param_types[name]
      types = @method_argument_types[name]&.types || (@method_param_types[name] && [@method_param_types[name]])
      return nil unless types
      kinds=types.map do |type|
        kind=normalize_typeset_kind(type)
        kind if saved_array_kind?(kind) || saved_hash_kind?(kind)
      end
      kinds.any? ? kinds : nil
    end

    # Solve scalar parameter and normal-return TypeSets together. A missing hash
    # entry is lattice bottom (no reached callsite/RETURN); it is never encoded
    # as the guest/runtime :nil type or the unsupported :unknown atom.
    def solve_interprocedural_types
      if @instance_stateful
        root_entry=@instance_type_entries.fetch('App_call')
        @instance_type_entries={'App_call'=>root_entry};@instance_type_exits={}
      end
      methods = @methods.select { |name, _| name.start_with?('App#') && name != 'App#initialize' }
      entries = { 'App_call' => ArgumentFacts.new([TypeSet.new([:env_hash])]) }
      if @instance_dispatch && !@instance_dispatch.empty?
        @instance_dispatch.each do |site|
          record=@ireps.fetch(site['target_irep'])
          entries["App_#{site['alias']}"]=ArgumentFacts.new([]) if method_arity(record)==0
        end
      end
      returns = {}
      sites = {}
      snapshot_global_types=@snapshot.fetch('global_variables',{}).to_h{|name,value|[name,global_value_types(TypeSet.new([saved_kind(value)]))]}
      @global_type_facts=snapshot_global_types.dup
      @global_type_writes=[]
      @global_type_reached_names=Set.new
      updates = 0
      limit = [methods.length * methods.length * 32, 128].max
      changed = true
      @global_type_iteration=true
      @global_tracking_active=true
      while changed
        changed = false
        methods.each do |ruby_name, id|
          name = "App_#{ruby_name.split('#', 2).last}"
          entry = entries[name]
          next unless entry
          record = @ireps.fetch(id)
          scalar_app_call = instructions(record).any? do |ins|
            call=static_type_call(record,ins)
            call && methods.key?(call[:target].sub('App_','App#')) && !@heap_param_types.key?(call[:target])
          end
          # Programs with no scalar App call stay on the established Gate 8
          # local/effect analyses; their Rack env is not a scalar-flow root.
          global_flow=instructions(record).any?{|ins|%w[GETGV SETGV].include?(ins['op'])}
          next if name == 'App_call' && !scalar_app_call && !global_flow && !@instance_stateful
          next if @instance_stateful && !@instance_type_entries.key?(name)
          analysis = analyze_union(record, blocks_for(record,phase: :provisional), param_types: entry.types,
            force: true, return_types: returns, phase: :provisional)
          raise Unsupported,"IREP #{id}: cyclic instance type flow is not supported" unless analysis
          reached_instructions=instructions(record).select{|ins|analysis[:facts].key?(ins['pc'])}
          reached_instructions.each{|ins|@global_type_reached_names << symbol(record,ins['args'][1]) if %w[GETGV SETGV].include?(ins['op'])}
          invalid_global_effect=reached_instructions.any?{|ins|untracked_global_effect?(record,ins,analysis) || %w[MODULE DEF TDEF SDEF ALIAS UNDEF EVAL].include?(ins['op']) || (ins['op']=='BLOCK' && untracked_global_block_effect?(record,ins))}
          if invalid_global_effect && !@global_type_dynamic_effect_seen
            @global_type_dynamic_effect_seen=true;changed=true
          end
          if @global_type_dynamic_effect_seen
            @global_type_reached_names.each do |global_name|
              unless @global_type_facts[global_name]&.atoms==[:unknown]
                @global_type_facts[global_name]=TypeSet.new([:unknown]);changed=true
              end
            end
          end
          reached_instructions.each do |ins|
            if ins['op']=='GETGV'
              global_name=symbol(record,ins['args'][1])
              inferred=@global_type_dynamic_effect_seen ? TypeSet.new([:unknown]) : TypeSet.new([:nil])
              old=@global_type_facts[global_name]
              if !old || (@global_type_dynamic_effect_seen && old.atoms!=[:unknown])
                @global_type_facts[global_name]=inferred;changed=true
              end
            end
            next unless ins['op']=='SETGV'
            name=symbol(record,ins['args'][1]);fact=analysis[:facts][ins['pc']][ins['args'][0]]
            value_type=fact ? global_value_types(fact[0]) : TypeSet.new([:unknown])
            old_global=@global_type_facts[name] || TypeSet.new([@global_type_dynamic_effect_seen ? :unknown : :nil])
            joined=@global_type_dynamic_effect_seen ? TypeSet.new([:unknown]) : old_global.union(value_type)
            if old_global!=joined
              @global_type_facts[name]=joined
              changed=true
            end
            @global_type_writes << {'name'=>name,'type'=>value_type.to_s,'irep'=>id,'pc'=>ins['pc']}
          end
          instructions(record).each do |ins|
            call=static_type_call(record,ins);next unless call
            target=call[:target]
            next unless methods.key?(target.sub('App_','App#')) && !@heap_param_types.key?(target)
            next unless analysis[:facts].key?(ins['pc'])
            actual = ArgumentFacts.new((1..call[:argc]).map do |index|
              fact=analysis[:facts][ins['pc']][ins['args'][0]+index]
              type=fact ? fact[0] : TypeSet.new([:unknown])
              if type.atoms.include?(:unknown)
                raise Unsupported, "IREP #{id} PC #{ins['pc']} SSEND: unknown actual param#{index} is unsupported"
              end
              type
            end)
            evidence = {'caller'=>name,'pc'=>ins['pc'],'callee'=>target,'actual'=>actual.first.to_s,
              'actuals'=>actual.manifest,'return'=>(returns[target]&.to_s || 'bottom')}
            sites[[name,ins['pc']]] = evidence
            joined = entries[target] ? entries[target].join(actual) : actual
            next if entries[target] == joined
            entries[target] = joined
            changed = true
          end
          if @instance_stateful
            exits=analysis.fetch(:exit_values).group_by{|exit|exit.fetch(:outcome).kind}.transform_values do |items|
              items.map{|exit|exit.fetch(:outcome).state.fetch(:facts).select{|key,_|app_type_location_key?(key)}}.reduce{|left,right|join_register_facts(left,right,0)}.to_h{|key,(types,_id)|[key,[types,"instance-exit:#{name}:#{key}"]]}
            end
            if @instance_type_exits[name]!=exits
              @instance_type_exits[name]=exits;changed=true
            end
          end
          normal = analysis.fetch(:exit_values).select{|exit|exit.fetch(:outcome).normal?}.filter_map{|exit|exit.fetch(:outcome).value_types}
          unless normal.empty?
            joined = normal.reduce { |left,right| left.union(right) }
            if joined.atoms.include?(:unknown)
              return_pc = analysis.fetch(:exit_values).find{|exit|exit.fetch(:outcome).normal? && exit.fetch(:outcome).value_types&.atoms&.include?(:unknown)}.fetch(:pc)
              raise Unsupported, "IREP #{id} PC #{return_pc} RETURN: unknown return type is unsupported"
            end
            unless returns[name] == joined
              returns[name] = joined
              changed = true
            end
          end
        end
        if @instance_type_changed
          changed=true;@instance_type_changed=false
        end
        if changed
          updates += 1
          raise Unsupported, "IREP #{@methods['App#call']} PC 0: interprocedural type worklist limit #{limit} exceeded" if updates > limit
        end
      end
      @global_type_iteration=false
      @global_tracking_active=false
      entries.each do |name, entry|
        next if name == 'App_call'
        @method_param_types[name] = entry.first
        @method_argument_types[name] = entry
      end
      @param_callsites.clear
      sites.values.each do |site|
        @param_callsites[site['callee']] << {'caller'=>site['caller'],'pc'=>site['pc'],'type'=>site['actual']}
      end
      @type_fixpoint = {'updates'=>updates,'limit'=>limit,
        'bottom'=>'absent (unreached), distinct from guest nil and unsupported unknown',
        'methods'=>entries.keys.sort.to_h { |name| [name, {'entry_param'=>entries[name].first.to_s,'entry_params'=>entries[name].manifest,'normal_return'=>(returns[name]&.to_s || 'bottom')}] },
        'globals'=>{'scope'=>'snapshot plus records reached by the active type worklist','initial'=>snapshot_global_types.transform_values(&:to_s),'fixed_point'=>@global_type_facts.transform_values(&:to_s),'slots'=>global_slot_map,'writes'=>@global_type_writes.uniq.sort_by{|write|[write['name'],write['irep'],write['pc']]},'limitations'=>['dynamic dispatch/definitions invalidate finite global proofs','unsupported initial snapshot values are rejected']},
        'callsites'=>sites.values.sort_by { |site| [site['caller'],site['pc']] }}
      @type_return_types = returns
    ensure
      @global_type_iteration=false
      @global_tracking_active=false
    end

    def method_wat(name, id)
      record = @ireps.fetch(id)
      entry=ClosureValues::PositionalEntry.decode(instructions(record).first['args'][0])
      if !proc_function?(id) && !app_keyword_method?(id) && entry.values_at(:optional,:rest,:post).any?{|count|count!=0}
        raise Unsupported,"IREP #{id}: ordinary method optional/rest/post entry requires positional adapter"
      end
      validate_rescue_handlers!(record,id)
      regs = record.fetch('nregs')
      raise Unsupported, "IREP #{id} register count exceeds 255" if regs > 255
      insns = instructions(record)
      raise_sites=insns.select{|ins|raise_site?(record,ins)}
      raise_sites.each{|site|verify_kernel_raise!(id,site['pc'])}
      if !@instance_stateful && !@block_profiles && (raise_sites.any? || insns.any?{|ins|%w[SSEND SSEND0].include?(ins['op']) && @method_summaries["App_#{symbol(record,ins['args'][1])}"]&.dig('exits','RAISE')})
        bad=insns.find{|ins|ins['op']=='SETIV'}
        raise Unsupported,"IREP #{id} PC #{bad['pc']} SETIV: A1 raise profile requires saved formal heap locations" if bad
      end
      positions = insns.map { |ins| ins.fetch('pc') }
      leaders = [positions.first]
      leaders.concat(proc_entry_destinations(record)) if proc_function?(id)
      split_outcomes=@app_positional_error_requested || app_keyword_method?(record['id']) || break_profile? || saved_closure_profile? || record.fetch('symbols').include?('raise')||insns.any?{|ins|guest_raise_call?(record,ins)||host_read_site?(record,ins)||arithmetic_division_site?(record,ins)||hash_missing_key_site?(record,ins)}||ensure_slice?(record)
      insns.each_with_index do |ins, i|
        if split_outcomes && ((general_control?(record) && ins['op']=='EXCEPT') || %w[RETURN RETURN_BLK RETSELF RETNIL RETTRUE RETFALSE RAISEIF BREAK].include?(ins['op']) || raise_transfer_site?(record,ins) || accepted_break_call?(record,ins))
          next_pc=insns[i+1]&.fetch('pc');leaders<<next_pc if next_pc
        end
        next unless %w[JMP JMPUW JMPIF JMPNOT JMPNIL].include?(ins.fetch('op'))
        next_pc = insns[i + 1]&.fetch('pc') || record.fetch('ilen')
        target = jump_target(ins, next_pc)
        raise Unsupported, "IREP #{id} PC #{ins['pc']} bad branch target #{target}" unless positions.include?(target)
        leaders << target
        leaders << next_pc if positions.include?(next_pc)
      end
      record.fetch('catch_handlers',[]).each{|handler|target=catch_field(handler,'target');leaders<<target if positions.include?(target)}
      leaders = leaders.uniq.sort
      blocks = leaders.each_with_index.map do |start, i|
        finish = leaders[i + 1] || record.fetch('ilen')
        [start, insns.select { |ins| ins['pc'] >= start && ins['pc'] < finish }, finish]
      end
      outcome_reachability=reachable_outcome_blocks(record,blocks,insns)
      blocks=outcome_reachability.fetch('blocks')
      raise_sites=blocks.flat_map{|block|block[1]}.select{|ins|raise_site?(record,ins)}
      cyclic_method = insns.each_with_index.any? do |branch, i|
        next false unless %w[JMP JMPUW JMPIF JMPNOT JMPNIL].include?(branch['op'])
        next_pc = insns[i + 1]&.fetch('pc') || record.fetch('ilen')
        jump_target(branch, next_pc) <= branch['pc']
      end
      param_ts = @method_param_types[name]
      argument_types = @method_argument_types[name]&.types
      heap_param_types_for_analysis=@heap_param_types[name]
      if heap_param_types_for_analysis && insns.any?{|candidate|%w[JMPIF JMPNOT].include?(candidate['op'])} &&
          heap_parameter_receiver_indices(record).length>1
        branch=insns.find{|candidate|%w[JMPIF JMPNOT].include?(candidate['op'])}
        raise Unsupported,"IREP #{id} PC #{branch['pc']}: heap-parameter mutation with callee branch unsupported for multiple formals"
      end
      scalar_param_flow = (argument_types || [param_ts]).compact.any?{|type|!(type.atoms - [:env_hash]).empty?}
      finite_points_to_flow = insns.any?{|ins|ins['op']=='SETIDX'} && insns.any?{|ins|%w[JMPIF JMPNOT].include?(ins['op'])}
      nested_heap_call = insns.any? do |candidate|
        %w[SSEND SSEND0].include?(candidate['op']) &&
          @heap_param_types.key?("App_#{symbol(record,candidate['args'][1])}")
      end
      if nested_heap_call && name!='App_call' && !@block_profiles
        unless heap_param_types_for_analysis&.length==1
          call=insns.find{|candidate|%w[SSEND SSEND0].include?(candidate['op'])&&@heap_param_types.key?("App_#{symbol(record,candidate['args'][1])}")}
          raise Unsupported,"IREP #{id} PC #{call['pc']}: nested heap summary composition requires one saved formal"
        end
        call=insns.find{|candidate|%w[SSEND SSEND0].include?(candidate['op'])&&@heap_param_types.key?("App_#{symbol(record,candidate['args'][1])}")}
        raise Unsupported,"IREP #{id} PC #{call['pc']}: nested heap wrapper CFG block budget 32 exceeded" if blocks.length>32
        wrapper_successors=cfg_successors(record,blocks)
        colors={};reachable=Set.new;cyclic=false;visit=nil
        visit=lambda do |start|
          if colors[start]==:visiting;cyclic=true;next;end
          return if colors[start]==:done
          colors[start]=:visiting;reachable<<start;wrapper_successors.fetch(start).each{|dest|visit.call(dest)};colors[start]=:done
        end
        visit.call(blocks.first[0])
        raise Unsupported,"IREP #{id} PC #{call['pc']}: nested heap wrapper cyclic CFG unsupported" if cyclic
        exits=reachable.select{|start|wrapper_successors.fetch(start).empty?}
        normal_wrapper_exits=exits.select{|start|blocks.find{|candidate|candidate[0]==start}[1].last['op']=='RETURN'}
        if normal_wrapper_exits.empty?
          invalid=exits.find do |start|
            last=blocks.find{|candidate|candidate[0]==start}[1].last
            !(raise_site?(record,last) || (guest_raise_call?(record,last) && normal_outcome_if_present!(@method_summaries["App_#{symbol(record,last['args'][1])}"],irep:id,pc:last['pc']).nil?))
          end
          raise Unsupported,"IREP #{id} PC #{call['pc']}: nested heap wrapper has no proven NORMAL/RAISE-only exit" if invalid || exits.empty?
        end
        exits.each do |start|
          terminal=blocks.find{|candidate|candidate[0]==start}[1].last
          raise Unsupported,"IREP #{id} PC #{terminal['pc']}: nested heap wrapper CFG requires explicit RETURN or proven RAISE-only edge" unless terminal['op']=='RETURN'||raise_site?(record,terminal)||(guest_raise_call?(record,terminal)&&normal_outcome_if_present!(@method_summaries["App_#{symbol(record,terminal['args'][1])}"],irep:id,pc:terminal['pc']).nil?)
        end
      end
      union_analysis = begin
        analyze_union(record, blocks,
          param_types: argument_types,
          param_type: (name == 'App_call' ? TypeSet.new([:env_hash]) : (param_ts || (heap_param_types_for_analysis && TypeSet.new([heap_param_types_for_analysis.first])) || TypeSet.new([:string]))),
          force: record['symbols'].any?{|selector|%w[nil? join split].include?(selector)} || insns.any?{|instruction|instruction['op']=='JMPNIL'} || ensure_slice?(record) || !!@instance_stateful || !!@block_profiles || @type_return_types.key?(name) || scalar_param_flow || finite_points_to_flow || nested_heap_call || !@heap_read_overrides[name].empty?, return_types: @type_return_types,
          heap_read_overrides:@heap_read_overrides[name],
          allow_cyclic: !!(heap_param_types_for_analysis && finite_points_to_flow) || (capture_enabled? && (@arithmetic_profile || (@singleton_definitions && !@singleton_definitions.empty?))))
      rescue Unsupported => error
        if error.message.include?('union loop unsupported') && !record.fetch('symbols').include?('is_a?')
          nil
        else
          raise
        end
      end
      emission_union_analysis = union_analysis
      probe_export = @block_activation && @block_function_ids.include?(id) ? (@block_profiles ? " (export \"_gate34_block_entry_#{id}\")" : ' (export "_gate33_block_entry_probe")') : ''
      lines = ["  (func $#{name}#{probe_export} (param $ctx i32) (param $self i64) (param $args i32) (param $argc i32) (param $kwargs i64) (param $block i64) (param $caller_token i64) (result i32 i64 i64)"]
      lines << "    #{Array.new(regs) { |i| "(local #{local(i)} i64)" }.join(' ')}"
      lines << '    (local $tmp i64) (local $pc i32) (local $status i32) (local $value i64) (local $target i64) (local $argv i32)'
      lines << '    (local $proc_passed_block i64)' if @proc_channel_ids&.include?(id)
      lines << '    (local $call_kwargs i64)' if @app_instance_profile
      lines << '    (local $native_acceptance i64) (local $native_owner i64) (local $native_previous i64) (local $native_flags i32)' if insns.any?{|instruction|instruction['app_iteration'] || instruction['common_block_acceptance']}
      lines << '    (local $capture_env i64)' if capture_runtime_enabled?
      lines << '    (local $proc_front i32) (local $proc_post i32) (local $proc_optional i32) (local $proc_rest_count i32)' if proc_function?(id)
      lines << '    (local $activation_token i64) (local $block_context i32)' if @block_activation
      lines << '    (local $method_token i64) (local $method_parent_token i64) (local $lexical_owner_token i64)' if return_enabled?
      lines << '    (local $owner_token i64)' if break_profile? && block_receiver?(id)
      lines << '    (local $pending_exception i64)' unless record.fetch('catch_handlers',[]).empty?
      lines << '    (local $pending_status i32) (local $pending_value i64) (local $pending_target i64)' if ensure_slice?(record) || general_control?(record)
      lines << general_control_locals(record) if general_control?(record)
      expected_arity = name=='App_call' ? 1 : positional_entry_count(record)
      lines << "    (if (i32.ne (local.get $argc) (i32.const #{expected_arity})) (then unreachable))" unless proc_function?(id)
      if @block_activation && block_receiver?(id)
        lines << '    (if (i64.eq (local.get $block) (i64.const 0)) (then unreachable))'
        lines << '    (if (i64.ne (local.get $block) (global.get $live_block_token)) (then unreachable))'
        lines << '    (if (i64.ne (local.get $self) (global.get $block_lexical_self)) (then unreachable))'
        lines << '    (if (i64.ne (global.get $accepted_block_token) (i64.const 0)) (then unreachable))'
        lines << '    (global.set $accepted_block_token (local.get $block))'
        if break_profile?
          lines << '    (if (i64.eq (global.get $break_acceptance_token) (i64.const 0)) (then unreachable))'
          lines << '    (if (i64.ne (global.get $break_owner_token) (i64.const 0)) (then unreachable))'
          lines << '    (local.set $owner_token (global.get $block_next_token))'
          lines << '    (global.set $block_next_token (i64.add (local.get $owner_token) (i64.const 1)))'
          lines << '    (global.set $block_token_count (i32.add (global.get $block_token_count) (i32.const 1)))'
          lines << '    (global.set $break_owner_token (local.get $owner_token))'
          lines << '    (global.set $break_owner_kind (i32.const 1))'
          lines << '    (global.set $break_last_owner_token (local.get $owner_token))'
          lines << '    (global.set $break_acceptance_owner (local.get $owner_token))'
          if @block_profiles
            lines << '    (call $record_activation (local.get $owner_token) (i32.const 1) (global.get $break_acceptance_token) (local.get $owner_token) (global.get $block_code) (local.get $self))'
            lines << '    (call $bind_acceptance_owner (global.get $break_acceptance_token) (local.get $owner_token))'
          end
          lines << '    (call $validate_break_acceptance (global.get $break_acceptance_token) (local.get $owner_token) (local.get $block) (i32.const 2))'
        end
        lines << '    (if (i64.ne (local.get $kwargs) (i64.const 0)) (then unreachable))'
      elsif @block_activation && @block_function_ids.include?(id)
        lines << '    (if (i64.ne (local.get $kwargs) (i64.const 0)) (then unreachable))'
      else
        lines << "    (if (i32.or (i64.ne (local.get $kwargs) (i64.const 0)) (i64.ne (local.get $block) (i64.const 0))) (then unreachable))" unless proc_function?(id) || saved_block_helper?(id) || app_keyword_method?(id)
      end
      if @block_activation && @block_function_ids.include?(id)
        lines << '    (if (i32.ne (global.get $block_active_count) (i32.const 1)) (then unreachable))'
        lines << '    (if (i64.ne (global.get $block_active_token) (local.get $caller_token)) (then unreachable))'
        lines << "    (if (i64.ne (global.get $block_parent_token) #{break_profile? ? '(global.get $break_acceptance_token)' : '(local.get $block)'}) (then unreachable))"
        lines << '    (if (i64.ne (local.get $block) (global.get $live_block_token)) (then unreachable))'
        lines << '    (if (i64.ne (local.get $self) (global.get $block_lexical_self)) (then unreachable))'
        lines << '    (call $validate_break_acceptance (global.get $break_acceptance_token) (global.get $break_owner_token) (local.get $block) (i32.const 2))' if break_profile?
        if @block_profiles
          lines << "    (if (i32.ne (global.get $block_code) (i32.const #{id})) (then unreachable))"
          lines << '    (call $validate_closure_record (local.get $block) (local.get $self) (global.get $block_code))'
          lines << '    (call $validate_activation_record (local.get $caller_token) (i32.const 4) (global.get $break_acceptance_token) (global.get $break_owner_token) (global.get $block_code))'
        end
      else
        lines << '    (if (i64.ne (local.get $caller_token) (i64.const 0)) (then unreachable))' unless proc_function?(id)
      end
      lines << method_activation_entry_wat(record) if return_enabled?
      lines << capture_scope_entry_wat(record) if capture_runtime_enabled?
      lines << proc_entry_pc_wat(record) if proc_function?(id)
      lines << '    (if (i32.ne (i32.and (local.get $args) (i32.const 7)) (i32.const 0)) (then unreachable))'
      lines << "    #{set(0, '(local.get $self)')}"
      (1..expected_arity).each{|index|lines<<"    #{set(index, "(i64.load offset=#{(index-1)*8} (local.get $args))")}" if regs>index}
      lines << set(method_arity(record)+1,'(local.get $block)') if saved_block_helper?(id)
      initial_param = name == 'App_call' ? :env_hash : (param_ts ? (param_ts.one? ? param_ts.atoms.first : param_ts) : :string)
      heap_params=@heap_param_types[name]
      if heap_params && insns.any?{|candidate|%w[JMPIF JMPNOT].include?(candidate['op'])} && insns.any?{|candidate|candidate['op']=='SETIDX'}
        branch=insns.find{|candidate|%w[JMPIF JMPNOT].include?(candidate['op'])}
        formal_receivers=heap_parameter_receiver_indices(record)
        raise Unsupported,"IREP #{id} PC #{branch['pc']}: heap-parameter mutation with callee branch unsupported for multiple formals" unless formal_receivers.one?
        raise Unsupported,"IREP #{id} PC #{branch['pc']}: conditional formal heap CFG block budget 32 exceeded" if blocks.length>32
        block_successors=cfg_successors(record,blocks)
        colors={};reachable=Set.new;has_cycle=false;visit=nil
        visit=lambda do |start|
          if colors[start]==:visiting
            has_cycle=true
            next
          end
          return if colors[start]==:done
          colors[start]=:visiting;reachable<<start;block_successors.fetch(start).each{|dest|visit.call(dest)};colors[start]=:done
        end
        visit.call(blocks.first[0])
        normal_exits=[]
        reachable.each do |start|
          next unless block_successors.fetch(start).empty?
          terminal=blocks.find{|candidate|candidate[0]==start}[1].last
          raise Unsupported,"IREP #{id} PC #{terminal['pc']}: conditional formal heap CFG requires explicit RETURN or RAISE" unless terminal['op']=='RETURN'||raise_site?(record,terminal)
          normal_exits<<start if terminal['op']=='RETURN'
        end
        if normal_exits.empty?
          raise_only_exits=reachable.select do |start|
            next false unless block_successors.fetch(start).empty?
            terminal=blocks.find{|candidate|candidate[0]==start}[1].last
            raise_site?(record,terminal) || (guest_raise_call?(record,terminal) && normal_outcome_if_present!(@method_summaries["App_#{symbol(record,terminal['args'][1])}"],irep:id,pc:terminal['pc']).nil?)
          end
          raise Unsupported,"IREP #{id} PC #{branch['pc']}: conditional formal heap CFG has neither a reachable normal RETURN nor proven RAISE-only exits" if raise_only_exits.empty? || raise_only_exits.length!=reachable.count{|start|block_successors.fetch(start).empty?}
        end
        unsupported_app_call=insns.find do |candidate|
          %w[SSEND SSEND0].include?(candidate['op']) && @methods.key?("App##{symbol(record,candidate['args'][1])}") &&
            !@heap_param_types.key?("App_#{symbol(record,candidate['args'][1])}")
        end
        if unsupported_app_call && !@method_summaries["App_#{symbol(record,unsupported_app_call['args'][1])}"]&.dig('exits','RAISE')
          raise Unsupported,"IREP #{id} PC #{unsupported_app_call['pc']}: nested App call without heap-summary composition unsupported"
        end
        allocation=insns.find{|candidate|%w[ARRAY HASH].include?(candidate['op'])}
        raise Unsupported,"IREP #{id} PC #{allocation['pc']}: aggregate allocation in conditional formal heap CFG unsupported" if allocation
      end
      provenance = { 0 => (array_method_self_type(record)&.then{|type|normalize_typeset_kind(type)} || @scalar_method_self_types&.fetch(id,nil) || :self) }
      (1..expected_arity).each{|index|provenance[index]=heap_params ? heap_params[index-1] : (argument_types && argument_types[index-1] ? normalize_typeset_kind(argument_types[index-1]) : (index==1 ? initial_param : :unknown))}
      origins = {}
      (1..expected_arity).each{|index|origins[index]=[:parameter,index]} unless name=='App_call'
      ivar_types = @app.fetch('ivars').to_h { |slot, value| [slot, saved_kind(value)] }
      literal_reg = {}
      literal_int = {}
      literal_origin = {}
      operations = []
      summary_writes = []
      applied_summaries = []
      entry_ivar_requirements = {}
      written_ivars = Set.new
      fact_events = []
      @method_calls[name] = []
      lines << '    (block $exit (loop $dispatch'
      blocks.each do |start, block_insns, finish|
        lines << "      (if (i32.eq (local.get $pc) (i32.const #{start})) (then"
        terminal = false
        block_insns.each do |ins|
        op = ins.fetch('op')
        a, b, c = ins.fetch('args')
        typed_source=ensure_code_pc?(record,ins['pc']) ? emission_union_analysis : union_analysis
        if (@app_instance_profile || saved_closure_profile?) && typed_source && !typed_source[:facts].key?(ins['pc'])
          # The same finalized type worklist proved this branch unreachable
          # (for example an Integer guard applied to an exact Array value).
          # Retain a defensive CFG trap instead of lowering an impossible op.
          lines << '        unreachable'
          terminal=true
          break
        end
        if typed_source && (typed = typed_source[:facts][ins['pc']])
          typed.each { |r,(ts,_vid)| provenance[r] = normalize_typeset_kind(ts) if r>=0 }
        end
        receiver_kind = provenance[a]
        receiver_origin = origins[a]
        origins.delete(a) unless %w[ENTER NOP DEBUG SETIV SETIDX JMP JMPUW JMPIF JMPNOT JMPNIL RETURN RETSELF RETNIL RETTRUE RETFALSE].include?(op)
        resolved_target = nil
        resolved_core_contract = nil
        resolved_location = nil
        boundary_outcome_contract = nil
        operation_result_type = nil
        heap_argument_bindings = nil
        next_pc = insns[positions.index(ins['pc']) + 1]&.fetch('pc') || record.fetch('ilen')
        proc_binding=proc_call_binding(record,ins) || saved_block_call_binding(record,ins)
        emit = if saved_closure_profile? && %w[BLOCK LAMBDA].include?(op) && @request_proc_sites.key?([id,ins['pc']])
          descriptor=request_proc_descriptor(record,ins)
          provenance[a]="saved_proc_#{descriptor.fetch('id')}".to_sym
          set(a,request_proc_wat(record,ins))
        elsif request_proc_constructor?(record,ins)
          provenance[a]=provenance[a+c+1]
          set(a,get(a+c+1))
        elsif proc_binding
          if ins['runtime_proc_arguments']
            types=typed_source[:facts].fetch(ins['pc'])[a+1]&.first
            ids=types && saved_object_ids(types)
            raise Unsupported,'runtime Proc Array lacks current reference binding' if !ids || ids.empty?
            heap_argument_bindings=[{'formal_param'=>1,'kind'=>types.to_s,'object_ids'=>ids}]
          end
          resolved_target='$dispatch_saved_proc'
          prior_proc_emit_source=@proc_emit_typed_source
          @proc_emit_typed_source=typed_source
          begin
            operation_result_type,proc_effects,proc_emit=emit_saved_proc_call(record,ins,proc_binding)
          ensure
            @proc_emit_typed_source=prior_proc_emit_source
          end
          provenance[a]=operation_result_type
          proc_emit
        elsif missing_exception_name_site?(record,ins,receiver_kind)
          field=symbol(record,ins['args'][1]);offset={'name'=>40,'args'=>48,'receiver'=>56}.fetch(field)
          operation_result_type=TypeSet.new(ins.fetch('native_missing_field_types'))
          operation_result_type=:symbol if field=='name'
          provenance[a]=operation_result_type
          set(a,"(i64.load offset=#{offset} (i32.wrap_i64 #{get(a)}))")
        elsif sealed_exception_message_site?(record,ins,receiver_kind)
          operation_result_type=:string
          provenance[a]=:string
          set(a,"(i64.load offset=32 (i32.wrap_i64 #{get(a)}))")
        else
        case op
               when 'PROCAPIERROR' then proc_api_error_wat(record,ins)
               when 'PROCCOPY'
                 set(a,"(block (result i64) (local.set $tmp (i64.extend_i32_u (call $alloc (i32.const #{ClosureValues::CLOSURE_BYTES})))) (memory.copy (i32.wrap_i64 (local.get $tmp)) (i32.wrap_i64 (local.get $block)) (i32.const #{ClosureValues::CLOSURE_BYTES})) (local.get $tmp))")
               when 'PROCCURRYLIMIT' then proc_api_limit_wat(record,ins)
               when 'ENTER' then app_keyword_method?(id) ? app_keyword_entry_wat(record) : (proc_function?(id) ? proc_enter_wat(record) : '')
               when 'KARG'
                 keyword_name=symbol(record,b);types=@app_keyword_types.fetch(id).fetch(keyword_name,TypeSet.new([:unknown]))
                 provenance[a]=types.one? ? types.atoms.first : types
                 error=@app_dynamic_keyword_targets&.include?(id) ? app_dynamic_missing_keyword_wat(record,ins) : app_keyword_error_wat(record,ins['pc'],"missing keyword: #{keyword_name}")
                 "(call $app_keyword_take #{get(@app_keyword_specs.fetch(id)[:keyword_slot])} (i64.const #{graph_symbol_id(keyword_name)*8+3})) (local.set $value) (local.set $status)\n(if (i32.eqz (local.get $status)) (then #{error}))\n#{set(a,'(local.get $value)')}"
               when 'KEY_P'
                 provenance[a]=:bool
                 "(call $app_hash_lookup #{get(@app_keyword_specs.fetch(id)[:keyword_slot])} (i64.const #{graph_symbol_id(symbol(record,b))*8+3})) (local.set $value) (local.set $status)\n#{set(a,'(if (result i64) (local.get $status) (then (i64.const 6)) (else (i64.const 2)))')}"
               when 'APPNAMEIS','APPNAMEGUARD'
                 domain=ins['ruby_name_domain'];input=provenance[b];atoms=input.is_a?(TypeSet) ? input.atoms : [input]
                 raise Unsupported,"IREP #{id} PC #{ins['pc']}: invalid finite Symbol name guard" unless atoms==[:symbol] && domain.is_a?(Array) && !domain.empty? && domain.all?{|value|value.is_a?(String)} && domain.include?(symbol(record,ins['args'][2]))
                 provenance[a]=:bool if op=='APPNAMEIS'
                 check="(i64.eq #{get(b)} (i64.const #{graph_symbol_id(symbol(record,ins['args'][2]))*8+3}))"
                 op=='APPNAMEGUARD' ? "(if (i32.eqz #{check}) (then unreachable))" : set(a,"(select (i64.const 6) (i64.const 2) #{check})")
               when 'APPSDEF'
                 provenance[a]=:symbol
                 definition=ins.fetch('singleton_definition')
                 "(call $app_singleton_set #{get(a)} (i32.const #{graph_symbol_id(definition['method'])}) (i32.const #{definition['target_irep']}))\n#{set(a,"(i64.const #{graph_symbol_id(definition['method'])*8+3})")}"
               when 'APPMETHODIS','APPMETHODGUARD'
                 provenance[a]=:bool if op=='APPMETHODIS'
                 app_singleton_test_wat(ins)
               when 'APPHASHAPI'
                 hash_api_validate!(record,ins,typed_source[:facts].fetch(ins['pc']))
                 operation_result_type=normalize_typeset_kind(hash_api_result_type(record,ins,typed_source[:facts].fetch(ins['pc'])))
                 provenance[a]=operation_result_type
                 hash_api_wat(record,ins)
               when 'APPNOBLOCK'
                 terminal=true;provenance[a]=:local_jump_error
                 "(call $no_block_given (local.get $ctx)) (local.set $target) (local.set $value) (local.set $status) #{emit_raise_result_dispatch(record,ins['pc'],{'provenances'=>['guest-local-jump-error-v1']})} #{emit_nonzero_result_exit(record)}"
               when 'APPBLOCKGIVEN'
                 provenance[a]=:bool
                 set(a,'(select (i64.const 6) (i64.const 2) (i64.ne (local.get $block) (i64.const 0)))')
               when 'APPSPLATERROR'
                 terminal=true;provenance[a]=ins['array_size_error'] ? array_native_error_kind(ins) : :type_error
                 splat_error_wat(record,ins)
               when 'APPARRAYIDENTITY'
                 provenance[a]=:bool
                 set(a,"(select (i64.const 6) (i64.const 2) (i64.eq #{get(a)} #{get(b)}))")
               when 'APPARRAYFREEZE'
                 "(i32.store offset=4 (call $app_collection_ptr #{get(a)} (i32.const 2)) (i32.or (i32.load offset=4 (call $app_collection_ptr #{get(a)} (i32.const 2))) (i32.const 1)))"
               when 'APPARRAYCLEAR'
                 "(call $app_collection_mutable (call $app_collection_ptr #{get(a)} (i32.const 2))) (i32.store offset=32 (call $app_collection_ptr #{get(a)} (i32.const 2)) (i32.const 0))"
               when 'APPARRAYFROZEN'
                 provenance[a]=:bool
                 set(a,"(if (result i64) (i32.and (i32.load offset=4 (call $app_collection_ptr #{get(b)} (i32.const 2))) (i32.const 1)) (then (i64.const 6)) (else (i64.const 2)))")
               when 'APPCLASSIS','APPCLASSGUARD' 
                 provenance[a]=:bool if op=='APPCLASSIS'
                 app_class_test_wat(ins)
               when 'APPDUCKCALL'
                 provenance[a]=:integer
                 set(a,app_duck_wat(ins,get(a)))
               when 'APPUNPACKINTEGER'
                 raise Unsupported,'integer unpack lost receiver proof' unless receiver_kind==:string
                 data=ins.fetch('binary_unpack');provenance[a]=:integer
                 truth=->(r){"(i32.and (i64.ne #{get(r)} (i64.const 0)) (i64.ne #{get(r)} (i64.const 2)))"}
                 offset=data['dynamic_offset'] ? "(i32.add (i32.const 48) (i32.wrap_i64 (i64.shr_s #{get(a+1)} (i64.const 3))))" : "(i32.const #{48+data['offset']})"
                 bits="(call $binary_integer_load (i32.add (i32.wrap_i64 #{get(a)}) #{offset}) (i32.const #{data['width']}) #{truth.call(a+3)} #{truth.call(a+4)})"
                 set(a,"(i64.or (i64.shl #{bits} (i64.const 3)) (i64.const 1))")
               when 'APPCODECBINARY'
                 raise Unsupported,'codec binary copy lost String proof' unless receiver_kind==:string
                 provenance[a]=:string
                 "(local.set $tmp (call $string_copy (call $web_string_data #{get(a)}) (i32.load offset=32 (i32.wrap_i64 #{get(a)})))) (i32.store offset=4 (i32.wrap_i64 (local.get $tmp)) (i32.const 4)) #{set(a,'(local.get $tmp)')}"
               when 'APPCODECSLICE'
                 raise Unsupported,'codec slice lost type proof' unless receiver_kind==:string && provenance[a+1]==:integer && provenance[a+2]==:integer
                 provenance[a]=:string
                 set(a,"(call $string_copy (i32.add (i32.add (i32.wrap_i64 #{get(a)}) (i32.const 48)) (i32.wrap_i64 (i64.shr_s #{get(a+1)} (i64.const 3)))) (i32.wrap_i64 (i64.shr_s #{get(a+2)} (i64.const 3))))")
               when 'APPCODECBYTE'
                 raise Unsupported,'codec byte lost type proof' unless receiver_kind==:string && provenance[a+1]==:integer
                 provenance[a]=:integer
                 set(a,"(i64.or (i64.shl (i64.extend_i32_u (i32.load8_u (i32.add (i32.add (i32.wrap_i64 #{get(a)}) (i32.const 48)) (i32.wrap_i64 (i64.shr_s #{get(a+1)} (i64.const 3)))))) (i64.const 3)) (i64.const 1))")
               when 'APPBASE64'
                 raise Unsupported,'Base64 lost receiver proof' unless receiver_kind==:string
                 mode=ins.fetch('base64_mode');provenance[a]=mode=='end' ? :integer : :string
                 set(a,"(call $aot_base64_#{mode} #{get(a)} #{mode=='encode' ? '' : get(a+1)})")
               when 'APPPACKFLOAT','APPUNPACKFLOAT'
                 provenance[a]=op=='APPPACKFLOAT' ? :string : :float
                 set(a,"(call $aot_#{op=='APPPACKFLOAT' ? 'pack' : 'unpack'}_float #{get(a)} (i32.const #{ins.fetch('binary_width')}) #{get(a+2)})")
               when 'APPPACKINTEGER'
                 raise Unsupported,'integer codec lost receiver proof' unless receiver_kind==:integer
                 provenance[a]=:string
                 set(a,"(call $aot_pack_integer #{get(a)} (i32.const #{ins.fetch('binary_width')}) #{get(a+2)})")
               when 'APPTOSTRING'
                 atoms=receiver_kind.is_a?(TypeSet) ? receiver_kind.atoms : [receiver_kind]
                 raise Unsupported,"to_s requires current sealed Integer/String, got #{receiver_kind}" unless !atoms.empty? && (atoms-((@hash_api_profile || @array_initialize_aot_profile || record['runtime_proc_loose']) ? [:integer,:string,:bool,:nil,:symbol] : [:integer,:string,:bool])).empty?
                 source=get(a);provenance[a]=:string
                 if (@hash_api_profile || @array_initialize_aot_profile || record['runtime_proc_loose']) && (atoms.include?(:nil) || atoms.include?(:symbol))
                   raise Unsupported,'NilClass#to_s lookup overridden' if @snapshot['classes'].key?('NilClass') && instance_method_lookup('NilClass','to_s')
                   expression=source
                   if atoms.include?(:symbol)
                     raise Unsupported,'Symbol#to_s lookup overridden' if instance_method_lookup('Symbol','to_s')
                     symbol_text='(unreachable)'
                     @app_symbols.each do |name,id|
                       bytes=name.b
                       copied="(call $string_copy (i32.const #{literal(bytes.unpack1('H*'))}) (i32.const #{bytes.bytesize}))"
                       symbol_text="(if (result i64) (i64.eq #{source} (i64.const #{id*8+3})) (then #{copied}) (else #{symbol_text}))"
                     end
                     expression="(if (result i64) (i64.eq (i64.and #{source} (i64.const 7)) (i64.const 3)) (then #{symbol_text}) (else #{expression}))"
                   end
                   expression="(if (result i64) (i64.eq (i64.and #{source} (i64.const 7)) (i64.const 1)) (then (call $app_integer_to_s #{source})) (else #{expression}))" if atoms.include?(:integer)
                   if atoms.include?(:bool)
                     raise Unsupported,'Boolean#to_s lookup overridden' if %w[TrueClass FalseClass Object].any?{|klass|@snapshot['methods'].key?("#{klass}#to_s")}
                     bool="(if (result i64) (i64.eq #{source} (i64.const 6)) (then (call $string_copy (i32.const #{literal('true'.unpack1('H*'))}) (i32.const 4))) (else (call $string_copy (i32.const #{literal('false'.unpack1('H*'))}) (i32.const 5))))"
                     expression="(if (result i64) (i32.or (i64.eq #{source} (i64.const 6)) (i64.eq #{source} (i64.const 2))) (then #{bool}) (else #{expression}))"
                   end
                   set(a,"(if (result i64) (i64.eqz #{source}) (then (call $string_copy (i32.const #{literal('')}) (i32.const 0))) (else #{expression}))")
                 elsif atoms==[:bool]
                   raise Unsupported,'Boolean#to_s lookup overridden' if %w[TrueClass FalseClass Object].any?{|klass| @snapshot.fetch('methods').key?("#{klass}#to_s")}
                   yes='true'.unpack1('H*');no='false'.unpack1('H*')
                   set(a,"(if (result i64) (i64.eq #{source} (i64.const 6)) (then (call $string_copy (i32.const #{literal(yes)}) (i32.const 4))) (else (call $string_copy (i32.const #{literal(no)}) (i32.const 5))))")
                 elsif atoms==[:string]
                   set(a,source)
                 elsif atoms==[:integer]
                   set(a,"(call $app_integer_to_s #{source})")
                 else
                   raise Unsupported,'mixed Boolean to_s requires guarded dispatch' if atoms.include?(:bool)
                   set(a,"(if (result i64) (i64.eq (i64.and #{source} (i64.const 7)) (i64.const 1)) (then (call $app_integer_to_s #{source})) (else #{source}))")
                 end
               when 'KEYEND'
                 if @app_dynamic_keyword_targets&.include?(id)
                   @component_roots << 'string.copy';@component_roots << 'string.concat'
                   slot=@app_keyword_specs.fetch(id)[:keyword_slot]
                   error=saved_closure_profile? ? "(call $new_saved_proc_error (call $app_unknown_keyword_message #{get(slot)}) (i32.const #{ClosureValues::CLASS_IDS.fetch('ArgumentError')}))" : "(call $app_argument_error (call $app_unknown_keyword_message #{get(slot)}))"
                   "(if (i32.gt_u (i32.load offset=32 (i32.wrap_i64 #{get(slot)})) (i32.const 0)) (then (local.set $value #{error}) (local.set $status (i32.const 1)) (local.set $target (i64.const 0)) #{emit_raise_result_dispatch(record,ins['pc'],{'provenances'=>['guest-argument-error-v1']})} #{emit_nonzero_result_exit(record)}))"
                 else
                 remaining=app_keyword_remaining(id).flatten.uniq
                 slot=@app_keyword_specs.fetch(id)[:keyword_slot]
                 checks=remaining.map{|key|"(if (i64.eq (local.get $value) (i64.const #{graph_symbol_id(key)*8+3})) (then #{app_keyword_error_wat(record,ins['pc'],"unknown keyword: #{key}")}))"}.join("\n")
                 "(if (i32.gt_u (i32.load offset=32 (i32.wrap_i64 #{get(slot)})) (i32.const 0)) (then (local.set $value (i64.load (i32.load offset=40 (i32.wrap_i64 #{get(slot)})))) #{checks} unreachable))"
                 end
               when 'NOP', 'DEBUG' then ''
               when 'APPITEREMPTY'
                 source=ins['app_iteration']['mode']==0 ? a+1 : a
                 operation_result_type=provenance[a]=provenance[source]
                 closure=get(ins['app_iteration']['block_register'])
                 "#{native_acceptance_entry_wat(closure)} (if (i32.ne (i32.load offset=32 (i32.wrap_i64 #{get(a)})) (i32.const 0)) (then unreachable)) #{native_acceptance_exit_wat(closure)}\n#{set(a,get(source))}"
               when 'BLOCK'
                 profile=site_profile(id,ins['pc'])
                 raise Unsupported,"IREP #{id} PC #{ins['pc']} BLOCK: block token mismatch" unless profile && ins['pc']==profile['create_pc']
                 provenance[a]=:block
                 code_setup=@block_profiles ? "(global.set $block_code (i32.const #{profile['block_irep']}))\n        (call $record_activation (local.get $tmp) (i32.const 3) (local.get $caller_token) #{return_enabled? ? "(global.get $block_return_owner)" : "(i64.const 0)"} (i32.const #{profile['block_irep']}) (local.get $self))\n        " : ''
                 "#{@block_profiles ? '(local.set $block_context (call $save_block_context))' : ''}(if (i64.ne (global.get $live_block_token) (i64.const 0)) (then unreachable))\n        (local.set $tmp (global.get $block_next_token))\n        (global.set $live_block_token (local.get $tmp))\n        (global.set $block_lexical_self (local.get $self))\n        (global.set $block_next_token (i64.add (local.get $tmp) (i64.const 1)))\n        (global.set $block_token_count (i32.add (global.get $block_token_count) (i32.const 1)))\n        #{return_enabled? ? closure_return_binding_wat(record,profile) : ""}#{code_setup}#{capture_runtime_enabled? ? closure_capture_binding_wat(record,profile) : ''}#{set(a,'(local.get $tmp)')}"
               when 'GETUPVAR'
                 binding=capture_binding(record,ins)
                 resolved_location={'kind'=>'internal.Cell.value',**binding}
                 operation_result_type=provenance[a]=capture_operation_type(record,ins,emission_union_analysis)
                 set(a,"(call $capture_cell_get #{capture_cell_wat(binding)})")
               when 'SETUPVAR'
                 binding=capture_binding(record,ins)
                 resolved_location={'kind'=>'internal.Cell.value',**binding}
                 "(call $capture_cell_set #{capture_cell_wat(binding)} #{get(a)})"
               when 'SSENDB'
                 profile=site_profile(id,ins['pc'])
                 raise Unsupported,"IREP #{id} PC #{ins['pc']} SSENDB: block token mismatch" unless profile && ins['pc']==profile['send_pc']
                 call_summary=static_summary_for(record,ins,profile['callee'])
                 invoke_normal=normal_outcome_if_present!(call_summary,irep:id,pc:ins['pc'])
                 resolved_target="$#{profile['callee']}"
                 operation_result_type=invoke_normal ? normalize_typeset_kind(TypeSet.new(invoke_normal.fetch('return_type').split('|'))) : :bottom
                 provenance[a]=operation_result_type
                 @method_calls[name] << {'pc'=>ins['pc'],'callee'=>profile['callee'],'kind'=>'block-call'}
                 applied_summaries << {'pc'=>ins['pc'],'callee'=>profile['callee'],'return_type'=>invoke_normal ? invoke_normal.fetch('return_type') : 'bottom','return_value_id'=>"call-result:#{profile['callee']}:#{ins['pc']}",'return_source'=>'final callee NORMAL/control join','effects'=>invoke_normal ? invoke_normal.fetch('effects',{}) : block_outcome_effects(call_summary.fetch('exits'))}
                 terminal=true unless invoke_normal
                 accept_setup=break_profile? ? "(if (i64.ne (global.get $break_acceptance_token) (i64.const 0)) (then unreachable))\n        (local.set $tmp (global.get $block_next_token))\n        (global.set $block_next_token (i64.add (local.get $tmp) (i64.const 1)))\n        (global.set $block_token_count (i32.add (global.get $block_token_count) (i32.const 1)))\n        (global.set $break_acceptance_token (local.get $tmp))\n        (global.set $break_last_acceptance_token (local.get $tmp))\n        (global.set $break_acceptance_kind (i32.const 2))\n        (global.set $break_acceptance_closure #{get(a+1)})\n        (global.set $break_last_closure_token #{get(a+1)})\n        #{@block_profiles ? "(call $record_activation (local.get $tmp) (i32.const 2) #{get(a+1)} (i64.const 0) (global.get $block_code) (local.get $self))" : ''}\n        " : ''
                 "#{accept_setup}(call #{resolved_target} (local.get $ctx) (local.get $self) (i32.const 0) (i32.const 0) (i64.const 0) #{get(a+1)} (i64.const 0))\n        (local.set $target) (local.set $value) (local.set $status)\n        #{@block_profiles ? '(call $restore_block_context (local.get $block_context))' : ''}\n        #{return_enabled? ? emit_return_result_dispatch(record,ins['pc']) : ''}#{emit_raise_result_dispatch(record,ins['pc'],call_summary.dig('exits','RAISE')) if call_summary.dig('exits','RAISE')}\n        #{emit_nonzero_result_exit(record)}\n        #{invoke_normal ? set(a,'(local.get $value)') : 'unreachable'}"
               when 'BLKPUSH'
                 if saved_block_helper?(id)
                   provenance[a]=:closure
                   set(a,'(local.get $block)')
                 else
                 raise Unsupported,"IREP #{id} PC #{ins['pc']} BLKPUSH: expected accepted block" unless @block_activation && block_receiver?(id)
                 provenance[a]=:block
                 "(if (i32.or (i64.eq (local.get $block) (i64.const 0)) (i64.ne (local.get $block) (global.get $accepted_block_token))) (then unreachable))\n        #{set(a,'(local.get $block)')}"
                 end
               when 'BLKCALL'
                 raise Unsupported,"IREP #{id} PC #{ins['pc']} BLKCALL: expected accepted block" unless @block_activation && block_receiver?(id) && (b==1 || (saved_closure_profile? && b==0))
                 raise Unsupported,"IREP #{id} PC #{ins['pc']} BLKCALL: block argument must be String" unless b==0 || provenance[a+1]==:string
                 resolved_target=@block_profiles ? "$dispatch_literal_#{id}" : "$App_block_#{@block_activation['block_irep']}"
                 block_outcomes=yield_outcomes!(record,pc:ins['pc'])
                 block_normal=block_outcomes['NORMAL']
                 operation_result_type=block_normal ? normalize_typeset_kind(TypeSet.new(block_normal.fetch('return_type').split('|'))) : :bottom
                 provenance[a]=operation_result_type if block_normal
                 @method_calls[name] << {'pc'=>ins['pc'],'callee'=>resolved_target,'kind'=>'block-activation'}
                 applied_summaries << {'pc'=>ins['pc'],'callee'=>resolved_target.delete_prefix('$'),'return_type'=>block_normal ? block_normal.fetch('return_type') : 'bottom','return_value_id'=>"block-result:#{resolved_target.delete_prefix('$')}:#{ins['pc']}",'return_source'=>'final block NORMAL outcome','effects'=>block_outcome_effects(block_outcomes,consumed:true),'outcome_mapping'=>block_outcomes.keys.to_h{|kind|[kind,kind=='NORMAL' ? 'continue' : (kind=='BREAK_TO' ? 'consume into callee NORMAL' : 'propagate control')]}}
                 parent=break_profile? ? '(global.get $break_acceptance_token)' : get(a)
                 consume=block_outcomes.key?('BREAK_TO') ? "(if (i32.eq (local.get $status) (i32.const 3)) (then\n          (call $validate_break_acceptance (local.get $target) (local.get $owner_token) (local.get $block) (i32.const 2))\n          (global.set $break_last_consumed_target (local.get $target))\n          (global.set $break_consumed_count (i32.add (global.get $break_consumed_count) (i32.const 1)))\n          #{acceptance_retirement_wat}\n          (return (i32.const 0) (local.get $value) (i64.const 0))))\n        " : ''
                 if @block_profiles && block_outcomes.key?('BREAK_TO')
                   consume="(if (i32.eq (local.get $status) (i32.const 3)) (then #{emit_pending_break(record,ins['pc'],'(local.get $value)','(local.get $target)')}))\n        "
                 end
                 terminal=true unless block_normal
                 continuation=block_normal ? set(a,'(local.get $value)') : 'unreachable'
                 "(if (i32.ne (global.get $block_active_count) (i32.const 0)) (then unreachable))\n        (if (i64.ne #{get(a)} (global.get $accepted_block_token)) (then unreachable))\n        (local.set $activation_token (global.get $block_next_token))\n        (global.set $block_next_token (i64.add (local.get $activation_token) (i64.const 1)))\n        (global.set $block_token_count (i32.add (global.get $block_token_count) (i32.const 1)))\n        (global.set $block_active_token (local.get $activation_token))\n        (global.set $block_last_activation_token (local.get $activation_token))\n        (global.set $block_parent_token #{parent})\n        (global.set $block_active_count (i32.const 1))\n        #{@block_profiles ? '(call $record_activation (local.get $activation_token) (i32.const 4) (global.get $break_acceptance_token) (local.get $owner_token) (global.get $block_code) (local.get $self))' : ''}\n        (global.set $block_last_parent_token #{parent})\n        (global.set $yield_token_#{@block_profiles ? "#{id}_" : ""}#{ins['pc']} (local.get $activation_token))\n        (global.set $yield_parent_#{@block_profiles ? "#{id}_" : ""}#{ins['pc']} #{parent})\n        (local.set $argv (call $alloc (i32.const 8)))\n        (i64.store (local.get $argv) #{b==0 ? '(i64.const 0)' : get(a+1)})\n        (call #{resolved_target} (local.get $ctx) (local.get $self) (local.get $argv) (i32.const #{b}) (i64.const 0) #{get(a)} (local.get $activation_token))\n        (local.set $target) (local.set $value) (local.set $status)\n        (if (i32.ne (global.get $block_active_count) (i32.const 0)) (then unreachable))\n        #{consume}#{return_enabled? ? emit_return_result_dispatch(record,ins['pc']) : ''}#{@block_profiles && block_outcomes['RAISE'] ? emit_raise_result_dispatch(record,ins['pc'],block_outcomes['RAISE']) : '(if (i32.ne (local.get $status) (i32.const 0)) (then unreachable))'}\n        #{continuation}"
               when 'MOVE' then provenance[a] = provenance[b]; origins[a] = origins[b] if origins[b]; literal_reg[a] = literal_reg[b]; literal_int[a] = literal_int[b]; literal_origin[a] = literal_origin.fetch(b,b); (ins['array_initialize_zero_clear'] ? "(i32.store offset=32 (call $app_collection_ptr #{get(b)} (i32.const 2)) (i32.const 0))\n" : '')+set(a,ins['array_initialize_copy'] ? "(call $app_array_initialize_copy #{get(ins['array_initialize_copy']['target_register'])} #{get(ins['array_initialize_copy']['source_register'])})" : get(b))
               when 'LOADSELF' then provenance[a] = (array_method_self_type(record)&.then{|type|normalize_typeset_kind(type)} || @scalar_method_self_types&.fetch(id,nil) || :self); set(a, '(local.get $self)')
               when 'LOADL'
                 value=record.fetch('pool')[b]
                 if value.key?('float_bits')
                   provenance[a]=:float
                   bytes=[12,1,@snapshot['classes'].fetch('Float')['id'],8,0,0,1].pack('V4Q<V2')+[value.fetch('float_bits')].pack('Q<')
                   set(a,"(i64.const #{literal(bytes.unpack1('H*'))})")
                 else
                   provenance[a]=:integer;set(a,encoded_int(value.fetch('integer')))
                 end
               when 'APPFLOATTOINT'
                 provenance[a]=:integer
                 set(a,"(i64.or (i64.shl (i64.trunc_f64_s (f64.load offset=32 (i32.wrap_i64 #{get(b)}))) (i64.const 3)) (i64.const 1))")
               when 'LOADNIL' then provenance[a] = :nil; set(a, '(i64.const 0)')
               when 'LOADTRUE' then provenance[a] = :bool; set(a, '(i64.const 6)')
               when 'LOADFALSE' then provenance[a] = :bool; set(a, '(i64.const 2)')
               when 'NOT' then provenance[a] = :bool; set(a, "(select (i64.const 6) (i64.const 2) (call $false_value #{get(a)}))")
               when 'LOADI8' then provenance[a] = :integer; literal_int[a] = b; literal_origin[a]=a; set(a, encoded_int(b))
               when 'LOADINEG' then provenance[a] = :integer; literal_int[a] = -b; literal_origin[a]=a; set(a, encoded_int(-b))
               when 'LOADI__1' then provenance[a] = :integer; literal_int[a] = -1; literal_origin[a]=a; set(a, encoded_int(-1))
               when /\ALOADI_([0-7])\z/ then n = Regexp.last_match(1).to_i; provenance[a] = :integer; literal_int[a] = n; literal_origin[a]=a; set(a, encoded_int(n))
               when 'LOADI16' then n = b >= 32_768 ? b - 65_536 : b; provenance[a] = :integer; literal_int[a] = n; literal_origin[a]=a; set(a, encoded_int(n))
               when 'LOADI32'
                 n = (b << 16) | c
                 provenance[a] = :integer
                 literal_int[a] = n >= 2**31 ? n - 2**32 : n
                 literal_origin[a]=a
                 set(a, encoded_int(literal_int[a]))
               when 'APPGETIDX','APPSETIDX','APPPUSH'
                 data=ins.fetch('collection_operation');resolved_location=app_collection_location(ins)
                 receiver_kind=provenance[data.fetch('receiver_register')]
                 if op=='APPGETIDX'
                   if ins['dynamic_array_read']
                     type=typed_source && typed_source[:facts].dig(ins['pc'],data['key_register'],0)
                     raise Unsupported,'dynamic Array read requires exact Integer index' unless type&.atoms==[:integer]
                   end
                   hash_collection_default_proc_validate!(ins,typed_source && typed_source[:facts][ins['pc']])
                   result=if typed_source && typed_source[:facts][ins['pc']]
                     app_collection_type_read(ins,typed_source[:facts][ins['pc']],@heap_read_overrides[name])
                   else
                     app_collection_read_type(ins,@heap_read_overrides[name])
                   end
                   provenance[a]=result.include?('|') ? TypeSet.new(result.split('|')) : result.to_sym
                   resolved_location['result_type']=result
                   key=data['key_constant'].nil? ? get(data.fetch('key_register')) : encoded_int(data['key_constant'])
                   resolved_target=data['kind']=='Array.slot' ? '$app_array_get' : '$app_hash_get'
                   if (post=ins['array_runtime_suffix'])
                     set(a,"(call $app_array_post_get #{get(post['source_register'])} (i32.const #{post['pre']}) (i32.const #{post['post']}) (i32.const #{post['offset']}))")
                   else
                     set(a,"(call #{resolved_target} #{get(data['receiver_register'])} #{key})")
                   end
                 elsif (copy=ins['array_runtime_concat'])
                   operation_result_type='array'
                   set(a,"(call $app_array_concat_copy #{get(a)} #{get(copy['source_register'])})")
                 else
                   value_register=op=='APPPUSH' ? a+1 : a+2
                   assigned=provenance[value_register]
                   raise Unsupported,'app collection assigned value is unknown' if assigned==:unknown || assigned.nil?
                   operation_result_type=assigned.to_s
                   resolved_target=op=='APPPUSH' ? '$app_array_push' : (data['kind']=='Array.slot' ? '$app_array_set' : '$app_hash_set')
                   call=op=='APPPUSH' ? "(call #{resolved_target} #{get(a)} #{get(a+1)})" : "(call #{resolved_target} #{get(a)} #{get(a+1)} #{get(a+2)})"
                   op=='APPPUSH' ? set(a,call) : "(drop #{call})"
                 end
               when 'INSTANCEGETIV'
                 field=ins.fetch('instance_ivar');resolved_location=instance_location(ins)
                 fact=typed_source && typed_source[:facts].dig(ins['pc'],field.fetch('type_key'))
                 provenance[a]=fact ? normalize_typeset_kind(fact.first) : :unknown
                 provenance[a]=normalize_typeset_kind(TypeSet.new(@heap_read_overrides[name][ins['pc']].split('|'))) if @heap_read_overrides[name][ins['pc']]
                 set(a,app_instance_field_access(field,result: 'i64'){|geometry|"(i64.load offset=#{geometry.fetch('value_offset')} (i32.wrap_i64 (local.get $self)))"})
               when 'INSTANCESETIV'
                 field=ins.fetch('instance_ivar');object=@object_by_id.fetch(field.fetch('object_id'));layout=@instance_layouts.fetch(object['id'])
                 raise Unsupported,"IREP #{id} PC #{ins['pc']}: write to frozen Instance" if object['frozen']
                 kind=provenance[a];atoms=kind.is_a?(TypeSet) ? kind.atoms : [kind]
                 allowed_field_atoms=@app_instance_profile ? [:string,:integer,:bool,:nil,:instance,:array,:hash,:symbol] : [:string,:integer,:bool,:nil]
                 raise Unsupported,"IREP #{id} PC #{ins['pc']}: instance field value type unsupported #{kind}" unless atoms.all?{|atom|allowed_field_atoms.include?(atom) || (@app_instance_profile && saved_object_ids(atom).any?)}
                 resolved_location=instance_location(ins)
                 app_instance_field_access(field,result: nil) do |geometry|
                   bit_offset=geometry.fetch('presence_offset');mask=geometry.fetch('presence_mask')
                   "(i64.store offset=#{geometry.fetch('value_offset')} (i32.wrap_i64 (local.get $self)) #{get(a)})\n        (i64.store offset=#{bit_offset} (i32.wrap_i64 (local.get $self)) (i64.or (i64.load offset=#{bit_offset} (i32.wrap_i64 (local.get $self))) (i64.const #{mask})))"
                 end
               when 'LOADGRAPHVALUE'
                 provenance[a]=saved_kind(@graph_values.fetch(b))
                 set(a, ins.dig('instance_ivar','offset') ? "(i64.load offset=#{ins.fetch('instance_ivar').fetch('offset')} (i32.wrap_i64 (local.get $self)))" : "(i64.const #{@closure_snapshot.value_number(@graph_values.fetch(b))})")
               when 'LOADGRAPHREF'
                 provenance[a]=saved_kind({'ref'=>b})
                 set(a,"(i64.const #{@closure_snapshot.offsets.fetch(b)})")
               when 'LOADSYM'
                 provenance[a]=:symbol
                 set(a,"(i64.const #{graph_symbol_id(symbol(record,b))*8+3})")
               when 'STRING'
                 hex = pool(record, b)
                 provenance[a] = :string
                 literal_reg[a] = hex
                 set(a, "(call $string_copy (i32.const #{literal(hex)}) (i32.const #{hex.length / 2}))")
               when 'GETGV'
                 global_name=symbol(record,b);global_slot=global_slot_map[global_name]
                 raise Unsupported,"IREP #{id} PC #{ins['pc']} GETGV: global is outside reached finite set" unless global_slot
                 global_types=@global_type_facts[global_name]
                 raise Unsupported,"IREP #{id} PC #{ins['pc']} GETGV: global type is unknown" unless global_types && !global_types.atoms.include?(:unknown)
                 provenance[a]=normalize_typeset_kind(global_types)
                 set(a,"(global.get $ruby_gv_#{global_slot})")
               when 'SETGV'
                 global_name=symbol(record,b);global_slot=global_slot_map[global_name]
                 raise Unsupported,"IREP #{id} PC #{ins['pc']} SETGV: global is outside reached finite set" unless global_slot
                 global_types=@global_type_facts[global_name]
                 value_types=provenance[a].is_a?(TypeSet) ? provenance[a] : TypeSet.new([provenance[a] || :unknown])
                 raise Unsupported,"IREP #{id} PC #{ins['pc']} SETGV: value/global type is unknown" if value_types.atoms.include?(:unknown) || !global_types || global_types.atoms.include?(:unknown)
                 "(global.set $ruby_gv_#{global_slot} #{get(a)})"
               when 'GETIV'
                 ivar = symbol(record, b)
                 slot = @slots.index(ivar)
                 raise Unsupported, "IREP #{id} PC #{ins['pc']} unknown ivar" unless slot
                 provenance[a] = @block_profiles && typed_source && typed_source[:facts].dig(ins['pc'],-slot-1) ? normalize_typeset_kind(typed_source[:facts][ins['pc']][-slot-1].first) : ivar_types.fetch(ivar)
                 if !@block_profiles && @block_activation && block_receiver?(id) && ![:string,:bool].include?(provenance[a])
                   raise Unsupported,"IREP #{id} PC #{ins['pc']} GETIV: Gate33 callee state read requires snapshot-proven String or Boolean"
                 end
                 entry_ivar_requirements[ivar] ||= provenance[a].to_s unless written_ivars.include?(ivar)
                 set(a, "(i64.load offset=#{32 + slot * 8} (i32.wrap_i64 (local.get $self)))")
               when 'SETIV'
                 raise Unsupported,"IREP #{id} PC #{ins['pc']} write to frozen root Instance" if @snapshot['schema_version']==4 && @app['frozen']
                 raise Unsupported, "IREP #{id} PC #{ins['pc']} SETIV: parameter-derived mutation fact unsupported" if origins[a].is_a?(Array)&&origins[a].first==:parameter
                 ivar = symbol(record, b)
                 slot = @slots.index(ivar)
                 raise Unsupported, "IREP #{id} PC #{ins['pc']} unknown ivar" unless slot
                 kind = provenance[a]
                 raise Unsupported, "IREP #{id} PC #{ins['pc']} SETIV unknown value type" if kind.nil? || kind == :unknown
                 ivar_types[ivar] = kind
                 written_ivars << ivar
                 summary_writes << { 'location' => 'App.ivar', 'ivar' => ivar,
                   'value_type' => kind.to_s, 'source_irep' => id, 'source_pc' => ins['pc'],
                   'semantic_op' => 'WriteField' }
                 fact_events << { 'pc' => ins['pc'], 'facts' => { ivar => kind.to_s } }
                 "(i64.store offset=#{32 + slot * 8} (i32.wrap_i64 (local.get $self)) #{get(a)})"
               when 'GETIDX','GETIDX0'
                 operands=index_read_operands(ins)
                 receiver_register=operands.fetch(:receiver);key_register=operands[:key_register]
                 fixed_index=operands[:key_constant]
                 kind = provenance[receiver_register]
                 receiver_kind=kind;receiver_origin=origins[receiver_register] if receiver_register!=a
                 raise Unsupported, "IREP #{id} PC #{ins['pc']} GETIDX receiver #{kind}" unless saved_array_kind?(kind) || saved_hash_kind?(kind) || kind == :env_hash || kind == :string_array || (kind==:array && ins['proc_bound_array_read_types'])
                 key = key_register && literal_reg[key_register] && [literal_reg[key_register]].pack('H*')
                 if kind==:array && ins['proc_bound_array_read_types']
                   provenance[a]=normalize_typeset_kind(TypeSet.new(ins['proc_bound_array_read_types']))
                   resolved_target='$index_get'
                   @component_roots << 'index.get'
                 elsif saved_array_kind?(kind)
                   raise Unsupported, "IREP #{id} PC #{ins['pc']} Array index not integer" unless !fixed_index.nil? || provenance[key_register] == :integer
                   begin
                    dynamic_loop_index = fixed_index.nil? && cyclic_method && literal_origin[key_register] && insns.any? { |candidate| candidate['pc'] > ins['pc'] && candidate['args'][0] == literal_origin[a + 1] && %w[ADD ADDI ADDILV].include?(candidate['op']) }
                    if !fixed_index.nil? || (literal_int.key?(key_register) && !dynamic_loop_index)
                      ids=saved_object_ids(kind)
                      provenance[a] = ids.length>1 ? saved_array_candidate_value_type(kind,(fixed_index || literal_int.fetch(key_register))) : saved_array_value_type(kind, (fixed_index || literal_int.fetch(key_register)))
                      resolved_location = { 'kind'=>'Array.slot', 'object_ids'=>ids, 'selector'=>(fixed_index || literal_int.fetch(key_register)), 'result_type'=>provenance[a].to_s }
                      resolved_location['object_id']=ids.first if ids.one?
                    else
                      receiver_def,_receiver_chain=trace_move_def(insns,a,ins['pc'])
                      array_ivar = receiver_def&&receiver_def['op']=='GETIV' ? symbol(record,receiver_def['args'][1]) : nil
                      loop_proof = array_ivar && bounded_array_loop_proof(record,insns,blocks,ins,literal_origin[a+1],array_ivar)
                      raise Unsupported,"IREP #{id} PC #{ins['pc']} dynamic saved Array index lacks bounded-loop proof" unless loop_proof
                      candidates=saved_object_for(kind).fetch('elements').map{|value|saved_kind(value)}
                      provenance[a]=join_saved_candidate_kinds(candidates)
                      resolved_location = { 'kind'=>'Array.slots', 'object_id'=>saved_object_for(kind).fetch('id'), 'selectors'=>(0...candidates.length).to_a, 'selector'=>'dynamic-bounded', 'candidate_result_types'=>candidates.map(&:to_s), 'result_type'=>provenance[a].to_s, 'proof'=>loop_proof }
                    end
                   rescue Unsupported => error
                     raise Unsupported, "IREP #{id} PC #{ins['pc']} GETIDX: #{error.message}"
                   end
                 elsif kind == :string_array
                   raise Unsupported,'split Array index must be Integer' unless !fixed_index.nil? || provenance[key_register]==:integer
                   raise Unsupported,'split Array [] lookup overridden' if closed_instance_method_lookup('Array','[]')
                   provenance[a]=TypeSet.new([:string,:nil])
                   resolved_target='$web_split_array_get'
                   @component_roots << 'array.split_index'
                 elsif kind == :env_hash
                   raise Unsupported,'Rack env [] lookup overridden' if closed_instance_method_lookup('Hash','[]')
                   types=TypeSet.new(RackEnvTypes.lookup(key))
                   raise Unsupported, "IREP #{id} PC #{ins['pc']} env field type unknown #{key.inspect}" if types.atoms==[:unknown]
                   provenance[a] = normalize_typeset_kind(types)
                 else
                   if @snapshot['schema_version']==4
                     key=graph_request_selector(record,key_register,ins['pc'])
                     saved_object_ids(kind).each{|oid|raise Unsupported,'compare_by_identity Hash lookup is outside executable profile' if @object_by_id.fetch(oid)['compare_by_identity']}
                   end
                   raise Unsupported, "IREP #{id} PC #{ins['pc']} dynamic saved Hash key" unless key
                   begin
                    provenance[a] = saved_hash_value_type(kind, key)
                    resolved_location = { 'kind'=>'Hash.entry', 'object_ids'=>saved_object_ids(kind), 'selector'=>key, 'result_type'=>provenance[a].to_s }
                   rescue Unsupported => error
                     raise Unsupported, "IREP #{id} PC #{ins['pc']} GETIDX: #{error.message}"
                   end
                 end
                 unless kind == :env_hash || kind == :string_array
                   resolved_core_contract = @snapshot['schema_version']==4 && saved_hash_kind?(kind) ? graph_hash_contract(kind,provenance[key_register]) : Components.resolve_core_opcode(kind, 'GETIDX')
                   raise Unsupported, "IREP #{id} PC #{ins['pc']} GETIDX: core contract unavailable for #{kind}" unless resolved_core_contract
                   verify_core_contract!(resolved_core_contract, id, ins['pc'])
                   expected = resolved_core_contract[:args].first.to_sym
                   actual = fixed_index.nil? ? provenance[key_register] : :integer
                   raise Unsupported, "IREP #{id} PC #{ins['pc']} GETIDX: core contract #{resolved_core_contract[:id]} arg requires #{expected}, got #{actual}" unless actual == expected
                   resolved_target = Components::REGISTRY.fetch(resolved_core_contract[:component])[:provides].find { |symbol| symbol.start_with?('$') }
                 end
                 if (heap_type=@heap_read_overrides[name][ins['pc']])
                   provenance[a]=heap_type.include?('|') ? TypeSet.new(heap_type.split('|')) : heap_type.to_sym
                   resolved_location['result_type']=heap_type if resolved_location
                 end
                 if resolved_location && receiver_origin.is_a?(Array) && receiver_origin.first==:parameter
                   resolved_location['formal_param']=receiver_origin.last
                 end
                 literal_reg.delete(a)
                 set(a, "(call #{resolved_target || '$index_get'} #{get(receiver_register)} #{fixed_index.nil? ? get(key_register) : encoded_int(fixed_index)})")
               when 'SETIDX'
                 if origins[a + 2].is_a?(Array) && origins[a + 2].first==:parameter
                   raise Unsupported, "IREP #{id} PC #{ins['pc']} SETIDX: parameter-derived assigned value unsupported"
                 end
                 kind = provenance[a]
                 raise Unsupported, "IREP #{id} PC #{ins['pc']} SETIDX receiver #{kind}" unless saved_array_kind?(kind) || saved_hash_kind?(kind)
                 raise Unsupported,"IREP #{id} PC #{ins['pc']} write to frozen saved collection" if @snapshot['schema_version']==4 && saved_object_ids(kind).any?{|oid|@object_by_id.fetch(oid)['frozen']}
                 receiver_abs=abstract_saved_value(kind,proof:'cfg finite saved-object join')
                 raise Unsupported,"IREP #{id} PC #{ins['pc']} SETIDX points-to limit exceeded" if receiver_abs.points_to.length>16
                 if saved_array_kind?(kind)
                   raise Unsupported, "IREP #{id} PC #{ins['pc']} Array index not integer" unless provenance[a + 1] == :integer
                   dynamic_loop_index = cyclic_method && literal_origin[a + 1] && insns.any? { |candidate| candidate['pc'] > ins['pc'] && candidate['args'][0] == literal_origin[a + 1] && %w[ADD ADDI ADDILV].include?(candidate['op']) }
                   raise Unsupported, "IREP #{id} PC #{ins['pc']} dynamic saved Array index write unsupported" if dynamic_loop_index
                   raise Unsupported, "IREP #{id} PC #{ins['pc']} dynamic saved Array index" unless literal_int.key?(a + 1)
                   begin
                     expected = saved_array_candidate_value_type(kind, literal_int.fetch(a + 1))
                   rescue Unsupported => error
                     raise Unsupported, "IREP #{id} PC #{ins['pc']} SETIDX: #{error.message}"
                   end
                 else
                   key = literal_reg[a + 1] && [literal_reg[a + 1]].pack('H*')
                   raise Unsupported, "IREP #{id} PC #{ins['pc']} Hash update requires literal existing key" unless key
                   begin
                     expected = saved_hash_value_type(kind, key)
                   rescue Unsupported => error
                     raise Unsupported, "IREP #{id} PC #{ins['pc']} SETIDX: #{error.message}"
                   end
                 end
                 assigned = provenance[a + 2]
                 if saved_array_kind?(assigned) || saved_hash_kind?(assigned) || assigned.is_a?(TypeSet)
                   raise Unsupported,"IREP #{id} PC #{ins['pc']} SETIDX: points-to-valued weak/strong write unsupported"
                 end
                 unless assigned == expected || ([expected,assigned].all?{|candidate|%i[integer string].include?(candidate)})
                   raise Unsupported, "IREP #{id} PC #{ins['pc']} SETIDX: saved collection value type change #{expected} -> #{assigned || :unknown} is unsupported"
                 end
                 type_changing=assigned!=expected
                 object_ids=receiver_abs.points_to
                 selector=saved_array_kind?(kind) ? literal_int.fetch(a+1) : key
                 location_kind=saved_array_kind?(kind) ? 'Array.slot':'Hash.entry'
                 # The v3 weak profile is selected from the AbsValue points-to set, never
                 # from digits embedded in a debug kind name.  Until write-entry facts are
                 # threaded into this instruction pass, reject an earlier mutation/call
                 # rather than selecting v3 from stale snapshot element types.
                 prior_overlap=operations.any? do |prior|
                   next false unless prior['pc']<ins['pc']
                   next true if %w[SSEND SSEND0].include?(prior['rite_op'])
                   prior_location=prior['resolved_location']
                   prior['rite_op']=='SETIDX' && prior_location && prior_location['kind']==location_kind && prior_location['selector']==selector &&
                     !((prior_location['object_ids']||[prior_location['object_id']]).compact & object_ids).empty?
                 end
                 if assigned!=expected && object_ids.length>1 && prior_overlap
                   raise Unsupported,"IREP #{id} PC #{ins['pc']} SETIDX: multi-target type-changing write requires unchanged candidate entry facts"
                 end
                 resolved_core_contract=Components.resolve_core_scalar_write(kind,op,expected,assigned,candidate_count:object_ids.uniq.length)
                 raise Unsupported,"IREP #{id} PC #{ins['pc']} SETIDX: core contract unavailable for #{kind}" unless resolved_core_contract
                 verify_core_contract!(resolved_core_contract,id,ins['pc'])
                 expected_key=resolved_core_contract[:args].first.to_sym
                 raise Unsupported,"IREP #{id} PC #{ins['pc']} SETIDX: core contract #{resolved_core_contract[:id]} key requires #{expected_key}, got #{provenance[a+1]}" unless provenance[a+1]==expected_key
                 resolved_target=Components::REGISTRY.fetch(resolved_core_contract[:component])[:provides].find{|symbol|symbol.start_with?('$')}
                 strength=object_ids.one? ? 'strong' : 'weak'
                 locations=object_ids.map{|oid|{'kind'=>(saved_array_kind?(kind) ? 'Array.slot':'Hash.entry'),'object_id'=>oid,'selector'=>selector}}
                 resolved_location={ 'kind'=>(saved_array_kind?(kind) ? 'Array.slot' : 'Hash.entry'), 'object_ids'=>object_ids,
                   'selector'=>selector, 'value_type'=>assigned.to_s, 'write'=>'existing-value',
                   'update_strength'=>strength,'certainty'=>(strength=='strong' ? 'must':'may'),'candidate_locations'=>locations,
                   'abstract_receiver'=>receiver_abs.manifest,
                   'heap_nodes'=>object_ids.map{|oid|HeapNode.new(site:"snapshot:#{oid}",object_cardinality: :one,version:0).manifest},
                   'post_heap_fact'=>{'version'=>(strength=='strong' ? 1 : '0|1'),
                     'type_transfer'=>(strength=='strong' ? "replace #{expected} -> #{assigned}" : "join #{expected}|#{assigned}"),
                     'preserves'=>['shape','selector-exists']+(type_changing ? []:['value-type']),
                     'kills'=>['literal-value','exact-referent','prior-value-version']} }
                 formal_param=origins[a].is_a?(Array)&&origins[a].first==:parameter ? origins[a].last : nil
                 resolved_location['formal_param']=formal_param if formal_param
                 resolved_location['object_id']=object_ids.first if object_ids.one?
                 operation_result_type=assigned.to_s
                 summary_writes << { 'location' => (saved_array_kind?(kind) ? 'saved_array_slot' : 'saved_hash_entry'),
                   'object_ids' => object_ids, 'candidate_locations'=>locations,
                   'update_strength'=>strength,'certainty'=>(strength=='strong' ? 'must':'may'),
                   'post_heap_fact'=>resolved_location.fetch('post_heap_fact'),
                   'selector' => selector,
                   'value_type' => assigned.to_s, 'source_irep' => id, 'source_pc' => ins['pc'],
                   'semantic_op' => resolved_core_contract[:semantic_op], 'core_contract_id'=>resolved_core_contract[:id] }
                 summary_writes.last['formal_param']=formal_param if formal_param
                 summary_writes.last['object_id']=object_ids.first if object_ids.one?
                 "(drop (call #{resolved_target} #{get(a)} #{get(a + 1)} #{get(a + 2)}))"
               when 'ADD', 'STRCAT','SUB','MUL','DIV'
                 literal_int.delete(a)
                 literal_reg.delete(a)
                 resolved_core_contract = Components.resolve_core_opcode(provenance[a], op)
                 contract_arg_ok=resolved_core_contract&&resolved_core_contract[:args].first&.to_sym==provenance[a+1]
                 if op=='ADD' && !contract_arg_ok
                   block_start=blocks.find{|start,_list,finish|ins['pc']>=start&&ins['pc']<finish}&.first
                   predecessor=blocks.find do |_start,list,_finish|
                     last=list.last;next false unless last&&last['op']=='JMPNOT';npc=insns[positions.index(last['pc'])+1]&.fetch('pc')||record.fetch('ilen');jump_target(last,npc)==block_start
                   end
                   guard_send=predecessor&&predecessor[1].reverse.find{|candidate|%w[SEND SSEND].include?(candidate['op'])}
                   resolved_core_contract=Components.resolve_core_opcode(:string,op) if guard_send&&symbol(record,guard_send['args'][1])=='is_a?'
                 end
                 raise Unsupported, "IREP #{id} PC #{ins['pc']} #{op}: core contract unavailable for #{provenance[a]}" unless resolved_core_contract
                 verify_core_contract!(resolved_core_contract, id, ins['pc'])
                 expected = resolved_core_contract[:args].first&.to_sym
                 raise Unsupported, "IREP #{id} PC #{ins['pc']} #{op}: core contract #{resolved_core_contract[:id]} arg requires #{expected}, got #{provenance[a + 1]}" unless (expected == :tagged_value && proven_tagged_value_type?(provenance[a + 1])) || provenance[a + 1] == expected
                 resolved_target = Components::REGISTRY.fetch(resolved_core_contract[:component])[:provides].find { |symbol| symbol.start_with?('$') }
                 provenance[a] = resolved_core_contract[:result].to_sym
                 boundary_outcome_contract=Components.resolve_outcome_contract('integer.divide') if op=='DIV'
                 op=='DIV' ? arithmetic_division_wat(record,ins,get(a),get(a+1)) : set(a, "(call #{resolved_target} #{get(a)} #{get(a + 1)})")
               when 'ADDILV','SUBILV'
                 literal_int.delete(a)
                 resolved_core_contract = Components.resolve_core_opcode(provenance[a], op)
                 raise Unsupported, "IREP #{id} PC #{ins['pc']} ADDILV: core contract unavailable for #{provenance[a]}" unless resolved_core_contract
                 verify_core_contract!(resolved_core_contract, id, ins['pc'])
                 resolved_target = Components::REGISTRY.fetch(resolved_core_contract[:component])[:provides].find { |symbol| symbol.start_with?('$') }
                 provenance[a] = resolved_core_contract[:result].to_sym
                 set(a, "(call #{resolved_target} #{get(a)} #{encoded_int(c)})")
               when 'ADDI','SUBI'
                 literal_int.delete(a)
                 resolved_core_contract = Components.resolve_core_opcode(provenance[a], op)
                 if !resolved_core_contract && provenance[a].is_a?(TypeSet) && provenance[a].atoms.include?(:integer) && union_analysis
                   block_start=blocks.find{|start,_list,finish|ins['pc']>=start&&ins['pc']<finish}&.first
                   predecessor=blocks.find{|_start,list,_finish|last=list.last;last&&last['op']=='JMPNOT'&&insns[positions.index(last['pc'])+1]&.fetch('pc')==block_start}
                   guard_send=predecessor&&predecessor[1].reverse.find{|candidate|%w[SEND SSEND].include?(candidate['op'])}
                   refined=guard_send&&symbol(record,guard_send['args'][1])=='is_a?'&&predecessor[1].last['op']=='JMPNOT'
                   resolved_core_contract=Components.resolve_core_opcode(:integer,op) if refined
                 end
                 if !resolved_core_contract && @heap_probe
                   resolved_core_contract=Components.resolve_core_opcode(:integer,op)
                   @heap_probe_assumptions<<{'irep'=>id,'pc'=>ins['pc'],'op'=>op,'observed'=>provenance[a].to_s,'assumed'=>'integer'}
                 end
                 raise Unsupported, "IREP #{id} PC #{ins['pc']} ADDI requires refined Integer, got #{provenance[a]}; core contract unavailable" unless resolved_core_contract
                 verify_core_contract!(resolved_core_contract, id, ins['pc'])
                 resolved_target = Components::REGISTRY.fetch(resolved_core_contract[:component])[:provides].find { |symbol| symbol.start_with?('$') }
                 provenance[a] = resolved_core_contract[:result].to_sym
                 set(a, "(call #{resolved_target} #{get(a)} #{encoded_int(b)})")
               when 'EQ'
                 if typed_source && native_array_equality_types?(typed_source[:facts].fetch(ins['pc'])[a]&.first,typed_source[:facts].fetch(ins['pc'])[a+1]&.first)
                   validate_native_array_equality!(typed_source[:facts].fetch(ins['pc']),a)
                   resolved_target='$app_array_equal'
                   provenance[a]=:bool
                   set(a, "(call $app_array_equal #{get(a)} #{get(a+1)})")
                 else
                 resolved_core_contract = Components.resolve_core_opcode(provenance[a], op)
                 raise Unsupported, "IREP #{id} PC #{ins['pc']} EQ: core contract unavailable for #{provenance[a]}" unless resolved_core_contract
                 verify_core_contract!(resolved_core_contract, id, ins['pc'])
                 expected = resolved_core_contract[:args].first&.to_sym
                 raise Unsupported, "IREP #{id} PC #{ins['pc']} EQ: core contract #{resolved_core_contract[:id]} arg requires #{expected}, got #{provenance[a + 1]}" unless (expected == :tagged_value && proven_tagged_value_type?(provenance[a + 1])) || provenance[a + 1] == expected
                 resolved_target = Components::REGISTRY.fetch(resolved_core_contract[:component])[:provides].find { |symbol| symbol.start_with?('$') }
                 provenance[a] = resolved_core_contract[:result].to_sym
                 set(a, "(call #{resolved_target} #{get(a)} #{get(a + 1)})")
                 end
               when 'LT','LE','GT','GE'
                 literal_int.delete(a)
                 resolved_core_contract = Components.resolve_core_opcode(provenance[a], op)
                 raise Unsupported, "IREP #{id} PC #{ins['pc']} LT: core contract unavailable for #{provenance[a]}" unless resolved_core_contract
                 verify_core_contract!(resolved_core_contract, id, ins['pc'])
                 expected = resolved_core_contract[:args].first.to_sym
                 raise Unsupported, "IREP #{id} PC #{ins['pc']} LT: core contract #{resolved_core_contract[:id]} arg requires #{expected}, got #{provenance[a + 1]}" unless (expected == :tagged_value && proven_tagged_value_type?(provenance[a + 1])) || provenance[a + 1] == expected
                 resolved_target = Components::REGISTRY.fetch(resolved_core_contract[:component])[:provides].find { |symbol| symbol.start_with?('$') }
                 provenance[a] = resolved_core_contract[:result].to_sym
                 set(a, "(call #{resolved_target} #{get(a)} #{get(a + 1)})")
               when 'GETCONST'
                 constant = symbol(record, b)
                 if @snapshot.fetch('scalar_constants',{}).key?(constant)
                   provenance[a]=scalar_constant_type(constant)
                   set(a, "(i64.const #{scalar_constant_bits(constant)})")
                 elsif constant == 'Host'
                   provenance[a] = :host
                    set(a, '(i64.const 4096)')
                 elsif saved_closure_profile? && constant == 'Proc'
                   provenance[a]=:builtin_proc_class
                   set(a,"(i64.const #{ClosureValues::CLASS_IDS.fetch('Proc')})")
                 elsif @app_allocation_requested && @snapshot.fetch('classes').key?(constant) && !sealed_rescue_class?(constant)
                   provenance[a]=:app_class
                   set(a,"(i64.const #{@snapshot.fetch('classes').fetch(constant).fetch('id')})")
                 elsif constant == 'Integer'
                   provenance[a] = :builtin_integer_class
                   set(a, '(i64.const 11)')
                 elsif sealed_rescue_class?(constant)
                   provenance[a] = :builtin_runtime_error_class
                   set(a, "(i64.const #{@snapshot.fetch('classes').fetch(constant).fetch('id')})")
                 else
                   raise Unsupported, "IREP #{id} PC #{ins['pc']} unknown constant #{constant}"
                 end
               when 'EXCEPT'
                 if general_control?(record)
                   provenance[a]=normalize_typeset_kind(general_exception_types(record,ins, nil))
                   general_except_wat(record,ins)
                 else
                 provenance[a]=:runtime_error
                 ensure_entry=record.fetch('catch_handlers',[]).find{|handler|catch_field(handler,'type')==1&&catch_field(handler,'target')==ins['pc']}
                 set(a,ensure_entry ? '(if (result i64) (i32.ne (local.get $pending_status) (i32.const 0)) (then (local.get $pending_value)) (else (i64.const 0)))' : '(local.get $pending_exception)')
                 end
               when 'RESCUE'
                 raise Unsupported,"IREP #{id} PC #{ins['pc']} RESCUE: outside validated RuntimeError handler" if record.fetch('catch_handlers',[]).empty?
                 provenance[b]=:bool
                 set(b,'(i64.const 6)')
               when 'RAISEIF'
                 terminal=true
                 if general_control?(record)
                   general_resume_wat(record,ins,next_pc)
                 elsif @block_profiles && ensure_slice?(record)
                   if (handler=ensure_handler_for(record,ins['pc']))
                     "(if (i32.ne (local.get $pending_status) (i32.const 0)) (then (local.set $pc (i32.const #{catch_field(handler,'target')})) (br $dispatch)))\n        (local.set $pc (i32.const #{next_pc})) (br $dispatch)"
                   else
                     "(if (i32.eq (local.get $pending_status) (i32.const 5)) (then (local.set $pc (i32.wrap_i64 (local.get $pending_target))) (local.set $pending_status (i32.const 0)) (local.set $pending_value (i64.const 0)) (local.set $pending_target (i64.const 0)) (br $dispatch)))\n        #{emit_method_return_resume(record)}(if (i32.ne (local.get $pending_status) (i32.const 0)) (then #{emit_control_exit(record,'(local.get $pending_status)','(local.get $pending_value)','(local.get $pending_target)')}))\n        (local.set $pc (i32.const #{next_pc})) (br $dispatch)"
                   end
                 elsif ensure_slice?(record) && (handler=ensure_handler_for(record,ins['pc']))
                   "(if (i32.ne (local.get $pending_status) (i32.const 0)) (then (local.set $pc (i32.const #{catch_field(handler,'target')})) (br $dispatch)))\n        (local.set $pc (i32.const #{next_pc})) (br $dispatch)"
                 elsif ensure_slice?(record) && record.fetch('catch_handlers',[]).any?{|handler|catch_field(handler,'type')==1&&instructions(record).any?{|candidate|candidate['pc']==catch_field(handler,'target')&&candidate['op']=='EXCEPT'&&candidate['args'][0]==a}}
                   "#{emit_method_return_resume(record)}(if (i32.ne (local.get $pending_status) (i32.const 0)) (then #{emit_direct_result_exit(record,'(local.get $pending_status)','(local.get $pending_value)','(local.get $pending_target)')}))\n        (local.set $pc (i32.const #{next_pc})) (br $dispatch)"
                 else
                   "(if (i64.ne #{get(a)} (i64.const 0)) (then #{emit_direct_result_exit(record,'(i32.const 1)',get(a),'(i64.const 0)')}))\n        (local.set $pc (i32.const #{next_pc})) (br $dispatch)"
                 end
               when 'APPNEWCOLLECTION'
                 site=ins.fetch('app_collection_site');provenance[a]=app_collection_creation_type(ins)
                 target=site['kind']=='Array' ? '$app_array_new':'$app_hash_new'
                 set(a,site['kind']=='Array' ? "(call #{target} (i32.const 0))" : "(call #{target} (i32.const 0) #{site['hash_default_register'] ? get(site['hash_default_register']) : '(i64.const 0)'} (i64.const 0) (i32.const 0))")
               when 'ARRAY'
                 if (data=ins['array_dynamic_fill'])
                   provenance[a]=app_collection_creation_type(ins)
                   set(a,"(call $app_array_filled #{get(data['count_register'])} #{get(data['fill_register'])})")
                 elsif ins['array_runtime']
                   data=ins['array_runtime'];provenance[a]=app_collection_creation_type(ins)
                   set(a,"(call $app_array_slice_copy #{get(data['source_register'])} (i32.const #{data['start']}) (i32.const #{data['suffix']}))")
                 else
                 if (a...(a + b)).any? { |i| provenance[i] == :builtin_integer_class }
                   raise Unsupported, "IREP #{id} PC #{ins['pc']} builtin class token may only be consumed by is_a?"
                 end
                 values = (a...(a + b)).map { |i| get(i) }
                 provenance[a] = ins['app_collection_site'] ? app_collection_creation_type(ins) : :array
                 ["(local.set $tmp (call $new_array (i32.const #{b})))",
                  *values.each_with_index.map { |expr, i| @app_collection_profile ? app_collection_literal_store('(local.get $tmp)',i,expr) : "(i64.store offset=#{40 + i * 8} (i32.wrap_i64 (local.get $tmp)) #{expr})" },
                  set(a, '(local.get $tmp)')].join("\n    ")
                 end
               when 'ARRAY2'
                 values = (b...(b + c)).map { |i| get(i) }
                 provenance[a] = ins['app_collection_site'] ? app_collection_creation_type(ins) : :array
                 ["(local.set $tmp (call $new_array (i32.const #{c})))",
                  *values.each_with_index.map { |expr, i| @app_collection_profile ? app_collection_literal_store('(local.get $tmp)',i,expr) : "(i64.store offset=#{40 + i * 8} (i32.wrap_i64 (local.get $tmp)) #{expr})" },
                  set(a, '(local.get $tmp)')].join("\n    ")
               when 'HASH'
                 if (a...(a + b * 2)).any? { |i| provenance[i] == :builtin_integer_class }
                   raise Unsupported, "IREP #{id} PC #{ins['pc']} builtin class token may only be consumed by is_a?"
                 end
                 values = (a...(a + b * 2)).map { |i| get(i) }
                 provenance[a] = ins['app_collection_site'] ? app_collection_creation_type(ins) : :hash
                 ["(local.set $tmp (call $new_hash (i32.const #{b})))",
                  *values.each_with_index.map { |expr, i| @app_collection_profile ? app_collection_literal_store('(local.get $tmp)',i,expr) : "(i64.store offset=#{40 + i * 8} (i32.wrap_i64 (local.get $tmp)) #{expr})" },
                  set(a, '(local.get $tmp)')].join("\n    ")
               when 'JMP','JMPUW'
                 terminal = true
                 if op=='JMPUW' && general_control?(record)
                   general_jump_wat(record,ins,next_pc)
                 elsif op=='JMPUW' && @block_profiles && (handler=local_jump_ensure_handler(record,ins['pc'],jump_target(ins,next_pc)))
                   "(local.set $pending_status (i32.const 5)) (local.set $pending_value (i64.const 0)) (local.set $pending_target (i64.const #{jump_target(ins,next_pc)})) (local.set $pc (i32.const #{catch_field(handler,'target')})) (br $dispatch)"
                 else
                 "(local.set $pc (i32.const #{jump_target(ins, next_pc)}))\n        (br $dispatch)"
                 end
               when 'JMPNIL'
                 terminal = true
                 target = jump_target(ins,next_pc)
                 "(local.set $pc (select (i32.const #{target}) (i32.const #{next_pc}) (i64.eqz #{get(a)}))) (br $dispatch)"
               when 'JMPNOT', 'JMPIF'
                 terminal = true
                 target = jump_target(ins, next_pc)
                 condition = "(call $false_value #{get(a)})"
                 condition = "(i32.eqz #{condition})" if op == 'JMPIF'
                 clear_pending = !general_control?(record) && rescue_match_branch?(record,ins) && ensure_slice?(record) ? "(if #{condition} (then (local.set $pending_status (i32.const 0)) (local.set $pending_value (i64.const 0)) (local.set $pending_target (i64.const 0))))\n        " : ''
                 "#{clear_pending}(local.set $pc (select (i32.const #{target}) (i32.const #{next_pc}) #{condition}))\n        (br $dispatch)"
      when 'SEND', 'SEND0', 'SSEND', 'SSEND0'
                 method = symbol(record, b)
                 argc = %w[SEND0 SSEND0].include?(op) ? 0 : c
                 raise Unsupported, "IREP #{id} PC #{ins['pc']} #{op}: arity #{argc}" unless [0, 1, 2].include?(argc) || ((0..14).cover?(argc) && %w[start_with? end_with?].include?(method)) || static_type_call(record,ins) || ((0..14).cover?(argc) && ins['app_receiver_binding'] && ins['keyword_call'])
                 receiver = if ins['scalar_method_lookup']
                   ins['scalar_method_lookup']['receiver_register'] ? get(ins['scalar_method_lookup']['receiver_register']) : '(local.get $self)'
                 elsif ins['app_receiver_binding']
                   ins['app_new_site'] ? app_new_instance_expression(ins) : (ins['app_receiver_binding']['receiver_register'] ? get(ins['app_receiver_binding']['receiver_register']) : '(local.get $self)')
                 else
                   ins['instance_receiver_id'] ? "(i64.const #{@closure_snapshot.offsets.fetch(ins['instance_receiver_id'])})" : (op.start_with?('SSEND') ? '(local.get $self)' : get(a))
                 end
                 kind = op.start_with?('SSEND') ? (ins['scalar_method_lookup'] || ins['app_receiver_binding'] ? :self : (array_method_self_type(record)&.then{|type|normalize_typeset_kind(type)} || @scalar_method_self_types&.fetch(id,nil) || :self)) : provenance[a]
                 arg = argc == 1 ? get(a + 1) : '(i64.const 0)'
                 arg = get(a + 1) if argc == 2
                 arg2 = argc == 2 ? get(a + 2) : '(i64.const 0)'
                 core_contract = Components.resolve_core(kind, method, argc)
                 if core_contract
                   verify_core_contract!(core_contract, id, ins['pc'])
                   if core_contract[:semantic_op]=='CoreAPI46' && (saved_array_kind?(kind) || saved_hash_kind?(kind))
                     saved_object_ids(kind).each do |oid|
                       object=@object_by_id.fetch(oid)
                       raise Unsupported, "core API receiver method overridden: #{object['class']}##{method}" if instance_method_lookup(object['class'] || object['kind'],method)
                     end
                   end
                   if core_contract[:component]=='core46.chomp' && @objects.any?{|object|object['kind']=='String' && object['string_mode']=='binary'}
                     definition=app_reference_definition(record,a+1,ins['pc'])
                     separator=definition && definition['op']=='STRING' && [pool(record,definition['args'][1])].pack('H*')
                     unless provenance[a+1]==:nil || (separator && separator.ascii_only?)
                       raise Unsupported,'String#chomp: mixed encoding separator compatibility is not proven'
                     end
                   end
                   if core_contract[:semantic_op]=='SplitLiteralString'
                     separator=literal_reg[a+1] && [literal_reg[a+1]].pack('H*')
                     raise Unsupported,'String#split: nonempty non-space literal separator required' unless separator && !separator.empty? && separator!=' '
                     raise Unsupported,'String#split: binary String profile unsupported' if @objects.any?{|object|object['kind']=='String' && object['string_mode']=='binary'}
                   end
                   if core_contract[:semantic_op]=='JoinStringArray'
                     raise Unsupported,'Array#join: current flow facts unavailable' unless typed_source
                     validate_string_array_join!(typed_source[:facts].fetch(ins['pc']),a)
                   end
                   core_contract[:args].each_with_index do |expected_type, index|
                     next if expected_type == 'site_same_type'
                     next if expected_type == 'string_or_nil' && (provenance[a+1+index].to_s.split('|')-%w[string nil]).empty?
                     next if expected_type == 'tagged_value' && proven_tagged_value_type?(provenance[a + 1 + index])
                     actual_type = provenance[a + 1 + index]
                     unless actual_type == expected_type.to_sym
                       raise Unsupported, "IREP #{id} PC #{ins['pc']} #{op}: core contract #{core_contract[:id]} arg#{index} requires #{expected_type}, got #{actual_type}"
                     end
                   end
                   if core_contract[:result] == 'site_resolved'
                     if saved_array_kind?(kind)
                       raise Unsupported, "IREP #{id} PC #{ins['pc']} SEND []: dynamic saved Array index" unless literal_int.key?(a + 1)
                       site_type = saved_array_value_type(kind, literal_int.fetch(a + 1))
                       resolved_location = { 'kind'=>'Array.slot', 'object_id'=>saved_object_for(kind).fetch('id'), 'selector'=>literal_int.fetch(a + 1), 'result_type'=>site_type.to_s }
                     elsif saved_hash_kind?(kind)
                       site_key = literal_reg[a + 1] && [literal_reg[a + 1]].pack('H*')
                       raise Unsupported, "IREP #{id} PC #{ins['pc']} SEND []: dynamic saved Hash key" unless site_key
                       site_type = saved_hash_value_type(kind, site_key)
                       resolved_location = { 'kind'=>'Hash.entry', 'object_id'=>saved_object_for(kind).fetch('id'), 'selector'=>site_key, 'result_type'=>site_type.to_s }
                     else
                       raise Unsupported, "IREP #{id} PC #{ins['pc']} SEND []: unresolved collection site"
                     end
                   elsif core_contract[:result] == 'assigned_value'
                     raise Unsupported,"IREP #{id} PC #{ins['pc']} SEND []=: multi-site candidate receiver unsupported" unless saved_object_ids(kind).one?
                     if saved_array_kind?(kind)
                       raise Unsupported,"IREP #{id} PC #{ins['pc']} SEND []=: dynamic saved Array index" unless literal_int.key?(a+1)
                       site_key=literal_int.fetch(a+1);site_type=saved_array_value_type(kind,site_key)
                       resolved_location={'kind'=>'Array.slot','object_id'=>saved_object_for(kind).fetch('id'),'selector'=>site_key,'value_type'=>provenance[a+2].to_s,'write'=>'existing-value'}
                     elsif saved_hash_kind?(kind)
                       site_key=literal_reg[a+1]&&[literal_reg[a+1]].pack('H*')
                       raise Unsupported,"IREP #{id} PC #{ins['pc']} SEND []=: dynamic saved Hash key" unless site_key
                       site_type=saved_hash_value_type(kind,site_key)
                       resolved_location={'kind'=>'Hash.entry','object_id'=>saved_object_for(kind).fetch('id'),'selector'=>site_key,'value_type'=>provenance[a+2].to_s,'write'=>'existing-value'}
                     else
                       raise Unsupported,"IREP #{id} PC #{ins['pc']} SEND []=: unresolved collection site"
                     end
                     raise Unsupported,"IREP #{id} PC #{ins['pc']} SEND []=: saved collection value type change #{site_type} -> #{provenance[a+2]} is unsupported" unless provenance[a+2]==site_type
                   end
                   resolved_core_contract = core_contract
                   target = Components::REGISTRY.fetch(core_contract[:component]).fetch(:provides).find { |symbol| symbol.start_with?('$') }
                 end
                 raise Unsupported,'Rack env [] lookup overridden' if kind==:env_hash && method=='[]' && closed_instance_method_lookup('Hash','[]')
                 target = if (kind == :self || record['splat_scalar_type']) && method == 'raise' && op == 'SSEND' && argc == 1
                            '$new_runtime_error'
                          elsif kind == :self && @methods.key?("App##{method}")
                            "$App_#{method}"
                          elsif (saved_array_kind?(kind) || saved_hash_kind?(kind) || kind == :env_hash) && method == '[]' && argc == 1
                            '$index_get'
                          elsif kind == :host && method == 'read' && argc == 1
                            '$host_read'
                          else target
                          end
                 raise Unsupported, "IREP #{id} PC #{ins['pc']} #{op}: unresolved #{kind}##{method}" unless target
                 resolved_target = target
                 provenance[a] = if core_contract&.fetch(:result,nil)=='assigned_value' then provenance[a+2]
                   elsif kind == :env_hash && method == '[]'
                     key=literal_reg[a+1] && [literal_reg[a+1]].pack('H*')
                     normalize_typeset_kind(TypeSet.new(RackEnvTypes.lookup(key)))
                   elsif resolved_location then resolved_location.fetch('result_type').to_sym
                   else (core_contract ? core_contract[:result].to_sym :
                   (target == '$host_read' || target == '$string_concat' ? :string : :unknown)
                   ) end
                 if target=='$int_div'
                   boundary_outcome_contract=Components.resolve_outcome_contract('integer.divide')
                   arithmetic_division_wat(record,ins,get(a),get(a+1))
                 elsif target == '$new_runtime_error'
                   verify_kernel_raise!(id,ins['pc'])
                   unless provenance[a+1]==:string && block_insns.last==ins
                     raise Unsupported,"IREP #{id} PC #{ins['pc']} SSEND raise: requires one String argument at terminal block edge"
                   end
                   terminal=true
                   boundary_outcome_contract=Components.resolve_outcome_contract('exception.runtime_error')
                   if general_control?(record)
                     general_raise_wat(record,ins,arg)
                   elsif (handler=exception_handler_for(record,ins['pc']))
                     statements=["(local.set $pending_exception (call $new_runtime_error #{arg}))"]
                     if ensure_slice?(record)
                       statements.concat(['(local.set $pending_status (i32.const 1))','(local.set $pending_value (local.get $pending_exception))','(local.set $pending_target (i64.const 0))'])
                     end
                     statements.concat(["(local.set $pc (i32.const #{catch_field(handler,'target')}))",'(br $dispatch)'])
                     statements.join("\n        ")
                   else
                     ["(local.set $value (call $new_runtime_error #{arg}))",
                      (@block_profiles ? emit_control_exit(record,'(i32.const 1)','(local.get $value)','(i64.const 0)') : '(return (i32.const 1) (local.get $value) (i64.const 0))')].join("\n        ")
                   end
                 elsif target == '$host_read'
                   boundary_outcome_contract=Components.resolve_outcome_contract('host.read')
                   raise Unsupported,"IREP #{id} PC #{ins['pc']} #{op}: unsupported Host outcome lowering" unless boundary_outcome_contract[:lowering]=='propagate-nonzero-triple'
                   ensure_handler=ensure_handler_for(record,ins['pc'])
                   handle_host_raise=ensure_handler ? "(if (i32.eq (local.get $status) (i32.const 1)) #{emit_handler_jump(record,ensure_handler)})" : ''
                   ["(call $host_read (i32.const 1) #{arg})",
                    '(local.set $target) (local.set $value) (local.set $status)',
                    handle_host_raise,
                    emit_nonzero_result_exit(record),
                    set(a, '(local.get $value)')].join("\n        ")
                 elsif target.start_with?('$App_')
                   keyword_setup,keyword_argument=app_keyword_call_wat(ins)
                   callee_name = target.delete_prefix('$')
                   summary = static_summary_for(record,ins,callee_name)
                   raise Unsupported, "IREP #{id} PC #{ins['pc']} #{op}: mutation summary unavailable for #{callee_name}" unless summary
                   normal=normal_outcome_if_present!(summary,irep:id,pc:ins['pc'])
                   raised=raise_outcome!(summary,irep:id,pc:ins['pc'])
                   heap_argument_bindings=(1..argc).filter_map do |index|
                     actual_kind=provenance[a+index]
                     accepted_kind=reference_parameter_kinds(callee_name).fetch(index-1)
                     next unless accepted_kind
                     unless (saved_object_ids(actual_kind)-saved_object_ids(accepted_kind)).empty?
                       raise Unsupported,"IREP #{id} PC #{ins['pc']} #{op}: heap actual param#{index} #{actual_kind} outside #{accepted_kind}"
                     end
                     actual_origin=origins[a+index]
                     {'formal_param'=>index,'kind'=>actual_kind.to_s,'object_ids'=>saved_object_ids(actual_kind),
                       'actual_formal_param'=>(actual_origin.is_a?(Array) && actual_origin.first == :parameter ? actual_origin.last : nil)}
                   end if reference_parameter_kinds(callee_name)
                   if raised && raised.fetch('heap_effects').any?{|effect|effect.fetch('locations').any?{|location|raised.fetch('heap_transformers').none?{|transformer|transformer['object_id']==location['object_id'] && transformer['location_kind']==location['kind'] && transformer['selector']==location['selector']}}}
                     raise Unsupported,"IREP #{id} PC #{ins['pc']} #{op}: non-formal RAISE heap effects require a bounded transformer"
                   end
                   if (accepted=@method_argument_types[callee_name])
                     raise Unsupported,'lowered call argument signature arity mismatch' unless accepted.types.length==argc
                     accepted.types.each_with_index do |expected,index|
                       actual=provenance[a+index+1];actual_ts=actual.is_a?(TypeSet) ? actual : TypeSet.new([actual])
                       unless (actual_ts.atoms-expected.atoms).empty?
                         raise Unsupported,"IREP #{id} PC #{ins['pc']} #{op}: actual param#{index+1} #{actual_ts} outside #{callee_name} entry #{expected}"
                       end
                     end
                   end
                   summary.fetch('entry_ivar_requirements').each do |ivar,required|
                     actual=ivar_types.fetch(ivar).to_s
                     unless actual==required
                       raise Unsupported,"IREP #{id} PC #{ins['pc']} #{op}: #{callee_name} entry fact #{ivar}=#{required}, got #{actual}"
                     end
                     entry_ivar_requirements[ivar] ||= required unless written_ivars.include?(ivar)
                   end
                   if normal.nil?
                     raise Unsupported,"IREP #{id} PC #{ins['pc']} #{op}: proven raise-only callee missing RAISE payload" unless raised || (return_enabled? && summary.dig('exits','RETURN_TO'))
                     terminal=true
                     [keyword_setup,"(local.set $argv (call $alloc (i32.const #{argc*8})))",
                      *(1..argc).map{|index|"(i64.store offset=#{(index-1)*8} (local.get $argv) #{get(a+index)})"},
                      "(call #{target} (local.get $ctx) #{receiver} (local.get $argv) (i32.const #{argc}) #{keyword_argument} (i64.const 0) (i64.const 0))",
                      '(local.set $target) (local.set $value) (local.set $status)',
                      (return_enabled? ? emit_return_result_dispatch(record,ins['pc']) : ''),
                      (return_enabled? ? emit_return_result_dispatch(record,ins['pc']) : ''),
                    (raised ? emit_raise_result_dispatch(record,ins['pc'],raised) : ''),
                      '(unreachable)'].join("\n        ")
                   else
                   if name!='App_call' && normal.dig('heap_cfg_profile','kind')=='bounded-cyclic-normal-exit-v1'
                     raise Unsupported,"IREP #{id} PC #{ins['pc']} #{op}: cyclic leaf heap summary composition unsupported"
                   end
                   callee_return=normal.fetch('return_type','unknown')
                   provenance[a]=ins['app_new_site'] ? :instance : normalize_typeset_kind(TypeSet.new(callee_return.split('|'))) unless callee_return=='unknown'
                   if normal.fetch('ambiguous_ivars').any?
                     raise Unsupported, "IREP #{id} PC #{ins['pc']} #{op}: #{callee_name} normal-exit ivar facts ambiguous: #{normal.fetch('ambiguous_ivars').join(',')}"
                   end
                   normal.fetch('ordered_writes').each do |write|
                     rebound=write
                     if write['formal_param']
                       actual_kind=provenance[a+write['formal_param']]
                       ids=saved_object_ids(actual_kind);selector=write['selector'];kind_name=write['location']=='saved_array_slot' ? 'Array.slot':'Hash.entry'
                       rebound=write.merge('object_ids'=>ids,'candidate_locations'=>ids.map{|oid|{'kind'=>kind_name,'object_id'=>oid,'selector'=>selector}},
                         'update_strength'=>(ids.one? ? 'strong':'weak'),'certainty'=>(ids.one? ? 'must':'may'))
                     end
                     summary_writes << rebound.merge('via_call_irep' => id, 'via_call_pc' => ins['pc'])
                   end
                   normal.fetch('ivar_facts').each do |ivar, value_type|
                     ivar_types[ivar] = value_type.to_sym
                     written_ivars << ivar
                   end
                   fact_events << { 'pc' => ins['pc'], 'facts' => normal.fetch('ivar_facts') }
                   applied_summaries << { 'pc' => ins['pc'], 'callee' => callee_name,
                     'write_count' => normal.fetch('ordered_writes').length,
                     'actual_param_type' => (provenance[a + 1].to_s), 'return_type' => callee_return,
                     'return_value_id'=>"call-result:#{name}:#{ins['pc']}", 'return_source'=>'final callee normal RETURN join' }
                   stores=(1..argc).map{|index|"(i64.store offset=#{(index-1)*8} (local.get $argv) #{get(a+index)})"}
                   [keyword_setup,"(local.set $argv (call $alloc (i32.const #{argc*8})))",
                   *stores,
                    "(call #{target} (local.get $ctx) #{receiver} (local.get $argv) (i32.const #{argc}) #{keyword_argument} (i64.const 0) (i64.const 0))",
                    '(local.set $target) (local.set $value) (local.set $status)',
                    (raised ? emit_raise_result_dispatch(record,ins['pc'],raised) : emit_nonzero_result_exit(record)),
                    set(a, ins['app_new_site'] ? '(local.get $tmp)' : '(local.get $value)')].join("\n        ")
                   end
                 elsif target == '$value_is_integer'
                   set(a, "(call $value_is_integer #{receiver})")
                 elsif core_contract&.fetch(:lowering,nil) == 'call_string_predicate_list'
                   expression=(1..argc).to_a.reverse.reduce('(i64.const 2)') do |rest,index|
                     "(if (result i64) (i64.eq (call #{target} #{receiver} #{get(a+index)}) (i64.const 6)) (then (i64.const 6)) (else #{rest}))"
                   end
                   set(a,expression)
                 elsif core_contract&.fetch(:lowering,nil) == 'call_ternary_value_helper'
                   set(a,"(call #{target} #{receiver} #{arg} #{arg2})")
                 else
                   set(a, "(call #{target} #{receiver} #{arg})")
                 end
               when 'RETURN'
                 raise Unsupported, "IREP #{id} PC #{ins['pc']} builtin class token may only be consumed by is_a?" if provenance[a] == :builtin_integer_class
                 terminal = true
                 if (handler=ensure_handler_for(record,ins['pc']))
                   emit_method_return_handler(record,ins,handler,get(a),outcome_reachability)
                 elsif @block_profiles
                   emit_control_exit(record,'(i32.const 0)',get(a),'(i64.const 0)')
                 elsif @block_activation && @block_function_ids.include?(id)
                   parent=break_profile? ? '(global.get $break_acceptance_token)' : '(local.get $block)'
                   "#{activation_retirement_wat(parent)}\n        (return (i32.const 0) #{get(a)} (i64.const 0))"
                 else
                   cleanup=+''
                   if @block_activation && block_receiver?(id)
                     cleanup << (break_profile? ? acceptance_retirement_wat+"\n        " : "(if (i32.ne (global.get $block_active_count) (i32.const 0)) (then unreachable))\n        (global.set $accepted_block_token (i64.const 0))\n        (global.set $live_block_token (i64.const 0))\n        (global.set $block_lexical_self (i64.const 0))\n        ")
                   elsif @block_activation && name=='App_call'
                     cleanup << "(if (i32.ne (global.get $block_active_count) (i32.const 0)) (then unreachable))\n        (if (i64.ne (global.get $accepted_block_token) (i64.const 0)) (then unreachable))\n        "
                   end
                   "#{cleanup}(return (i32.const 0) #{get(a)} (i64.const 0))"
                 end
               when 'RETURN_BLK'
                 if literal_proc_return?(record)
                   terminal=true
                   literal_proc_return_wat(record,ins,get(a))
                 elsif proc_function?(id)
                   terminal=true
                   proc_control_wat(record,ins,get(a))
                 else
                 raise Unsupported,"IREP #{id} PC #{ins['pc']}: RETURN_BLK needs a literal lexical owner and known value" unless return_enabled? && @block_function_ids.include?(id) && provenance[a] && ![:unknown,:block,:self,:builtin_integer_class].include?(provenance[a])
                 terminal=true
                 "(call $validate_return_owner (local.get $lexical_owner_token) (i32.const #{lexical_return_target(record).fetch(:method_irep)}) (local.get $self)) #{emit_pending_return(record,ins['pc'],get(a),'(local.get $lexical_owner_token)')}"
                 end
               when 'BREAK'
                 if proc_function?(id)
                   terminal=true
                   proc_control_wat(record,ins,get(a))
                 else
                 raise Unsupported,"IREP #{id} PC #{ins['pc']} BREAK: requires admitted block String payload" unless break_block?(record)&&provenance[a] && provenance[a]!=:unknown && provenance[a]!=:block
                 terminal=true
                 if @block_profiles
                   emit_pending_break(record,ins['pc'],get(a),'(global.get $break_acceptance_token)')
                 else
                 "(call $validate_break_acceptance (global.get $break_acceptance_token) (global.get $break_owner_token) (local.get $block) (i32.const 2))\n        #{activation_retirement_wat('(global.get $break_acceptance_token)')}\n        (return (i32.const 3) #{get(a)} (global.get $break_acceptance_token))"
                 end
                 end
               when 'RETSELF' then terminal = true; (handler=ensure_handler_for(record,ins['pc'])) ? emit_method_return_handler(record,ins,handler,'(local.get $self)',outcome_reachability) : (@block_profiles ? emit_control_exit(record,'(i32.const 0)','(local.get $self)','(i64.const 0)') : '(return (i32.const 0) (local.get $self) (i64.const 0))')
               when 'RETTRUE','RETFALSE'
                 terminal = true
                 value = op=='RETTRUE' ? '(i64.const 6)' : '(i64.const 2)'
                 (handler=ensure_handler_for(record,ins['pc'])) ? emit_method_return_handler(record,ins,handler,value,outcome_reachability) : (@block_profiles ? emit_control_exit(record,'(i32.const 0)',value,'(i64.const 0)') : "(return (i32.const 0) #{value} (i64.const 0))")
               when 'RETNIL' then terminal = true; (handler=ensure_handler_for(record,ins['pc'])) ? emit_method_return_handler(record,ins,handler,'(i64.const 0)',outcome_reachability) : (@block_profiles ? emit_control_exit(record,'(i32.const 0)','(i64.const 0)','(i64.const 0)') : '(return (i32.const 0) (i64.const 0) (i64.const 0))')
               else raise Unsupported, "IREP #{id} PC #{ins['pc']} #{op} unsupported in WAT"
               end
        end
          semantic, component, effects, resolved_contract = if saved_closure_profile? && %w[BLOCK LAMBDA].include?(op) && @request_proc_sites.key?([id,ins['pc']])
            ['CreateProc','heap.header32',{'allocs'=>['Proc'],'writes'=>['new.Proc'],'traps'=>['OOM']},nil]
          elsif (proc_function?(id) && %w[RETURN_BLK BREAK].include?(op)) || (literal_proc_return?(record) && op=='RETURN_BLK')
            kinds=(literal_proc_return?(record) ? literal_proc_return_events(record,ins) : proc_control_events(record,ins)).map(&:kind).uniq
            proc_control_effects={'control_exits'=>kinds}
            if kinds.include?('RAISE')
              proc_control_effects.merge!('allocs'=>['LocalJumpError','String'],'raises'=>['LocalJumpError'],'traps'=>['OOM'])
            end
            ['ProcControl',nil,proc_control_effects,nil]
          elsif ins['missing_error_details']
            ['RaiseNoMethodError','string.copy',{'allocs'=>['NoMethodError','String','Array'],'raises'=>['NoMethodError'],'control_exits'=>['RAISE'],'traps'=>['OOM']},nil]
          elsif missing_exception_name_site?(record,ins,receiver_kind)
            ['ReadMissingMethodField',nil,{'reads'=>["current.NoMethodError.#{symbol(record,ins['args'][1])}"]},nil]
          elsif proc_binding
            ['CallProc',nil,proc_effects,nil]
          elsif resolved_target=='$new_runtime_error'
            ['Raise','exception.runtime_error',{'allocs'=>['RuntimeError'],'raises'=>['RuntimeError'],'control_exits'=>['RAISE']},nil]
          elsif op=='RETURN_BLK'
            ['ReturnTo',nil,{'control_exits'=>['RETURN_TO']},nil]
          elsif op=='BREAK'
            ['BreakTo',nil,{'control_exits'=>['BREAK_TO']},nil]
          elsif op=='ENTER' && capture_runtime_enabled?
            entry_effects={'allocs'=>['internal.Env','internal.Cell'],'writes'=>['scope.Cell.formals']}
            if proc_function?(id)
              entry_effects['allocs'] << 'Array' if proc_entry_spec(record)[:rest]==1
              if @proc_call_bindings.values.any?{|binding|binding['irep_id']==id && binding['arity_error']}
                entry_effects['allocs'].concat(['ArgumentError','String'])
                entry_effects['raises']=['ArgumentError']
                entry_effects['control_exits']=['RAISE']
              end
            end
            ['CaptureScopeEnter','capture.env',entry_effects,nil]
          elsif app_keyword_method?(id) && %w[KARG KEYEND].include?(op)
            ['KeywordBind',nil,{'allocs'=>['ArgumentError','String'],'raises'=>['ArgumentError'],'control_exits'=>['RAISE']},nil]
          elsif ins['array_initialize_copy']
            ['ArrayInitializeCopy',nil,{'reads'=>['current.Array.element'],'writes'=>['current.Array.element','current.Array.length'],'allocs'=>['arena.Array.payload']},nil]
          elsif ins['array_size_error']
            ['ArraySizeError','string.copy',{'allocs'=>[ins['array_error_class'] || 'ArgumentError','String'],'raises'=>[ins['array_error_class'] || 'ArgumentError'],'control_exits'=>['RAISE'],'traps'=>['OOM']},nil]
          elsif op=='APPITEREMPTY'
            ['EmptyArrayIteration',nil,{'reads'=>['current.Array.length']},nil]
          elsif op=='GETUPVAR'
            ['ReadCell','capture.cell',{'reads'=>['lexical.Cell.value']},nil]
          elsif op=='SETUPVAR'
            ['WriteCell','capture.cell',{'writes'=>['lexical.Cell.value']},nil]
          else semantic_for(op, receiver_kind, resolved_target, resolved_core_contract) end
          if capture_enabled?
            access={}
            access['reads']=['scope.Cell.value'] if emit.include?('(call $capture_cell_get ')
            access['writes']=['scope.Cell.value'] if emit.include?('(call $capture_cell_set ')
            access['writes']=(Array(access['writes'])|['scope.Env.closed']) if emit.include?('(call $capture_close_env ')
            unless access.empty?
              semantic ||= 'CaptureLocalAccess'
              effects=(effects || {}).dup
              access.each{|field,locations|effects[field]=Array(effects[field])|locations}
            end
          end
          if !@block_profiles && @block_activation && [@block_activation['block_irep'],@block_activation['callee_irep'],@block_activation['caller_irep']].include?(id) && op=='ADD' && resolved_core_contract&.fetch(:id)!='core.string.concat.plus.v1'
            raise Unsupported,"IREP #{id} PC #{ins['pc']} ADD: Gate33 permits only sealed String#+"
          end
          if semantic
            @component_roots << component if component
            @method_calls[name] << resolved_target.delete_prefix('$') if semantic == 'CallStatic'
            operations << { 'pc' => ins.fetch('pc'), 'rite_op' => op, **(ins['arithmetic_source_opcode'] ? {'input_rite_op'=>ins['arithmetic_source_opcode']} : {}),
              'semantic_op' => semantic, 'result_type' => (operation_result_type || provenance[a] || :unknown).to_s,
              'effects' => effects }.tap do |operation|
              if @block_activation && semantic=='CallStatic' && (resolved_target&.start_with?('$App_') || op=='BLKCALL') && (@block_profiles || [@block_activation['caller_irep'],@block_activation['callee_irep']].include?(id))
                callee_summary=op=='BLKCALL' ? nil : static_summary_for(record,ins,resolved_target.delete_prefix('$'))
                callee_normal=op=='BLKCALL' ? yield_outcomes!(record,pc:ins['pc'])['NORMAL'] : normal_outcome_if_present!(callee_summary,irep:id,pc:ins['pc'])
                # No NORMAL payload means a proven raise-only continuation,
                # not an empty normal effect. Its RAISE summary remains intact.
                operation['callee_effects']=callee_normal.fetch('effects',{}) if callee_normal
                if op=='BLKCALL' && break_profile?
                  operation['callee_effects']=block_outcome_effects(yield_outcomes!(record,pc:ins['pc']),consumed:true)
                  operation['consumed_outcomes']={'BREAK_TO'=>'NORMAL'}
                end
              end
              operation['duck_dispatch']=ins['app_duck_dispatch'] if ins['app_duck_dispatch']
              operation['core_contract'] = Components.contract_manifest(resolved_contract) if resolved_contract
              operation['outcome_contract'] = boundary_outcome_contract.transform_keys(&:to_s) if boundary_outcome_contract
              operation['resolved_location'] = resolved_location if resolved_location
              if (site=ins['app_collection_site'])
                operation['collection_creation_values']=app_collection_creation_cells(record,ins).map do |cell|
                  cell.merge('type'=>(typed_source && typed_source[:facts].dig(ins['pc'],cell['register'],0)&.to_s || 'unknown'))
                end
              end
              operation['array_runtime_expansion']=ins['array_runtime'] || ins['array_runtime_concat'] || ins['array_runtime_suffix'] if ins['array_runtime'] || ins['array_runtime_concat'] || ins['array_runtime_suffix']
              operation['receiver_binding']=app_proc_receiver_binding(proc_binding) if @app_instance_profile && proc_binding
              operation['heap_argument_bindings'] = heap_argument_bindings if heap_argument_bindings
              operation['receiver_binding'] = app_operation_receiver_binding(record,ins) if ins['app_receiver_binding']
              operation['method_lookup'] = ins['array_method_lookup'] || ins['scalar_method_lookup'] if ins['array_method_lookup'] || ins['scalar_method_lookup']
              operation['input_rite_op'] = ins['scalar_source_opcode'] if ins['scalar_source_opcode']
              end
          end
          lines << "        #{emit}" unless emit.empty?
          break if terminal
        end
        unless terminal
          raise Unsupported, "IREP #{id} block #{start} falls off end" unless positions.include?(finish)
          lines << "        (local.set $pc (i32.const #{finish})) (br $dispatch)"
        end
        lines << '      ))'
      end
      lines << '      unreachable'
      lines << '    ))'
      lines << '    (i32.const 0) (i64.const 0) (i64.const 0)'
      lines << '  )'
      block_for_pc = lambda do |pc|
        blocks.find { |start, _ins, finish| pc >= start && pc < finish }.fetch(0)
      end
      successors=cfg_successors(record,blocks);backedges=[]
      successors.each{|start,edges|edges.each{|target|backedges<<[start,target] if target<=start}}
      initial = @app.fetch('ivars').to_h { |ivar, value| [ivar, Set.new([saved_kind(value).to_s])] }
      scalar_algebra=OutcomeAlgebra.new(
        copy_state: ->(facts){facts.transform_values(&:dup)},
        join_state: ->(left,right){(left.keys|right.keys).to_h{|ivar|[ivar,(left[ivar]||Set.new)|(right[ivar]||Set.new)]}},
        join_values: ->(left,right){left.nil? || right.nil? ? nil : left.union(right)},
        join_effects: ->(left,right){left.nil? || right.nil? ? nil : Components.merge_effects([left,right])})
      source=outcome_reachability.fetch('entry_source')
      scalar_inputs={source=>outcome_reachability.fetch('outcome_inputs').fetch(source).with(state: initial)}
      scalar_outputs={};queue=[source];updates=0;limit=[blocks.length*32,32].max
      until queue.empty?
        source=queue.shift;start=source[0];input=scalar_algebra.snapshot(scalar_inputs.fetch(source));facts=input.state
        fact_events.select{|event|block_for_pc.call(event.fetch('pc'))==start}.sort_by{|event|event.fetch('pc')}.each do |event|
          event.fetch('facts').each{|ivar,type|facts[ivar]=Set[type]}
        end
        body=input.with(state: facts)
        next if scalar_outputs[source]==body
        scalar_outputs[source]=scalar_algebra.snapshot(body)
        updates+=1
        raise Unsupported,"IREP #{id} PC #{start}: CFG worklist convergence limit #{limit} exceeded" if updates>limit
        edges=outcome_reachability.fetch('outcome_transitions').fetch(source,[]).select{|edge|edge[:domain_visible]!=false && successors.fetch(start).include?(edge[:destination][0])}
        edges.group_by{|edge|edge[:destination][0]}.each do |dest,alternatives|
          scalar_algebra.branch(body,alternatives.map{|edge|->(snapshot){scalar_algebra.singleton(edge.fetch(:outcome).with(state: snapshot.state))}}).each do |outcome|
            destination=[dest,outcome.key];old=scalar_inputs[destination]
            joined=old ? scalar_algebra.join_payload(old,outcome) : scalar_algebra.snapshot(outcome)
            next if old==joined
            scalar_inputs[destination]=joined;queue<<destination unless queue.include?(destination)
          end
        end
      end
      project_scalar=lambda do |keyed|
        keyed.group_by{|(pc,_key),_|pc}.to_h do |pc,entries|
          [pc,entries.map{|_key,outcome|outcome.state}.reduce{|left,right|scalar_algebra.join_payload(
            AbstractOutcome.new(kind: 'NORMAL',target: nil,context: nil,value_types: nil,state: left,effects: nil),
            AbstractOutcome.new(kind: 'NORMAL',target: nil,context: nil,value_types: nil,state: right,effects: nil)).state}]
        end
      end
      block_inputs=project_scalar.call(scalar_inputs);block_outputs=project_scalar.call(scalar_outputs)
      summary_writes.each do |write|
        pc = write['via_call_pc'] || write['source_pc']
        write['certainty'] = blocks.length == 1 ? (write['certainty'] || 'must') : 'may'
      end
      scalar_normal_exits=outcome_reachability.fetch('outcome_exits').filter_map do |source,terminal|
        scalar_outputs[source].state if scalar_outputs.key?(source) && terminal.any?{|exit|exit.fetch(:outcome).kind=='NORMAL'}
      end
      touched_ivars = fact_events.flat_map { |event| event.fetch('facts').keys }.uniq
      normal_exit_facts = {}
      ambiguous_exit_ivars = []
      touched_ivars.each do |ivar|
        values = scalar_normal_exits.flat_map{|facts|facts.fetch(ivar,initial.fetch(ivar)).to_a}.uniq
        values.length == 1 ? normal_exit_facts[ivar] = values.first : ambiguous_exit_ivars << ivar
      end
      # General control uses per-edge TypeSets and per-outcome ivar exits;
      # the legacy scalar-only join cannot reject its refined union reads.
      unless ambiguous_exit_ivars.empty? || @block_profiles
        first_write_pc = fact_events.map { |event| event.fetch('pc') }.min
        later_read = operations.find { |operation| operation['rite_op'] == 'GETIV' && operation['pc'] > first_write_pc }
        raise Unsupported, "IREP #{id} PC #{later_read['pc']} GETIV: worklist join ivar facts ambiguous: #{ambiguous_exit_ivars.join(',')}" if later_read
      end
      worklist_manifest = { 'updates' => updates, 'limit' => limit, 'backedges' => backedges,
        'block_inputs' => block_inputs.transform_keys(&:to_s).transform_values { |facts| facts.transform_values { |v| v.to_a.sort } },
        'block_outputs' => block_outputs.transform_keys(&:to_s).transform_values { |facts| facts.transform_values { |v| v.to_a.sort } } }
      # Exit selection belongs to the graph, including consumed BREAK and
      # ensure overrides. Instruction transfers supply values, never routes.
      value_analysis=emission_union_analysis || union_analysis
      typed_exits=value_analysis ? value_analysis.fetch(:exit_values) : []
      normal_values=typed_exits.select{|exit|exit.fetch(:outcome).kind=='NORMAL'}
      reached_returns=normal_values.reject{|exit|exit[:consume] && exit[:source_outcome]!='METHOD_RETURN'}.map{|exit|exit[:pc]}.uniq
      consumed_break_pcs=normal_values.select{|exit|exit[:consume] && exit[:source_outcome]=='BREAK_TO'}.map{|exit|exit[:pc]}.uniq
      return_types=normal_values.map do |exit|
        types=exit.fetch(:outcome).value_types
        raise Unsupported,"IREP #{id} PC #{exit[:pc]} RETURN: reached cyclic return fact is unknown" unless types
        raise Unsupported,"IREP #{id} PC #{exit[:pc]} RETURN: reached unknown cyclic return type is unsupported" if types.atoms.include?(:unknown)
        if heap_param_types_for_analysis && cyclic_method && (types.atoms-[:integer,:string]).any?
          raise Unsupported,"IREP #{id} PC #{exit[:pc]} RETURN: cyclic heap return #{types} outside Integer|String profile"
        end
        types
      end
      break_values=typed_exits.select{|exit|exit.fetch(:outcome).kind=='BREAK_TO'}
      break_pcs=break_values.empty? ? [] : outcome_reachability.fetch('exit_states').select{|exit|exit['outcome']=='BREAK_TO'}.flat_map{|exit|exit['origins']}.uniq.sort
      break_types=break_values.map do |exit|
        types=exit.fetch(:outcome).value_types
        raise Unsupported,"IREP #{id} PC #{exit[:pc]} BREAK: reached unknown payload" unless types && (types.atoms & [:unknown,:block,:self,:builtin_integer_class]).empty?
        types
      end
      return_type = return_types.empty? ? (break_block?(record) && break_pcs.any? ? 'bottom' : 'unknown') : return_types.reduce { |a,b| a.union(b) }.to_s
      abstract_heap = analyze_abstract_heap(record,blocks,operations,name)
      native_break_block=(proc_function?(id) && proc_control_contexts(record).any?{|context|@saved_closures.fetch(context.fetch(:proc_object))['native_acceptance_target']}) || (saved_block_helper?(id) && common_native_block_target(record))
      block_normal_absent=(break_block?(record) || native_break_block)&&!outcome_reachability.fetch('normal_return_reachable')&&(outcome_reachability.fetch('break_exit_reachable') || (return_enabled? && outcome_reachability.fetch('return_exit_reachable')))
      if !outcome_reachability.fetch('normal_return_reachable') && !block_normal_absent
        raise Unsupported,"IREP #{id} PC 0: cyclic/nonterminating method without a reachable NORMAL return is unsupported" if cyclic_method && !@block_profiles
        raise Unsupported,"IREP #{id} PC 0: NORMAL absence is unproven without a reachable RAISE exit" unless outcome_reachability.fetch('raise_exit_reachable') || (return_enabled? && outcome_reachability.fetch('return_exit_reachable'))
      end
      normal_absent=block_normal_absent || (!outcome_reachability.fetch('normal_return_reachable') && (outcome_reachability.fetch('raise_exit_reachable') || (return_enabled? && outcome_reachability.fetch('return_exit_reachable'))) && !cyclic_method)
      splat_raise_only=insns.any?{|i|i['op']=='APPSPLATERROR'} && typed_exits.any?{|exit|exit[:outcome].kind=='RAISE'} && typed_exits.none?{|exit|%w[NORMAL METHOD_RETURN].include?(exit[:outcome].kind)}
      normal_absent ||= splat_raise_only
      if saved_block_helper?(id) && capture_analysis_context && typed_exits.any?{|exit|exit[:outcome].kind=='RAISE'} && normal_values.empty?
        normal_absent=true
      end
      if normal_absent
        raise Unsupported,"IREP #{id} PC 0: raise-only proof requires finite acyclic CFG" if cyclic_method && !@block_profiles
      end
      method_effects=nil
      if @block_activation && [@block_activation['caller_irep'],@block_activation['callee_irep'],@block_activation['block_irep']].include?(id)
      effect_inputs=operations.flat_map{|operation|[operation['effects'],operation['callee_effects']]}.compact.map do |effect|
        {'reads'=>Array(effect['reads']||effect[:reads]),'writes'=>Array(effect['writes']||effect[:writes]),
         'allocs'=>Array(effect['allocs']||effect[:allocs]),'ruby_raises'=>Array(effect['ruby_raises']||effect[:ruby_raises]||effect['raises']),
         'traps'=>Array(effect['traps']||effect[:traps]),'suspend'=>!!(effect['suspend']||effect[:suspend]||effect['may_suspend']),
         'control'=>Array(effect['control']||effect[:control]||effect['control_exits'])}.transform_keys(&:to_sym)
      end
      method_effects=Components.merge_effects(effect_inputs).transform_keys(&:to_s)
      method_effects['calls']=operations.filter_map{|operation|operation.dig('effects','calls')}.flatten.uniq.sort unless operations.none?{|operation|operation.dig('effects','calls')}
      end
      @method_ir[name] = { 'irep_id' => id, 'entry_block' => positions.first,
        'blocks' => blocks.map { |start, ins, finish| { 'start' => start, 'end' => finish,
          'instruction_pcs' => ins.map { |instruction| instruction.fetch('pc') } } },
        'operations' => operations, 'calls' => @method_calls.fetch(name).uniq,
        'outcome_reachability'=>outcome_reachability.fetch('reachable_states'),
        'state_carry'=>{'version'=>'common-keyed-state-carry-v1',
          'transfers'=>outcome_reachability.fetch('control_transfers').flat_map{|source,edges|edges.map{|edge|edge.merge('source'=>source)}},
          'exits'=>outcome_reachability.fetch('exit_states')},
        'union_analysis' => union_analysis && union_analysis[:manifest],
        'heap_parameter_entry' => heap_params && {'params'=>heap_params.each_with_index.map{|kind,index|abstract_saved_value(kind,proof:"all-callsite join param#{index+1}").manifest.merge('index'=>index+1)}},
        'abstract_heap_analysis' => abstract_heap.reject{|key,_|key=='effects'},
        'type_summary' => { 'param1' => param_ts&.to_s, 'callsites' => @param_callsites[name], 'return_type' => return_type,
          'normal_return_analysis'=>{'reachable_return_pcs'=>reached_returns,
            'bottom'=>'absent fact (unreached), excluded from join','unknown'=>'reached unknown rejects with IREP/PC'} },
        'mutation_summary' => { 'binding' => (@instance_stateful ? 'exact-saved-instance-fields-v1' : 'exact-self-root-v1'),
          'entry_ivar_requirements' => entry_ivar_requirements,
          'ordered_writes' => summary_writes,
          'normal_exit_ivar_facts' => normal_exit_facts,
          'ambiguous_exit_ivars' => ambiguous_exit_ivars,
          'cfg_worklist' => worklist_manifest },
        'applied_callee_summaries' => applied_summaries }
      normal_summary=unless normal_absent
        normal_outcome(return_type:return_type,ivar_facts:normal_exit_facts,
          ambiguous_ivars:ambiguous_exit_ivars,ordered_writes:summary_writes,abstract_heap:abstract_heap,
          effects:break_block?(record) ? outcome_effects_for(record,blocks,operations,'NORMAL') : method_effects)
      end
      raise_payload=nil
      unless abstract_heap.fetch('raise_exits').empty?
        source_pcs=abstract_heap.fetch('raise_exits').map{|entry|entry.fetch('pc')}.uniq.sort
        provenances=abstract_heap.fetch('raise_exits').flat_map{|entry|entry.fetch('provenances')}.uniq.sort
        identity=raise_payload_identity(provenances)
        raise_payload={**identity,'provenances'=>provenances,
          'source_pcs'=>source_pcs,'ivar_facts'=>{},'ordered_writes'=>[],
          'heap_effects'=>abstract_heap.fetch('raise_flat_effects'),'heap_transformers'=>abstract_heap.fetch('raise_exit_transformers'),
          'heap_exit_facts'=>abstract_heap.fetch('raise_exits'),
          'formal_write_model'=>'transformers-only-v1',
          'heap_read_requirements'=>abstract_heap.fetch('read_requirements'),
          'heap_cfg_profile'=>{'kind'=>'bounded-acyclic-raise-exit-v1','raise_pcs'=>source_pcs}}
      end
      outcome_exits={};outcome_exits['NORMAL']=normal_summary if normal_summary;outcome_exits['RAISE']=raise_payload if raise_payload
      if break_block?(record) && break_pcs.any?
        break_type=break_types.reduce{|left,right|left.union(right)}.to_s
        outcome_exits['BREAK_TO']={'version'=>'block-acceptance-break-v1','value_type'=>break_type,
          'source_pcs'=>break_pcs,'target_binding'=>{'kind'=>'BlockAcceptance','caller_irep'=>@block_activation['caller_irep'],'callee_irep'=>@block_activation['callee_irep'],'block_irep'=>id},
          'effects'=>outcome_effects_for(record,blocks,operations,'BREAK_TO')}
        @method_ir[name]['type_summary']['break_value_analysis']={'reachable_break_pcs'=>break_pcs,'value_type'=>break_type}
      end
      @method_ir[name]['consumed_break_exits']={'source_yield_pcs'=>consumed_break_pcs,'source_outcome'=>'BREAK_TO','result_outcome'=>'NORMAL','value_type'=>return_type} if consumed_break_pcs.any?
      @method_summaries[name] = { 'outcome_schema_version'=>OUTCOME_SCHEMA_VERSION,
        'exits'=>outcome_exits, 'entry_ivar_requirements' => entry_ivar_requirements,
        'ordered_writes' => summary_writes, 'normal_exit_ivar_facts' => normal_exit_facts,
        'ambiguous_exit_ivars' => ambiguous_exit_ivars, 'return_type' => return_type,
        'abstract_heap_effects'=>abstract_heap.fetch('effects'),
        'abstract_heap_exit_transformers'=>abstract_heap.fetch('exit_transformers'),
        'abstract_heap_read_requirements'=>abstract_heap.fetch('read_requirements'),
        'abstract_heap_cfg_profile'=>abstract_heap.fetch('cfg_profile') }.tap do |summary|
          if normal_absent
            summary['normal_absent_reason']=block_normal_absent ? 'proven-block-control-unreachable' : 'proven-unreachable'
            summary['normal_absence_proof']={'kind'=>block_normal_absent ? 'finite-block-break-cfg-v1' : 'finite-pending-outcome-cfg-v1',
              'normal_return_reachable'=>false,'raise_exit_reachable'=>true,'cyclic_cfg'=>false,
              'reachable_states'=>outcome_reachability.fetch('reachable_states')}
            if block_normal_absent
              summary['normal_absence_proof'].delete('raise_exit_reachable')
              summary['normal_absence_proof']['break_exit_reachable']=true
            end
          end
          summary['block_control_profile']={'version'=>'literal-block-break-v1','block_irep'=>id,'caller_irep'=>@block_activation['caller_irep'],'callee_irep'=>@block_activation['callee_irep']} if break_block?(record)
        end
      @method_ir[name]['outcome_summary']={'schema_version'=>OUTCOME_SCHEMA_VERSION,'exits'=>outcome_exits}.tap do |outcome|
        if normal_absent
          outcome['normal_absent_reason']=@method_summaries[name].fetch('normal_absent_reason')
          outcome['normal_absence_proof']=@method_summaries[name].fetch('normal_absence_proof')
        end
      end
      @method_ir[name]['outcome_summary']['block_control_profile']=@method_summaries[name]['block_control_profile'] if break_block?(record)
      lines.join("\n")
    end

    def ordered_app_methods
      methods = @methods.select { |name, _| name.start_with?('App#') && name != 'App#initialize' }
      state = {}
      order = []
      visit = lambda do |name|
        return if state[name] == :done
        id = methods.fetch(name)
        if state[name] == :visiting
          raise Unsupported, "IREP #{id} PC 0: recursive App call graph unsupported for mutation summaries"
        end
        state[name] = :visiting
        record = @ireps.fetch(id)
        record.fetch('instructions').each do |ins|
          next unless %w[SSEND SSEND0 SSENDB].include?(ins.fetch('op'))
          target = "App##{symbol(record, ins.fetch('args')[1])}"
          next unless methods.key?(target)
          if state[target] == :visiting
            raise Unsupported, "IREP #{id} PC #{ins['pc']} #{ins['op']}: recursive App call graph unsupported for mutation summaries"
          end
          visit.call(target)
        end
        state[name] = :done
        order << [name, id]
      end
      methods.each_key { |name| visit.call(name) }
      order
    end

    # Shared Value/heap/Host ABI, independent of application analysis.
    def value_runtime_wat
      WatBaseRuntimeIR.write_fields(
        schema_version: @snapshot['schema_version'],
        runtime_error_class: @snapshot.dig('classes', 'RuntimeError', 'id') || 0, max_heap_bytes: @native_heap_max_bytes, generic_array: !!@native_generic_array
      )
    end















































































































































































































































































































































    def generate
      raise Unsupported, 'App#call absent' unless @methods['App#call']
      Components.validate!
      prepare_block_activation!
      collect_heap_param_bindings
      solve_interprocedural_types
      emit_methods = lambda do
        ordered_app_methods.map do |name, id|
        wat_name="App_#{name.split('#',2).last}"
        @heap_probe=true;@heap_probe_assumptions=[]
        wat=method_wat(wat_name,id)
        @heap_probe=false
        mismatches=@method_ir.fetch(wat_name).fetch('operations').filter_map do |operation|
          next if @app_collection_profile && operation['rite_op']=='APPGETIDX'
          mismatch=operation.dig('abstract_result','codegen_mismatch');mismatch&&[operation['pc'],mismatch['heap']]
        end
        unless mismatches.empty?
          mismatches.each do |pc,type|
            raise Unsupported,"IREP #{id} PC #{pc} GETIDX: abstract heap result unknown" if type=='unknown'
            @heap_read_overrides[wat_name][pc]=type
          end
          wat=method_wat(wat_name,id)
          remaining=@method_ir.fetch(wat_name).fetch('operations').find{|operation|operation.dig('abstract_result','codegen_mismatch')}
          raise Unsupported,"IREP #{id} PC #{remaining['pc']} GETIDX: abstract heap/codegen did not converge" if remaining
        else
          unless @heap_probe_assumptions.empty?
            assumption=@heap_probe_assumptions.first
            raise Unsupported,"IREP #{id} PC #{assumption['pc']} #{assumption['op']}: provisional heap type assumption was not justified"
          end
        end
          solve_interprocedural_types if @instance_stateful
          wat
        end
      end
      block_funcs = if @block_activation || saved_closure_profile? || capture_enabled?
        emit_literal_functions
      else
        []
      end
      funcs = block_funcs + emit_methods.call
      funcs.concat(literal_dispatch_functions) if @block_profiles
      heap_entry_updates=0
      heap_entry_limit=@instance_stateful ? [@methods.length*4,16].max : (@block_profiles ? [static_block_order.length*2,8].max : 4)
      while @heap_entry_changed
        heap_entry_updates+=1
        raise Unsupported,'heap/control entry TypeSet fixed point limit exceeded' if heap_entry_updates>heap_entry_limit
        @heap_entry_changed=false
        @method_ir={};@method_summaries={};@method_calls={};@component_roots=Set.new(Components::HOST_BOUNDARY)
        block_funcs = if @block_activation || saved_closure_profile?
          emit_literal_functions
        else
          []
        end
        funcs=block_funcs + emit_methods.call
        funcs.concat(literal_dispatch_functions) if @block_profiles
      end
      @component_roots << 'hash.typed_comparison' if @snapshot['schema_version']==4 && (@component_roots.include?('index.get') || @component_roots.include?('index.write'))
      @selected = Components.closure(@component_roots.to_a)
      resolved_contracts = @method_ir.values.flat_map { |method| method['operations'] }
        .filter_map { |operation| operation['core_contract'] }.uniq { |contract| contract['id'] }
      @manifest = { 'schema_version' => 1, 'abi_version' => @snapshot.fetch('abi_version'),
        'outcome_schema'=>{'version'=>OUTCOME_SCHEMA_VERSION,'known_kinds'=>OUTCOME_KINDS,
          'implemented_method_kinds'=>A0_METHOD_OUTCOMES,
          'host_boundary'=>Components::OUTCOME_CONTRACTS.transform_values{|contract|contract.transform_keys(&:to_s)}},
        'snapshot_sha256' => Digest::SHA256.hexdigest(JSON.generate(@snapshot)),
        'component_roots' => @component_roots.to_a.sort,
        'graph_default_sites'=>@graph_default_sites,
        'missing_method_aot_sites'=>@snapshot['missing_method_aot_sites'],
        'missing_method_semantics'=>@snapshot['missing_method_semantics'],
        'array_opcode_lowering'=>@array_opcode_sites,
        'array_state_transfers'=>@array_state_sites,
        'core_registry_version' => Components::VERSION, 'resolved_core_contracts' => resolved_contracts,
        'components' => Components.manifest(@selected), 'type_fixpoint' => @type_fixpoint,
        'heap_entry_fixpoint'=>{'updates'=>heap_entry_updates,'limit'=>heap_entry_limit,'scope'=>'reached current callsite HeapFacts only',
          'instance_entries'=>(@instance_heap_entries && @instance_heap_entries.transform_values{|entries|entries.map{|(kind,oid,selector),fact|{'kind'=>kind,'object_id'=>oid,'selector'=>selector,'fact'=>fact.manifest}}}),'methods'=>@heap_entry_overrides.transform_values{|entries|entries.map{|(formal,kind,selector),fact|{'formal_param'=>formal,'kind'=>kind,'selector'=>selector,'fact'=>fact.manifest}}}},
        'heap_parameter_analysis'=>{'scope'=>'direct exact-self saved Array/Hash arguments','callsites'=>@heap_param_callsites.flat_map{|callee,sites|sites.map{|site|site.merge('callee'=>callee)}}},
        'methods' => @method_ir }
      if break_profile?
        @manifest['outcome_schema']['block_profiles']=(@block_profiles || [@block_activation]).map{|profile|{'version'=>@block_profiles ? 'static-literal-block-control-v2' : 'literal-block-break-v1','irep_id'=>profile['block_irep'],'implemented_kinds'=>@method_summaries.fetch("App_block_#{profile['block_irep']}").fetch('exits').keys,'consumer'=>profile['callee'],'caller'=>profile['caller'],'create_pc'=>profile['create_pc'],'acceptance_pc'=>profile['send_pc'],'consumed_outcome'=>'NORMAL'}}
        @manifest['block_activation']={'profile'=>@block_profiles ? 'static-noncapturing-sync-control-v2' : 'noncapturing-sync-break-v1','closure'=>'literal-code-and-lexical-self','acceptance'=>'unique-send-invocation','owner'=>'unique-callee-activation','yield_parent'=>'acceptance','break_target'=>'acceptance','ended_instance'=>'discard'}
      end
      if return_enabled?
        @manifest['return_activation']={'profile'=>'static-lexical-return-v1','record_bytes'=>activation_record_bytes,'method_kind'=>1,'method_irep_offset'=>52,'dynamic_method_parent_offset'=>56,'acceptance_link_offset'=>16,'closure_lexical_owner_offset'=>24,'consume'=>'live owner activation after ensure','offsets'=>{'id'=>0,'kind'=>8,'live'=>12,'acceptance_or_yield_parent'=>16,'acceptance_owner_or_closure_lexical_owner'=>24,'block_irep'=>32,'self'=>40,'next_record'=>48,'method_irep'=>52,'dynamic_method_parent'=>56},'method_roles'=>['dynamic callee','lexical return owner'],'implemented_method_kind'=>'RETURN_TO (target-bound profile only)'}
      end
      if @closure_snapshot
        object_offsets = @closure_snapshot.offsets
        static = @closure_snapshot.wat_data
        @manifest['object_graph'] = @snapshot.fetch('object_graph_contract').merge('symbols'=>@snapshot['symbols'],'shapes'=>@snapshot['shapes'],'classes'=>@snapshot['classes'],'object_offsets'=>object_offsets) if @snapshot['schema_version']==4
        @manifest['closure_snapshot'] = @snapshot.fetch('closure_contract').merge(
          'profile' => 'saved-known-synchronous-proc-v1',
          'object_offsets' => object_offsets, 'restore' => 'allocate-then-relocate',
          'initialization_home' => 'inactive', 'schema2_adapter' => true) if @snapshot.key?('closure_contract')
      else
        object_offsets = { @app['id'] => 8 }
        cursor = [64, (8 + 32 + @slots.length * 8 + 7) & ~7].max
        @objects.each do |object|
          next if object['id'] == @app['id']
          length = case object['kind']
                   when 'String' then 16 + object.fetch('bytes').length / 2
                   when 'Array' then 8 + object.fetch('elements').length * 8
                   when 'Hash' then 8 + object.fetch('entries').length * 16
                   else raise Unsupported, "snapshot kind #{object['kind']}"
                   end
          object_offsets[object['id']] = cursor
          cursor += ((32 + length + 7) & ~7)
        end
        raise Unsupported, 'snapshot static area exhausted' if cursor >= 4096
        value_bytes = lambda do |value|
          n = if value.nil? then 0
              elsif value == false then 2
              elsif value == true then 6
              elsif value.is_a?(Integer)
                raise Unsupported, 'snapshot int61' unless (-2**60...2**60).cover?(value)
                value * 8 + 1
              elsif value.is_a?(Hash) && value.keys == ['ref']
                object_offsets.fetch(value.fetch('ref'))
              else
                raise Unsupported, "snapshot value #{value.inspect}"
              end
          [n & (2**64 - 1)].pack('Q<')
        end
        static = @objects.map do |object|
          if object['kind'] == 'Instance'
            values = @slots.map do |slot|
              object.fetch('ivars').fetch(slot)
            end
            payload = values.map(&value_bytes).join
            bytes = header32(4, 0, @snapshot.fetch('classes').fetch('App').fetch('id'), payload.bytesize, object.fetch('id'), 1) + payload
          elsif object['kind'] == 'String'
            raw = [object.fetch('bytes')].pack('H*')
            payload = [raw.bytesize, raw.bytesize, 0, 0].pack('V4') + raw
            bytes = header32(1, object.fetch('frozen') ? 1 : 0, 0, payload.bytesize, object.fetch('id')) + payload
          elsif object['kind'] == 'Array'
            values = object.fetch('elements')
            payload = [values.length, values.length].pack('V2') + values.map(&value_bytes).join
            bytes = header32(2, 0, 0, payload.bytesize, object.fetch('id')) + payload
          elsif object['kind'] == 'Hash'
            entries = object.fetch('entries')
            payload = [entries.length, entries.length].pack('V2') + entries.flatten(1).map(&value_bytes).join
            bytes = header32(3, 0, 0, payload.bytesize, object.fetch('id')) + payload
          end
          escaped = bytes.bytes.map { |b| format('\\%02x', b) }.join
          %(  (data (i32.const #{object_offsets.fetch(object.fetch('id'))}) "#{escaped}"))
        end
      end
      data = @literals.map do |hex, offset|
        %(  (data (i32.const #{offset}) "#{hex.scan(/../).map { |b| "\\#{b}" }.join}"))
      end
      wat = [<<~WAT, *static, *data, *funcs, <<~WAT].join("\n")
        (module
          (import "tiny_host" "call" (func $host_read (param i32 i64) (result i32 i64 i64)))
          (memory (export "memory") #{@closure_snapshot ? @closure_snapshot.memory_pages : 2} 16)
          (global $heap (mut i32) (i32.const #{@closure_snapshot ? @closure_snapshot.heap_start : 16384}))
          (global $next_object_id (mut i64) (i64.const #{@first_dynamic_id}))
          #{(@block_activation || saved_closure_profile?) ? ['(global $live_block_token (export "_gate33_live_block_token") (mut i64) (i64.const 0))','(global $block_lexical_self (mut i64) (i64.const 0))',* (@block_profiles ? @block_profiles.flat_map{|p|p['yield_pcs'].map{|pc|"#{p['callee_irep']}_#{pc}"}}.uniq : @block_activation['yield_pcs']).flat_map{|pc|["(global $yield_token_#{pc} (export \"_gate33_yield_token_#{pc}\") (mut i64) (i64.const 0))","(global $yield_parent_#{pc} (export \"_gate33_yield_parent_#{pc}\") (mut i64) (i64.const 0))"]},'(global $block_next_token (mut i64) (i64.const 1))','(global $block_token_count (export "_gate33_token_count") (mut i32) (i32.const 0))','(global $block_active_count (export "_gate33_active_count") (mut i32) (i32.const 0))','(global $block_active_token (mut i64) (i64.const 0))','(global $block_parent_token (mut i64) (i64.const 0))','(global $block_last_parent_token (export "_gate33_last_parent_token") (mut i64) (i64.const 0))','(global $block_last_activation_token (export "_gate33_last_activation_token") (mut i64) (i64.const 0))','(global $accepted_block_token (mut i64) (i64.const 0))'].join("\n          ") : ''}
          #{global_runtime_wat}
          #{break_runtime_wat}
          #{general_block_runtime_wat if @block_profiles}
          #{capture_runtime_wat if capture_runtime_enabled?}
          (data (i32.const 4096) "#{header32(5, 0, 4, 0, @host_object_id).bytes.map { |b| format('\\%02x', b) }.join}")
          #{value_runtime_wat}
      WAT
        #{WatAppCallWrapperIR.write}





      )
      WAT
      prune_runtime(wat)
    end
  end
end
require_relative 'block_control'
require_relative 'control_flow'
require_relative 'outcome_domains'

require_relative 'return_control'
require_relative 'cell_capture'

require_relative 'proc_closure'

require_relative 'graph_lowering'

require_relative 'instance_receivers'
require_relative 'app_instances'
require_relative 'app_collection_lowering'
require_relative 'app_allocation'

require_relative 'app_keywords'
require_relative 'app_proc_receivers'

require_relative 'app_scalar_lowering'

require_relative 'app_collection_creation'
require_relative 'app_iteration'
require_relative 'app_collection_facts'
require_relative 'app_iteration_control'

require_relative 'app_duck_dispatch'

require_relative 'general_control'

require_relative 'app_general_dispatch'

require_relative 'app_singleton_methods'

require_relative 'arithmetic_lowering'

require_relative 'scalar_method_lookup'

require_relative 'nil_branch'

require_relative 'array_opcode_lowering'

require_relative 'array_runtime_lowering'

require_relative 'array_method_lookup'

require_relative 'splat_coercion'

require_relative "hash_api"
require_relative 'hash_iteration'
require_relative 'hash_api_facts'
require_relative 'hash_presence'

require_relative "hash_views"

require_relative "hash_iteration_facts"

require_relative "hash_api_selection"

require_relative "hash_api_guards"

require_relative "hash_error_lowering"

require_relative "hash_constructor"

require_relative "hash_slice_bang"

require_relative "hash_dig"

require_relative "hash_persistent_facts"

require_relative "hash_method_dependencies"

require_relative "hash_default_proc_value"

require_relative "hash_default_callback"

require_relative 'array_constructor_aot'
require_relative 'array_dynamic_fill'
require_relative 'array_initialize_aot'

require_relative "array_callback_scratch"

require_relative 'common_block_aot'

require_relative 'proc_api_aot'

require_relative 'missing_method_aot'

require_relative 'array_equality_aot'
require_relative 'array_join_aot'

require_relative 'binary_integer_aot'

require_relative 'base64_aot'

require_relative 'codec_loop_aot'

require_relative 'binary_float_aot'
