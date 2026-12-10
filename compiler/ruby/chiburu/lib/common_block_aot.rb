# frozen_string_literal: true
module ChiburuPrototype
  class WatGenerator
    def common_block_method?(id)
      record=@ireps.fetch(id)
      (instructions(record).first.fetch('args').first & 1)==1 || instructions(record).any?{|ins|%w[APPBLOCKGIVEN BLKCALL].include?(ins['op'])}
    end
    alias_method :instance_prepare_before_symbol_block, :prepare_instance_receivers!
    def prepare_instance_receivers!
      lower_common_symbol_blocks!
      instance_prepare_before_symbol_block
    end
    def lower_common_symbol_blocks!
      if saved_closure_profile?
        @ireps.dup.each do |record|
          instructions(record).each do |call|
            next unless %w[SSENDB SENDB].include?(call['op']) && (call['args'][2]&15)<15 && (call['args'][2]>>4)<15
            register=call_block_register(call)
            definition,=trace_move_def(instructions(record),register,call['pc'])
            next unless definition && definition['op']=='LOADSYM'
            local=last_register_def(instructions(record),register,call['pc'])
            next unless local && register>=record['nlocals']
            classes=@snapshot.fetch('classes')
            unless @snapshot['builtin_semantics']=='sealed-core-v1' && classes['Symbol']&.fetch('builtin',false) && !classes['Symbol']['reopened'] && !@snapshot.fetch('aot_lookup_methods',@methods).keys.any?{|name|name.end_with?('#to_proc') && name.start_with?('Symbol#')}
              raise Unsupported,'Symbol#to_proc lookup is unproved'
            end
            selector=symbol(record,definition['args'][1]);id=@ireps.length
            @ireps << {'id'=>id,'nlocals'=>3,'nregs'=>4,'ilen'=>4,'children'=>[],'symbols'=>[selector],'pool'=>[],'catch_handlers'=>[],'symbol_block'=>selector,
              'instructions'=>[{'pc'=>0,'op'=>'ENTER','args'=>[1<<18]},{'pc'=>1,'op'=>'MOVE','args'=>[3,1]},{'pc'=>2,'op'=>'SEND0','args'=>[3,0]},{'pc'=>3,'op'=>'RETURN','args'=>[3]}]}
            record['children'] << id
            local['op']='LAMBDA';local['args']=[register,record['children'].length-1]
          end
        end
      end
    end
    def common_native_block_target(record)
      return nil unless saved_block_helper?(record['id'])
      contexts=capture_analysis_context ? [capture_analysis_context] : @capture_context_inputs.values.select{|entry|entry[:context][:irep]==record['id']}.map{|entry|entry[:context]}
      targets=contexts.filter_map{|context|id=context[:saved_block];id && @saved_closures.fetch(id)['native_acceptance_target']}.uniq
      raise Unsupported,'block receiver has multiple direct BREAK targets' if targets.length>1
      targets.first
    end
    alias_method :acceptance_target_before_common_block, :control_acceptance_target
    def control_acceptance_target(record)
      common_native_block_target(record) || acceptance_target_before_common_block(record)
    end
    def common_missing_block_closure(context)
      key=[:missing_block,capture_context_key(context)]
      @request_proc_descriptors[key] ||= begin
        id=1_000_000+@request_proc_descriptors.length
        closure={'id'=>id,'kind'=>'Closure','irep'=>@common_missing_block_irep,'strict'=>false,'orphan'=>true,'missing_block'=>true,
          'runtime'=>true,'defining_context'=>context,'return_home'=>{'scope_irep'=>context[:irep],'scope_kind'=>'method','state'=>'inactive'},'break_home'=>{'state'=>'inactive'}}
        @saved_closures[id]=closure
        closure
      end
    end
    def common_missing_block_runtime_wat
      @component_roots << 'string.copy'
      message='no block given (yield)';address=literal(message.unpack1('H*'))
      "(func $no_block_given (param $ctx i32) (result i32 i64 i64) (i32.const 1) (call $new_saved_proc_error (call $string_copy (i32.const #{address}) (i32.const #{message.bytesize})) (i32.const #{ClosureValues::CLASS_IDS.fetch('LocalJumpError')})) (i64.const 0))"
    end
    alias_method :variants_before_common_block, :control_payload_variants
    def control_payload_variants(record,ins,phase: :finalized)
      return [{kind:'RAISE',target:nil,payload:{'provenances'=>['guest-local-jump-error-v1'],'value_type'=>'local_jump_error','return_type'=>'local_jump_error',
        'effects'=>{'allocs'=>['LocalJumpError','String'],'raises'=>['LocalJumpError'],'control_exits'=>['RAISE'],'traps'=>['OOM']}}}] if ins['op']=='APPNOBLOCK'
      variants_before_common_block(record,ins,phase:phase)
    end
    alias_method :transfer_before_common_block, :raise_transfer_site?
    def raise_transfer_site?(record,ins)
      (ins && ins['op']=='APPNOBLOCK') || transfer_before_common_block(record,ins)
    end
    alias_method :event_value_before_common_block, :capture_event_value
    def capture_event_value(record,last,domain,selector,payloads)
      return CellFact.new(types:TypeSet.new([:local_jump_error]),expressions:[{'exception'=>'LocalJumpError'}]) if last['op']=='APPNOBLOCK' && selector=='RAISE'
      event_value_before_common_block(record,last,domain,selector,payloads)
    end
    alias_method :activation_before_common_block, :prepare_block_activation!
    def prepare_block_activation!
      if saved_closure_profile?
        @ireps.each do |record|
          instructions(record).each do |ins|
            next unless %w[SSEND SSEND0].include?(ins['op']) && symbol(record,ins['args'][1])=='block_given?' && proc_argc(ins)==0 && !@methods.key?('App#block_given?')
            classes=@snapshot.fetch('classes')
            unless @snapshot['builtin_semantics']=='sealed-core-v1' && classes['Kernel']&.fetch('builtin',false) && !classes['Kernel']['reopened'] && !@snapshot.fetch('aot_lookup_methods',@methods).keys.any?{|name|name.end_with?('#block_given?')}
              raise Unsupported,'Kernel#block_given? lookup is unproved'
            end
            ins['op']='APPBLOCKGIVEN';ins['args']=[ins['args'][0]]
          end
        end
      end
      activation_before_common_block
    end
    def common_block_truth(record,register,pc)
      context=capture_analysis_context
      return nil unless saved_block_helper?(record['id']) && context && context.key?(:saved_block)
      common_block_register?(record,register,pc) ? !!context[:saved_block] : nil
    end
    def common_block_register?(record,register,pc)
      insns=instructions(record);predecessors=Hash.new{|hash,key|hash[key]=[]}
      insns.each_with_index do |ins,index|
        following=insns[index+1]&.fetch('pc') || record['ilen']
        targets=case ins['op']
        when 'JMP','JMPUW' then [jump_target(ins,following)]
        when 'JMPIF','JMPNOT','JMPNIL' then [following,jump_target(ins,following)]
        when 'RETURN','RETURN_BLK','BREAK','RETSELF','RETNIL','RETTRUE','RETFALSE' then []
        else [following] end
        targets.each{|target|predecessors[target]<<index}
      end
      queue=predecessors[pc].map{|index|[index,register]};seen=Set.new;proved=false
      nonwrites=%w[ENTER NOP DEBUG JMP JMPUW JMPIF JMPNOT JMPNIL RETURN RETURN_BLK BREAK RETSELF RETNIL RETTRUE RETFALSE SETIV INSTANCESETIV SETUPVAR SETIDX RAISEIF]
      until queue.empty?
        index,reg=queue.shift;next unless seen.add?([index,reg]);ins=insns.fetch(index)
        if ins['args'][0]==reg && !nonwrites.include?(ins['op'])
          case ins['op']
          when 'MOVE' then reg=ins['args'][1]
          when 'BLKPUSH','APPBLOCKGIVEN' then proved=true;next
          else return false end
        end
        previous=predecessors[ins['pc']]
        if previous.empty?
          return false unless reg==method_block_slot(record)
          proved=true
        else
          queue.concat(previous.map{|prior|[prior,reg]})
        end
      end
      proved
    end
    def common_literal_indices(record,register,pc)
      insns=instructions(record);predecessors=Hash.new{|hash,key|hash[key]=[]}
      insns.each_with_index do |ins,index|
        following=insns[index+1]&.fetch('pc') || record['ilen']
        targets=case ins['op']
        when 'JMP','JMPUW' then [jump_target(ins,following)]
        when 'JMPIF','JMPNOT','JMPNIL' then [following,jump_target(ins,following)]
        when 'RETURN','RETURN_BLK','BREAK','RETSELF','RETNIL','RETTRUE','RETFALSE' then []
        else [following] end
        targets.each{|target|predecessors[target]<<index}
      end
      queue=predecessors[pc].map{|index|[index,register]};seen=Set.new;values=[]
      nonwrites=%w[ENTER NOP DEBUG JMP JMPUW JMPIF JMPNOT JMPNIL RETURN RETURN_BLK BREAK RETSELF RETNIL RETTRUE RETFALSE SETIV INSTANCESETIV SETUPVAR SETIDX RAISEIF]
      until queue.empty?
        index,reg=queue.shift;next unless seen.add?([index,reg]);ins=insns.fetch(index)
        if ins['args'][0]==reg && !nonwrites.include?(ins['op'])
          if ins['op']=='MOVE'
            reg=ins['args'][1]
          elsif !(value=app_integer_definition(ins)).nil?
            values << value;next
          else return nil end
        end
        previous=predecessors[ins['pc']];return nil if previous.empty?
        queue.concat(previous.map{|prior|[prior,reg]})
      end
      values.empty? ? nil : values.uniq.sort
    end
    alias_method :events_before_common_block, :control_terminal_events
    def control_terminal_events(record,last,pending,following,next_pc,phase:)
      if %w[JMPIF JMPNOT].include?(last['op']) && !(truth=common_block_truth(record,last['args'][0],last['pc'])).nil?
        target=jump_target(last,next_pc)
        destination=(last['op']=='JMPIF' ? truth : !truth) ? target : following
        return control_algebra.singleton(control_event(record,'NORMAL',origins:pending.state[:origins].to_a,destinations:[destination].compact,action: :continue,return_sites:pending.state.fetch(:return_sites,Set.new).to_a))
      end
      events_before_common_block(record,last,pending,following,next_pc,phase:phase)
    end
    alias_method :type_before_common_block, :capture_type_before
    def capture_type_before(record,ins,facts,domain,phase,last:)
      if ins['op']=='APPBLOCKGIVEN'
        context=capture_analysis_context
        truths=context && context.key?(:saved_block) ? [!!context[:saved_block]] : @capture_context_inputs.values.select{|entry|entry[:context][:irep]==record['id']}.map{|entry|!!entry[:context][:saved_block]}.uniq
        raise Unsupported,'block_given? has no proved incoming block context' if truths.empty?
        value=CellFact.new(types:TypeSet.new([:bool]),literals:truths,expressions:truths.map{|truth|{'literal'=>truth,'type'=>'bool'}})
        facts[ins['args'][0]]=[value.types,"block-given:#{ins['pc']}"]
        domain[:capture_values][ins['args'][0]]=value
        return true
      end
      type_before_common_block(record,ins,facts,domain,phase,last:last)
    end
  end
end
