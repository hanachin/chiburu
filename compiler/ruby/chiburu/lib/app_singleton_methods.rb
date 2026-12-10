# frozen_string_literal: true
module ChiburuPrototype
  class WatGenerator
    # A definition catalog bounds executable bodies, not object identities or
    # their current method state. The runtime table uses actual object pointers.
    def prepare_singleton_catalog!
      @singleton_definitions={};@singleton_sites={}
      @snapshot.fetch('ireps').each do |record|
        instructions(record).each do |ins|
          next unless ins['op']=='SDEF'
          name=symbol(record,ins['args'][1]);target=record.fetch('children').fetch(ins['args'][2])
          body=@snapshot.fetch('ireps').fetch(target)
          singleton_entry_contract!(body)
          raise Unsupported,'SDEF lexical capture requires a method-body contract' if instructions(body).any?{|i|%w[GETUPVAR SETUPVAR].include?(i['op'])}
          (@singleton_definitions[name] ||= []) << target
        end
      end
      @singleton_definitions.transform_values!(&:uniq)
    end

    def singleton_entry_contract!(record)
      enter=instructions(record).first
      raise Unsupported,'singleton method body requires ENTER' unless enter && enter['op']=='ENTER'
      spec=AppKeywordEntry.decode(enter['args'][0])
      raise Unsupported,'singleton methods currently require fixed positional entry' unless spec.values_at(:optional,:rest,:post,:keywords,:keyword_rest).all?(&:zero?)
      spec
    end

    def app_discover_singleton_definition!(record,ins,receiver,queue)
      if %w[SENDB SSENDB].include?(ins['op']) && @singleton_definitions.key?(symbol(record,ins['args'][1]))
        raise Unsupported,'singleton method block calls require method-state guarded block lowering'
      end
      return unless ins['op']=='SDEF'
      targets=app_receiver_candidates(record,ins['args'][0],ins['pc'],receiver)
      raise Unsupported,"IREP #{record['id']} PC #{ins['pc']}: SDEF requires proved ordinary Instance receivers" if targets.empty? || targets.any?{|o|o['kind']!='Instance' || o['frozen']}
      target=record.fetch('children').fetch(ins['args'][2]);name=symbol(record,ins['args'][1])
      raise Unsupported,'singleton replacement of the exported root call requires entry dispatch' if name=='call' && targets.any?{|o|o['id']==@app['id']}
      @singleton_sites[[record['id'],ins['pc']]]={'method'=>name,'target_irep'=>target,'object_ids'=>targets.map{|o|o['id']}.uniq}
      @methods["App#singleton_#{target}_#{name}"]=target
      targets.each{|object|queue << [target,object,name]}
    end

    def app_singleton_call_plan(record,ins,targets)
      name=symbol(record,ins['args'][1]);definitions=@singleton_definitions[name]
      return nil unless definitions && !targets.empty? && targets.all?{|o|o['kind']=='Instance'}
      @app_returned_reference_requested=true
      call=%w[SEND0 SSEND0].include?(ins['op']) ? {positional_count:0,keyword_count:0} : AppKeywordEntry.decode_call(ins['args'][2])
      raise Unsupported,'singleton dispatch requires unpacked positional calls' if call[:packed_positional] || call[:packed_keywords] || call[:keyword_count]>0
      variants=[];arms=[]
      targets.each do |object|
        ordinary=instance_method_lookup(object['class'],name)
        # Every reached definition with this name is a conservative alternative.
        # The runtime method guard selects a body using object identity + name.
        ([ordinary&.last].compact+definitions).uniq.each do |source|
          entry=singleton_entry_contract!(@snapshot.fetch('ireps').fetch(source))
          raise Unsupported,'singleton dispatch arity needs method-state-sensitive argument-error lowering' unless entry[:required]==call[:positional_count]
          variants << object.merge('singleton_target_irep'=>source)
          key=[object['class'],source]
          arm=arms.find{|a|[a['class'],a['method_state_irep']]==key}
          unless arm
            arm={'class'=>object['class'],'owner'=>object['class'],'target_irep'=>source,'method_state_irep'=>source,'fallback_irep'=>(ordinary&.last || 0),'object_ids'=>[]}
            arms << arm
          end
          arm['object_ids'] |= [object['id']]
        end
      end
      {'general'=>true,'singleton'=>true,'arms'=>arms,'object_ids'=>targets.map{|o|o['id']}.uniq,
       'receiver_register'=>(ins['op'].start_with?('SSEND') ? 0 : ins['args'][0]),'method'=>name,'targets'=>variants}
    end

    def app_singleton_test_wat(ins)
      arm=ins.fetch('singleton_arm');receiver=get(ins['args'][1])
      klass=@snapshot.fetch('classes').fetch(arm['class']).fetch('id')
      check="(i32.and (i32.eq (i32.load offset=8 (call $app_singleton_receiver #{receiver})) (i32.const #{klass})) (i32.eq (call $app_singleton_get #{receiver} (i32.const #{graph_symbol_id(arm['method'])}) (i32.const #{arm['fallback_irep']})) (i32.const #{arm['method_state_irep']})))"
      ins['op']=='APPMETHODGUARD' ? "(if (i32.eqz #{check}) (then unreachable))" : set(ins['args'][0],"(select (i64.const 6) (i64.const 2) #{check})")
    end

    alias_method :capture_entry_before_method_world, :capture_type_entry
    def capture_type_entry(record,facts,phase)
      domain=capture_entry_before_method_world(record,facts,phase)
      if capture_enabled? && @singleton_definitions && record['id']==@methods['App#call']
        @object_by_id.each do |oid,object|
          next unless object['kind']=='Instance'
          @singleton_definitions.each do |name,definitions|
            # Snapshot objects can retain definitions across exported calls.
            states=@app_allocated_objects.key?(oid) ? [0] : [0,*definitions]
            domain[:cells][[:instance_method,oid,name]] ||= singleton_state_fact(states)
          end
        end
      end
      domain
    end

    def singleton_state_fact(states)
      CellFact.new(types:TypeSet.new([:method_lookup]),literals:states)
    end

    alias_method :capture_before_method_world, :capture_type_before
    def capture_type_before(record,ins,facts,domain,phase,last:)
      if capture_enabled? && ins['op']=='APPSDEF'
        site=ins.fetch('singleton_definition')
        ids=domain[:capture_values][ins['args'][0]]&.points_to || []
        raise Unsupported,'SDEF has no current receiver identity proof' if ids.empty?
        ids.each do |oid|
          key=[:instance_method,oid,site['method']]
          value=singleton_state_fact([site['target_irep']])
          value=domain[:cells].fetch(key,singleton_state_fact([0])).join(value) unless ids.one? && !app_allocation_many?(oid)
          capture_record_write(domain,key,record,ins,value)
        end
      end
      if capture_enabled? && (site=ins['general_dispatch_site']) && ins['singleton_arm'] && site['arms'].any?{|arm|arm['fallback_irep']==0}
        ids=domain[:capture_values][site['receiver_register']]&.points_to || []
        states=ids.map{|oid|domain[:cells][[:instance_method,oid,site['method']]]}
        unless !states.empty? && states.all?{|state|state && !state.literals.empty? && !state.literals.include?(0)}
          raise Unsupported,"singleton call #{site['method']}: method may be absent; NoMethodError lowering required"
        end
      end
      capture_before_method_world(record,ins,facts,domain,phase,last:last)
    end

    alias_method :capture_before_method_guard, :capture_type_after
    def capture_type_after(record,ins,facts,domain,literals)
      if %w[APPMETHODIS APPMETHODGUARD].include?(ins['op'])
        if ins['op']=='APPMETHODGUARD' && domain[:capture_values]
          app_class_filter!(domain,ins['args'][1],ins.fetch('singleton_arm')['class'],true)
        elsif domain[:capture_values]
          domain[:capture_values][ins['args'][0]]=CellFact.new(types:TypeSet.new([:bool]))
        end
        return
      end
      capture_before_method_guard(record,ins,facts,domain,literals)
    end

    alias_method :truth_before_singleton_guard, :capture_truth_refine
    def capture_truth_refine(last,truth,facts,domain)
      if truth && (test=last['singleton_class_test'])
        return false unless app_class_filter!(domain,test['receiver'],test['class'],true)
      end
      truth_before_singleton_guard(last,truth,facts,domain)
    end

    alias_method :prune_before_singleton_methods, :prune_runtime
    def prune_runtime(wat)
      wat=prune_before_singleton_methods(wat)
      wat.insert(wat.rindex(')'),singleton_runtime_wat) if @singleton_definitions && !@singleton_definitions.empty?
      wat
    end

    alias_method :generate_before_singleton_methods, :generate
    def generate
      wat=generate_before_singleton_methods
      if @singleton_definitions && !@singleton_definitions.empty?
        @manifest['singleton_methods']={'version'=>'instance-method-world-v1','storage'=>'lazy singleton class attached to actual receiver; its own definition table; ordinary class as superclass',
          'definitions'=>@singleton_sites.values,'calls'=>'method-state guarded ordinary AOT calls; existing self/arguments/outcome ABI',
          'scope'=>'ordinary mutable Instance; finite known names/bodies; fixed positional entry; absent ordinary method admitted only with definition proof',
          'proof'=>'current receiver points_to; per-object finite Heap method states; runtime method-state read at every affected call',
          'heap_states'=>singleton_heap_state_manifest}
      end
      wat
    end

    def singleton_heap_state_manifest
      (@capture_phase_types || {}).flat_map do |(irep,context),analysis|
        analysis.fetch(:capture_lane_states,{}).flat_map do |(pc,lane),domain|
          domain.fetch(:cells,{}).filter_map do |binding,fact|
            next unless binding.first==:instance_method
            {'irep'=>irep,'context'=>context,'pc'=>pc,'lane'=>lane.kind.to_s,
             'object_id'=>binding[1],'method'=>binding[2],'states'=>fact.literals,
             'ordinary_state'=>0,'cardinality'=>app_allocation_many?(binding[1]) ? 'many' : 'one'}
          end
        end
      end
    end

    def singleton_runtime_wat
      @app_singleton_runtime_ir ||= ModuleIR::NativeFoldedRecipeIR::Template.load(
        File.join(__dir__,'app_singleton_runtime.folded-ir.json')
      )
      @app_singleton_runtime_ir.bind.write_fields
    end
  end
end
