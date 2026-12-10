# frozen_string_literal: true
require_relative 'proc_closure_runtime_ir'
module ChiburuPrototype
  class WatGenerator
    alias_method :prepare_before_saved_proc!, :prepare_block_activation!
    alias_method :saved_kind_before_proc, :saved_kind
    alias_method :context_before_proc, :capture_callee_context
    alias_method :candidates_before_proc, :capture_summary_candidates
    alias_method :scope_entry_before_proc, :capture_scope_entry_wat
    alias_method :activation_entry_before_proc, :method_activation_entry_wat
    alias_method :retirement_before_proc, :method_retirement_wat
    alias_method :ordered_before_proc, :ordered_app_methods
    alias_method :literal_emission_before_proc, :emit_literal_functions
    alias_method :literal_dispatch_before_proc, :literal_dispatch_functions
    alias_method :type_entry_before_proc, :capture_type_entry
    alias_method :collect_before_proc!, :collect_capture_contexts!
    alias_method :routing_order_before_proc, :static_block_order
    alias_method :call_payloads_before_proc, :static_call_payloads
    alias_method :transfer_site_before_proc?, :raise_transfer_site?
    alias_method :capture_generate_before_proc, :generate

    alias_method :bind_arguments_before_proc, :bind_capture_arguments
    alias_method :entry_count_before_proc, :positional_entry_count

    def proc_entry_spec(record)
      ClosureValues::PositionalEntry.decode(instructions(record).first.fetch('args').first)
    end
    def positional_entry_count(record)
      return entry_count_before_proc(record) unless proc_function?(record['id'])
      proc_entry_spec(record).values_at(:required,:optional,:rest,:post).sum
    end
    def proc_array_elements(fact)
      arrays=fact.expressions.filter_map{|expression|expression['array_elements']}
      if arrays.one?
        return arrays.first.map{|value|CellFact.new(types: TypeSet.new(value.fetch('types').split('|')),
          literals: value.fetch('literals'),points_to: value.fetch('points_to'),
          versions: value.fetch('versions'),expressions: value.fetch('value_sources'))}
      end
      if fact.types.atoms.all?{|kind|saved_array_kind?(kind)} && fact.points_to.one?
        object=@object_by_id.fetch(fact.points_to.first)
        return object.fetch('elements').map do |value|
          heap=heap_fact_for_snapshot_value(value)
          CellFact.new(types: TypeSet.new(heap.type.split('|')),literals: heap.literals,
            points_to: heap.points_to,versions: heap.versions,expressions: [{'snapshot_value'=>value}])
        end
      end
      raise Unsupported,'Proc Array expansion requires one known element shape' if fact.types.atoms.any?{|kind|kind==:array || saved_array_kind?(kind)}
      nil
    end
    alias_method :capture_type_before_proc_array, :capture_type_before
    def capture_type_before(record,ins,facts,domain,phase,last:)
      if proc_function?(record['id']) && %w[GETIDX GETIDX0].include?(ins['op'])
        operands=index_read_operands(ins)
        source=domain[:capture_values][operands.fetch(:receiver)]
        if source && source.types==TypeSet.new([:array])
          elements=proc_array_elements(source)
          index=operands[:key_constant]
          unless index
            key=domain[:capture_values][operands[:key_register]]
            index=key.literals.first if key && key.types==TypeSet.new([:integer]) && key.literals.one?
          end
          raise Unsupported,'Proc rest Array index requires a current Integer literal' unless elements && index.is_a?(Integer)
          index+=elements.length if index<0
          value=index>=0 && index<elements.length ? elements[index] : CellFact.new(types:TypeSet.new([:nil]),literals:[nil],expressions:[{'literal'=>nil,'type'=>'nil'}])
          prior=TypeSet.new(Array(ins['proc_bound_array_read_types']))
          ins['proc_bound_array_read_types']=prior.union(value.types).atoms.map(&:to_s)
          facts[ins['args'][0]]=[value.types,'current-proc-bound-array-element']
          domain[:capture_values][ins['args'][0]]=value
          return true
        end
      end
      capture_type_before_proc_array(record,ins,facts,domain,phase,last:last)
    end
    def bind_capture_arguments(record,ins,arguments)
      binding=proc_call_binding(record,ins)
      return bind_arguments_before_proc(record,ins,arguments) unless binding
      closure=@saved_closures.fetch(binding.fetch('closure_id'));callee=@ireps.fetch(binding.fetch('irep_id'))
      result=ClosureValues::PositionalEntry.bind(instructions(callee).first.fetch('args').first & ~((31<<2)|(1<<1)),
        arguments.sort.map(&:last),strict: closure.fetch('strict') || callee['curried_proc'],
        array_elements: method(:proc_array_elements),
        make_array: ->(values){CellFact.new(types: TypeSet.new([:array]),expressions: [{'array_elements'=>values.map(&:manifest)}])},
        missing_value: CellFact.new(types: TypeSet.new([:nil]),literals: [nil],expressions: [{'literal'=>nil,'type'=>'nil'}]))
      if result[:error]
        # No formal is bound on an arity failure. The ENTER graph exits before
        # body transfer; explicit nil slots only initialize fresh local Cells.
        binding['arity_error']=result.fetch(:error)
        return (1..positional_entry_count(callee)).to_h{|index|[index,CellFact.new(types: TypeSet.new([:nil]),literals: [nil]) ]}
      end
      binding['optional_supplied']=result.fetch(:optional_supplied)
      result.fetch(:values).each_with_index.to_h{|value,index|[index+1,value]}
    end
    def proc_entry_destinations(record)
      optional=proc_entry_spec(record).fetch(:optional)
      return [instructions(record).fetch(1).fetch('pc')] if optional.zero?
      instructions(record)[1,optional+1].map{|instruction|instruction.fetch('pc')}
    end
    def proc_entry_pc_wat(record)
      spec=proc_entry_spec(record)
      required,optional,rest,post=spec.values_at(:required,:optional,:rest,:post)
      count=required+optional+rest+post
      @component_roots << 'array.new' if rest==1
      array_payload=@app_collection_profile ? '(i32.load offset=40 (i32.wrap_i64 (local.get $tmp)))' : '(i32.add (i32.wrap_i64 (local.get $tmp)) (i32.const 40))'
      expansion = if count > 1 && !record['curried_proc']
        "(if (i32.and (i32.eqz (i32.and (i32.load offset=36 (i32.wrap_i64 (local.get $block))) (i32.const #{ClosureValues::STRICT}))) (i32.eq (local.get $argc) (i32.const 1))) (then (local.set $tmp (i64.load (local.get $args))) (if (i32.and (i64.ne (local.get $tmp) (i64.const 0)) (i64.eqz (i64.and (local.get $tmp) (i64.const 7)))) (then (if (i32.eq (i32.load (i32.wrap_i64 (local.get $tmp))) (i32.const 2)) (then (local.set $argc (i32.load offset=32 (i32.wrap_i64 (local.get $tmp)))) (local.set $args #{array_payload})))))))"
      else
        ''
      end
      channels=@proc_channel_ids&.include?(record['id']) ? ['(local.set $proc_passed_block (i64.load (i32.add (local.get $args) (i32.mul (local.get $argc) (i32.const 8)))))'] : []
      lines=[*channels,proc_arity_error_wat(record),expansion,
        "(local.set $proc_post (i32.sub (local.get $argc) (i32.const #{required})))",
        '(if (i32.lt_s (local.get $proc_post) (i32.const 0)) (then (local.set $proc_post (i32.const 0))))',
        "(if (i32.gt_u (local.get $proc_post) (i32.const #{post})) (then (local.set $proc_post (i32.const #{post}))))",
        '(local.set $proc_front (i32.sub (local.get $argc) (local.get $proc_post)))',
        "(local.set $proc_optional (i32.sub (local.get $argc) (i32.const #{required+post})))",
        '(if (i32.lt_s (local.get $proc_optional) (i32.const 0)) (then (local.set $proc_optional (i32.const 0))))',
        "(if (i32.gt_u (local.get $proc_optional) (i32.const #{optional})) (then (local.set $proc_optional (i32.const #{optional}))))",
        "(local.set $argv (call $alloc (i32.const #{count*8})))",
        *(0...required+optional).map{|index|"(i64.store offset=#{index*8} (local.get $argv) (if (result i64) (i32.gt_u (local.get $proc_front) (i32.const #{index})) (then (i64.load offset=#{index*8} (local.get $args))) (else (i64.const 0))))"},
        *(0...post).map{|index|"(i64.store offset=#{(required+optional+rest+index)*8} (local.get $argv) (if (result i64) (i32.gt_u (local.get $proc_post) (i32.const #{index})) (then (i64.load (i32.add (local.get $args) (i32.mul (i32.add (local.get $proc_front) (i32.const #{index})) (i32.const 8))))) (else (i64.const 0))))"}]
      if rest==1
        lines.concat([
          "(local.set $proc_rest_count (i32.sub (local.get $proc_front) (i32.const #{required+optional})))",
          '(if (i32.lt_s (local.get $proc_rest_count) (i32.const 0)) (then (local.set $proc_rest_count (i32.const 0))))',
          '(local.set $tmp (call $new_array (local.get $proc_rest_count)))',
          "(memory.copy #{array_payload} (i32.add (local.get $args) (i32.const #{(required+optional)*8})) (i32.mul (local.get $proc_rest_count) (i32.const 8)))",
          "(i64.store offset=#{(required+optional)*8} (local.get $argv) (local.get $tmp))"])
      end
      (lines+['(local.set $args (local.get $argv))']).join("\n")
    end
    def proc_arity_error_wat(record)
      errors=@proc_call_bindings.values.select{|binding|binding['irep_id']==record['id'] && binding['arity_error']}.uniq{|binding|[binding['argc'],binding['arity_error']]}
      return '' if errors.empty?
      @component_roots.merge(['exception.runtime_error','string.copy'])
      errors.map do |binding|
        message=binding.fetch('arity_error');address=literal(message.unpack1('H*'))
        value="(call $new_saved_proc_error (call $string_copy (i32.const #{address}) (i32.const #{message.bytesize})) (i32.const #{ClosureValues::CLASS_IDS.fetch('ArgumentError')}))"
        "(if (i32.and (i32.ne (i32.and (i32.load offset=36 (i32.wrap_i64 (local.get $block))) (i32.const #{ClosureValues::STRICT})) (i32.const 0)) (i32.eq (local.get $argc) (i32.const #{binding.fetch('argc')}))) (then #{emit_control_exit(record,'(i32.const 1)',value,'(i64.const 0)')}))"
      end.join("\n")
    end
    def proc_enter_wat(record)
      destinations=proc_entry_destinations(record)
      passed=@proc_channel_ids&.include?(record['id']) ? set(method_block_slot(record),'(local.get $proc_passed_block)') : ''
      return passed if proc_entry_spec(record)[:optional].zero?
      # mrbc emits optional+1 consecutive JMP instructions after ENTER.
      passed+destinations.each_with_index.map{|pc,index|"(if (i32.eq (local.get $proc_optional) (i32.const #{index})) (then (local.set $pc (i32.const #{pc})) (br $dispatch)))"}.join("\n")
    end

    def request_proc_wat(record,instruction)
      descriptor=request_proc_descriptor(record,instruction)
      flags=(descriptor['strict'] ? ClosureValues::STRICT : 0)|(descriptor['orphan'] ? ClosureValues::ORPHAN : 0)|
        (descriptor['return_home']['scope_kind']=='lambda' ? ClosureValues::LAMBDA_HOME : 0)|
        (descriptor['ruby2_keywords'] ? ClosureValues::RUBY2_KEYWORDS : 0)
      parent=proc_function?(record['id'])
      strict_parent='(i32.ne (i32.and (i32.load offset=36 (i32.wrap_i64 (local.get $block))) (i32.const 1)) (i32.const 0))'
      choose=->(own,inherited){parent ? "(if (result i64) #{strict_parent} (then #{own}) (else #{inherited}))" : own}
      owner=choose.call('(local.get $method_token)','(i64.load offset=56 (i32.wrap_i64 (local.get $block)))')
      home_env=choose.call('(local.get $capture_env)','(i64.load offset=88 (i32.wrap_i64 (local.get $block)))')
      state=parent ? "(if (result i32) #{strict_parent} (then (i32.const 2)) (else (i32.load offset=84 (i32.wrap_i64 (local.get $block)))))" : '(i32.const 2)'
      guard=parent ? "(if (result i64) #{strict_parent} (then (i64.load offset=48 (i32.wrap_i64 (local.get $block)))) (else (i64.load offset=64 (i32.wrap_i64 (local.get $block)))))" : '(i64.const 0)'
      "(call $new_request_proc (i32.const #{descriptor['irep']}) (i32.const #{flags}) (local.get $self) (local.get $capture_env) #{owner} #{guard} #{home_env} #{state})"
    end
    def proc_control_contexts(record)
      context=capture_analysis_context
      return [context] if context && context[:irep]==record['id']
      @capture_context_inputs.values.select{|entry|entry[:context][:irep]==record['id']}.map{|entry|entry[:context]}
    end
    def literal_proc_return?(record)
      saved_closure_profile? && @block_profiles.any?{|profile|profile['block_irep']==record['id'] && profile['return_owner_kind']=='ProcInvocation'}
    end
    def literal_proc_return_target(context)
      owner=context.fetch(:literal_owner_context)
      closure=@saved_closures.fetch(owner.fetch(:proc_object))
      return {kind:'ProcInvocation',irep:owner.fetch(:irep)} if closure.fetch('strict')
      home=closure.fetch('return_home')
      target=home['scope_kind']=='lambda' ? {kind:'ProcInvocation',irep:home.fetch('scope_irep')} : {kind:'LexicalMethodActivation',method_irep:home.fetch('scope_irep')}
      @return_owner_ids << target[:method_irep] if target[:method_irep]
      target
    end
    def literal_proc_return_events(record,instruction)
      proc_control_contexts(record).map do |context|
        owner=context.fetch(:literal_owner_context)
        closure=@saved_closures.fetch(owner.fetch(:proc_object))
        active=Array(context[:active_scopes])
        live=if closure.fetch('strict')
          closure['runtime'] && active.include?(closure.fetch('defining_context').fetch(:scope))
        else
          home=closure.fetch('return_home')
          home.fetch('state')=='request' && active.include?(home.fetch('scope')) && (!closure['return_guard_scope'] || active.include?(closure['return_guard_scope']))
        end
        live ? control_event(record,'RETURN_TO',origins:[instruction['pc']],target:literal_proc_return_target(context),return_sites:[[record['id'],instruction['pc']]]) : control_event(record,'RAISE',origins:['guest-local-jump-error-v1'])
      end
    end
    def literal_proc_return_wat(record,instruction,value)
      @component_roots << 'string.copy';message='unexpected return';address=literal(message.unpack1('H*'))
      error="(call $new_saved_proc_error (call $string_copy (i32.const #{address}) (i32.const #{message.bytesize})) (i32.const #{ClosureValues::CLASS_IDS.fetch('LocalJumpError')}))"
      closure='(i32.wrap_i64 (i64.load offset=24 (call $find_activation (local.get $lexical_owner_token))))'
      defining_env="(i64.load offset=48 #{closure})"
      raised="(local.set $status (i32.const 1)) (local.set $value #{error}) (local.set $target (i64.const 0)) #{emit_raise_result_dispatch(record,instruction['pc'],{'provenances'=>['guest-local-jump-error-v1']})} #{emit_nonzero_result_exit(record)}"
      strict="(if (i32.eqz (i32.load offset=4 (i32.wrap_i64 #{defining_env}))) (then #{emit_pending_return(record,instruction['pc'],value,'(local.get $lexical_owner_token)')}) (else #{raised}))"
      home="(i64.load offset=88 #{closure})";guard="(i64.load offset=64 #{closure})"
      active="(i32.eqz (i32.and (i32.load offset=84 #{closure}) (i32.const #{ClosureValues::INACTIVE_HOME})))"
      home_open="(i32.eqz (i32.load offset=4 (i32.wrap_i64 #{home})))"
      guard_open="(if (result i32) (i64.eqz #{guard}) (then (i32.const 1)) (else (i32.eqz (i32.load offset=4 (i32.wrap_i64 #{guard})))))"
      loose="(if (i32.and (i32.and #{active} #{home_open}) #{guard_open}) (then #{emit_pending_return(record,instruction['pc'],value,"(i64.load offset=56 #{closure})")}) (else #{raised}))"
      "(if (i32.ne (i32.and (i32.load offset=36 #{closure}) (i32.const #{ClosureValues::STRICT})) (i32.const 0)) (then #{strict}) (else #{loose}))"
    end
    def proc_control_events(record,instruction)
      proc_control_contexts(record).map do |context|
        closure=@saved_closures.fetch(context.fetch(:proc_object))
        if closure.fetch('strict')
          control_event(record,'RETURN_TO',origins: [instruction['pc']],
            target: {kind: 'ProcInvocation',irep: record['id']},return_sites: [[record['id'],instruction['pc']]])
        else
          home=instruction['op']=='BREAK' ? closure.fetch('break_home') : closure.fetch('return_home')
          if instruction['op']=='RETURN_BLK' && home.fetch('state')=='request' && Array(context[:active_scopes]).include?(home.fetch('scope')) && (!closure['return_guard_scope'] || Array(context[:active_scopes]).include?(closure['return_guard_scope']))
            control_event(record,'RETURN_TO',origins: [instruction['pc']],target: (home['scope_kind']=='lambda' ? {kind:'ProcInvocation',irep:home.fetch('scope_irep')} : {kind:'LexicalMethodActivation',method_irep:home.fetch('scope_irep')}),return_sites:[[record['id'],instruction['pc']]])
          else
            control_event(record,'RAISE',origins: ['guest-local-jump-error-v1'])
          end
        end
      end
    end
    alias_method :lexical_target_before_saved_proc, :lexical_return_target
    def lexical_return_target(record)
      if literal_proc_return?(record)
        targets=proc_control_contexts(record).map{|context|literal_proc_return_target(context)}.uniq
        raise Unsupported,'literal Proc return lexical owner is ambiguous' unless targets.one?
        return targets.first
      end
      return lexical_target_before_saved_proc(record) unless proc_function?(record['id'])
      targets=proc_control_contexts(record).map do |context|
        home=@saved_closures.fetch(context.fetch(:proc_object)).fetch('return_home')
        home['scope_kind']=='lambda' ? {kind:'ProcInvocation',irep:home.fetch('scope_irep')} : {kind:'LexicalMethodActivation',method_irep:home.fetch('scope_irep')}
      end.uniq
      raise Unsupported,'Proc return lexical owner is ambiguous' unless targets.one?
      targets.first
    end
    def proc_control_wat(record,instruction,value)
      @component_roots << 'string.copy'
      message=instruction['op']=='BREAK' ? 'break from proc-closure' : 'unexpected return'
      address=literal(message.unpack1('H*'))
      error="(call $new_saved_proc_error (call $string_copy (i32.const #{address}) (i32.const #{message.bytesize})) (i32.const #{ClosureValues::CLASS_IDS.fetch('LocalJumpError')}))"
      raised="(local.set $status (i32.const 1)) (local.set $value #{error}) (local.set $target (i64.const 0)) #{emit_raise_result_dispatch(record,instruction['pc'],{'provenances'=>['guest-local-jump-error-v1']})} #{emit_nonzero_result_exit(record)}"
      if instruction['op']=='RETURN_BLK'
        home='(i64.load offset=88 (i32.wrap_i64 (local.get $block)))'
        active="(i32.eqz (i32.and (i32.load offset=84 (i32.wrap_i64 (local.get $block))) (i32.const #{ClosureValues::INACTIVE_HOME})))"
        open_home="(i32.eqz (i32.load offset=4 (i32.wrap_i64 #{home})))"
        owner='(i64.load offset=56 (i32.wrap_i64 (local.get $block)))'
        guard='(i64.load offset=64 (i32.wrap_i64 (local.get $block)))'
        guard_open="(if (result i32) (i64.eqz #{guard}) (then (i32.const 1)) (else (i32.eqz (i32.load offset=4 (i32.wrap_i64 #{guard})))))"
        raised="(if (i32.and (i32.and #{active} #{open_home}) #{guard_open}) (then #{emit_pending_return(record,instruction['pc'],value,owner)}) (else #{raised}))"
      end
      "(if (i32.ne (i32.and (i32.load offset=36 (i32.wrap_i64 (local.get $block))) (i32.const #{ClosureValues::STRICT})) (i32.const 0)) (then #{emit_pending_return(record,instruction['pc'],value,'(local.get $method_token)')}) (else #{raised}))"
    end
    alias_method :control_exit_before_saved_proc, :emit_control_exit
    def emit_control_exit(record,status,value,target)
      return control_exit_before_saved_proc(record,status,value,target) unless proc_function?(record['id'])
      # A ProcInvocation is a distinct activation family. Local lambda control
      # is consumed here without reinterpreting it as a method activation.
      "(local.set $value #{value}) (if (i32.and (i32.eq #{status} (i32.const 2)) (i64.eq #{target} (local.get $method_token))) (then (call $validate_proc_invocation (local.get $method_token) (local.get $block) (i32.const #{record['id']})) (call $capture_close_env (local.get $capture_env)) #{method_retirement_wat(record)} (return (i32.const 0) (local.get $value) (i64.const 0)))) (if (i32.eq #{status} (i32.const 2)) (then (call $validate_saved_proc_return_target #{target} (local.get $self)) (call $capture_close_env (local.get $capture_env)) #{method_retirement_wat(record)} (return #{status} (local.get $value) #{target}))) #{control_exit_before_saved_proc(record,status,'(local.get $value)',target)}"
    end

    def saved_closure_profile? = !!@closure_snapshot && @snapshot.key?('closure_contract')
    def proc_function?(id) = saved_closure_profile? && @proc_function_ids&.include?(id)
    def saved_kind(value)
      kind=saved_kind_before_proc(value)
      kind==:closure ? "saved_proc_#{value.fetch('ref')}".to_sym : kind
    end
    def saved_proc_kind?(kind) = kind.to_s.start_with?('saved_proc_')

    def prepare_block_activation!
      return prepare_before_saved_proc! unless saved_closure_profile?
      # Saved/request Proc Values and directly accepted literals keep their
      # own runtime identities while sharing the same control/capture graph.
      @block_profiles=[];@block_function_ids=Set.new;@block_method_ids={}
      @saved_closures=@objects.select{|object|object['kind']=='Closure'}.to_h{|object|[object['id'],object]}
      @proc_function_ids=@saved_closures.values.map{|object|object.fetch('irep')}.to_set
      @common_missing_block_irep=@ireps.length
      @ireps << {'id'=>@common_missing_block_irep,'nlocals'=>2,'nregs'=>2,'ilen'=>5,'children'=>[],'symbols'=>[],'pool'=>[],'catch_handlers'=>[],
        'instructions'=>[{'pc'=>0,'op'=>'ENTER','args'=>[0]},{'pc'=>4,'op'=>'APPNOBLOCK','args'=>[1]}]}
      @proc_function_ids << @common_missing_block_irep
      if @app_instance_profile
        @instance_receivers[@common_missing_block_irep]=@instance_receivers.fetch(@methods.fetch('App#call')).dup
      end
      @request_proc_sites={};@request_proc_descriptors={};@common_block_acceptance_sites={}
      @ireps.each do |record|
        next if @app_instance_profile && !@app_receiver_contexts.key?(record['id'])
        instructions(record).each do |instruction|
          next unless %w[BLOCK LAMBDA].include?(instruction['op'])
          constructor=instructions(record).find{|candidate|((candidate['app_iteration'] && candidate['app_iteration']['block_pc']==instruction['pc']) || (request_proc_constructor?(record,candidate) && call_block_register(candidate)==instruction['args'][0])) && candidate['pc']>instruction['pc']}
          direct_calls=instructions(record).select do |candidate|
            target=(candidate['op']=='SSENDB' && @methods["App##{symbol(record,candidate['args'][1])}"]) || candidate.dig('proc_call_channels','target')
            target && candidate['pc']>instruction['pc'] && common_block_method?(target) &&
              (call_block_register(candidate)==instruction['args'][0] ||
                (proc_api_unique_definition(record,call_block_register(candidate),candidate['pc'])==instruction))
          end
          direct=direct_calls.first
          next unless instruction['op']=='LAMBDA' || constructor || direct
          @request_proc_sites[[record['id'],instruction['pc']]]={code:record.fetch('children').fetch(instruction['args'][1]),strict:instruction.key?('proc_api_strict') ? instruction['proc_api_strict'] : (instruction['op']=='LAMBDA' || (constructor && symbol(record,constructor['args'][1])=='lambda'))}
          @proc_function_ids << @request_proc_sites[[record['id'],instruction['pc']]][:code]
          if direct && instructions(@ireps.fetch(record.fetch('children').fetch(instruction['args'][1]))).any?{|op|op['op']=='BREAK'}
            site=@request_proc_sites[[record['id'],instruction['pc']]]
            site[:direct_call]=[record['id'],direct['pc']]
            # Count arms accept one original Ruby block invocation. Their shared
            # static owner is independent of the arm chosen at runtime.
            accepts=direct['finite_argument_arm'] ? direct_calls.select{|call|call['finite_argument_arm']} : [direct]
            accepts.each do |call|
              call['common_block_acceptance']={'block_register'=>call_block_register(call),'block_irep'=>site[:code]}
              call['common_block_acceptance']['acceptance_site']=site[:direct_call] if call['finite_argument_arm']
              @common_block_acceptance_sites[[record['id'],call['pc']]]=call['common_block_acceptance']
            end
          end
        end
      end
      @lexical_parent_ids=Hash.new{|hash,id|hash[id]=[]}
      @ireps.each{|record|record.fetch('children').each{|child|@lexical_parent_ids[child]<<record['id']}}
      @return_enabled=true # Proc invocation records and method home links.
      @return_owner_ids=Set.new
      literal_sites=@ireps.select{|record|!@app_instance_profile || @app_receiver_contexts.key?(record['id'])}.flat_map{|record|instructions(record).filter_map{|ins|[record,ins] if ins['op']=='BLOCK' && !@request_proc_sites.key?([record['id'],ins['pc']]) && !(@snapshot['schema_version']==4 && @objects.any?{|object|object['kind']=='Hash' && object['default_proc'] && @object_by_id.fetch(object['default_proc']['ref'])['irep']==record['children'][ins['args'][1]]})}}
      unless literal_sites.empty?
        prepare_without_return_bindings!(sites: literal_sites,profile_only: true)
        bind_lexical_return_profiles!
      end
      @capture_enabled=true
      prepare_capture_plan!
      @component_roots << 'capture.env'
      @saved_cell_inputs=@objects.select{|object|object['kind']=='Cell'}.to_h do |cell|
        value=cell.fetch('value');heap=heap_fact_for_snapshot_value(value)
        [[:saved_cell,cell.fetch('id')],CellFact.new(types: TypeSet.new(heap.type.split('|')),
          literals: heap.literals,points_to: heap.points_to,versions: heap.versions,
          expressions: [{'snapshot_cell'=>cell.fetch('id')}])]
      end
      @proc_call_bindings={};@saved_block_calls={};@saved_block_helper_ids=Set.new
      collect_capture_contexts!
    end

    def collect_capture_contexts!
      return collect_before_proc! unless saved_closure_profile? # Only called on this profile below.
      context={irep: @methods.fetch('App#call'),literal: nil,site: [:root],scope: [:root]}
      arguments={1=>CellFact.new(types: TypeSet.new([:env_hash]),expressions: [{'argument'=>[:root,1]}])}
      arguments[0]=CellFact.new(types:TypeSet.new([:instance]),points_to:[@app['id']],expressions:[{'root_self'=>@app['id']}]) if @app_instance_profile
      capture_global_fixedpoint(context,@saved_cell_inputs,arguments)
    end

    def request_proc_constructor?(record,ins)
      return false unless saved_closure_profile? && ins
      if ins['op']=='SSENDB' && %w[proc lambda].include?(symbol(record,ins['args'][1])) && !@methods.key?("App##{symbol(record,ins['args'][1])}")
        raise Unsupported,'Proc constructor arguments are unsupported' unless ins['args'][2]==0
        return true
      end
      if ins['op']=='SENDB' && symbol(record,ins['args'][1])=='new'
        receiver,=trace_move_def(instructions(record),ins['args'][0],ins['pc'])
        if receiver && receiver['op']=='GETCONST' && symbol(record,receiver['args'][1])=='Proc'
          raise Unsupported,'Proc.new arguments are unsupported' unless ins['args'][2]==0
          return true
        end
      end
      false
    end
    def request_proc_descriptor(record,instruction,context=capture_analysis_context)
      site=@request_proc_sites[[record['id'],instruction['pc']]]
      return nil unless site
      unless context
        values=@request_proc_descriptors.select{|key,_|key[0,2]==[record['id'],instruction['pc']]}.values
        raise Unsupported,'request Closure descriptor uncomputed' if values.empty?
        return values.first
      end
      key=[record['id'],instruction['pc'],capture_context_key(context)]
      @request_proc_descriptors[key] ||= begin
        id=1_000_000+@request_proc_descriptors.length
        parent=context[:proc_object] && @saved_closures.fetch(context[:proc_object])
        home=if parent && !parent.fetch('strict') then parent.fetch('return_home')
          else {'scope_irep'=>record['id'],'scope_kind'=>parent ? 'lambda' : 'method','state'=>'request','scope'=>context.fetch(:scope)} end
        guard_scope=if parent && parent.fetch('strict')
          parent['runtime'] ? parent.fetch('defining_context').fetch(:scope) : :inactive
        elsif parent then parent['return_guard_scope'] end
        keyword_ireps=@snapshot.fetch('irep_ruby2_keywords',{})
        flagged=keyword_ireps[site.fetch(:code).to_s] || keyword_ireps[site.fetch(:code)]
        descriptor={'id'=>id,'kind'=>'Closure','irep'=>site.fetch(:code),'strict'=>site.fetch(:strict),'orphan'=>!site.fetch(:strict),
          'ruby2_keywords'=>!!flagged,
          'runtime'=>true,'defining_context'=>context,'return_home'=>home,
          'break_home'=>{'state'=>'inactive'},'return_guard_scope'=>guard_scope,'parent_proc'=>context[:proc_object]}
        descriptor['native_acceptance_target']={kind:'BlockAcceptance',native_site:site[:direct_call],block_irep:site[:code]} if site[:direct_call]
        @saved_closures[id]=descriptor
        @return_owner_ids << home.fetch('scope_irep') if home['state']=='request'
        descriptor
      end
    end
    def proc_closure_from_definition(record,register,pc,context=nil,seen=Set.new)
      return nil unless seen.add?([record['id'],register,pc])
      definition,=trace_move_def(instructions(record),register,pc)
      return nil unless definition
      case definition['op']
      when 'BLOCK','LAMBDA'
        request_proc_descriptor(record,definition,context)
      when 'SSENDB','SENDB'
        if request_proc_constructor?(record,definition)
          proc_closure_from_definition(record,definition['args'][0]+definition['args'][2]+1,definition['pc'],context,seen)
        end
      when 'SSEND','SSEND0'
        child=capture_callee_context(record,definition,context)
        if child
          callee=@ireps.fetch(child.fetch(:irep))
          returns=instructions(callee).select{|candidate|candidate['op']=='RETURN'}
          if returns.one?
            proc_closure_from_definition(callee,returns.first['args'][0],returns.first['pc'],child,seen)
          end
        end
      when 'SEND','SEND0'
        if symbol(record,definition['args'][1])=='call'
          candidates=proc_transfer_bindings(record,definition,context)
          returns=candidates.filter_map do |candidate|
            with_proc_candidate(candidate) do
              child=capture_callee_context(record,definition,context)
              callee=@ireps.fetch(child.fetch(:irep))
              exits=instructions(callee).select{|instruction|instruction['op']=='RETURN'}
              proc_closure_from_definition(callee,exits.first['args'][0],exits.first['pc'],child,seen) if exits.one?
            end
          end.uniq{|closure|closure.fetch('id')}
          returns.first if returns.one?
        end
      when 'LOADGRAPHVALUE'
        value=@graph_values.fetch(definition['args'][1])
        object=value.is_a?(Hash) && @object_by_id[value['ref']]
        object if object && object['kind']=='Closure'
      when 'LOADGRAPHREF'
        object=@object_by_id[definition['args'][1]]
        object if object && object['kind']=='Closure'
      when 'GETIV'
        value=@app['ivars'][symbol(record,definition['args'][1])]
        object=value.is_a?(Hash) && @object_by_id[value['ref']]
        object if object && object['kind']=='Closure'
      when 'INSTANCEGETIV'
        field=definition.fetch('instance_ivar')
        ids=@instance_receivers.fetch(record['id']).fetch('object_ids')
        closures=ids.filter_map do |id|
          value=@object_by_id.fetch(id).fetch('ivars',{})[field.fetch('name')]
          object=value.is_a?(Hash) && @object_by_id[value['ref']]
          object if object && object['kind']=='Closure'
        end.uniq{|object|object['id']}
        closures.first if closures.one? && ids.length==1
      when 'GETUPVAR'
        binding=capture_binding(record,definition)
        key=capture_lexical_key(record,binding,context)
        fact=@capture_input_cells && @capture_input_cells[key]
        ids=fact && fact.types.atoms.select{|kind|saved_proc_kind?(kind)}.flat_map{|kind|saved_object_ids(kind)}.uniq
        @saved_closures[ids.first] if ids && ids.one?
      end
    end
    def proc_reaching_closures(record,register,pc,context,allow_nil: false)
      insns=instructions(record);indices=insns.each_with_index.to_h{|instruction,index|[instruction['pc'],index]}
      predecessors=Hash.new{|hash,key|hash[key]=[]}
      insns.each_with_index do |instruction,index|
        following=insns[index+1]&.fetch('pc') || record['ilen']
        targets=case instruction['op']
          when 'JMP','JMPUW' then [jump_target(instruction,following)]
          when 'JMPIF','JMPNOT','JMPNIL' then [following,jump_target(instruction,following)]
          when 'RETURN','RETURN_BLK','BREAK','RETSELF','RETNIL' then []
          else [following] end
        targets.each{|target|predecessors[target]<<index}
      end
      queue=predecessors[pc].map{|index|[index,register]};seen=Set.new;closures=[];unresolved=false
      nonwrites=%w[ENTER NOP DEBUG JMP JMPUW JMPIF JMPNOT JMPNIL RETURN RETURN_BLK BREAK RETSELF RETNIL SETIV SETUPVAR SETIDX RAISEIF]
      until queue.empty?
        index,reg=queue.shift;next unless seen.add?([index,reg]);instruction=insns.fetch(index)
        if instruction['args'][0]==reg && !nonwrites.include?(instruction['op'])
          if allow_nil && instruction['op']=='LOADNIL'
            closures << nil
          elsif instruction['op']=='MOVE'
            queue.concat(predecessors[instruction['pc']].map{|prior|[prior,instruction['args'][1]]})
            if predecessors[instruction['pc']].empty? && context && context.key?(:saved_block) && instruction['args'][1]==method_block_slot(record)
              closures << (context[:saved_block] ? @saved_closures.fetch(context[:saved_block]) : nil)
            end
          else
            closure=proc_closure_from_definition(record,reg,insns[index+1]&.fetch('pc') || record['ilen'],context)
            closure ? closures << closure : unresolved=true
          end
        else
          previous=predecessors[instruction['pc']]
          if previous.empty?
            if context && context.key?(:saved_block) && reg==method_block_slot(record)
              closures << (context[:saved_block] ? @saved_closures.fetch(context[:saved_block]) : nil)
            else
              unresolved=true
            end
          end
          queue.concat(previous.map{|prior|[prior,reg]})
        end
      end
      raise Unsupported,'Proc receiver has an unresolved reaching alternative' if unresolved && !closures.empty?
      closures.uniq{|closure|closure && closure.fetch('id')}
    end
    def with_proc_candidate(binding)
      previous=@selected_proc_binding;@selected_proc_binding=binding
      yield
    ensure
      @selected_proc_binding=previous
    end
    # Saved lexical self is data, but the current request adapter uses root slots.
    # Admit execution only with exact-root identity, including generated children.
    def admit_proc_root_self!(closure,seen=Set.new)
      return unless @snapshot['schema_version'] == 4
      raise Unsupported, 'Proc lexical self proof is cyclic' unless seen.add?(closure.fetch('id'))
      saved=@objects.find{|object|object['id']==closure['id'] && object['kind']=='Closure'}
      if saved
        valid=saved['self']=={'ref'=>@app.fetch('id')}
      elsif @request_proc_descriptors.values.any?{|descriptor|descriptor.equal?(closure)}
        context=closure.fetch('defining_context')
        owner=context[:proc_object] || context[:saved_block] || context.dig(:literal_owner_context,:proc_object)
        if owner
          admit_proc_root_self!(@saved_closures.fetch(owner),seen)
          valid=true
        else
          scope=context[:scope]
          # Only root and root-dispatched ordinary method contexts introduce self.
          while scope.is_a?(Array) && scope[0]==:method
            scope=scope[2]
          end
          valid=scope==[:root]
        end
      end
      raise Unsupported, 'Proc execution lexical self is not proven exact root' unless valid
    end
    def proc_transfer_bindings(record,ins,context=capture_analysis_context)
      return [] unless saved_closure_profile? && ins
      return [@selected_proc_binding] if @selected_proc_binding && @selected_proc_binding['site']==[record['id'],ins['pc']]
      if !context
        return (@proc_call_bindings.values+@saved_block_calls.values).select{|binding|binding['site']==[record['id'],ins['pc']]}.uniq
      end
      target=%w[SSEND SSEND0 SSENDB].include?(ins['op']) && @methods["App##{symbol(record,ins['args'][1])}"]
      helper=target && (ins['op']=='SSENDB' || common_block_method?(target) || @saved_block_helper_ids.include?(target))
      closures=if ins['op']=='BLKCALL' && context.key?(:saved_block) && !context[:saved_block]
        [common_missing_block_closure(context)]
      elsif ins['op']=='BLKCALL' && context[:saved_block]
        [@saved_closures.fetch(context[:saved_block])]
      elsif (%w[SEND SEND0 SENDB].include?(ins['op']) && symbol(record,ins['args'][1])=='call') || helper
        register=helper ? call_block_register(ins) : ins['args'][0]
        # Once the type transfer has supplied current receiver facts, they
        # supersede snapshot/lexical discovery (which only seeds routing).
        observed=@proc_receiver_candidates && @proc_receiver_candidates[[capture_context_key(context),record['id'],ins['pc']]]
        helper && ins['op']!='SSENDB' ? [nil] : (observed ? observed.map{|id|id && @saved_closures.fetch(id)} : proc_reaching_closures(record,register,ins['pc'],context,allow_nil: !!helper))
      else [] end
      (helper ? closures : closures.compact).map do |closure|
        admit_proc_root_self!(closure) if closure && !closure['missing_block']
        closure_id=closure && closure.fetch('id')
        key=[record['id'],ins['pc'],closure_id,capture_context_key(context)]
        table=helper ? @saved_block_calls : @proc_call_bindings
        table[key] ||= begin
          target=helper ? @methods.fetch("App##{symbol(record,ins['args'][1])}") : closure.fetch('irep')
          @saved_block_helper_ids << target if helper
          {'closure_id'=>closure_id,'irep_id'=>target,'helper'=>!!helper,'missing_block'=>!!(closure && closure['missing_block']),'site'=>[record['id'],ins['pc']]}
        end
      end
    end
    def proc_call_binding(record,ins)
      proc_transfer_bindings(record,ins).find{|binding|!binding['helper']}
    end
    def saved_block_call_binding(record,ins)
      proc_transfer_bindings(record,ins).find{|binding|binding['helper']}
    end
    def capture_callee_contexts(record,ins,context)
      candidates=proc_transfer_bindings(record,ins,context)
      return [capture_callee_context(record,ins,context)].compact if candidates.empty?
      candidates.map{|binding|with_proc_candidate(binding){capture_callee_context(record,ins,context)}}
    end
    def capture_call_transfers(record,ins,cells,arguments,context,ivars=nil)
      candidates=proc_transfer_bindings(record,ins,context)
      return nil if candidates.empty?
      candidates.flat_map do |binding|
        with_proc_candidate(binding) do
          bound=bind_capture_arguments(record,ins,arguments)
          child=capture_callee_context(record,ins,context)
          analysis=capture_analyze_context(child,cells.dup,bound,ivars)
          capture_analysis_variants(analysis,cells,bound,record,ins)
        end
      end
    end
    def capture_payload_arguments(record,ins,arguments,payload)
      key=payload.dig('capture_effects','context_key') || payload['capture_context_key']
      context=key && @capture_context_inputs.fetch(key).fetch(:context)
      return bind_capture_arguments(record,ins,arguments) unless saved_closure_profile? && context
      return arguments unless context[:proc_object]
      binding={'closure_id'=>context.fetch(:proc_object),'irep_id'=>context.fetch(:irep),'site'=>[record['id'],ins['pc']]}
      with_proc_candidate(binding){bind_capture_arguments(record,ins,arguments)}
    end
    def saved_block_helper?(id) = saved_closure_profile? && @saved_block_helper_ids&.include?(id)
    def proc_argc(ins) = %w[SEND0 SSEND0].include?(ins['op']) ? 0 : (ins['op']=='BLKCALL' ? ins['args'][1] : AppKeywordEntry.decode_call(ins['args'][2])[:positional_count])
    def capture_callee_context(record,ins,context)
      return context_before_proc(record,ins,context) unless saved_closure_profile?
      return nil if request_proc_constructor?(record,ins)
      if (binding=saved_block_call_binding(record,ins))
        return {irep: binding.fetch('irep_id'),literal: nil,site: [record['id'],ins['pc']],
          scope: [:saved_block_method,binding.fetch('irep_id'),binding.fetch('closure_id')],saved_block: binding.fetch('closure_id'),active_scopes: Array(context[:active_scopes])+[context.fetch(:scope)]}
      end
      if (binding=proc_call_binding(record,ins))
        closure=@saved_closures.fetch(binding.fetch('closure_id'))
        argc=proc_argc(ins)
        raise Unsupported,'Symbol#to_proc callback currently requires one receiver argument' if @ireps.fetch(binding.fetch('irep_id'))['symbol_block'] && argc!=1
        binding['argc']=argc
        if closure.fetch('strict') || @ireps.fetch(binding.fetch('irep_id'))['curried_proc']
          entry=ClosureValues::PositionalEntry.bind(instructions(@ireps.fetch(binding.fetch('irep_id'))).first.fetch('args').first & ~((31<<2)|(1<<1)),
            Array.new(argc),strict: true,array_elements: ->(_value){nil},make_array: ->(values){values})
          binding['arity_error']=entry[:error]
          binding['optional_supplied']=entry[:optional_supplied] unless entry[:error]
        end
        passed=nil
        if ins['op']=='SENDB'
          passed=proc_reaching_closures(record,call_block_register(ins),ins['pc'],context,allow_nil:true)
          raise Unsupported,'Proc passed block requires one closed producer per context' unless passed.one?
          passed=passed.first && passed.first['id']
        end
        extra=@proc_channel_ids&.include?(binding['irep_id']) ? {saved_block:passed} : {}
        {irep: binding.fetch('irep_id'),literal: nil,site: [record['id'],ins['pc']],
          scope: [:saved_proc,binding.fetch('closure_id'),binding['optional_supplied'],binding['arity_error'],*extra.values],proc_object: binding.fetch('closure_id'),optional_supplied: binding['optional_supplied'],arity_error: binding['arity_error'],argc: argc,active_scopes: Array(context[:active_scopes])+[context.fetch(:scope)]}.merge(extra)
      else
        child=context_before_proc(record,ins,context)
        child && child.merge(scope: [:method,child[:irep],context.fetch(:scope),ins['pc']],active_scopes:Array(context[:active_scopes])+[context.fetch(:scope)],literal_owner_context: context[:proc_object] ? context : context[:literal_owner_context])
      end
    end
    def capture_local_key(record,slot)
      return [record['id'],slot] unless saved_closure_profile?
      context=capture_analysis_context
      [:scope,context ? context.fetch(:scope) : [:emission,record['id']],record['id'],slot]
    end
    def capture_lexical_key(record,binding,context=capture_analysis_context)
      return binding.values_at('owner_irep','local_slot') unless saved_closure_profile?
      context ||= @capture_context_inputs&.values&.find{|entry|entry[:context][:irep]==record['id']}&.fetch(:context)
      if context && context[:proc_object]
        closure=@saved_closures.fetch(context[:proc_object])
        if closure['runtime']
          defining=closure.fetch('defining_context')
          if defining.fetch(:irep)==binding.fetch('owner_irep')
            return [:scope,defining.fetch(:scope),binding.fetch('owner_irep'),binding.fetch('local_slot')]
          end
          return capture_lexical_key(@ireps.fetch(defining.fetch(:irep)),binding.merge('depth'=>binding.fetch('depth')-1),defining)
        end
        env=@object_by_id.fetch(closure.fetch('env').fetch('ref'))
        (binding.fetch('depth')-1).times do
          parent=env['parent'];raise Unsupported,'saved lexical Env chain missing' unless parent
          env=@object_by_id.fetch(parent.fetch('ref'))
        end
        unless env.fetch('scope_irep')==binding.fetch('owner_irep')
          raise Unsupported,'saved lexical Env/code ancestry disagrees'
        end
        entry=env.fetch('cells').find{|item|item.first==binding.fetch('local_slot')}
        raise Unsupported,'saved captured slot missing' unless entry
        cell=entry.last
        [:saved_cell,cell.fetch('ref')]
      else
        owner_context=@capture_context_inputs.values.map{|entry|entry[:context]}.find{|candidate|candidate[:irep]==binding.fetch('owner_irep') && Array(context && context[:active_scopes]).include?(candidate[:scope])}
        owner_context ? [:scope,owner_context.fetch(:scope),binding.fetch('owner_irep'),binding.fetch('local_slot')] : binding.values_at('owner_irep','local_slot')
      end
    end
    def capture_type_entry(record,facts,phase)
      if proc_function?(record['id'])
        # mruby 4 OP_CALL clears registers from original argc+2 through nregs;
        # ENTER then clears nonformal locals and installs the nil block slot.
        # Only those proved slots receive nil facts, never arbitrary unknowns.
        contexts=proc_control_contexts(record)
        maximum_argc=contexts.map{|context|context.fetch(:argc)}.max
        raise Unsupported,'Proc original argument count uncomputed' unless maximum_argc
        nil_slots=((maximum_argc+2)...record.fetch('nregs')).to_a
        nil_slots.concat(((positional_entry_count(record)+2)...record.fetch('nlocals')).to_a)
        nil_slots << positional_entry_count(record)+1 unless @proc_channel_ids&.include?(record['id'])
        nil_slots.uniq.each{|slot|facts[slot]=[TypeSet.new([:nil]),"proc-clear:#{slot}"] if slot<record.fetch('nregs')}
      end
      result=type_entry_before_proc(record,facts,phase)
      if nil_slots
        nil_slots.uniq.each do |slot|
          next if slot>=record.fetch('nregs')
          result[:capture_values][slot]=CellFact.new(types: TypeSet.new([:nil]),literals: [nil],expressions: [{'literal'=>nil,'type'=>'nil'}])
        end
      end
      return result unless saved_closure_profile?
      if saved_block_helper?(record['id']) || @proc_channel_ids&.include?(record['id'])
        contexts=capture_analysis_context ? [capture_analysis_context] : @capture_context_inputs.values.select{|entry|entry[:context][:irep]==record['id']}.map{|entry|entry[:context]}
        ids=contexts.map{|context|context[:saved_block]}.uniq
        slot=method_block_slot(record)
        value=CellFact.new(types:TypeSet.new(ids.map{|id|id ? "saved_proc_#{id}".to_sym : :nil}),expressions:[{'saved_block'=>ids}])
        facts[slot]=[value.types,'saved-block-formal'];result[:capture_values][slot]=value
      end
      # All incoming formal slots are values, including Ruby nil defaults;
      # the existing solver retains ENTRY expressions for substitution.
      (@capture_input_arguments || {}).each do |register,value|
        facts[register]=[value.types,"arg:param#{register}"]
        result[:capture_values][register]=CellFact.new(types: value.types,literals: value.literals,
          points_to: value.points_to,versions: value.versions,expressions: [{'argument'=>[record['id'],register]}]+value.expressions.select{|expression|expression.key?('array_elements')})
      end
      result
    end
    def capture_summary_candidates(record,ins)
      return [] if request_proc_constructor?(record,ins)
      return candidates_before_proc(record,ins) unless saved_closure_profile? && (proc_call_binding(record,ins) || saved_block_call_binding(record,ins))
      if (context=capture_analysis_context) && context[:irep]==record['id']
        capture_callee_contexts(record,ins,context).map do |child|
          key=capture_context_key(child);summary=@capture_producer_summaries&.fetch(key,nil)
          raise Unsupported,"IREP #{record['id']} PC #{ins['pc']}: finalized Proc context uncomputed" unless summary
          [key,summary]
        end
      else
        id=(proc_call_binding(record,ins) || saved_block_call_binding(record,ins)).fetch('irep_id')
        (@capture_producer_summaries || {}).select{|key,_|key[2]==[record['id'],ins['pc']]}.to_a
      end
    end
    def static_call_payloads(record,ins,phase: :finalized)
      return [] if request_proc_constructor?(record,ins)
      return call_payloads_before_proc(record,ins,phase: phase) unless saved_closure_profile? && (proc_call_binding(record,ins) || saved_block_call_binding(record,ins))
      candidates=capture_summary_candidates(record,ins)
      if candidates.empty?
        return UNCOMPUTED_SUMMARY if phase==:provisional
        raise Unsupported,"IREP #{record['id']} PC #{ins['pc']}: finalized Proc summary missing"
      end
      candidates.map{|_,summary|summary.fetch('exits')}
    end
    def raise_transfer_site?(record,ins)
      !!proc_call_binding(record,ins) || !!saved_block_call_binding(record,ins) || transfer_site_before_proc?(record,ins)
    end
    def static_block_order
      return routing_order_before_proc unless saved_closure_profile?
      @capture_context_analyses.keys.map(&:first).uniq
    end
    def ordered_app_methods
      return ordered_before_proc unless saved_closure_profile?
      static_block_order.filter_map{|id|name=@methods.key(id);[name,id] if name && name!='App#initialize'}
    end
    def emit_literal_functions
      return literal_emission_before_proc unless saved_closure_profile?
      @capture_producer_summaries={};@capture_producer_ir={};@capture_producer_transforms={}
      @capture_context_analyses.each_key do |key|
        entry=@capture_context_inputs.fetch(key);context=entry.fetch(:context)
        with_capture_final_context(context,entry) do
          id=context.fetch(:irep);name=@methods.key(id)&.sub('App#','App_') || "App_block_#{id}"
          method_wat(name,id);summary=@method_summaries.fetch(name);summary['capture_context_key']=key
          analysis=@capture_final_analyses.fetch(key)
          @capture_producer_transforms[key]=capture_analysis_variants(analysis,entry[:cells],entry[:arguments],@ireps.fetch(id),{'pc'=>0})
          attach_capture_summary!(summary,key,@capture_producer_transforms[key])
          @capture_producer_summaries[key]=Marshal.load(Marshal.dump(summary))
          @capture_producer_ir[key]=Marshal.load(Marshal.dump(@method_ir.fetch(name)))
        end
      end
      @capture_finalizing_context=nil
      static_block_order.select{|id|proc_function?(id) || @block_function_ids.include?(id)}.map{|id|method_wat("App_block_#{id}",id)}
    end
    def capture_scope_entry_wat(record)
      return scope_entry_before_proc(record) unless proc_function?(record['id'])
      slots=@capture_slots[record['id']].to_a.sort
      parent="(i64.load offset=#{ClosureValues::OFFSETS.fetch(:env)} (i32.wrap_i64 (local.get $block)))"
      ["(local.set $capture_env (call $capture_new_env #{parent} (i32.const #{record['id']}) (i32.const #{slots.length})))",
        *slots.each_with_index.map{|slot,index|"(call $capture_init_slot (local.get $capture_env) (i32.const #{index}) (i32.const #{slot}))"}].join("\n")
    end
    def method_activation_entry_wat(record)
      return activation_entry_before_proc(record) unless proc_function?(record['id'])
      "(local.set $method_token (local.get $caller_token)) (global.set $current_proc_token (local.get $method_token)) (call $validate_proc_invocation (local.get $method_token) (local.get $block) (i32.const #{record['id']}))"
    end
    def method_retirement_wat(record)
      return retirement_before_proc(record) unless proc_function?(record['id'])
      '(global.set $current_proc_token (call $proc_parent (local.get $method_token))) (call $retire_activation (local.get $method_token)) (global.set $proc_active_count (i32.sub (global.get $proc_active_count) (i32.const 1)))'
    end
    def emit_saved_proc_call(record,ins,binding)
      candidates=capture_summary_candidates(record,ins)
      raise Unsupported,'Proc call has no finalized producer' if candidates.empty?
      summaries=candidates.map(&:last);normal=summaries.filter_map{|summary|normal_outcome_if_present!(summary,irep:record['id'],pc:ins['pc'])}
      types=normal.map{|payload|TypeSet.new(payload.fetch('return_type').split('|'))}.reduce{|a,b|a.union(b)}
      if ins['common_block_acceptance']
        summaries.filter_map{|summary|summary.dig('exits','BREAK_TO','value_type')}.each{|value|types=types ? types.union(TypeSet.new(value.split('|'))) : TypeSet.new(value.split('|'))}
      end
      kind=types ? normalize_typeset_kind(types) : :bottom
      effects=Components.merge_effects(summaries.flat_map{|summary|summary.fetch('exits').values.map{|payload|normalize_control_effects(payload.fetch('effects'))}}).transform_keys(&:to_s)
      a=ins['args'][0];argc=proc_argc(ins)
      call_argc,argument_setup=proc_call_argument_buffer(record,ins,binding,effects)
      receiver=ins['app_receiver_binding']&.fetch('receiver_register',nil)
      self_value=receiver ? get(receiver) : '(local.get $self)'
      keyword_setup,keyword_value=(binding['helper'] || ins['proc_call_channels']) ? app_keyword_call_wat(ins) : ['', '(i64.const 0)']
      raw_block=if %w[SSENDB SENDB].include?(ins['op'])
        get(call_block_register(ins))
      else
        '(i64.const 0)'
      end
      # A captured literal/saved Proc is already a Proc. Dynamic arbitrary
      # `&value` coercion needs guest `to_proc` dispatch and is outside strict AOT.
      convert_block=if binding['helper'] && %w[SSENDB SENDB].include?(ins['op'])
        block_register=call_block_register(ins)
        raw_types=@proc_emit_typed_source&.dig(:facts,ins['pc'],block_register)&.first
        atoms=raw_types&.atoms
        unless atoms && !atoms.empty? && atoms.all?{|type|type==:nil || saved_proc_kind?(type)}
          raise Unsupported,"IREP #{record['id']} PC #{ins['pc']} #{ins['op']}: dynamic &value to_proc conversion is unsupported"
        end
        ''
      else
        ''
      end
      invocation=if binding['helper']
        "(call $App_#{symbol(record,ins['args'][1])} (local.get $ctx) #{self_value} (local.get $argv) #{call_argc} #{keyword_value} #{ins['op']=='SSENDB' || ins['op']=='SENDB' ? raw_block : '(i64.const 0)'} (i64.const 0))"
      else
        if ins['op']=='BLKCALL'
          "(if (result i32 i64 i64) (i64.eq #{get(a)} (i64.const 0)) (then (call $no_block_given (local.get $ctx))) (else (call $dispatch_saved_proc (local.get $ctx) #{get(a)} (local.get $argv) #{call_argc} (i64.const 0))))"
        else
          if candidates.any?{|key,_|@proc_channel_ids&.include?(@capture_context_inputs.fetch(key)[:context][:irep])}
            "(call $dispatch_saved_proc_channels (local.get $ctx) #{get(a)} (local.get $argv) #{call_argc} #{keyword_value} #{ins['op']=='SENDB' ? get(call_block_register(ins)) : '(i64.const 0)'})"
          else
            "(call $dispatch_saved_proc (local.get $ctx) #{get(a)} (local.get $argv) #{call_argc} (i64.const 0))"
          end
        end
      end
      acceptance=ins['common_block_acceptance']
      emit=[*(acceptance ? [native_acceptance_entry_wat(get(acceptance['block_register']))] : []),argument_setup,keyword_setup,convert_block,
        invocation,
        '(local.set $target) (local.set $value) (local.set $status)',
        *(acceptance ? ["(if (i32.and (i32.eq (local.get $status) (i32.const 3)) (i64.eq (local.get $target) (local.get $native_acceptance))) (then (call $app_native_accept_validate (local.get $native_acceptance) (local.get $native_owner) #{get(acceptance['block_register'])}) (local.set $status (i32.const 0)) (local.set $target (i64.const 0))))",native_acceptance_exit_wat(get(acceptance['block_register']))] : []),
        *(summaries.any?{|summary|summary.dig('exits','RAISE')} ? [emit_raise_result_dispatch(record,ins['pc'],{'provenances'=>summaries.flat_map{|summary|summary.dig('exits','RAISE','provenances') || []}.uniq})] : []),emit_return_result_dispatch(record,ins['pc']),
        *(!acceptance && summaries.any?{|summary|summary.dig('exits','BREAK_TO')} ? ["(if (i32.eq (local.get $status) (i32.const 3)) (then #{emit_pending_break(record,ins['pc'],'(local.get $value)','(local.get $target)')}))"] : []),
        emit_nonzero_result_exit(record),set(a,'(local.get $value)')].join("\n")
      [kind,effects,emit]
    end
    def literal_dispatch_functions
      return literal_dispatch_before_proc unless saved_closure_profile?
      literal_dispatch_before_proc + [saved_proc_runtime_wat,common_missing_block_runtime_wat]
    end
    def saved_proc_runtime_wat
      cases=(@proc_function_ids.to_a & static_block_order).sort.map do |id|
        modes=@saved_closures.values.select{|closure|closure['irep']==id}.map do |closure|
          (closure.fetch('strict') ? ClosureValues::STRICT : 0) |
            (closure.fetch('orphan') ? ClosureValues::ORPHAN : 0) |
            (closure.fetch('return_home').fetch('scope_kind')=='lambda' ? ClosureValues::LAMBDA_HOME : 0) |
            ((@snapshot.fetch('irep_ruby2_keywords',{}).fetch(closure.fetch('irep').to_s,false) ||
              @snapshot.fetch('irep_ruby2_keywords',{}).fetch(closure.fetch('irep'),false)) ? ClosureValues::RUBY2_KEYWORDS : 0)
        end.uniq
        {'code'=>id,'modes'=>modes}
      end
      ModuleIR::ProcClosureRuntime.runtime_fields(cases:cases,
        channels:!(@proc_channel_ids.nil? || @proc_channel_ids.empty?),literal_return:true)





































































    end
    def generate
      wat=capture_generate_before_proc
      if saved_closure_profile?
        @manifest.delete('block_activation') if @block_profiles.empty?
        @manifest['saved_closure_calls']={'version'=>ClosureValues::VERSION,'dispatch'=>'finite-known-code-contexts',
          'binding_sites'=>@proc_call_bindings.map{|(id,pc),binding|binding.merge('caller_irep'=>id,'pc'=>pc)},
          'snapshot_home_activation'=>'inactive-never-restored','invocation_kind'=>ClosureValues::PROC_INVOCATION_KIND,
          'runtime_parent_offset'=>16,'current_proc_token'=>'request-instance-local',
          'return_target_schema'=>'lexical-return-targets-v2',
          'candidate_transfer'=>'same-input-per-context-then-OutcomeKey-join',
          'request_creation_sites'=>@request_proc_descriptors.map do |(owner,pc,key),descriptor|
            {'owner_irep'=>owner,'pc'=>pc,'context_key'=>key,'code'=>descriptor.fetch('irep'),
             'strict'=>descriptor.fetch('strict'),'orphan'=>descriptor.fetch('orphan'),
             'identity'=>'static-analysis-descriptor-not-runtime-token'}
          end}
      end
      wat
    end
  end
end
