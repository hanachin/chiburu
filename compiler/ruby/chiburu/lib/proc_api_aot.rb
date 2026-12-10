# frozen_string_literal: true
require_relative 'proc_metadata'
require_relative 'proc_api_builder'
module ChiburuPrototype
  class WatGenerator
    include ProcApiBuilder
    alias_method :prepare_before_proc_api, :prepare_instance_receivers!
    def prepare_instance_receivers!
      lower_proc_bracket_calls!
      lower_proc_argument_arrays!
      lower_method_procs!
      lower_proc_curry!
      lower_proc_metadata!
      prepare_before_proc_api
    end
    def lower_proc_bracket_calls!
      return unless @snapshot.fetch('classes').key?('Proc')
      return if closed_instance_method_lookup('Proc','[]')
      @ireps.each do |record|
        replacements={}
        instructions(record).each do |ins|
          indexed=%w[GETIDX GETIDX0].include?(ins['op'])
          next unless indexed || (%w[SEND SEND0 SENDB].include?(ins['op']) && symbol(record,ins['args'][1])=='[]')
          receiver=indexed ? index_read_operands(ins)[:receiver] : ins['args'][0]
          next unless proc_api_static_closure(record,receiver,ins['pc'])
          raise Unsupported,'native Proc#[] requires sealed Proc#call lowering' if closed_instance_method_lookup('Proc','call')
          index=record['symbols'].index('call') || record['symbols'].length.tap{record['symbols'] << 'call'}
          if ins['op']=='GETIDX0'
            a=ins['args'][0];hidden=[record['nregs'],a+2].max;record['nregs']=hidden+1
            raise Unsupported,'Proc bracket adapter exceeds register ABI' if record['nregs']>255
            replacements[ins['pc']]=[{'op'=>'MOVE','args'=>[hidden,a+1]},{'op'=>'MOVE','args'=>[a,receiver]},{'op'=>'LOADI_0','args'=>[a+1]},{'op'=>'SEND','args'=>[a,index,1],'proc_bracket_call'=>true},{'op'=>'MOVE','args'=>[a+1,hidden]}]
          else
            ins['proc_bracket_call']=true
            if indexed
              ins['op']='SEND';ins['args']=[ins['args'][0],index,1]
            else
              ins['args'][1]=index
            end
          end
        end
        proc_api_rewrite(record,replacements)
        unless replacements.empty?
          instructions(record).each_with_index do |op,pc|
            next unless %w[JMP JMPUW JMPIF JMPNOT JMPNIL].include?(op['op']) && op.key?('aot_jump_target')
            operand=%w[JMP JMPUW].include?(op['op']) ? 0 : 1
            op['args'][operand]=(op['aot_jump_target']-(pc+1)) & 65535
          end
        end
      end
    end
    alias_method :union_before_proc_api, :analyze_union
    def analyze_union(record,blocks,**options)
      if (record['method_proc'] && ProcMetadata.spec(record)[:optional]>0 || record['curried_proc'] && instructions(record).any?{|ins|ins['curry_rest_register']}) && !capture_analysis_context && @capture_final_analyses && !@capture_routing_only
        analyses=@capture_final_analyses.select{|key,_|key.first==record['id']}.values
        unless analyses.empty?
          result=Marshal.load(Marshal.dump(analyses.first));result[:facts]={}
          analyses.each do |analysis|
            analysis.fetch(:facts).each do |pc,facts|
              result[:facts][pc]=result[:facts].key?(pc) ? join_register_facts(result[:facts][pc],facts,pc) : facts
            end
          end
          result[:typed_exits]=analyses.flat_map{|analysis|Array(analysis[:typed_exits])}.uniq
          @capture_phase_types ||= {};@capture_phase_types[[record['id'],nil]]=result
          return result
        end
      end
      union_before_proc_api(record,blocks,**options)
    end
    alias_method :capture_before_proc_api, :capture_type_before
    def capture_type_before(record,ins,facts,domain,phase,last:)
      if ins['op']=='PROCAPIERROR'
        value=CellFact.new(types:TypeSet.new([:argument_error]),expressions:[{'exception'=>'ArgumentError'}]);facts[ins['args'][0]]=[value.types,'proc-api-error'];(domain[:capture_values] ||= {})[ins['args'][0]]=value;return true
      elsif ins['op']=='PROCCOPY'
        context=capture_analysis_context
        ids=context ? [context.fetch(:proc_object)] : @capture_context_inputs.values.select{|entry|entry[:context][:irep]==record['id']}.map{|entry|entry[:context].fetch(:proc_object)}.uniq
        value=CellFact.new(types:TypeSet.new(ids.map{|id|"saved_proc_#{id}".to_sym}),expressions:[{'curried_copy'=>ids}])
        facts[ins['args'][0]]=[value.types,'curried-proc-copy'];domain[:capture_values][ins['args'][0]]=value;return true
      elsif ins['op']=='PROCCURRYLIMIT'
        source=domain[:capture_values][ins['args'][0]]
        elements=source && proc_array_elements(source)
        raise Unsupported,'curried excess argument shape is unproved' unless elements
        ins['extra_counts'] ||= [];ins['extra_counts'] |= [elements.length]
        return true
      end
      capture_before_proc_api(record,ins,facts,domain,phase,last:last)
    end
    alias_method :variants_before_proc_api, :control_payload_variants
    def control_payload_variants(record,ins,phase: :finalized)
      if ins['op']=='PROCAPIERROR'
        return [{kind:'RAISE',target:nil,payload:{'provenances'=>['guest-argument-error-v1'],'value_type'=>'argument_error','return_type'=>'argument_error','effects'=>{'allocs'=>['ArgumentError','String'],'raises'=>['ArgumentError'],'control_exits'=>['RAISE'],'traps'=>['OOM']}}}]
      end
      if ins['op']=='PROCCURRYLIMIT' && ins['curry_strict']
        return [{kind:'NORMAL',target:nil,payload:{'return_type'=>'array','effects'=>{}}},
          {kind:'RAISE',target:nil,payload:{'provenances'=>['guest-argument-error-v1'],'value_type'=>'argument_error','return_type'=>'argument_error',
          'effects'=>{'allocs'=>['ArgumentError','String'],'raises'=>['ArgumentError'],'control_exits'=>['RAISE'],'traps'=>['OOM']}}}]
      end
      variants_before_proc_api(record,ins,phase:phase)
    end
    alias_method :raise_before_proc_api, :raise_transfer_site?
    def raise_transfer_site?(record,ins)
      (ins && (ins['op']=='PROCAPIERROR' || ins['op']=='PROCCURRYLIMIT' && ins['curry_strict'])) || raise_before_proc_api(record,ins)
    end
    alias_method :event_before_proc_api, :capture_event_value
    def capture_event_value(record,last,domain,selector,payloads)
      return CellFact.new(types:TypeSet.new([:argument_error]),expressions:[{'exception'=>'ArgumentError'}]) if %w[PROCCURRYLIMIT PROCAPIERROR].include?(last['op']) && selector=='RAISE'
      event_before_proc_api(record,last,domain,selector,payloads)
    end
    def proc_api_error_wat(record,ins)
      if (dynamic=ins['runtime_arity_error'])
        @component_roots << 'string.copy';@component_roots << 'string.concat'
        before='wrong number of arguments (given ';after=", expected #{dynamic['expected']})"
        message="(call $string_concat (call $string_concat (call $string_copy (i32.const #{literal(before.unpack1('H*'))}) (i32.const #{before.bytesize})) (call $app_integer_to_s #{get(dynamic['count_register'])})) (call $string_copy (i32.const #{literal(after.unpack1('H*'))}) (i32.const #{after.bytesize})))"
        error=saved_closure_profile? ? "(call $new_saved_proc_error #{message} (i32.const #{ClosureValues::CLASS_IDS.fetch('ArgumentError')}))" : "(call $app_argument_error #{message})"
        return "(local.set $value #{error}) (local.set $status (i32.const 1)) (local.set $target (i64.const 0)) #{emit_raise_result_dispatch(record,ins['pc'],{'provenances'=>['guest-argument-error-v1']})} #{emit_nonzero_result_exit(record)}"
      end
      return app_keyword_error_wat(record,ins['pc'],ins.fetch('proc_api_error')) unless saved_closure_profile?
      @component_roots << 'string.copy';message=ins.fetch('proc_api_error');address=literal(message.unpack1('H*'))
      error="(call $new_saved_proc_error (call $string_copy (i32.const #{address}) (i32.const #{message.bytesize})) (i32.const #{ClosureValues::CLASS_IDS.fetch('ArgumentError')}))"
      "(local.set $status (i32.const 1)) (local.set $value #{error}) (local.set $target (i64.const 0)) #{emit_raise_result_dispatch(record,ins['pc'],{'provenances'=>['guest-argument-error-v1']})} #{emit_nonzero_result_exit(record)}"
    end
    def proc_api_limit_wat(record,ins)
      return '' unless ins['curry_strict']
      @component_roots << 'string.copy'
      counts=ins.fetch('extra_counts');a=ins['args'][0];total=ins['curry_total']
      counts.reject(&:zero?).map do |count|
        message="wrong number of arguments (given #{total+count}, expected #{total})";address=literal(message.unpack1('H*'))
        error="(call $new_saved_proc_error (call $string_copy (i32.const #{address}) (i32.const #{message.bytesize})) (i32.const #{ClosureValues::CLASS_IDS.fetch('ArgumentError')}))"
        "(if (i32.eq (i32.load offset=32 (i32.wrap_i64 #{get(a)})) (i32.const #{count})) (then #{emit_control_exit(record,'(i32.const 1)',error,'(i64.const 0)')}))"
      end.join("\n")
    end
    alias_method :closure_definition_before_proc_api, :proc_closure_from_definition
    def proc_closure_from_definition(record,register,pc,context=nil,seen=Set.new)
      definition,=trace_move_def(instructions(record),register,pc)
      return @saved_closures.fetch(context.fetch(:proc_object)) if definition && definition['op']=='PROCCOPY' && context
      closure_definition_before_proc_api(record,register,pc,context,seen)
    end
    def capture_curry_forward_arguments(record,ins,arguments,values)
      return arguments unless proc_argument_array_register(ins)
      rest=values.fetch(proc_argument_array_register(ins))
      elements=proc_array_elements(rest)
      raise Unsupported,'Proc argument Array requires a proved current element shape' unless elements
      ins['curry_extra_by_context'] ||= {}
      ins['curry_extra_by_context'][capture_context_key(capture_analysis_context)]=elements.length if capture_analysis_context
      base=ins['args'][2]
      arguments.merge(elements.each_with_index.to_h{|value,index|[base+index+1,value]})
    end
    alias_method :argc_before_curry_forward, :proc_argc
    def proc_argc(ins)
      count=argc_before_curry_forward(ins)
      return count unless proc_argument_array_register(ins)
      known=ins.fetch('proc_argument_array_length',0)
      extra=capture_analysis_context ? ins.fetch('curry_extra_by_context',{}).fetch(capture_context_key(capture_analysis_context),known) : known
      count+extra
    end
    # A packed Proc call already owns a contiguous argument Array.
    # Normalize its operand count; the shared transport borrows its payload.
    def lower_proc_argument_arrays!
      return unless saved_closure_profile?
      @ireps.each do |record|
        instructions(record).each do |ins|
          next unless ins['op']=='SEND' && ins['args'][2]==15 && symbol(record,ins['args'][1])=='call'
          next unless proc_api_static_closure(record,ins['args'][0],ins['pc'])
          raise Unsupported,'packed Proc call lookup is overridden' if closed_instance_method_lookup('Proc','call')
          ins['proc_argument_array_register']=ins['args'][0]+1
          array=proc_api_unique_definition(record,ins['args'][0]+1,ins['pc'])
          if array && %w[ARRAY ARRAY2].include?(array['op']) && !array['array_runtime'] && !array['array_dynamic_fill'] && !array['array_initialize_target']
            ins['proc_argument_array_length']=array['args'][array['op']=='ARRAY' ? 1 : 2]
          end
          ins['args'][2]=0
        end
      end
    end
    def proc_argument_array_register(ins)
      ins['proc_argument_array_register'] || ins['curry_rest_register']
    end
    def proc_call_argument_buffer(record,ins,binding,effects)
      a=ins['args'][0];base=ins['args'][2] || 0
      if (register=proc_argument_array_register(ins))
        array=get(register)
        extra="(i32.load offset=32 (i32.wrap_i64 #{array}))"
        payload=@app_collection_profile ? "(i32.load offset=40 (i32.wrap_i64 #{array}))" : "(i32.add (i32.wrap_i64 #{array}) (i32.const 40))"
        entry=ProcMetadata.spec(@ireps.fetch(binding.fetch('irep_id')))
        # Measured fast path: larger signatures and rest kept the copy path faster.
        small_entry=entry.values_at(:required,:optional,:post).sum<=2
        return [extra,"(local.set $argv #{payload})"] if base.zero? && small_entry && entry[:rest].zero? && Array(effects['allocs']).all?{|allocation|%w[internal.Cell internal.Env].include?(allocation)}
        argc="(i32.add (i32.const #{base}) #{extra})"
        setup=["(local.set $argv (call $alloc (i32.mul #{argc} (i32.const 8))))",
          "(memory.copy (i32.add (local.get $argv) (i32.const #{base*8})) #{payload} (i32.mul #{extra} (i32.const 8)))",
          *(1..base).map{|index|"(i64.store offset=#{(index-1)*8} (local.get $argv) #{get(a+index)})"}].join("\n")
        return [argc,setup]
      end
      argc=proc_argc(ins)
      ["(i32.const #{argc})",["(local.set $argv (call $alloc (i32.const #{argc*8})))",
        *(1..argc).map{|index|"(i64.store offset=#{(index-1)*8} (local.get $argv) #{get(a+index)})"}].join("\n")]
    end
    def proc_api_hidden_slot(record)
      slot=record['nregs'];record['nregs']+=1;record['nlocals']=record['nregs']
      record['local_names'] ||= [];record['local_names'] << nil while record['local_names'].length<record['nlocals']-1
      slot
    end
    def proc_api_method_uses_safe?(record,definition)
      aliases=Set.new([definition['args'][0]])
      instructions(record).select{|ins|ins['pc']>definition['pc']}.each do |ins|
        op=ins['op'];a,b,c=ins['args']
        if op=='MOVE'
          aliases.include?(b) ? aliases.add(a) : aliases.delete(a)
          next
        end
        if %w[SEND SEND0].include?(op) && aliases.include?(a) && symbol(record,b)=='to_proc' && (op=='SEND0' || c==0)
          aliases.delete(a);next
        end
        reads=case op
        when /\ALOAD/, 'STRING','GETIV','GETCONST','ENTER','NOP','DEBUG','JMP','JMPUW','BLOCK','LAMBDA' then []
        when 'ARRAY' then (a...a+b).to_a
        when 'ARRAY2' then (b...b+c).to_a
        when 'HASH' then (a...a+b*2).to_a
        when 'SEND','SSEND','SENDB','SSENDB' then (a..a+(c & 15)+1).to_a
        when 'ADD','SUB','MUL','DIV','EQ','LT','LE','GT','GE','GETIDX','SETIDX','STRCAT' then [a,a+1,a+2]
        else [a] end
        return false unless (aliases & reads.to_set).empty?
        aliases.delete(a) unless %w[SETIV SETUPVAR JMPIF JMPNOT JMPNIL RETURN RETURN_BLK SETIDX].include?(op)
      end
      true
    end
    def lower_method_procs!
      return unless saved_closure_profile?
      @ireps.dup.each do |record|
        next unless proc_api_root_record?(record)
        replacements={}
        method_bindings={}
        instructions(record).each do |conversion|
          next unless %w[SEND SEND0].include?(conversion['op']) && symbol(record,conversion['args'][1])=='to_proc' && (conversion['op']=='SEND0' || conversion['args'][2]==0)
          definition=proc_api_unique_definition(record,conversion['args'][0],conversion['pc'])
          next unless definition && %w[SEND SSEND].include?(definition['op']) && symbol(record,definition['args'][1])=='method' && definition['args'][2]==1
          selector,=trace_move_def(instructions(record),definition['args'][0]+1,definition['pc'])
          next unless selector && selector['op']=='LOADSYM'
          raise Unsupported,'Method value escapes its proved to_proc conversion' unless proc_api_method_uses_safe?(record,definition)
          name=symbol(record,selector['args'][1]);receiver=@app
          unless definition['op']=='SSEND'
            source,=trace_move_def(instructions(record),definition['args'][0],definition['pc'])
            if source && source['op']=='GETIV'
              slotname=symbol(record,source['args'][1]);value=@app['ivars'][slotname];receiver=value.is_a?(Hash) && @object_by_id[value['ref']]
              next unless receiver && receiver['kind']=='Instance'
              raise Unsupported,'Method receiver may be replaced before binding' if @methods.reject{|method,_|method.end_with?('#initialize')}.values.uniq.any?{|id|r=@ireps.fetch(id);instructions(r).any?{|ins|ins['op']=='SETIV' && symbol(r,ins['args'][1])==slotname}}
            elsif !source || source['op']=='LOADSELF' || (source['op']=='MOVE' && source['args'][1]==0)
              receiver=@app
            else next end
          end
          next if closed_instance_method_lookup(receiver['class'],'method') || closed_instance_method_lookup('Proc','to_proc')
          target=closed_instance_method_lookup(receiver['class'],name);next unless target
          code=@ireps.fetch(target.last);spec=ProcMetadata.spec(code)
          argc=spec[:required];a=definition['args'][0];bound=method_bindings[definition['pc']] ||= proc_api_hidden_slot(record)
          child,index=proc_api_method_wrapper(record,code,receiver,bound,name,target.last)
          replacements[definition['pc']]=[{'op'=>definition['op']=='SSEND' ? 'LOADSELF' : 'MOVE','args'=>definition['op']=='SSEND' ? [bound] : [bound,a]},{'op'=>'MOVE','args'=>[a,bound]}]
          replacements[conversion['pc']]=[{'op'=>'LAMBDA','args'=>[conversion['args'][0],index]}]
        end
        proc_api_rewrite(record,replacements)
      end
    end
    def lower_proc_curry!
      return unless saved_closure_profile?
      @ireps.dup.each do |record|
        replacements={}
        instructions(record).each do |ins|
          next unless %w[SEND SEND0].include?(ins['op']) && symbol(record,ins['args'][1])=='curry'
          closure=proc_api_static_closure(record,ins['args'][0],ins['pc']);next unless closure
          raise Unsupported,'Proc#curry lookup is overridden' if closed_instance_method_lookup('Proc','curry')
          raise Unsupported,'curry of runtime positional entry is unsupported' if @ireps.fetch(closure['irep'])['runtime_proc_entry']
          spec=ProcMetadata.spec(@ireps.fetch(closure['irep']))
          raise Unsupported,'Proc#curry currently requires fixed positional source entry' unless spec.values_at(:keywords,:keyword_rest,:block).all?(&:zero?)
          minimum=spec[:required]+spec[:post];maximum=minimum+spec[:optional];forward=spec[:rest]>0 || spec[:optional]>0 || spec[:post]>0 || !closure['strict']
          threshold=minimum
          if ins['op']=='SEND' && ins['args'][2]>0
            raise Unsupported,'Proc#curry accepts at most one arity argument' unless ins['args'][2]==1
            arg=proc_api_unique_definition(record,ins['args'][0]+1,ins['pc']);threshold=arg && (arg['op']=='LOADNIL' ? minimum : app_integer_definition(arg))
            raise Unsupported,'Proc#curry arity requires a proved Integer literal' unless threshold.is_a?(Integer)
            if closure['strict'] && (threshold<minimum || spec[:rest]==0 && threshold>maximum)
              replacements[ins['pc']]=[{'op'=>'PROCAPIERROR','args'=>[ins['args'][0]],'proc_api_error'=>"wrong number of arguments (given #{threshold}, expected #{spec[:rest]>0 ? "#{minimum}+" : maximum>minimum ? "#{minimum}..#{maximum}" : minimum})"}];next
            end
          end
          raise Unsupported,'Proc#curry positional entry exceeds direct-call limit (14)' unless (0..14).cover?(threshold)
          hidden=proc_api_hidden_slot(record);wrapper,index=proc_api_curry_wrapper(record,threshold,0,hidden,closure['strict'],forward)
          replacements[ins['pc']]=[{'op'=>'MOVE','args'=>[hidden,ins['args'][0]]},{'op'=>'LAMBDA','args'=>[ins['args'][0],index],'proc_api_strict'=>closure['strict']}]
        end
        proc_api_rewrite(record,replacements)
      end
    end
    def proc_api_root_record?(record)
      ids=@methods.select{|name,_|name.start_with?('App#')}.values.to_set
      parents={};@ireps.each{|r|r['children'].each{|child|parents[child]=r['id']}}
      id=record['id'];seen=Set.new
      while seen.add?(id)
        return true if ids.include?(id)
        id=parents[id];break unless id
      end
      false
    end
    def proc_api_unique_definition(record,register,pc)
      insns=instructions(record);predecessors=Hash.new{|h,k|h[k]=[]}
      insns.each_with_index do |ins,index|
        following=insns[index+1]&.fetch('pc') || record['ilen']
        targets=case ins['op']
        when 'JMP','JMPUW' then [jump_target(ins,following)]
        when 'JMPIF','JMPNOT','JMPNIL' then [following,jump_target(ins,following)]
        when 'RETURN','RETURN_BLK','BREAK','RETSELF','RETNIL' then []
        else [following] end
        targets.each{|target|predecessors[target]<<index}
      end
      queue=predecessors[pc].map{|index|[index,register]};seen=Set.new;roots=[]
      nonwrites=%w[ENTER NOP DEBUG JMP JMPUW JMPIF JMPNOT JMPNIL RETURN RETURN_BLK BREAK RETSELF RETNIL SETIV INSTANCESETIV SETUPVAR SETIDX RAISEIF]
      until queue.empty?
        index,reg=queue.shift;next unless seen.add?([index,reg]);ins=insns.fetch(index)
        if ins['args'][0]==reg && !nonwrites.include?(ins['op'])
          if ins['op']=='MOVE'
            reg=ins['args'][1]
          else roots<<ins;next end
        end
        previous=predecessors[ins['pc']];return nil if previous.empty?
        queue.concat(previous.map{|prior|[prior,reg]})
      end
      roots.uniq.one? ? roots.first : nil
    end
    def proc_api_static_closure(record,register,pc,seen=Set.new)
      return nil unless seen.add?([record['id'],register,pc])
      definition=proc_api_unique_definition(record,register,pc)
      return nil unless definition
      a,b,c=definition['args']
      case definition['op']
      when 'BLOCK','LAMBDA'
        {'irep'=>record['children'].fetch(b),'strict'=>definition.key?('proc_api_strict') ? definition['proc_api_strict'] : definition['op']=='LAMBDA'}
      when 'SSENDB'
        if %w[proc lambda].include?(symbol(record,b)) && !@methods.key?("App##{symbol(record,b)}")
          closure=proc_api_static_closure(record,a+c+1,definition['pc'],seen)
          closure && closure.merge('strict'=>symbol(record,b)=='lambda')
        end
      when 'SEND','SEND0'
        if symbol(record,b)=='call'
          receiver=proc_api_static_closure(record,a,definition['pc'],seen)
          if receiver && (callee=@ireps.fetch(receiver['irep']))['curried_proc']
            argc=definition['op']=='SEND0' ? 0 : c;optional=ProcMetadata.spec(callee)[:optional]
            branch=instructions(callee).fetch([argc,optional].min+1)
            start=branch['aot_jump_target'];exit=instructions(callee).drop_while{|op|op['pc']<start}.find{|op|op['op']=='RETURN'}
            result=exit && proc_api_unique_definition(callee,exit['args'][0],exit['pc'])
            return receiver if result && result['op']=='PROCCOPY'
            return proc_api_static_closure(callee,exit['args'][0],exit['pc'],seen) if result && result['op']=='LAMBDA'
          end
        end
      when 'GETIV'
        return nil unless proc_api_root_record?(record)
        slot=symbol(record,b)
        return nil if @methods.reject{|name,_|name.end_with?('#initialize')}.values.uniq.any?{|id|r=@ireps.fetch(id);instructions(r).any?{|ins|ins['op']=='SETIV' && symbol(r,ins['args'][1])==slot}}
        value=@app.fetch('ivars')[symbol(record,b)];object=value.is_a?(Hash) && @object_by_id[value['ref']]
        object if object && object['kind']=='Closure'
      when 'LOADGRAPHREF'
        object=@object_by_id[b];object if object && object['kind']=='Closure'
      end
    end
    def proc_api_rewrite(record,replacements)
      return if replacements.empty?
      old=instructions(record);mapping={};result=[]
      old.each do |ins|
        mapping[ins['pc']]=result.length
        result.concat(replacements.fetch(ins['pc'],[ins]).map{|item|Marshal.load(Marshal.dump(item))})
      end
      mapping[record['ilen']]=result.length
      old.each_with_index do |ins,index|
        next unless %w[JMP JMPUW JMPIF JMPNOT JMPNIL].include?(ins['op'])
        target=jump_target(ins,old[index+1]&.fetch('pc') || record['ilen'])
        result[mapping.fetch(ins['pc'])]['aot_jump_target']=mapping.fetch(target)
      end
      record.fetch('catch_handlers',[]).each{|handler|%w[begin end target].each{|key|handler[key]=mapping.fetch(handler.fetch(key))}}
      @objects.each do |object|
        Array(object['constructor_chain']).each do |site|
          site['pc']=mapping.fetch(site['pc']) if site['irep']==record['id']
        end
      end
      result.each_with_index{|ins,index|ins['aot_jump_target']=index+ins.delete('aot_relative_target') if ins.key?('aot_relative_target');ins['pc']=index}
      record['instructions']=result;record['ilen']=result.length
    end
    def lower_proc_metadata!
      return unless saved_closure_profile?
      @ireps.each do |record|
        replacements={}
        instructions(record).each do |ins|
          next unless %w[SEND SEND0].include?(ins['op']) && %w[arity parameters lambda?].include?(symbol(record,ins['args'][1]))
          next unless (ins['op']=='SEND0' || ins['args'][2]==0)
          closure=proc_api_static_closure(record,ins['args'][0],ins['pc']);next unless closure
          raise Unsupported,'Proc API requires sealed lookup' if @snapshot.fetch('aot_lookup_methods',@methods).keys.any?{|name|name.start_with?('Proc#') && name.end_with?("##{symbol(record,ins['args'][1])}")}
          code=@ireps.fetch(closure.fetch('irep'));a=ins['args'][0];name=symbol(record,ins['args'][1])
          sequence=if name=='arity'
            value=ProcMetadata.arity(code,closure.fetch('strict'));[{'op'=>'LOADI16','args'=>[a,value & 65535]}]
          elsif name=='lambda?'
            [{'op'=>closure.fetch('strict') ? 'LOADTRUE' : 'LOADFALSE','args'=>[a]}]
          else
            params=ProcMetadata.parameters(code,closure.fetch('strict'));@snapshot['symbols'] ||= [];base=record['nregs'];record['nregs']+=params.length+3
            seq=[]
            params.each_with_index do |pair,index|
              pair.each_with_index do |value,part|
                symbol_name=value.to_s;symbol_index=record['symbols'].index(symbol_name) || (record['symbols']<<symbol_name;record['symbols'].length-1)
                if @snapshot['symbols'] && !@snapshot['symbols'].any?{|entry|entry['name']==symbol_name}
                  @snapshot['symbols']<<{'id'=>(@snapshot['symbols'].map{|entry|entry['id']}.max || 0)+1,'name'=>symbol_name}
                end
                seq<<{'op'=>'LOADSYM','args'=>[base+params.length+part,symbol_index]}
              end
              seq<<{'op'=>'ARRAY','args'=>[base+params.length,pair.length]}
              seq<<{'op'=>'MOVE','args'=>[base+index,base+params.length]}
            end
            seq<<{'op'=>'ARRAY','args'=>[base,params.length]};seq<<{'op'=>'MOVE','args'=>[a,base]};seq
          end
          replacements[ins['pc']]=sequence
        end
        proc_api_rewrite(record,replacements)
      end
    end
  end
end
