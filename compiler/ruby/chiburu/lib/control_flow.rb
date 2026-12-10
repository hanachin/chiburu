# frozen_string_literal: true
require_relative 'abstract_outcomes'

module ChiburuPrototype
  class WatGenerator
    def control_algebra
      @control_algebra ||= OutcomeAlgebra.new(
        copy_state: ->(state){state.merge(origins: state.fetch(:origins).dup, destinations: state.fetch(:destinations).dup,return_sites: state.fetch(:return_sites,Set.new).dup)},
        join_state: ->(left,right){left.merge(origins: left.fetch(:origins)|right.fetch(:origins), destinations: left.fetch(:destinations)|right.fetch(:destinations),return_sites: left.fetch(:return_sites,Set.new)|right.fetch(:return_sites,Set.new))},
        join_values: ->(left,right){left.nil? || right.nil? ? nil : left.union(right)},
        join_effects: ->(left,right){left.nil? || right.nil? ? nil : Components.merge_effects([left,right])})
    end

    def control_acceptance_target(record)
      if @block_function_ids.include?(record['id'])
        profile=profile_for(record['id'])
        {kind: 'BlockAcceptance', site: [profile['caller_irep'],profile['send_pc']], callee: profile['callee_irep']}
      elsif block_receiver?(record['id'])
        # A callee's symbolic acceptance argument is bound at each literal
        # callsite. It is an analysis identity, never a runtime token/code ID.
        {kind: 'BlockAcceptanceArgument', callee: record['id']}
      end
    end

    def control_handler_identity(record,handler)
      [record['id'],*%w[type begin end target].map{|field|catch_field(handler,field)}]
    end

    def control_event(record,kind,origins: [],destinations: [],target: nil,action: :route,return_sites: [])
      AbstractOutcome.new(kind: kind, target: target, context: nil, value_types: nil,
        state: {origins: origins.to_set, destinations: destinations.to_set, action: action,return_sites: return_sites.to_set}, effects: nil)
    end

    # The only raw-op control interpreter. Domain passes evaluate instruction
    # transfers, then consume these event/handler/exit selectors unchanged.
    def control_terminal_events(record,last,pending,following,next_pc,phase:)
      algebra=control_algebra
      normal=control_event(record,'NORMAL',origins: pending.state[:origins].to_a,destinations: [following].compact,action: :continue,return_sites: pending.state.fetch(:return_sites,Set.new).to_a)
      seed=algebra.singleton(pending.with(kind: 'NORMAL',target: nil))
      events=case last['op']
      when 'ENTER'
        if proc_function?(record['id'])
          context=capture_analysis_context
          contexts=if context && context[:irep]==record['id'] then [context]
            else @capture_context_inputs.values.select{|entry|entry[:context][:irep]==record['id']}.map{|entry|entry[:context]} end
          alternatives=contexts.map do |entry_context|
            if entry_context[:arity_error]
              control_event(record,'RAISE',origins: ['guest-argument-error-v1'])
            else
              destinations=proc_entry_destinations(record)
              unless proc_entry_spec(record)[:optional].zero? || (@capture_routing_only && !(record['curried_proc'] && !entry_context[:optional_supplied].nil?))
                supplied=entry_context.fetch(:optional_supplied)
                raise Unsupported,'Proc optional supplied count uncomputed' if supplied.nil?
                destinations=[destinations.fetch(supplied)]
              end
              normal.with(state: normal.state.merge(destinations: destinations.to_set))
            end
          end
          algebra.join(*alternatives.map{|event|algebra.singleton(event)})
        else
          algebra.singleton(normal)
        end
      when 'JMP'
        algebra.singleton(normal.with(state: normal.state.merge(destinations: Set[jump_target(last,next_pc)])))
      when 'JMPUW'
        target=jump_target(last,next_pc)
        if @block_profiles && local_jump_ensure_handler(record,last['pc'],target)
          algebra.singleton(control_event(record,'JUMP_TO',origins: [target],target: target))
        else
          algebra.singleton(normal.with(state: normal.state.merge(destinations: Set[target])))
        end
      when 'JMPIF','JMPNOT','JMPNIL'
        alternatives=[jump_target(last,next_pc),following].compact.map do |target|
          ->(input){algebra.singleton(input.with(state: normal.state.merge(destinations: Set[target])))}
        end
        algebra.branch(normal,alternatives)
      when 'RETURN','RETSELF','RETNIL','RETTRUE','RETFALSE'
        if ensure_handler_for(record,last['pc']) || !pending.normal?
          algebra.singleton(control_event(record,'METHOD_RETURN',origins: [last['pc']],target: {kind: 'MethodResult',irep: record['id']}))
        else
          algebra.singleton(normal.with(state: normal.state.merge(action: :return,destinations: Set.new)))
        end
      when 'RETURN_BLK'
        if literal_proc_return?(record)
          algebra.join(*literal_proc_return_events(record,last).map{|event|algebra.singleton(event)})
        elsif proc_function?(record['id'])
          algebra.join(*proc_control_events(record,last).map{|event|algebra.singleton(event)})
        else
        algebra.singleton(control_event(record,'RETURN_TO',origins: [last['pc']],target: lexical_return_target(record),return_sites: [[record['id'],last['pc']]]))
        end
      when 'BREAK'
        if proc_function?(record['id'])
          algebra.join(*proc_control_events(record,last).map{|event|algebra.singleton(event)})
        else
          algebra.singleton(control_event(record,'BREAK_TO',origins: [last['pc']],target: control_acceptance_target(record)))
        end
      when 'RAISEIF'
        algebra.singleton(normal.with(state: normal.state.merge(action: :resume,destinations: Set.new)))
      else
        available=control_payload_variants(record,last,phase: phase)
        variants=if available.equal?(UNCOMPUTED_SUMMARY)
          [{kind: 'UNCOMPUTED',target: nil,payload: {}}]
        elsif last['op']=='BLKCALL' && @block_activation
          yield_outcomes!(record,pc: last['pc']) unless phase==:provisional && capture_collection? # finalized capability/proof validation
          available
        elsif raise_site?(record,last)
          [{kind: 'RAISE',target: nil,payload: {'provenances'=>['guest-runtime-error-v1']}}]
        elsif !available.empty?
          available
        elsif host_read_site?(record,last)
          [{kind: 'NORMAL',target: nil,payload: {}},{kind: 'RAISE',target: nil,payload: {'provenances'=>['opaque-host-error-v1']}}]
        else
          [{kind: 'NORMAL',target: nil,payload: {}}]
        end
        algebra.join(*variants.map do |variant|
          kind=variant.fetch(:kind);payload=variant.fetch(:payload)
          event=case kind
          when 'NORMAL' then normal
          when 'UNCOMPUTED' then normal.with(kind: 'UNCOMPUTED')
          when 'BREAK_TO' then control_event(record,kind,origins: [last['pc']],target: control_acceptance_target(record))
          when 'RETURN_TO' then control_event(record,kind,origins: [last['pc']],target: variant.fetch(:target),return_sites: payload.fetch('source_producers').map{|source|[source.fetch('irep_id'),source.fetch('pc')]} )
          when 'RAISE' then control_event(record,kind,origins: payload.fetch('provenances'))
          else raise Unsupported,"IREP #{record['id']} PC #{last['pc']}: unknown control event #{kind}"
          end
          algebra.singleton(event)
        end)
      end
      # Bind has one definition: abrupt alternatives bypass the continuation.
      # An ensure body runs as a normal computation over each pending state.
      seed.sequence{events}
    end

    def control_carry_policy(edge)
      # NORMAL cleanup preserves pending values. New abrupt results replace
      # them. Resume/consume reads the pending result before clearing control.
      mode = edge[:resume] ? 'preserve' : (edge[:source_outcome]=='NORMAL' ? 'preserve' : 'replace')
      { 'state'=>'post_instruction', 'value'=>mode,
        'control'=>edge[:consume] ? 'consume' : (edge[:resume] ? 'resume' : 'carry'),
        'join'=>'same_outcome_target_and_handler' }.freeze
    end

    def emit_method_return_handler(record,ins,handler,value,graph)
      routes=graph.fetch('outcome_transitions').select{|(pc,_),_|graph.fetch('blocks').find{|b|b[0]==pc}[1].last['pc']==ins['pc']}.values.flatten
      identity=control_handler_identity(record,handler)
      unless routes.any?{|edge|edge[:source_outcome]=='METHOD_RETURN' && edge[:handler]==identity && edge[:carry]['value']=='replace'}
        raise Unsupported,"IREP #{record['id']} PC #{ins['pc']}: method return lacks verified ensure edge"
      end
      "(local.set $pending_status (i32.const 6)) (local.set $pending_value #{value}) (local.set $pending_target (i64.const 0)) (local.set $pc (i32.const #{catch_field(handler,'target')})) (br $dispatch)"
    end

    def emit_method_return_resume(record)
      return '' unless instructions(record).any?{|ins|%w[RETURN RETSELF RETNIL RETTRUE RETFALSE].include?(ins['op']) && ensure_handler_for(record,ins['pc'])}
      "(if (i32.eq (local.get $pending_status) (i32.const 6)) (then #{emit_control_exit(record,'(i32.const 0)','(local.get $pending_value)','(i64.const 0)')}))\n        "
    end

    def shared_control_graph(record,blocks,insns,phase: :finalized)
      algebra=control_algebra;starts=blocks.map(&:first).to_set;by_start=blocks.to_h{|start,list,_|[start,list]}
      entry=control_event(record,'NORMAL',action: :continue)
      entry_source=[blocks.first[0],entry.key]
      inputs={entry_source=>entry};queue=[entry_source];transitions={};exits={}
      until queue.empty?
        source=queue.shift;start,_key=source;pending=inputs.fetch(source);last=by_start.fetch(start).last
        next_pc=insns[insns.index(last)+1]&.fetch('pc')||record['ilen'];following=starts.include?(next_pc) ? next_pc : nil
        events=control_terminal_events(record,last,pending,following,next_pc,phase: phase)
        routed=[];terminal=[]
        events.each do |event|
          action=event.state.fetch(:action);selector=event.kind;source_target=event.target
          if action==:return
            terminal<<{outcome: event,source_outcome: 'NORMAL',source_target: nil,consume: false,resume: false} if @block_profiles || pending.kind=='NORMAL'
            next
          end
          combined=algebra.singleton(pending).ensure_cleanup{algebra.singleton(event)}.first
          if action==:continue
            event.state[:destinations].each do |dest|
              routed<<{destination: [dest,combined.key],outcome: combined,source_outcome: selector,source_target: source_target,consume: false,resume: false,handler: nil}
            end
            next
          end
          if action==:resume && pending.kind=='NORMAL'
            if following
              resumed=pending.with(state: pending.state.merge(origins: Set.new))
              routed<<{destination: [following,resumed.key],outcome: resumed,source_outcome: 'NORMAL',source_target: nil,consume: false,resume: true,handler: nil}
            end
            next
          end
          if action==:resume && pending.kind=='JUMP_TO'
            resumed=combined.with(kind: 'NORMAL',target: nil,context: nil,state: combined.state.merge(origins: Set.new))
            routed<<{destination: [pending.target,resumed.key],outcome: resumed,source_outcome: 'NORMAL',source_target: nil,consume: false,resume: true,handler: nil}
            next
          end
          # Provenance chooses a handler before keyed join. A runtime rescue
          # must never consume an opaque exception joined at the same PC.
          alternatives=combined.kind=='RAISE' ? combined.state.fetch(:origins).map{|origin|combined.with(state: combined.state.merge(origins: Set[origin]))} : [combined]
          alternatives.each do |active|
            selector=active.kind;source_target=active.target
            handler=case active.kind
            when 'RAISE'
              choice=raise_provenance_route(record,last['pc'],active.state.fetch(:origins).to_a)
              choice[:runtime_rescue]||choice[:ensure]
            when 'JUMP_TO' then local_jump_ensure_handler(record,last['pc'],active.target)
            else ensure_handler_for(record,last['pc'])
            end
            if handler
              identity=control_handler_identity(record,handler)
              caught=active.kind=='RAISE' && catch_field(handler,'type')==0
              continuation=active.with(kind: caught ? 'NORMAL' : active.kind,target: caught ? nil : active.target,
                context: caught ? nil : {handler: identity,resume: active.kind=='JUMP_TO' ? active.target : nil})
              routed<<{destination: [catch_field(handler,'target'),continuation.key],outcome: continuation,
                source_outcome: selector,source_target: source_target,consume: caught,resume: action==:resume,handler: identity}
            else
              break_consume=block_receiver?(record['id']) && active.kind=='BREAK_TO'
              return_consume=return_enabled? && active.kind=='RETURN_TO' && !@block_function_ids.include?(record['id']) && active.target=={kind: 'LexicalMethodActivation',method_irep: record['id']}
              return_consume ||= proc_function?(record['id']) && active.kind=='RETURN_TO' && active.target=={kind:'ProcInvocation',irep:record['id']}
              method_consume=active.kind=='METHOD_RETURN' && active.target=={kind: 'MethodResult',irep: record['id']}
              consumed=break_consume || return_consume || method_consume
              binding=break_consume ? control_acceptance_target(record) : active.target
              result=consumed ? algebra.singleton(active).consume(kind: active.kind,target: binding).first : active
              terminal<<{outcome: result,source_outcome: selector,source_target: source_target,consume: consumed,resume: action==:resume}
            end
          end
        end
        transitions[source]=routed;exits[source]=terminal
        if %w[JMPIF JMPNOT].include?(last['op'])
          target=jump_target(last,next_pc)
          routed.each do |transfer|
            transfer[:predicate_truth]=target==following ? nil : (transfer[:destination][0]==target ? last['op']=='JMPIF' : last['op']!='JMPIF')
            transfer[:domain_visible]=!rescue_match_branch?(record,last) || transfer[:destination][0]==target
          end
        elsif last['op']=='JMPNIL'
          target=jump_target(last,next_pc)
          routed.each{|edge|edge[:predicate_nil]=target==following ? nil : edge[:destination][0]==target}
        end
        routed.each do |transfer|
          destination=transfer.fetch(:destination)
          unless starts.include?(destination[0])
            raise Unsupported,"IREP #{record['id']} PC #{last['pc']}: control destination #{destination[0]} has no instruction block"
          end
          incoming=transfer.fetch(:outcome);old=inputs[destination]
          joined=old ? algebra.join_payload(old,incoming) : algebra.snapshot(incoming)
          next if old==joined
          inputs[destination]=joined;queue<<destination unless queue.include?(destination)
        end
      end
      # Every domain follows the same value decision. Stores/registers travel
      # on each keyed edge; only the pending result has separate lifetime.
      [*transitions.values.flatten,*exits.values.flatten].each do |edge|
        edge[:carry] = control_carry_policy(edge)
      end
      control_graph_result(record,blocks,phase,inputs,transitions,exits,entry_source)
    end

    def control_graph_result(record,blocks,phase,inputs,transitions,exits,entry_source)
      # Stable compatibility projections keep existing absence proofs and IR
      # fields, while each domain solver uses the unprojected keyed graph.
      lane=->(kind){{'NORMAL'=>'NORMAL','RAISE'=>'RAISED','BREAK_TO'=>'BREAK','JUMP_TO'=>'JUMP','UNCOMPUTED'=>'UNCOMPUTED','RETURN_TO'=>'RETURNED','METHOD_RETURN'=>'METHOD_RETURN'}.fetch(kind)}
      states=inputs.group_by{|(pc,key),_|[pc,lane.call(key.kind)]}.map do |(pc,pending),entries|
        { 'pc'=>pc,'pending'=>pending,'origins'=>entries.flat_map{|_key,value|value.state[:origins].to_a}.uniq.sort_by{|origin|[origin.is_a?(Integer) ? 0 : 1,origin]} }
      end
      edge_projection=Hash.new{|hash,key|hash[key]=[]};transfer_projection=Hash.new{|hash,key|hash[key]=[]};exit_projection=[]
      transitions.each do |(pc,key),list|
        source=[pc,lane.call(key.kind)]
        list.each do |transfer|
          dest,dest_key=transfer[:destination];destination=[dest,lane.call(dest_key.kind)]
          edge_projection[source]<<destination
          transfer_projection[source]<<{'destination'=>destination,'source_outcome'=>transfer[:source_outcome],
            'pending_context'=>{'kind'=>destination[1],'origins'=>transfer[:outcome].state[:origins].to_a.sort_by{|origin|[origin.is_a?(Integer) ? 0 : 1,origin]}},
            'carry'=>transfer[:carry],'handler'=>transfer[:handler],'consume'=>transfer[:consume],'resume'=>transfer[:resume],'source_target'=>transfer[:source_target]}
        end
        edge_projection[source].uniq!;transfer_projection[source].uniq!
      end
      exits.each do |(pc,key),list|
        list.each{|exit|exit_projection<<{'pc'=>pc,'pending'=>lane.call(key.kind),'outcome'=>exit[:outcome].kind,
          'origins'=>exit[:outcome].state[:origins].to_a.sort_by{|origin|[origin.is_a?(Integer) ? 0 : 1,origin]},'source_outcome'=>exit[:source_outcome],
          'carry'=>exit[:carry],'consume'=>exit[:consume],'resume'=>exit[:resume],'source_target'=>exit[:source_target]}}
      end
      exit_projection.uniq!
      {'phase'=>phase.to_s,'blocks'=>blocks.select{|start,_list,_|inputs.keys.any?{|pc,_|pc==start}},
        'normal_return_reachable'=>exit_projection.any?{|exit|exit['outcome']=='NORMAL'},
        'return_exit_reachable'=>exit_projection.any?{|exit|exit['outcome']=='RETURN_TO'},
        'break_exit_reachable'=>exit_projection.any?{|exit|exit['outcome']=='BREAK_TO'},
        'raise_exit_reachable'=>exit_projection.any?{|exit|exit['outcome']=='RAISE'},
        'control_edges'=>edge_projection,'control_transfers'=>transfer_projection,'exit_states'=>exit_projection,
        'reachable_states'=>states,'outcome_inputs'=>inputs,'outcome_transitions'=>transitions,'outcome_exits'=>exits,'entry_source'=>entry_source}
    end
  end
end
