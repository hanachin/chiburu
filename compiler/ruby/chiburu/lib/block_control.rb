# frozen_string_literal: true
# Static literal blocks share the existing method emitter. Runtime invocation
# identity is independent of the static code graph, including nested accepts.
module ChiburuPrototype
  class WatGenerator
    alias_method :prepare_single_literal_block!, :prepare_block_activation!
    alias_method :emit_method_without_block_context, :method_wat
    alias_method :validate_single_block_outcomes!, :block_control_outcomes!
    alias_method :validate_handlers_without_block_unwind!, :validate_rescue_handlers!
    alias_method :normal_without_static_control!, :normal_outcome_if_present!

    def prepare_block_activation!(sites: nil, profile_only: false)
      sites ||= @ireps.flat_map{|record|instructions(record).filter_map{|ins|[record,ins] if ins['op']=='BLOCK'}}
      return prepare_single_literal_block! if sites.empty?
      legacy_block = sites.one? && @ireps.fetch(sites.first[0].fetch('children').fetch(sites.first[1]['args'][1]))
      # Representation selection is decided before analysis/emission. Preserve
      # Gate33's String-only block representation only for its String producer
      # shape; typed constants/arithmetic use the general backend directly.
      legacy_shape = legacy_block && instructions(legacy_block).all?{|ins|%w[ENTER NOP DEBUG MOVE STRING ADD JMP JMPIF JMPNOT RETURN].include?(ins['op'])}
      if !profile_only && legacy_shape && !@ireps.any?{|r|instructions(r).any?{|i|i['op']=='BREAK'}}
        begin
          return prepare_single_literal_block!
        rescue Unsupported
          # Existing admitted Gate33 programs retain their representation.
          # Other static blocks use the complete control backend; the old
          # profile's historical rejection is not a new capability boundary.
          @block_activation=nil;@block_method_ids={};@block_function_ids=Set.new
        end
      end
      @block_profiles=sites.map do |caller,create|
        register,child=create.fetch('args');block_id=caller.fetch('children').fetch(child)
        send=instructions(caller)[instructions(caller).index(create)+1]
        unless send && send['op']=='SSENDB' && send['args'][2]==0 && send['args'][0]+1==register
          raise Unsupported,"IREP #{caller['id']} PC #{create['pc']} BLOCK: requires direct static block acceptance"
        end
        callee_name="App##{symbol(caller,send['args'][1])}";callee_id=@methods[callee_name]
        raise Unsupported,"IREP #{caller['id']} PC #{send['pc']} SSENDB: unknown block receiver" unless callee_id
        callee=@ireps.fetch(callee_id);block=@ireps.fetch(block_id)
        unless exact_positional_arity?(callee,0) && (exact_positional_arity?(block,1) || (profile_only && exact_positional_arity?(block,0)))
          raise Unsupported,"IREP #{block_id} PC 0: existing block positional signature requires 1/0 arguments"
        end
        yields=instructions(callee).select{|ins|ins['op']=='BLKCALL'}
        raise Unsupported,"IREP #{callee_id} PC 0: static block receiver does not yield" if yields.empty?
        instructions(callee).select{|ins|ins['op']=='BLKPUSH'}.each do |push|
          call=instructions(callee)[instructions(callee).index(push)+1]
          unless push['args'][1]==0 && call && call['op']=='BLKCALL' && (call['args']==[push['args'][0],1] || (profile_only && call['args']==[push['args'][0],0]))
            raise Unsupported,"IREP #{callee_id} PC #{push['pc']}: unsupported block forwarding/signature"
          end
        end
        {'caller'=>@methods.key(caller['id'])&.sub('App#','App_') || "App_block_#{caller['id']}",
          'callee'=>callee_name.sub('App#','App_'),'caller_irep'=>caller['id'],'callee_irep'=>callee_id,
          'block_irep'=>block_id,'block_register'=>register,'create_pc'=>create['pc'],'send_pc'=>send['pc'],
          'yield_pcs'=>yields.map{|i|i['pc']},'break_capability'=>true,'block_has_normal'=>instructions(block).any?{|i|i['op']=='RETURN'}}
      end
      @block_activation=@block_profiles.first
      @block_function_ids=@block_profiles.map{|p|p['block_irep']}.to_set
      if @block_function_ids.length!=@block_profiles.length
        raise Unsupported,"IREP #{@block_profiles.first['block_irep']} PC 0: ambiguous literal code owner"
      end
      @block_method_ids=@block_profiles.to_h{|p|[p['callee'],p['block_irep']]}
      if profile_only
        @block_profiles.each{|profile|validate_static_literal_uses!(profile)}
        return
      end
      participating=@block_profiles.flat_map{|p|p.values_at('caller_irep','callee_irep','block_irep')}.to_set
      participating.each do |id|
        record=@ireps.fetch(id)
        children=@block_profiles.select{|p|p['caller_irep']==id}.map{|p|p['block_irep']}
        unless record['children'].sort==children.sort
          raise Unsupported,"IREP #{id} PC 0: unsupported/ambiguous literal child metadata"
        end
        unless exact_positional_arity?(record,method_arity(record))
          raise Unsupported,"IREP #{id} PC 0 ENTER: static calls require exact positional signature"
        end
        supported=%w[ENTER NOP DEBUG MOVE BLOCK SSENDB BLKPUSH BLKCALL LOADSELF LOADNIL LOADTRUE LOADFALSE LOADI__1 LOADI_0 LOADI_1 LOADI_2 LOADI_3 LOADI_4 LOADI_5 LOADI_6 LOADI_7 LOADI8 LOADINEG LOADI16 LOADI32 STRING GETIV SETIV GETIDX GETIDX0 SETIDX ADD STRCAT ADDILV ADDI EQ LT GETCONST EXCEPT RESCUE RAISEIF ARRAY ARRAY2 HASH JMP JMPUW JMPNOT JMPIF RETURN RETURN_BLK BREAK RETSELF RETNIL SEND SEND0 SSEND SSEND0]
        supported+=%w[GETUPVAR SETUPVAR] if capture_enabled?
        unsupported=instructions(record).find{|i|!supported.include?(i['op'])}
        raise Unsupported,"IREP #{id} PC #{unsupported['pc']} #{unsupported['op']}: unknown raw block-control producer" if unsupported
        bad=instructions(record).find{|i|%w[SENDB LAMBDA METHOD].include?(i['op']) || (!capture_enabled? && %w[GETUPVAR SETUPVAR].include?(i['op']))}
        raise Unsupported,"IREP #{id} PC #{bad['pc']} #{bad['op']}: requires unsupported captured/dynamic closure semantics" if bad
        validate_rescue_handlers!(record,id)
        instructions(record).each do |ins|
          if %w[SSEND SSEND0].include?(ins['op']) && @block_method_ids.key?("App_#{symbol(record,ins['args'][1])}")
            raise Unsupported,"IREP #{id} PC #{ins['pc']}: yielding receiver requires a literal block at every callsite"
          end
        end
      end
      @block_profiles.each{|profile|validate_static_literal_uses!(profile)}
      bind_lexical_return_profiles! if return_enabled?
      collect_static_block_arguments
      # Code graph recursion is separate from nested, acyclic invocations.
      static_block_order
    end

    def profile_for(id)
      return @block_activation unless @block_profiles
      @block_profiles.find{|p|p['block_irep']==id} || @block_profiles.find{|p|p['callee_irep']==id} || @block_profiles.find{|p|p['caller_irep']==id}
    end
    def validate_static_literal_uses!(profile)
      record=@ireps.fetch(profile['caller_irep']);register=profile['block_register'];stale=false
      instructions(record).each do |ins|
        op=ins['op'];a,b,c=ins['args']
        if ins['pc']==profile['create_pc'];stale=true;next;end
        next if ins['pc']==profile['send_pc']
        reads=case op
          when 'MOVE' then [b]
          when 'SETIV','RETURN','BREAK','JMPIF','JMPNOT' then [a]
          when 'ADD','STRCAT','EQ','LT','GETIDX' then [a,a+1]
          when 'SETIDX' then [a,a+1,a+2]
          when 'ARRAY' then (a...(a+b)).to_a
          when 'ARRAY2' then (b...(b+c)).to_a
          when 'HASH' then (a...(a+b*2)).to_a
          when 'SEND','SSEND','SSENDB','SENDB' then (a..(a+c+(op.end_with?('B') ? 1 : 0))).to_a
          when 'SEND0','SSEND0' then [a]
          else [] end
        if stale && reads.include?(register)
          raise Unsupported,"IREP #{record['id']} PC #{ins['pc']} #{op}: literal token escape/alias after acceptance"
        end
        stale=false if a==register && !%w[ENTER NOP DEBUG SETIV SETIDX JMP JMPIF JMPNOT RETURN BREAK].include?(op)
      end
    end
    def collect_static_block_arguments
      changed=true
      while changed
        changed=false
        (@methods.values | @block_function_ids.to_a).each do |id|
          record=@ireps.fetch(id);name=@methods.key(id)&.sub('App#','App_') || "App_block_#{id}"
          instructions(record).each do |ins|
            next unless ins['op']=='SSEND' && (1..2).cover?(ins['args'][2])
            target="App_#{symbol(record,ins['args'][1])}";next unless @methods.key?(target.sub('App_','App#'))
            actuals=(1..ins['args'][2]).map do |index|
              register=ins['args'][0]+index;definition,=trace_move_def(instructions(record),register,ins['pc'])
              if definition && definition['op']=='GETIV'
                saved_kind(@app['ivars'].fetch(symbol(record,definition['args'][1])))
              elsif definition && definition['op']=='STRING' then :string
              elsif definition && definition['op'].start_with?('LOADI') then :integer
              elsif definition && %w[LOADTRUE LOADFALSE].include?(definition['op']) then :bool
              elsif definition && definition['op']=='LOADNIL' then :nil
              elsif !definition && (1..method_arity(record)).cover?(register)
                @heap_param_types[name]&.[](register-1) || @method_param_types[name]&.atoms&.first
              end
            end
            if actuals.all?{|kind|kind && (saved_array_kind?(kind)||saved_hash_kind?(kind))}
              old=@heap_param_types[target];joined=actuals.each_with_index.map{|kind,index|old && old[index] ? join_saved_candidate_kinds([old[index],kind]) : kind}
              if old!=joined;@heap_param_types[target]=joined;changed=true;end
            elsif actuals.length==1 && actuals.first && !saved_array_kind?(actuals.first) && !saved_hash_kind?(actuals.first)
              old=@method_param_types[target];actual=TypeSet.new([actuals.first]);joined=old ? old.union(actual) : actual
              if old!=joined;@method_param_types[target]=joined;changed=true;end
            end
          end
        end
      end
    end
    def record_control_ivar_entry(target,state,caller,pc)
      return unless @block_profiles
      @control_ivar_candidates||={};@control_ivar_entries||={}
      actual=@slots.each_with_index.to_h do |slot,index|
        fact=state[-index-1]
        [slot,fact ? fact.first : TypeSet.new([saved_kind(@app['ivars'][slot])])]
      end
      @control_ivar_candidates[[target,caller,pc]]=actual
      candidates=@control_ivar_candidates.select{|(name,_caller,_pc),_|name==target}.values
      joined=@slots.to_h{|slot|[slot,candidates.map{|facts|facts.fetch(slot)}.reduce{|a,b|a.union(b)}]}
      if @control_ivar_entries[target]!=joined
        @control_ivar_entries[target]=joined;@heap_entry_changed=true
      end
    end
    def site_profile(id,pc)
      @block_profiles&.find{|p|p['caller_irep']==id && [p['create_pc'],p['send_pc']].include?(pc)} || @block_activation
    end
    def block_receiver?(id) = @block_profiles ? @block_profiles.any?{|p|p['callee_irep']==id} : @block_activation && @block_activation['callee_irep']==id
    def break_block?(record) = break_profile? && @block_function_ids.include?(record['id'])
    def accepted_break_call?(record,ins) = break_profile? && block_receiver?(record['id']) && ins && ins['op']=='BLKCALL'
    def block_call_has_normal?
      profiles=@block_profiles ? @block_profiles.select{|p|p['callee_irep']==@block_activation['callee_irep']} : [@block_activation]
      profiles.any? do |profile|
        summary=@method_summaries["App_block_#{profile['block_irep']}"]
        summary ? summary.fetch('exits').key?('NORMAL') : profile['block_has_normal']
      end
    end
    def method_wat(name,id)
      old=@block_activation;@block_activation=profile_for(id) || old
      wat=emit_method_without_block_context(name,id)
      finalize_block_control_summary(name,@ireps.fetch(id)) if @block_profiles && @block_function_ids.include?(id)
      finalize_control_method_summary(name,@ireps.fetch(id)) if @block_profiles && !@block_function_ids.include?(id)
      wat
    ensure
      @block_activation=old
    end
    def block_control_outcomes!(summary,irep:,pc:)
      old=@block_activation
      @block_activation=profile_for(summary.dig('block_control_profile','block_irep')) if @block_profiles && summary.is_a?(Hash) && summary['block_control_profile']
      return validate_single_block_outcomes!(summary,irep:irep,pc:pc) unless @block_profiles
      prefix="IREP #{irep} PC #{pc}"
      expected={'version'=>'static-literal-block-control-v2','block_irep'=>@block_activation['block_irep'],'caller_irep'=>@block_activation['caller_irep'],'callee_irep'=>@block_activation['callee_irep']}
      unless [expected['block_irep'],expected['callee_irep']].include?(irep)
        raise Unsupported,"#{prefix}: block control proof belongs to another producer/receiver"
      end
      unless summary.is_a?(Hash) && summary['outcome_schema_version']==OUTCOME_SCHEMA_VERSION && summary['block_control_profile']==expected && summary['exits'].is_a?(Hash)
        raise Unsupported,"#{prefix}: missing/mismatched static block control profile"
      end
      record=@ireps.fetch(expected['block_irep']);flow=reachable_outcome_blocks(record,blocks_for(record,split_returns:true),instructions(record));exits=summary['exits']
      actual=flow['exit_states'].map{|s|s['outcome']}.uniq
      raise Unsupported,"#{prefix}: block exits disagree with reached control states" unless actual.sort==exits.keys.sort
      exits.each do |kind,payload|
        raise Unsupported,"#{prefix}: malformed #{kind} block payload" unless payload.is_a?(Hash)
        if kind=='NORMAL'
          normal_outcome!(summary.merge('exits'=>{'NORMAL'=>payload}),irep:irep,pc:pc)
          raise Unsupported,"#{prefix}: NORMAL value TypeSet disagrees with producer" unless payload['return_type']==control_value_type(record,flow,'NORMAL')
        elsif kind=='RAISE'
          raise_outcome!(summary.merge('exits'=>{'RAISE'=>payload}),irep:irep,pc:pc)
        elsif kind=='BREAK_TO'
          binding={'kind'=>'BlockAcceptance','caller_irep'=>expected['caller_irep'],'callee_irep'=>expected['callee_irep'],'block_irep'=>expected['block_irep']}
          source=flow['exit_states'].select{|s|s['outcome']=='BREAK_TO'}.flat_map{|s|s['origins']}.uniq.sort
          unless payload['version']=='block-acceptance-break-v2' && payload['target_binding']==binding && payload['source_pcs']==source
            raise Unsupported,"#{prefix}: invalid BREAK_TO source/acceptance proof"
          end
          types=payload['value_type']
          unless types.is_a?(String) && !types.empty? && (types.split('|') & %w[unknown bottom self block builtin_integer_class]).empty?
            raise Unsupported,"#{prefix}: unproven BREAK_TO payload TypeSet"
          end
          raise Unsupported,"#{prefix}: BREAK_TO value TypeSet disagrees with producer" unless types==control_value_type(record,flow,'BREAK_TO')
          heap=@method_ir.fetch("App_block_#{record['id']}").fetch('abstract_heap_analysis')
          unless payload['heap_effects']==heap.fetch('break_flat_effects') && payload['heap_transformers']==[]
            raise Unsupported,"#{prefix}: BREAK_TO heap payload disagrees with exit producer"
          end
        else raise Unsupported,"#{prefix}: unsupported block outcome #{kind}"
        end
        expected_effects=control_outcome_effects(record,@method_ir.fetch("App_block_#{record['id']}").fetch('operations'),flow,kind)
        raise Unsupported,"#{prefix}: #{kind} effects disagree with reached producer/control operations" unless payload['effects']==expected_effects
        expected_ivars=control_ivar_facts(record,@method_ir.fetch("App_block_#{record['id']}").fetch('operations'),flow,kind)
        raise Unsupported,"#{prefix}: #{kind} ivar facts disagree with control producer" unless payload['ivar_facts']==expected_ivars
      end
      if !exits.key?('NORMAL') && (summary['normal_absent_reason']!='proven-block-control-unreachable' || summary['normal_absence_proof']!=block_absence_proof(flow) || summary['return_type']!='bottom')
        raise Unsupported,"#{prefix}: false/unknown block NORMAL absence proof"
      end
      exits
    ensure
      @block_activation=old
    end
    def yield_outcomes!(record,pc:)
      profiles=yield_profiles_for(record)
      payloads=profiles.map{|p|block_control_outcomes!(yield_summary_for(p,record,pc),irep:record['id'],pc:pc)}
      %w[NORMAL BREAK_TO RAISE].to_h do |kind|
        values=payloads.filter_map{|exits|exits[kind]};next [kind,nil] if values.empty?
        if kind=='RAISE'
          provenances=values.flat_map{|v|v.fetch('provenances')}.uniq.sort
          next [kind,values.first.merge('provenances'=>provenances,'effects'=>block_outcome_effects(values.each_with_index.to_h{|v,index|[index,v]}))]
        end
        key=kind=='NORMAL' ? 'return_type' : 'value_type'
        types=values.map{|v|TypeSet.new(v.fetch(key).split('|'))}.reduce{|a,b|a.union(b)}
        effect=block_outcome_effects(values.each_with_index.to_h{|v,index|[index,v]})
        ivars=@slots.to_h do |slot|
          facts=values.filter_map{|payload|payload['ivar_facts'][slot] && TypeSet.new(payload['ivar_facts'][slot].split('|'))}
          [slot,facts.reduce{|a,b|a.union(b)}&.to_s]
        end.compact
        [kind,values.first.merge(key=>types.to_s,'effects'=>effect,'ivar_facts'=>ivars)]
      end.compact
    end
    def static_block_order
      records=@methods.reject{|name,_|name=='App#initialize'}.values | @block_function_ids.to_a
      result=[];state={};visit=nil
      visit=lambda do |id|
        raise Unsupported,"IREP #{id} PC 0: recursive static block/call graph" if state[id]==:visiting
        return if state[id]==:done
        state[id]=:visiting;record=@ireps.fetch(id)
        instructions(record).each do |ins|
          if ins['op']=='BLOCK'
            visit.call(record['children'].fetch(ins['args'][1]))
          elsif %w[SSEND SSEND0 SSENDB].include?(ins['op'])
            target=@methods["App##{symbol(record,ins['args'][1])}"];visit.call(target) if target && records.include?(target)
          elsif ins['op']=='BLKCALL'
            @block_profiles.select{|p|p['callee_irep']==id}.each{|p|visit.call(p['block_irep'])}
          end
        end
        state[id]=:done;result<<id
      end
      records.each{|id|visit.call(id)};result
    end
    def emit_literal_functions
      return [] unless @block_activation || @block_profiles
      return [method_wat("App_block_#{@block_activation['block_irep']}",@block_activation['block_irep'])] unless @block_profiles
      funcs=[]
      static_block_order.each do |id|
        name=@block_function_ids.include?(id) ? "App_block_#{id}" : @methods.key(id).sub('App#','App_')
        wat=method_wat(name,id);funcs<<wat if @block_function_ids.include?(id)
      end
      funcs
    end
    def literal_dispatch_functions
      @block_profiles.map{|p|p['callee_irep']}.uniq.map do |id|
        cases=@block_profiles.select{|p|p['callee_irep']==id}.map do |profile|
          "(if (i32.eq (global.get $block_code) (i32.const #{profile['block_irep']})) (then (return (call $App_block_#{profile['block_irep']} (local.get $ctx) (local.get $self) (local.get $args) (local.get $argc) (local.get $kwargs) (local.get $block) (local.get $caller_token)))))"
        end
        "(func $dispatch_literal_#{id} (param $ctx i32) (param $self i64) (param $args i32) (param $argc i32) (param $kwargs i64) (param $block i64) (param $caller_token i64) (result i32 i64 i64) #{cases.join(' ')} unreachable)"
      end
    end
    def general_block_runtime_wat
      fields=[['live_block_token','i64'],['block_lexical_self','i64'],['accepted_block_token','i64'],
        ['block_active_count','i32'],['block_active_token','i64'],['block_parent_token','i64'],
        ['break_acceptance_token','i64'],['break_acceptance_kind','i32'],['break_acceptance_closure','i64'],
        ['break_acceptance_owner','i64'],['break_owner_token','i64'],['break_owner_kind','i32'],['block_code','i32']]
      fields << ['block_return_owner','i64'] if return_enabled?
      stores=fields.each_with_index.map{|(name,type),index|"(#{type}.store offset=#{index*8} (local.get $frame) (global.get $#{name})) (global.set $#{name} (#{type}.const 0))"}
      restores=fields.each_with_index.map{|(name,type),index|"(global.set $#{name} (#{type}.load offset=#{index*8} (local.get $frame)))"}
      "(global $block_code (mut i32) (i32.const 0))\n"+
        "(func $save_block_context (result i32) (local $frame i32) (local.set $frame (call $alloc (i32.const #{fields.length*8}))) #{stores.join(' ')} (local.get $frame))\n"+
        "(func $restore_block_context (param $frame i32) (if (i64.ne (global.get $live_block_token) (i64.const 0)) (then unreachable)) #{restores.join(' ')})\n"+activation_record_runtime_wat
    end
    def activation_record_runtime_wat
      <<~WAT
        (global $activation_records (export "_gate34_token_records") (mut i32) (i32.const 0))
        (global $activation_record_count (export "_gate34_token_record_count") (mut i32) (i32.const 0))
        (func $record_activation (param $id i64) (param $kind i32) (param $parent i64) (param $owner i64) (param $code i32) (param $self i64) (local $p i32)
          (if (i64.eqz (local.get $id)) (then unreachable))
          (local.set $p (call $alloc (i32.const #{activation_record_bytes})))
          (i64.store (local.get $p) (local.get $id)) (i32.store offset=8 (local.get $p) (local.get $kind)) (i32.store offset=12 (local.get $p) (i32.const 1))
          (i64.store offset=16 (local.get $p) (local.get $parent)) (i64.store offset=24 (local.get $p) (local.get $owner))
          (i32.store offset=32 (local.get $p) (local.get $code)) (i64.store offset=40 (local.get $p) (local.get $self))
          (i32.store offset=48 (local.get $p) (global.get $activation_records))
          #{return_enabled? ? "(i32.store offset=52 (local.get $p) (i32.const 0)) (i64.store offset=56 (local.get $p) (i64.const 0))" : ""}
          (global.set $activation_records (local.get $p)) (global.set $activation_record_count (i32.add (global.get $activation_record_count) (i32.const 1))))
        (func $find_activation (param $id i64) (result i32) (local $p i32)
          (if (i64.eqz (local.get $id)) (then unreachable)) (local.set $p (global.get $activation_records))
          (loop $search
            (if (i32.eqz (local.get $p)) (then unreachable))
            (if (i64.eq (i64.load (local.get $p)) (local.get $id)) (then (return (local.get $p))))
            (local.set $p (i32.load offset=48 (local.get $p))) (br $search)) unreachable)
        (func $retire_activation (param $id i64) (local $p i32)
          (local.set $p (call $find_activation (local.get $id)))
          (if (i32.ne (i32.load offset=12 (local.get $p)) (i32.const 1)) (then unreachable))
          (i32.store offset=12 (local.get $p) (i32.const 0)))
        (func $bind_acceptance_owner (param $id i64) (param $owner i64) (local $p i32)
          (local.set $p (call $find_activation (local.get $id)))
          (if (i32.or (i32.ne (i32.load offset=8 (local.get $p)) (i32.const 2)) (i32.ne (i32.load offset=12 (local.get $p)) (i32.const 1))) (then unreachable))
          (if (i64.ne (i64.load offset=24 (local.get $p)) (i64.const 0)) (then unreachable))
          (i64.store offset=24 (local.get $p) (local.get $owner)))
        (func $validate_activation_record (export "_gate34_token_record_probe") (param $id i64) (param $kind i32) (param $parent i64) (param $owner i64) (param $code i32) (local $p i32)
          (local.set $p (call $find_activation (local.get $id)))
          (if (i32.ne (i32.load offset=12 (local.get $p)) (i32.const 1)) (then unreachable))
          (if (i32.ne (i32.load offset=8 (local.get $p)) (local.get $kind)) (then unreachable))
          (if (i64.ne (i64.load offset=16 (local.get $p)) (local.get $parent)) (then unreachable))
          (if (i64.ne (i64.load offset=24 (local.get $p)) (local.get $owner)) (then unreachable))
          (if (i32.ne (i32.load offset=32 (local.get $p)) (local.get $code)) (then unreachable)))
        (func $validate_closure_record (param $id i64) (param $self i64) (param $code i32) (local $p i32)
          (local.set $p (call $find_activation (local.get $id)))
          (if (i32.ne (i32.load offset=12 (local.get $p)) (i32.const 1)) (then unreachable))
          (if (i32.ne (i32.load offset=8 (local.get $p)) (i32.const 3)) (then unreachable))
          (if (i64.ne (i64.load offset=40 (local.get $p)) (local.get $self)) (then unreachable))
          (if (i32.ne (i32.load offset=32 (local.get $p)) (local.get $code)) (then unreachable)))
      WAT
    end
    def block_absence_proof(flow)
      {'kind'=>'block-pending-control-worklist-v2','normal_return_reachable'=>false,
        'reachable_states'=>flow.fetch('reachable_states'),'control_exit_states'=>flow.fetch('exit_states')}
    end
    def control_value_type(record,flow,kind)
      analysis=analyze_union(record,flow['blocks'],param_type:TypeSet.new([:string]),force:true,return_types:@type_return_types,include_ensure:true,allow_cyclic:true)
      values=analysis.fetch(:exit_values).select{|exit|exit.fetch(:outcome).kind==kind}
      types=values.map do |exit|
        value=exit.fetch(:outcome).value_types
        raise Unsupported,"IREP #{record['id']} PC #{exit[:pc]}: control value producer unavailable" unless value
        value
      end.reduce{|left,right|left.union(right)}
      raise Unsupported,"IREP #{record['id']}: absent #{kind} control value" unless types
      types.to_s
    end
    def finalize_control_method_summary(name,record)
      ir=@method_ir.fetch(name);summary=@method_summaries.fetch(name)
      flow=reachable_outcome_blocks(record,blocks_for(record,split_returns:true),instructions(record))
      summary['exits'].each do |kind,payload|
        payload['effects']=control_outcome_effects(record,ir['operations'],flow,kind)
        payload['ivar_facts']=control_ivar_facts(record,ir['operations'],flow,kind)
      end
      if (normal=summary['exits']['NORMAL'])
        summary['normal_exit_ivar_facts']=normal['ivar_facts'];ir['mutation_summary']['normal_exit_ivar_facts']=normal['ivar_facts']
      else
        summary['method_control_profile']={'version'=>'static-method-control-v2','irep_id'=>record['id']}
        summary['normal_absence_proof']=block_absence_proof(flow).merge('kind'=>'method-pending-control-worklist-v2')
        summary['normal_absent_reason']='proven-method-control-unreachable'
        ir['outcome_summary']['normal_absence_proof']=summary['normal_absence_proof'];ir['outcome_summary']['normal_absent_reason']=summary['normal_absent_reason']
        ir['outcome_summary']['method_control_profile']=summary['method_control_profile']
      end
      ir['control_flow']={'states'=>flow['reachable_states'],'exits'=>flow['exit_states'],
        'transfers'=>flow['control_transfers'].flat_map{|source,transfers|transfers.map{|transfer|transfer.merge('source'=>source)}}}
    end
    def normal_outcome_if_present!(summary,irep: nil,pc: nil)
      return normal_without_static_control!(summary,irep:irep,pc:pc) unless @block_profiles && summary.is_a?(Hash) && summary['method_control_profile']
      return normal_outcome!(summary,irep:irep,pc:pc) if summary.dig('exits','NORMAL')
      id=summary.dig('method_control_profile','irep_id');record=id.is_a?(Integer) && @ireps[id]
      prefix="IREP #{irep} PC #{pc}"
      unless record && summary['method_control_profile']=={'version'=>'static-method-control-v2','irep_id'=>id} && summary['normal_absent_reason']=='proven-method-control-unreachable'
        raise Unsupported,"#{prefix}: malformed method control absence profile"
      end
      flow=reachable_outcome_blocks(record,blocks_for(record,split_returns:true),instructions(record))
      unless !flow['normal_return_reachable'] && flow['raise_exit_reachable'] && summary['normal_absence_proof']==block_absence_proof(flow).merge('kind'=>'method-pending-control-worklist-v2')
        raise Unsupported,"#{prefix}: false/unknown method NORMAL absence"
      end
      raise_outcome!(summary,irep:irep,pc:pc)
      nil
    end
    def normalize_control_effects(effects)
      return nil if effects.nil?
      {'reads'=>Array(effects['reads']||effects[:reads]),'writes'=>Array(effects['writes']||effects[:writes]),
        'allocs'=>Array(effects['allocs']||effects[:allocs]),'ruby_raises'=>Array(effects['ruby_raises']||effects[:ruby_raises]||effects['raises']),
        'traps'=>Array(effects['traps']||effects[:traps]),'suspend'=>!!(effects['suspend']||effects[:suspend]||effects['may_suspend']),
        'control'=>Array(effects['control']||effects[:control]||effects['control_exits'])}.transform_keys(&:to_sym)
    end
    def control_effect_algebra
      @control_effect_algebra ||= OutcomeAlgebra.new(
        copy_state: ->(state){state.transform_values{|value|value.is_a?(Array) ? value.dup : value}},
        join_state: ->(left,right){Components.merge_effects([left,right])},
        join_values: ->(left,right){left.nil? || right.nil? ? nil : left.union(right)},
        join_effects: ->(left,right){left.nil? || right.nil? ? nil : Components.merge_effects([left,right])})
    end
    def control_outcome_effects(record,operations,flow,kind,target: nil)
      algebra=control_effect_algebra;blocks=flow.fetch('blocks').to_h{|start,list,_|[start,list]};by_pc=operations.to_h{|operation|[operation['pc'],operation]}
      zero=Components.merge_effects([]);entry=flow.fetch('entry_source')
      inputs={entry=>flow.fetch('outcome_inputs').fetch(entry).with(state: zero,effects: zero)};outputs={};queue=[entry];updates=0
      until queue.empty?
        source=queue.shift;input=algebra.snapshot(inputs.fetch(source));list=blocks.fetch(source[0]);state=input.state
        list.each do |ins|
          operation=by_pc[ins['pc']];next unless operation
          local=normalize_control_effects(operation['effects']);state=Components.merge_effects([state,local].compact)
          next if ins==list.last
          payloads=selected_control_payloads(record,ins,'NORMAL')
          calls=payloads.empty? ? [normalize_control_effects(operation['callee_effects'])].compact : payloads.map{|payload|normalize_control_effects(payload.fetch('effects'))}
          state=Components.merge_effects([state,*calls])
        end
        body=input.with(state: state,effects: state);outputs[source]=body
        flow.fetch('outcome_transitions').fetch(source,[]).reject{|edge|edge[:domain_visible]==false}.group_by{|edge|edge[:destination][0]}.each do |_pc,edges|
          alternatives=edges.map do |edge|
            ->(snapshot) do
              payloads=selected_control_payloads(record,list.last,edge.fetch(:source_outcome),target: edge[:source_target])
              operation=by_pc[list.last['pc']]
              calls=payloads.empty? ? [normalize_control_effects(operation && operation['callee_effects'])].compact : payloads.map{|payload|normalize_control_effects(payload.fetch('effects'))}
              merged=Components.merge_effects([snapshot.state,*calls])
              algebra.singleton(edge.fetch(:outcome).with(state: merged,effects: merged))
            end
          end
          algebra.branch(body,alternatives).each do |outcome|
            destination=[edges.first[:destination][0],outcome.key];old=inputs[destination]
            merged=old ? algebra.join_payload(old,outcome) : algebra.snapshot(outcome)
            next if old==merged
            inputs[destination]=merged;queue<<destination unless queue.include?(destination)
          end
        end
        updates+=1;raise Unsupported,"IREP #{record['id']} PC #{source[0]}: control effect worklist limit" if updates>blocks.length*128
      end
      results=flow.fetch('outcome_exits').flat_map do |source,exits|
        exits.filter_map do |exit|
          next unless outputs.key?(source) && exit.fetch(:outcome).kind==kind && (kind!='RETURN_TO' || exit.fetch(:outcome).target==target)
          state=outputs.fetch(source).state;last=blocks.fetch(source[0]).last
          payloads=selected_control_payloads(record,last,exit.fetch(:source_outcome),target: exit[:source_target])
          operation=by_pc[last['pc']]
          calls=payloads.empty? ? [normalize_control_effects(operation && operation['callee_effects'])].compact : payloads.map{|payload|normalize_control_effects(payload.fetch('effects'))}
          Components.merge_effects([state,*calls])
        end
      end
      Components.merge_effects(results).transform_keys(&:to_s).merge('control'=>[kind])
    end
    def finalize_block_control_summary(name,record)
      summary=@method_summaries.fetch(name);ir=@method_ir.fetch(name)
      flow=reachable_outcome_blocks(record,blocks_for(record,split_returns:true),instructions(record))
      exits=summary['exits'];actual=flow['exit_states'].map{|s|s['outcome']}.uniq
      exits.delete_if{|kind,_|!actual.include?(kind)}
      if actual.include?('BREAK_TO')
        pcs=flow['exit_states'].select{|s|s['outcome']=='BREAK_TO'}.flat_map{|s|s['origins']}.uniq.sort
        analysis=analyze_union(record,flow['blocks'],param_type:TypeSet.new([:string]),force:true,return_types:@type_return_types,include_ensure:true,allow_cyclic:true)
        types=control_value_type(record,flow,'BREAK_TO')
        exits['BREAK_TO']={'version'=>'block-acceptance-break-v2','value_type'=>types,'source_pcs'=>pcs,
          'target_binding'=>{'kind'=>'BlockAcceptance','caller_irep'=>@block_activation['caller_irep'],'callee_irep'=>@block_activation['callee_irep'],'block_irep'=>record['id']},
          'effects'=>control_outcome_effects(record,ir['operations'],flow,'BREAK_TO'),
          'heap_effects'=>ir.fetch('abstract_heap_analysis').fetch('break_flat_effects'),'heap_transformers'=>[],
          'heap_read_requirements'=>summary.fetch('abstract_heap_read_requirements')}
        ir['type_summary']['break_value_analysis']={'reachable_break_pcs'=>pcs,'value_type'=>types}
      end
      exits.each do |kind,payload|
        payload['effects']=control_outcome_effects(record,ir['operations'],flow,kind)
        payload['ivar_facts']=control_ivar_facts(record,ir['operations'],flow,kind)
      end
      summary['block_control_profile']={'version'=>'static-literal-block-control-v2','block_irep'=>record['id'],'caller_irep'=>@block_activation['caller_irep'],'callee_irep'=>@block_activation['callee_irep']}
      if exits.key?('NORMAL')
        summary.delete('normal_absence_proof');summary.delete('normal_absent_reason')
      else
        summary['normal_absent_reason']='proven-block-control-unreachable';summary['normal_absence_proof']=block_absence_proof(flow)
        summary['return_type']='bottom';ir['type_summary']['return_type']='bottom'
      end
      ir['outcome_summary']={'schema_version'=>OUTCOME_SCHEMA_VERSION,'exits'=>exits,'block_control_profile'=>summary['block_control_profile']}
      %w[normal_absent_reason normal_absence_proof].each{|key|ir['outcome_summary'][key]=summary[key] if summary[key]}
      ir['control_flow']={'states'=>flow['reachable_states'],'exits'=>flow['exit_states'],
        'transfers'=>flow['control_transfers'].flat_map{|source,transfers|transfers.map{|transfer|transfer.merge('source'=>source)}}}
    end
    def static_call_payloads(record,ins,phase: :finalized)
      names=if ins['op']=='BLKCALL'
        profiles=@block_profiles || [@block_activation].compact
        profiles.select{|profile|profile['callee_irep']==record['id']}.map{|profile|"App_block_#{profile['block_irep']}"}
      elsif ins['op']=='SSENDB'
        profile=site_profile(record['id'],ins['pc'])
        return UNCOMPUTED_SUMMARY if !profile && phase==:provisional
        raise Unsupported,"IREP #{record['id']} PC #{ins['pc']}: block argument target remains uncomputed" unless profile
        [profile['callee']]
      elsif %w[SSEND SSEND0].include?(ins['op']) && @methods.key?("App##{symbol(record,ins['args'][1])}")
        ["App_#{symbol(record,ins['args'][1])}"]
      else [] end
      missing=names.reject{|name|@method_summaries.key?(name)}
      unless missing.empty?
        return UNCOMPUTED_SUMMARY if phase==:provisional
        raise Unsupported,"IREP #{record['id']} PC #{ins['pc']}: finalized summary unavailable for #{missing.join(',')}"
      end
      names.map{|name|@method_summaries.fetch(name).fetch('exits')}
    end
    def ivar_outcome_algebra
      @ivar_outcome_algebra ||= OutcomeAlgebra.new(
        copy_state: ->(facts){facts.dup},
        join_state: ->(left,right){left.to_h{|ivar,types|[ivar,types.union(right.fetch(ivar))]}},
        join_values: ->(left,right){left.nil? || right.nil? ? nil : left.union(right)},
        join_effects: ->(left,right){left.nil? || right.nil? ? nil : Components.merge_effects([left,right])})
    end
    def control_ivar_facts(record,operations,flow,kind,target: nil)
      blocks=flow.fetch('blocks').to_h{|start,list,_|[start,list]};by_pc=operations.to_h{|op|[op['pc'],op]}
      name=@methods.key(record['id'])&.sub('App#','App_') || "App_block_#{record['id']}"
      initial=@app.fetch('ivars').transform_values{|value|TypeSet.new([saved_kind(value)])}.merge(@control_ivar_entries&.fetch(name,{}) || {})
      algebra=ivar_outcome_algebra;entry=flow.fetch('entry_source')
      inputs={entry=>flow.fetch('outcome_inputs').fetch(entry).with(state: initial)};outputs={};queue=[entry];updates=0
      until queue.empty?
        source=queue.shift;input=inputs.fetch(source);state=algebra.snapshot(input).state;list=blocks.fetch(source[0])
        list.each do |ins|
          if ins['op']=='SETIV'
            operation=by_pc.fetch(ins['pc']);state[symbol(record,ins['args'][1])]=TypeSet.new(operation.fetch('result_type').split('|'))
          elsif ins!=list.last
            apply_ivar_payloads(state,selected_control_payloads(record,ins,'NORMAL'))
          end
        end
        outputs[source]=input.with(state: state)
        # Alternatives share an input snapshot, never each other's writes.
        flow.fetch('outcome_transitions').fetch(source,[]).reject{|edge|edge[:domain_visible]==false}.group_by{|edge|edge[:destination][0]}.each do |_pc,edges|
          alternatives=edges.map do |edge|
            ->(snapshot) do
              apply_ivar_payloads(snapshot.state,selected_control_payloads(record,list.last,edge.fetch(:source_outcome),target: edge[:source_target]))
              algebra.singleton(edge.fetch(:outcome).with(state: snapshot.state))
            end
          end
          algebra.branch(outputs.fetch(source),alternatives).each do |outcome|
            destination=[edges.first[:destination][0],outcome.key];old=inputs[destination]
            merged=old ? algebra.join_payload(old,outcome) : algebra.snapshot(outcome)
            next if old==merged
            inputs[destination]=merged;queue<<destination unless queue.include?(destination)
          end
        end
        updates+=1;raise Unsupported,"IREP #{record['id']} PC #{source[0]}: control ivar worklist limit" if updates>blocks.length*128
      end
      exit_facts=flow.fetch('outcome_exits').flat_map do |source,exits|
        exits.filter_map do |exit|
          next unless outputs.key?(source) && exit.fetch(:outcome).kind==kind && (kind!='RETURN_TO' || exit.fetch(:outcome).target==target)
          state=algebra.snapshot(outputs.fetch(source)).state
          apply_ivar_payloads(state,selected_control_payloads(record,blocks.fetch(source[0]).last,exit.fetch(:source_outcome),target: exit[:source_target]))
          state
        end
      end
      initial.keys.to_h do |ivar|
        types=exit_facts.map{|state|state.fetch(ivar)}.reduce{|a,b|a.union(b)}
        [ivar,types&.to_s]
      end.compact
    end
    def apply_ivar_payloads(state,payloads)
      return if payloads.empty?
      state.keys.each do |ivar|
        values=payloads.map{|payload|payload['ivar_facts']&.key?(ivar) ? TypeSet.new(payload['ivar_facts'][ivar].split('|')) : state.fetch(ivar)}
        state[ivar]=values.reduce{|a,b|a.union(b)}
      end
    end
    def apply_control_heap_payloads(state,symbolic,payloads,pc)
      return if payloads.empty?
      keys=payloads.flat_map{|p|Array(p['heap_effects']).flat_map{|effect|effect.fetch('locations').map{|loc|[loc['kind'],loc['object_id'],loc['selector']]}}}.uniq
      keys.each do |key|
        old=state.fetch(key);new_values=payloads.map do |payload|
          effects=Array(payload['heap_effects']).select{|effect|effect['locations'].any?{|loc|[loc['kind'],loc['object_id'],loc['selector']]==key}}
          effects.reduce(old) do |current,effect|
            if @app_instance_profile && !effect.key?('assigned_points_to')
              atoms=effect.fetch('assigned_type').split('|')
              unless (atoms-%w[integer bool nil string]).empty?
                raise Unsupported,'control heap reference effect has no explicit points_to proof'
              end
            end
            points=effect.fetch('assigned_points_to') { effect['assigned_type']=='string' ? ['dynamic:string'] : [] }
            incoming=HeapFact.new(type:effect.fetch('assigned_type'),literals:effect.fetch('assigned_literals'),points_to:points,versions:["control-call:#{pc}:#{effect['source_pc']}"])
            effect['certainty']=='must' && effect['strength']=='strong' ? incoming : current.join(incoming)
          end
        end
        state[key]=new_values.reduce{|a,b|a.join(b)}
        symbolic[key]=[{'source_pc'=>pc,'fact'=>state[key]}]
      end
    end
    def control_heap_deltas(initial,states,pc)
      return [] if states.empty?
      initial.keys.filter_map do |key|
        post=states.map{|state|state.fetch(key)}.reduce{|a,b|a.join(b)};before=initial.fetch(key)
        next if post.type==before.type && post.literals==before.literals && post.versions==before.versions && (!@app_instance_profile || post.points_to==before.points_to)
        certain=!post.versions.include?(0)
        kind,object_id,selector=key
        effect={'source_pc'=>pc,'strength'=>certain ? 'strong' : 'weak','certainty'=>certain ? 'must' : 'may',
          'formal_param'=>nil,'location_kind'=>kind,'selector'=>selector,'assigned_type'=>post.type,'assigned_literals'=>post.literals,
          'locations'=>[{'kind'=>kind,'object_id'=>object_id,'selector'=>selector,'assigned_type'=>post.type,'assigned_literals'=>post.literals}]}
        effect['assigned_points_to']=post.points_to if @app_instance_profile
        effect
      end
    end
    def emit_control_exit(record,status,value,target)
      cleanup=if @block_function_ids.include?(record['id'])
        activation_retirement_wat('(global.get $break_acceptance_token)')
      elsif block_receiver?(record['id'])
        acceptance_retirement_wat
      else '' end
      consume=block_receiver?(record['id']) ? "(if (i32.eq #{status} (i32.const 3)) (then (call $validate_break_acceptance #{target} (local.get $owner_token) (local.get $block) (i32.const 2)) (global.set $break_last_consumed_target #{target}) (global.set $break_consumed_count (i32.add (global.get $break_consumed_count) (i32.const 1))) #{cleanup} (return (i32.const 0) #{value} (i64.const 0))))" : ''
      "#{consume}\n        #{cleanup}\n        (return #{status} #{value} #{target})"
    end
    def emit_pending_break(record,pc,value,target)
      if (handler=ensure_handler_for(record,pc))
        "(local.set $pending_status (i32.const 3)) (local.set $pending_value #{value}) (local.set $pending_target #{target}) (local.set $pc (i32.const #{catch_field(handler,'target')})) (br $dispatch)"
      else
        emit_control_exit(record,'(i32.const 3)',value,target)
      end
    end
    def local_jump_ensure_handler(record,pc,target)
      handler=ensure_handler_for(record,pc)
      handler if handler && !(target>=catch_field(handler,'begin') && target<catch_field(handler,'end'))
    end
    def local_jump_resume_targets(record,pc)
      instructions(record).filter_map do |ins|
        next unless ins['op']=='JMPUW'
        next_pc=instructions(record)[instructions(record).index(ins)+1]&.fetch('pc') || record['ilen']
        target=jump_target(ins,next_pc);handler=local_jump_ensure_handler(record,ins['pc'],target)
        target if handler && ensure_code_pc?(record,pc) && pc>=catch_field(handler,'target')
      end.uniq
    end
    def validate_rescue_handlers!(record,id)
      validate_handlers_without_block_unwind!(record,id)
    end
    def reachable_outcome_blocks(record,blocks,insns,phase: :finalized)
      shared_control_graph(record,blocks,insns,phase: phase)
    end
  end
end
