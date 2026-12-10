# frozen_string_literal: true
module ChiburuPrototype
  class WatGenerator
    # Legacy one-cleanup lowering is an equivalent small-frame specialization.
    # Structured scopes are selected from catch geometry, never Ruby fixtures.
    def general_control?(record)
      hs=record.fetch('catch_handlers',[])
      return false if hs.empty?
      return true if hs.length>2
      if hs.length==2
        en=hs.find{|h|catch_field(h,'type')==1};re=hs.find{|h|catch_field(h,'type')==0}
        return true unless en && re && hs.map{|h|catch_field(h,'type')}==[1,0] && catch_field(en,'begin')<=catch_field(re,'begin') && catch_field(en,'end')>catch_field(re,'end') && catch_field(re,'target')<catch_field(en,'end')
      end
      !@block_profiles && instructions(record).any?{|i|i['op']=='JMPUW' && ensure_handler_for(record,i['pc'])}
    end

    def general_scopes(record)
      insns=instructions(record)
      record.fetch('catch_handlers',[]).map do |h|
        start=insns.index{|i|i['pc']==catch_field(h,'target')};first=start && insns[start]
        raise Unsupported,'catch target requires EXCEPT' unless first && first['op']=='EXCEPT'
        finish=insns[(start+1)..].find{|i|i['op']=='RAISEIF' && i['args'][0]==first['args'][0]}
        raise Unsupported,'catch continuation has no matching RAISEIF' unless finish
        {handler:h,id:catch_field(h,'target'),register:first['args'][0],finish:finish['pc'],identity:control_handler_identity(record,h)}
      end
    end
    def general_scope_at(record,pc) = general_scopes(record).find{|s|s[:id]==pc}
    def general_resume_scope(record,ins) = general_scopes(record).find{|s|s[:finish]==ins['pc'] && s[:register]==ins['args'][0]}
    def general_ensure_scope?(scope) = scope && catch_field(scope[:handler],'type')==1
    def general_frames(outcome) = outcome.context&.fetch(:frames,[]) || []
    def general_descriptor(outcome) = {kind:outcome.kind,target:outcome.target,origins:outcome.state.fetch(:origins).to_a,return_sites:outcome.state.fetch(:return_sites,Set.new).to_a}
    def general_restore(record,descriptor,frames,state)
      control_event(record,descriptor.fetch(:kind),target:descriptor[:target],origins:descriptor.fetch(:origins),return_sites:descriptor.fetch(:return_sites,[])).with(context:frames.empty? ? nil : {frames:frames},state:state.merge(origins:descriptor.fetch(:origins).to_set,return_sites:descriptor.fetch(:return_sites,[]).to_set))
    end
    def general_retained_frames(record,frames,pc)
      scopes=general_scopes(record).to_h{|s|[s[:id],s]}
      frames.take_while{|f|s=scopes.fetch(f[:id]);pc>=s[:id] && pc<=s[:finish]}
    end
    def general_ambient(record,frames,state)
      desc=frames.empty? ? {kind:'NORMAL',target:nil,origins:[],return_sites:[]} : frames.last.fetch(:pending)
      general_restore(record,desc,frames,state)
    end
    def general_edge(destination,outcome,selector,target,**options)
      {destination:destination && [destination,outcome.key],outcome:outcome,source_outcome:selector,source_target:target,consume:false,resume:false,handler:nil,**options}
    end

    alias_method :validate_before_general_control!, :validate_rescue_handlers!
    def validate_rescue_handlers!(record,id)
      return validate_before_general_control!(record,id) unless general_control?(record)
      insns=instructions(record);pcs=insns.map{|i|i['pc']}.to_set
      scopes=general_scopes(record)
      raise Unsupported,'duplicate catch continuation identity' unless scopes.map{|s|s[:id]}.uniq.length==scopes.length
      # Catch priority is reverse table order. Overlapping protected
      # ranges must therefore be laminar, with the enclosing range first.
      scopes.each_with_index do |outer,index|
        a=outer[:handler];ab=catch_field(a,'begin');ae=catch_field(a,'end')
        scopes[(index+1)..].each do |inner|
          b=inner[:handler];bb=catch_field(b,'begin');be=catch_field(b,'end')
          next unless [ab,bb].max < [ae,be].min
          unless ab<=bb && be<=ae
            raise Unsupported,'structured catch ranges cross or violate enclosing catch order'
          end
        end
      end
      scopes.each do |s|
        h=s[:handler];b=catch_field(h,'begin');e=catch_field(h,'end');t=s[:id]
        unless [0,1].include?(catch_field(h,'type')) && b<=e && pcs.include?(b) && (pcs.include?(e)||e==record['ilen']) && t>=e
          raise Unsupported,"IREP #{id}: malformed structured catch range"
        end
        if general_ensure_scope?(s)
          raise Unsupported,'ensure entry must equal protected range end' unless t==e
        else
          slice=insns.select{|i|i['pc']>=t && i['pc']<=s[:finish]};ops=slice.select{|i|i['op']=='RESCUE'}
          raise Unsupported,'structured rescue needs one sealed class clause per catch' unless ops.one?
          op=ops.first;index=insns.index(op);branch=insns[index+1]
          load=insns[0...index].reverse.find{|i|i['op']=='GETCONST' && i['args'][0]==op['args'][1]}
          unless op['args'][0]==s[:register] && branch && branch['op']=='JMPIF' && branch['args'][0]==op['args'][1] && load && sealed_rescue_class?(symbol(record,load['args'][1]))
            raise Unsupported,'structured rescue class/branch contract is uncomputed'
          end
        end
      end
    end

    # Handler search respects catch priority. A nearer ensure cannot be
    # bypassed merely because a farther rescue matches the exception.
    def raise_provenance_route(record,pc,provenances)
      index=instructions(record).index{|i|i['pc']==pc};return {runtime_rescue:nil,ensure:nil} unless index
      npc=instructions(record)[index+1]&.fetch('pc')||record['ilen']
      chosen=record.fetch('catch_handlers',[]).reverse.find do |h|
        next false unless npc>catch_field(h,'begin') && npc<=catch_field(h,'end')
        catch_field(h,'type')==1 || provenances.any?{|p|name=guest_exception_provenance_classes[p];name && sealed_exception_matches?(name,rescue_clause_class(record,h))}
      end
      {runtime_rescue:chosen && catch_field(chosen,'type')==0 ? chosen : nil,ensure:chosen && catch_field(chosen,'type')==1 ? chosen : nil}
    end
    def local_jump_ensure_handler(record,pc,target)
      index=instructions(record).index{|i|i['pc']==pc};return nil unless index
      npc=instructions(record)[index+1]&.fetch('pc')||record['ilen']
      record.fetch('catch_handlers',[]).reverse.find do |h|
        catch_field(h,'type')==1 && npc>catch_field(h,'begin') && npc<=catch_field(h,'end') && !(target>=catch_field(h,'begin') && target<catch_field(h,'end'))
      end
    end

    alias_method :graph_before_general_control, :shared_control_graph
    def shared_control_graph(record,blocks,insns,phase: :finalized)
      return graph_before_general_control(record,blocks,insns,phase:phase) unless general_control?(record)
      algebra=control_algebra;by_start=blocks.to_h{|s,list,_|[s,list]};starts=by_start.keys.to_set
      entry=control_event(record,'NORMAL',action: :continue);entry_source=[blocks.first[0],entry.key]
      inputs={entry_source=>entry};queue=[entry_source];transitions={};exits={};steps=0
      until queue.empty?
        source=queue.shift;start=source[0];pending=inputs.fetch(source);last=by_start.fetch(start).last
        npc=insns[insns.index(last)+1]&.fetch('pc')||record['ilen'];following=starts.include?(npc) ? npc : nil
        frames=general_frames(pending);routed=[];terminal=[]
        if last['op']=='EXCEPT' && general_ensure_scope?(scope=general_scope_at(record,last['pc']))
          raise Unsupported,'cleanup scope re-entered without resume' if frames.any?{|f|f[:id]==scope[:id]}
          abrupt=pending.context&.dig(:enter)==scope[:id]
          ambient=general_ambient(record,frames,pending.state)
          parent=abrupt ? general_descriptor(ambient) : general_descriptor(pending)
          active=abrupt ? pending : control_event(record,'NORMAL')
          frame={id:scope[:id],pending:general_descriptor(active),parent:parent}
          continuation=active.with(context:{frames:frames+[frame]},state:pending.state.merge(origins:active.state[:origins]))
          routed<<general_edge(following,continuation,'NORMAL',nil,frame_save:scope[:id],frame_empty:!abrupt,value_clear:!abrupt)
        elsif last['op']=='RAISEIF' && general_ensure_scope?(scope=general_resume_scope(record,last))
          frame=frames.last
          raise Unsupported,'RAISEIF lacks its own active cleanup frame' unless frame && frame[:id]==scope[:id]
          remaining=frames[0...-1]
          if pending.normal?
            resumed=general_restore(record,frame[:parent],remaining,pending.state)
            routed<<general_edge(following,resumed,'NORMAL',nil,resume:true,value_load:remaining.last&.fetch(:id),value_clear:remaining.empty?) if following
          else
            active=pending.with(context:remaining.empty? ? nil : {frames:remaining})
            general_route_abrupt(record,last,active,active,remaining,routed,terminal,resume:true)
          end
        else
          events=control_terminal_events(record,last,pending,following,npc,phase:phase)
          if %w[RETURN RETSELF RETNIL RETTRUE RETFALSE].include?(last['op'])
            events=algebra.singleton(control_event(record,'METHOD_RETURN',target:{kind:'MethodResult',irep:record['id']},origins:[last['pc']]))
          elsif last['op']=='JMPUW'
            target=jump_target(last,npc)
            events=algebra.singleton(control_event(record,'JUMP_TO',target:target,origins:[target]))
          end
          events.each do |event|
            if event.state[:action]==:continue
              combined=event.normal? ? pending.with(state:event.state) : event.with(context:pending.context)
              event.state[:destinations].each{|dest|routed<<general_edge(dest,combined,event.kind,event.target)}
            elsif event.state[:action]==:resume
              # Unmatched rescue arms are excluded by the sealed route proof.
              next if pending.normal? || !general_resume_scope(record,last)
              general_route_abrupt(record,last,pending,pending,frames,routed,terminal,resume:true)
            else
              general_route_abrupt(record,last,event,pending,frames,routed,terminal)
            end
          end
        end
        transitions[source]=routed;exits[source]=terminal
        if %w[JMPIF JMPNOT].include?(last['op'])
          target=jump_target(last,npc)
          routed.each do |edge|
            edge[:predicate_truth]=target==following ? nil : (edge[:destination][0]==target ? last['op']=='JMPIF' : last['op']!='JMPIF')
            edge[:domain_visible]=!rescue_match_branch?(record,last) || edge[:destination][0]==target
          end
        elsif last['op']=='JMPNIL'
          target=jump_target(last,npc)
          routed.each{|edge|edge[:predicate_nil]=target==following ? nil : edge[:destination][0]==target}
        end
        routed.each do |edge|
          next if edge[:domain_visible]==false
          dest=edge.fetch(:destination);raise Unsupported,'control destination has no instruction block' unless dest && starts.include?(dest[0])
          value=edge.fetch(:outcome);old=inputs[dest];joined=old ? algebra.join_payload(old,value) : algebra.snapshot(value)
          next if old==joined
          inputs[dest]=joined;queue<<dest unless queue.include?(dest)
        end
        steps+=1;raise Unsupported,'structured control graph convergence limit exceeded' if steps>blocks.length*1024
      end
      [*transitions.values.flatten,*exits.values.flatten].each{|e|e[:carry]=control_carry_policy(e).merge('frame_save'=>e[:frame_save],'frame_empty'=>e[:frame_empty],'value_load'=>e[:value_load],'value_clear'=>e[:value_clear]).freeze}
      control_graph_result(record,blocks,phase,inputs,transitions,exits,entry_source)
    end

    def general_route_abrupt(record,last,event,pending,frames,routed,terminal,resume:false)
      alternatives=event.kind=='RAISE' ? event.state[:origins].map{|o|event.with(state:event.state.merge(origins:Set[o]))} : [event]
      alternatives.each do |active|
        handler=case active.kind
        when 'RAISE';choice=raise_provenance_route(record,last['pc'],active.state[:origins].to_a);choice[:runtime_rescue]||choice[:ensure]
        when 'JUMP_TO';local_jump_ensure_handler(record,last['pc'],active.target)
        else;ensure_handler_for(record,last['pc'])
        end
        selector=active.kind;target=active.target
        if handler
          retained=general_retained_frames(record,frames,catch_field(handler,'target'))
          identity=control_handler_identity(record,handler)
          if catch_field(handler,'type')==0
            ambient=general_ambient(record,retained,active.state)
            caught=ambient.with(context:{frames:retained,rescue_origins:active.state[:origins].to_a})
            routed<<general_edge(catch_field(handler,'target'),caught,selector,target,consume:true,resume:resume,handler:identity,value_load:retained.last&.fetch(:id),value_clear:retained.empty?,exception_origins:active.state[:origins].to_a)
          else
            continuation=active.with(context:{frames:retained,enter:catch_field(handler,'target')})
            routed<<general_edge(catch_field(handler,'target'),continuation,selector,target,resume:resume,handler:identity)
          end
        elsif active.kind=='JUMP_TO'
          retained=general_retained_frames(record,frames,active.target);normal=general_ambient(record,retained,active.state)
          routed<<general_edge(active.target,normal,selector,target,consume:true,resume:resume,value_load:retained.last&.fetch(:id),value_clear:retained.empty?)
        else
          consumed=active.kind=='METHOD_RETURN' || (block_receiver?(record['id']) && active.kind=='BREAK_TO') || (return_enabled? && active.kind=='RETURN_TO' && !@block_function_ids.include?(record['id']) && active.target=={kind:'LexicalMethodActivation',method_irep:record['id']}) || (proc_function?(record['id']) && active.kind=='RETURN_TO' && active.target=={kind:'ProcInvocation',irep:record['id']})
          result=consumed ? active.with(kind:'NORMAL',target:nil,context:nil) : active.with(context:nil)
          terminal<<general_edge(nil,result,selector,target,consume:consumed,resume:resume)
        end
      end
    end

    def control_type_snapshot(state)
      {control_values:state.fetch(:control_values,{}).dup,control_exception_types:state[:control_exception_types]}
    end
    def control_type_join(left,right)
      a=left.fetch(:control_values,{});b=right.fetch(:control_values,{})
      {control_values:(a.keys|b.keys).to_h{|k|[k,a[k] && b[k] ? a[k].union(b[k]) : (a[k]||b[k])]},control_exception_types:left[:control_exception_types] && right[:control_exception_types] ? left[:control_exception_types].union(right[:control_exception_types]) : (left[:control_exception_types]||right[:control_exception_types])}
    end
    def general_transfer_types(record,last,input,facts,edge,phase,domain)
      values=domain[:control_values] ||= {}
      values[edge[:frame_save]]=edge[:frame_empty] ? nil : input.value_types if edge[:frame_save]
      if edge[:exception_origins]
        domain[:control_exception_types]=transfer_value_types(record,last,input,facts,edge[:source_outcome],target:edge[:source_target],phase:phase)
      end
      return values.fetch(edge[:value_load]) if edge[:value_load]
      return nil if edge[:value_clear]
      return input.value_types if edge[:frame_save] || edge[:resume] || (edge[:source_outcome]=='NORMAL' && !input.normal?)
      transfer_value_types(record,last,input,facts,edge[:source_outcome],target:edge[:source_target],phase:phase)
    end
    def general_exception_types(record,ins,input)
      scope=general_scope_at(record,ins['pc'])
      return TypeSet.new([:runtime_error]) unless input
      if general_ensure_scope?(scope)
        input.context&.dig(:enter)==scope[:id] ? (input.value_types || TypeSet.new([:nil])) : TypeSet.new([:nil])
      else
        input.state[:control_exception_types] || TypeSet.new([:runtime_error])
      end
    end
    def general_capture_route(record,last,edge,domain,value)
      values=domain[:capture_control_values] ||= {}
      values[edge[:frame_save]]=edge[:frame_empty] ? nil : value if edge[:frame_save]
      domain[:capture_exception]=value if edge[:exception_origins]
      if edge[:value_load]
        domain[:capture_pending]=values.fetch(edge[:value_load])
      elsif edge[:value_clear]
        domain[:capture_pending]=nil
      end
    end
    alias_method :capture_before_general_control, :capture_type_before
    def capture_type_before(record,ins,facts,domain,phase,last:)
      if general_control?(record) && capture_enabled? && ins['op']=='EXCEPT'
        scope=general_scope_at(record,ins['pc']);ensure_entry=general_ensure_scope?(scope)
        abrupt=@capture_solver_source && @capture_solver_source[1].context&.dig(:enter)==scope[:id]
        value=ensure_entry ? (abrupt ? domain[:capture_pending] : nil) : domain[:capture_exception]
        value ||= CellFact.new(types:TypeSet.new([:nil]),literals:[nil])
        domain[:capture_values][ins['args'][0]]=value;facts[ins['args'][0]]=[value.types,"exception:#{ins['pc']}"]
        return true
      end
      capture_before_general_control(record,ins,facts,domain,phase,last:last)
    end

    def general_control_locals(record)
      ['    (local $control_entry i32)',*general_scopes(record).select{|s|general_ensure_scope?(s)}.map{|s|"    (local $cleanup_#{s[:id]}_status i32) (local $cleanup_#{s[:id]}_value i64) (local $cleanup_#{s[:id]}_target i64)"}].join("\n")
    end
    def general_except_wat(record,ins)
      scope=general_scope_at(record,ins['pc']);a=ins['args'][0]
      return "#{set(a,'(local.get $pending_exception)')} (local.set $control_entry (i32.const 0))" unless general_ensure_scope?(scope)
      id=scope[:id]
      "(local.set $cleanup_#{id}_status (if (result i32) (i32.eq (local.get $control_entry) (i32.const #{id})) (then (local.get $pending_status)) (else (i32.const 0)))) (local.set $cleanup_#{id}_value (if (result i64) (i32.eq (local.get $control_entry) (i32.const #{id})) (then (local.get $pending_value)) (else (i64.const 0)))) (local.set $cleanup_#{id}_target (if (result i64) (i32.eq (local.get $control_entry) (i32.const #{id})) (then (local.get $pending_target)) (else (i64.const 0)))) #{set(a,"(local.get $cleanup_#{id}_value)")} (local.set $control_entry (i32.const 0))"
    end
    alias_method :handler_jump_before_general_control, :emit_handler_jump
    def emit_handler_jump(record,handler)
      return handler_jump_before_general_control(record,handler) unless general_control?(record)
      "(then (local.set $pending_exception (local.get $value)) (local.set $pending_status (local.get $status)) (local.set $pending_value (local.get $value)) (local.set $pending_target (local.get $target)) (local.set $control_entry (i32.const #{catch_field(handler,'target')})) (local.set $pc (i32.const #{catch_field(handler,'target')})) (br $dispatch))"
    end
    alias_method :method_return_before_general_control, :emit_method_return_handler
    def emit_method_return_handler(record,ins,handler,value,graph)
      code=method_return_before_general_control(record,ins,handler,value,graph)
      general_control?(record) ? "(local.set $control_entry (i32.const #{catch_field(handler,'target')})) #{code}" : code
    end
    alias_method :pending_return_before_general_control, :emit_pending_return
    def emit_pending_return(record,pc,value,target)
      code=pending_return_before_general_control(record,pc,value,target)
      handler=general_control?(record) && ensure_handler_for(record,pc)
      handler ? "(local.set $control_entry (i32.const #{catch_field(handler,'target')})) #{code}" : code
    end
    alias_method :pending_break_before_general_control, :emit_pending_break
    def emit_pending_break(record,pc,value,target)
      code=pending_break_before_general_control(record,pc,value,target)
      handler=general_control?(record) && ensure_handler_for(record,pc)
      handler ? "(local.set $control_entry (i32.const #{catch_field(handler,'target')})) #{code}" : code
    end
    def general_raise_wat(record,ins,message)
      choice=raise_provenance_route(record,ins['pc'],['guest-runtime-error-v1']);handler=choice[:runtime_rescue]||choice[:ensure]
      value="(call $new_runtime_error #{message})"
      if handler
        "(local.set $value #{value}) (local.set $status (i32.const 1)) (local.set $target (i64.const 0)) #{emit_handler_jump(record,handler).sub('(then ','').sub(/\)\z/,'')}"
      else
        emit_control_exit(record,'(i32.const 1)',value,'(i64.const 0)')
      end
    end
    def general_jump_wat(record,ins,npc)
      target=jump_target(ins,npc);handler=local_jump_ensure_handler(record,ins['pc'],target)
      return "(local.set $pc (i32.const #{target})) (br $dispatch)" unless handler
      "(local.set $pending_status (i32.const 5)) (local.set $pending_value (i64.const 0)) (local.set $pending_target (i64.const #{target})) (local.set $control_entry (i32.const #{catch_field(handler,'target')})) (local.set $pc (i32.const #{catch_field(handler,'target')})) (br $dispatch)"
    end
    def general_jump_resume_wat(record,pc)
      targets=instructions(record).filter_map do |i|
        next unless i['op']=='JMPUW'
        npc=instructions(record)[instructions(record).index(i)+1]&.fetch('pc')||record['ilen'];jump_target(i,npc)
      end.uniq
      branches=targets.filter_map do |target|
        handler=local_jump_ensure_handler(record,pc,target);next unless handler
        "(if (i64.eq (local.get $target) (i64.const #{target})) (then (local.set $control_entry (i32.const #{catch_field(handler,'target')})) (local.set $pc (i32.const #{catch_field(handler,'target')})) (br $dispatch)))"
      end
      "(if (i32.eq (local.get $status) (i32.const 5)) (then #{branches.join(' ')} (local.set $pc (i32.wrap_i64 (local.get $target))) (br $dispatch)))"
    end
    def general_resume_wat(record,ins,npc)
      scope=general_resume_scope(record,ins)
      if general_ensure_scope?(scope)
        id=scope[:id]
        setup="(local.set $status (local.get $cleanup_#{id}_status)) (local.set $value (local.get $cleanup_#{id}_value)) (local.set $target (local.get $cleanup_#{id}_target))"
      else
        # Only a proved unmatched rescue can reach this fallback.
        setup="(local.set $status (if (result i32) (i64.eqz #{get(ins['args'][0])}) (then (i32.const 0)) (else (i32.const 1)))) (local.set $value #{get(ins['args'][0])}) (local.set $target (i64.const 0))"
      end
      origins=guest_exception_provenance_classes.keys+['opaque-host-error-v1']
      raises=origins.filter_map do |origin|
        choice=raise_provenance_route(record,ins['pc'],[origin]);handler=choice[:runtime_rescue]||choice[:ensure];next unless handler
        name=guest_exception_provenance_classes[origin]
        next if name && !@snapshot.fetch('classes').key?(name)
        condition=name ? "(i32.and (i32.eq (i32.load (i32.wrap_i64 (local.get $value))) (i32.const 7)) (i32.eq (i32.load offset=8 (i32.wrap_i64 (local.get $value))) (i32.const #{@snapshot.fetch('classes').fetch(name).fetch('id')})))" : '(i32.eq (i32.load (i32.wrap_i64 (local.get $value))) (i32.const 6))'
        "(if #{condition} #{emit_handler_jump(record,handler)})"
      end
      handler=ensure_handler_for(record,ins['pc'])
      abrupt=handler ? "(local.set $pending_status (local.get $status)) (local.set $pending_value (local.get $value)) (local.set $pending_target (local.get $target)) (local.set $control_entry (i32.const #{catch_field(handler,'target')})) (local.set $pc (i32.const #{catch_field(handler,'target')})) (br $dispatch)" : "(if (i32.eq (local.get $status) (i32.const 6)) (then #{emit_control_exit(record,'(i32.const 0)','(local.get $value)','(i64.const 0)')})) #{emit_control_exit(record,'(local.get $status)','(local.get $value)','(local.get $target)')}"
      "#{setup} (if (i32.eq (local.get $status) (i32.const 0)) (then (local.set $pc (i32.const #{npc})) (br $dispatch))) #{general_jump_resume_wat(record,ins['pc'])} (if (i32.eq (local.get $status) (i32.const 1)) (then #{raises.join(' ')} #{emit_control_exit(record,'(local.get $status)','(local.get $value)','(local.get $target)')})) #{abrupt}"
    end
  end
end
