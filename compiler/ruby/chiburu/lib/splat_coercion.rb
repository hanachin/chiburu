# frozen_string_literal: true
module ChiburuPrototype
  class WatGenerator
    SPLAT_SCALARS={'Integer'=>:integer,'String'=>:string,'NilClass'=>:nil,'TrueClass'=>:bool,'FalseClass'=>:bool,'Symbol'=>:symbol}.freeze

    def prepare_splat_scalar_methods!
      @splat_scalar_contexts ||= []
      @splat_scalar_methods ||= {}
      SPLAT_SCALARS.each do |klass,type|
        next unless @snapshot['classes'].key?(klass)
        found=scalar_splat_method_defined?(klass);next unless found
        next if @splat_scalar_methods.key?(klass)
        owner,source_id=found;source=@ireps.fetch(source_id)
        clone=Marshal.load(Marshal.dump(source));id=@ireps.length
        clone['id']=id;clone['splat_scalar_type']=type.to_s;clone['splat_scalar_class']=klass;clone['context_origin_irep']=source_id
        @ireps<<clone
        @snapshot['ireps'].first['children']<<id
        name="splat_#{klass}_#{id}";@methods["App##{name}"]=id
        oid=4_500_000+id
        object={'id'=>oid,'kind'=>'Scalar','class'=>klass,'ivars'=>{},'frozen'=>false}
        @object_by_id[oid]=object
        @splat_scalar_contexts<<[id,object]
        @splat_scalar_methods[klass]={'owner'=>owner,'source_irep'=>source_id,'target_irep'=>id,'alias'=>name,'type'=>type.to_s}
      end
    end

    # Coerce once, then feed an Array-only value to the existing copy/concat.
    # Local branches use the same outcome/type/heap machinery as ordinary RITE.
    def coerce_splat_steps!(record,steps,source,fresh,emit)
      original=fresh.call;test=fresh.call;call=fresh.call
      emit.call('MOVE',[original,source])
      steps.last['splat_coercion']=true
      done=[];wrap=[];empty=[]
      check=lambda do |klass,register=original|
        emit.call('APPCLASSIS',[test,register,0]);steps.last['splat_class']=klass;steps.last['class_name']=klass
      end
      branch=lambda do |op,target=nil,klass=nil,register=original|
        emit.call(op,op=='JMP' ? [0] : [test,0]);entry=steps.last
        entry['splat_class_test']={'class'=>klass,'receiver'=>register} if klass
        entry['splat_jump']=target if target
        entry
      end
      check.call('Array');done<<branch.call('JMPIF',nil,'Array')
      classes=@snapshot['classes'].keys.reject{|klass|klass=='Array'}.select{|klass|(SPLAT_SCALARS.key?(klass) ? scalar_splat_method_defined?(klass) : instance_method_lookup(klass,'to_a'))}
      classes.each do |klass|
        check.call(klass);skip=branch.call('JMPNOT',nil,klass)
        emit.call('MOVE',[call,original])
        name='to_a'
        if (target=@splat_scalar_methods[klass])
          name=target['alias']
        end
        sym=record['symbols'].index(name)||record['symbols'].length.tap{record['symbols']<<name}
        emit.call('SEND0',[call,sym])
        if target
          steps.last['splat_scalar_call']=target.merge('class'=>klass,'receiver_register'=>call)
        else
          steps.last['splat_instance_class']=klass
        end
        # Actual Ruby return determines the conversion, including nil fallback.
        check.call('NilClass',call);wrap<<branch.call('JMPIF',nil,'NilClass',call)
        emit.call('MOVE',[source,call])
        check.call('Array',source)
        ok=branch.call('JMPIF',nil,'Array',source)
        emit.call('APPSPLATERROR',[source]);steps.last['splat_error_class']=klass
        ok['splat_jump']=steps.length
        done<<branch.call('JMP')
        skip['splat_jump']=steps.length
      end
      check.call('NilClass');empty<<branch.call('JMPIF',nil,'NilClass')
      wrap.each{|entry|entry['splat_jump']=steps.length}
      emit.call('ARRAY2',[source,original,1]);steps.last['splat_wrap']=true;done<<branch.call('JMP')
      empty.each{|entry|entry['splat_jump']=steps.length}
      emit.call('ARRAY',[source,0])
      done.each{|entry|entry['splat_jump']=steps.length}
    end

    alias_method :class_test_before_splat, :app_class_test_wat
    def app_class_test_wat(ins)
      return class_test_before_splat(ins) unless (klass=ins['splat_class'])
      value=get(ins['args'][1]);predicate=case klass
      when 'NilClass' then "(i64.eqz #{value})"
      when 'TrueClass' then "(i64.eq #{value} (i64.const 6))"
      when 'FalseClass' then "(i64.eq #{value} (i64.const 2))"
      when 'Integer' then "(i64.eq (i64.and #{value} (i64.const 7)) (i64.const 1))"
      when 'Symbol' then "(i64.eq (i64.and #{value} (i64.const 7)) (i64.const 3))"
      else
        kind={'Array'=>2,'String'=>1,'Float'=>12}.fetch(klass,4)
        test="(i32.eq (i32.load (i32.wrap_i64 #{value})) (i32.const #{kind}))"
        test="(i32.and #{test} (i32.eq (i32.load offset=8 (i32.wrap_i64 #{value})) (i32.const #{@snapshot['classes'].fetch(klass)['id']})))" if kind==4
        "(if (result i32) (i32.and (i64.ne #{value} (i64.const 0)) (i64.eq (i64.and #{value} (i64.const 7)) (i64.const 0))) (then #{test}) (else (i32.const 0)))"
      end
      set(ins['args'][0],"(select (i64.const 6) (i64.const 2) #{predicate})")
    end

    def splat_filter!(test,truth,facts,domain)
      reg=test['receiver'];klass=test['class'];old=facts[reg];return true unless old
      value=domain[:capture_values]&.[](reg)
      atoms=old.first.atoms.select do |atom|
        hit=case klass
        when 'Array' then atom.to_s.start_with?('saved_array_') || atom==:array
        when 'String' then atom==:string || atom.to_s.start_with?('saved_string_')
        when 'TrueClass','FalseClass' then atom==:bool
        when 'Integer','Symbol','NilClass' then atom==SPLAT_SCALARS[klass]
        when 'Float' then atom==:float
        else
          if atom==:instance
            next true if !value || value.points_to.empty?
            next value.points_to.any?{|oid|(@object_by_id[oid]&.fetch('class')==klass)==truth}
          end
          false
        end
        if %w[TrueClass FalseClass].include?(klass) && atom==:bool
          next true if !truth # bool type represents both classes; literals refine below.
        end
        hit==truth
      end
      return false if atoms.empty?
      literals=value && value.literals
      literals=[true,false] if value && literals.empty? && old.first.atoms==[:bool] && %w[TrueClass FalseClass].include?(klass)
      if literals && !literals.empty? && %w[TrueClass FalseClass NilClass].include?(klass)
        expected={'TrueClass'=>true,'FalseClass'=>false,'NilClass'=>nil}[klass]
        selected=literals.select{|literal|(literal==expected)==truth}
        return false if selected.empty? && value.points_to.empty?
      end
      types=TypeSet.new(atoms);identity=old.last
      facts.each{|r,(type,id)|facts[r]=[TypeSet.new(type.atoms & atoms),id] if id==identity}
      if value
        ids=value.points_to.select do |oid|
          obj=@object_by_id[oid];match=if %w[Array String].include?(klass) then obj && obj['kind']==klass else obj && obj['class']==klass end
          !!match==truth
        end
        filtered=CellFact.new(types:types,literals:selected || value.literals,points_to:ids,versions:value.versions,expressions:value.expressions)
        domain[:capture_values].transform_values!{|v|v.expressions==value.expressions ? filtered : v}
        domain[:cells].transform_values!{|v|v.expressions==value.expressions ? filtered : v}
      end
      true
    end
    alias_method :truth_before_splat, :capture_truth_refine
    def capture_truth_refine(last,truth,facts,domain)
      return false if last['splat_class_test'] && !truth.nil? && !splat_filter!(last['splat_class_test'],truth,facts,domain)
      truth_before_splat(last,truth,facts,domain)
    end
    alias_method :capture_after_before_splat, :capture_type_after
    def capture_type_after(record,ins,facts,domain,literals)
      if ins['splat_class']
        domain[:capture_values][ins['args'][0]]=CellFact.new(types:TypeSet.new([:bool]),expressions:[{'splat_test'=>ins['splat_class']}]) if domain[:capture_values]
        return
      end
      capture_after_before_splat(record,ins,facts,domain,literals)
    end
    alias_method :self_type_before_splat, :array_method_self_type
    def array_method_self_type(record)
      record['splat_scalar_type'] ? TypeSet.new([record['splat_scalar_type'].to_sym]) : self_type_before_splat(record)
    end
    alias_method :resolve_send_before_splat, :resolve_scalar_send!
    def resolve_scalar_send!(record,ins,state)
      if (target=ins['splat_scalar_call'])
        type=state.dig(target['receiver_register'],0)
        expected=target['type'].to_sym
        raise Unsupported,'splat scalar call lacks current receiver type proof' unless type && type.atoms==[expected]
        ins['op']='SSEND0'
        ins['scalar_method_lookup']={'class'=>target['class'],'method'=>'to_a','target_irep'=>target['target_irep'],'receiver_register'=>target['receiver_register']}
        return
      end
      resolve_send_before_splat(record,ins,state)
    end
    alias_method :seed_value_before_splat_self, :app_iteration_seed_value
    def app_iteration_seed_value(record,register,pc,receiver)
      definition=app_reference_definition(record,register,pc)
      if record['splat_scalar_type'] && definition && definition['op']=='LOADSELF'
        return HeapFact.new(type:record['splat_scalar_type'],literals:[],points_to:[],versions:['provisional-splat-self'])
      end
      if definition && %w[ADD SUB MUL DIV ADDI SUBI].include?(definition['op'])
        left=app_iteration_seed_value(record,definition['args'][0],definition['pc'],receiver)
        right=%w[ADDI SUBI].include?(definition['op']) ? HeapFact.new(type:'integer',literals:[],points_to:[],versions:[]) : app_iteration_seed_value(record,definition['args'][0]+1,definition['pc'],receiver)
        type=left.type=='integer' && right.type=='integer' ? 'integer' : (definition['op']=='ADD' && left.type=='string' && right.type=='string' ? 'string' : '')
        return HeapFact.new(type:type,literals:[],points_to:[],versions:['provisional-splat-arithmetic']) unless type.empty?
      end
      seed_value_before_splat_self(record,register,pc,receiver)
    end
    def splat_to_a_returns_array_literal?(klass)
      found=instance_method_lookup(klass,'to_a');return false unless found
      record=@snapshot['ireps'].fetch(found.last)
      returns=instructions(record).select{|ins|%w[RETURN RETSELF RETNIL RETTRUE RETFALSE].include?(ins['op'])}
      !returns.empty? && returns.all? do |ret|
        next false unless ret['op']=='RETURN'
        defs=app_reaching_reference_definitions(record,ret['args'][0],ret['pc'])
        !defs.empty? && defs.all?{|ins|ins && %w[ARRAY ARRAY2].include?(ins['op'])}
      end
    end
    alias_method :created_types_before_splat_wrap, :app_collection_created_types!
    def app_collection_created_types!(record,ins,before,state)
      if ins['splat_wrap']
        type=before[ins['args'][1]]&.first
        bad=type&.atoms&.any?{|atom|atom.to_s.start_with?('saved_hash_') || %i[hash range unknown].include?(atom)}
        raise Unsupported,'splat native conversion is not yet supported for Hash/Range or an unknown source' if bad
      end
      created_types_before_splat_wrap(record,ins,before,state)
    end
    alias_method :returned_before_splat, :app_return_objects
    def app_return_objects(record,ins,receiver,seen=Set.new)
      return returned_before_splat(record,ins,receiver,seen) unless (target=ins['splat_scalar_call'])
      callee=@snapshot['ireps'].fetch(target['target_irep']);object=@splat_scalar_contexts.find{|id,_|id==target['target_irep']}.last
      instructions(callee).select{|ret|ret['op']=='RETURN'}.flat_map{|ret|app_receiver_candidates(callee,ret['args'][0],ret['pc'],object,seen)}.uniq{|o|o['id']}
    end
    alias_method :sources_before_splat, :array_runtime_sources
    def array_runtime_sources(record,ins,data)
      return sources_before_splat(record,ins,data) unless instructions(record).any?{|i|i['splat_coercion']}
      context=@app_receiver_contexts.fetch(record['id']);origin=@snapshot['ireps'].fetch(record['id'])
      defs=app_reaching_reference_definitions(origin,data.fetch('source_register'),ins['pc'],parameters:true).compact
      objects=defs.flat_map do |definition|
        if definition['op']=='APPPARAMETER'
          @app_parameter_objects[record['id']][definition['args'][0]]
        elsif %w[ARRAY ARRAY2].include?(definition['op'])
          [app_collection_allocation_site(origin,definition)['object']]
        elsif definition['splat_scalar_call']
          context['object_ids'].flat_map{|oid|app_return_objects(origin,definition,@object_by_id.fetch(oid))}
        elsif definition['op']=='APPSPLATERROR'
          []
        else
          context['object_ids'].flat_map{|oid|app_receiver_candidates(origin,definition['args'][0],definition['pc']+1,@object_by_id.fetch(oid))}
        end
      end.select{|object|object['kind']=='Array'}.uniq{|object|object['id']}
      return sources_before_splat(record,ins,data) if objects.empty?
      objects.map{|object|object['id']}
    end
    alias_method :general_control_before_splat_error, :general_control?
    def general_control?(record)
      (!record.fetch('catch_handlers',[]).empty? && instructions(record).any?{|ins|ins['op']=='APPSPLATERROR'}) || general_control_before_splat_error(record)
    end
    alias_method :transfer_types_before_splat_error, :transfer_value_types
    def transfer_value_types(record,last,input,facts,selector,**options)
      return TypeSet.new([:type_error]) if last['op']=='APPSPLATERROR' && selector=='RAISE'
      transfer_types_before_splat_error(record,last,input,facts,selector,**options)
    end
    def splat_exception_profile?
      @ireps.any?{|record|instructions(record).any?{|ins|ins['op']=='APPSPLATERROR'}}
    end
    alias_method :transfer_site_before_splat_error, :raise_transfer_site?
    def raise_transfer_site?(record,ins)
      (ins && ins['op']=='APPSPLATERROR') || transfer_site_before_splat_error(record,ins)
    end
    alias_method :rescue_class_before_splat_error, :sealed_rescue_class?
    def sealed_rescue_class?(name)
      (splat_exception_profile? && %w[TypeError StandardError Exception].include?(name)) || rescue_class_before_splat_error(name)
    end
    alias_method :exception_matches_before_splat_error, :sealed_exception_matches?
    def sealed_exception_matches?(name,expected)
      return exception_matches_before_splat_error(name,expected) unless splat_exception_profile?
      seen=Set.new
      while name
        return true if name==expected
        raise Unsupported,'cyclic splat exception ancestry' unless seen.add?(name)
        parent=@snapshot['classes'].fetch(name)['super'];name=@snapshot['classes'].find{|_,c|c['id']==parent}&.first
      end
      false
    end
    alias_method :exception_message_before_splat_error, :sealed_exception_message_site?
    def sealed_exception_message_site?(record,ins,kind)
      return true if splat_exception_profile? && %w[SEND SEND0].include?(ins['op']) && symbol(record,ins['args'][1])=='message' && (ins['op']=='SEND0' || ins['args'][2]==0) && !(kind.is_a?(TypeSet) ? kind.atoms : [kind]).empty? && ((kind.is_a?(TypeSet) ? kind.atoms : [kind])-[:type_error,:runtime_error]).empty?
      exception_message_before_splat_error(record,ins,kind)
    end
    alias_method :payloads_before_splat_error, :control_payload_variants
    def control_payload_variants(record,ins,phase: :finalized)
      return [{kind:'RAISE',target:nil,payload:{'provenances'=>['guest-type-error-v1'],'value_type'=>'type_error','return_type'=>'type_error',
        'effects'=>{'allocs'=>['TypeError','String'],'raises'=>['TypeError'],'control_exits'=>['RAISE'],'traps'=>['OOM']}}}] if ins['op']=='APPSPLATERROR'
      payloads_before_splat_error(record,ins,phase:phase)
    end
    alias_method :provenance_before_splat_error, :guest_exception_provenance_classes
    def guest_exception_provenance_classes
      provenance_before_splat_error.merge('guest-type-error-v1'=>'TypeError')
    end
    alias_method :event_value_before_splat_error, :capture_event_value
    def capture_event_value(record,last,domain,selector,payloads)
      return CellFact.new(types:TypeSet.new([:type_error]),expressions:[{'exception'=>'TypeError'}]) if last['op']=='APPSPLATERROR' && selector=='RAISE'
      event_value_before_splat_error(record,last,domain,selector,payloads)
    end
    def splat_error_wat(record,ins)
      message=ins['array_type_error'] || "#{ins['splat_error_class']} cannot be converted to Array";address=literal(message.unpack1('H*'))
      klass=@snapshot['classes'].fetch('TypeError')['id']
      "(local.set $tmp (i64.extend_i32_u (call $alloc (i32.const 40)))) (call $init_header (i32.wrap_i64 (local.get $tmp)) (i32.const 7) (i32.const 8))\n(i32.store offset=8 (i32.wrap_i64 (local.get $tmp)) (i32.const #{klass}))\n(i64.store offset=32 (i32.wrap_i64 (local.get $tmp)) (call $string_copy (i32.const #{address}) (i32.const #{message.bytesize})))\n(local.set $value (local.get $tmp)) (local.set $status (i32.const 1)) (local.set $target (i64.const 0))\n#{emit_raise_result_dispatch(record,ins['pc'],{'provenances'=>['guest-type-error-v1']})}\n#{emit_nonzero_result_exit(record)}"
    end
  end
end
