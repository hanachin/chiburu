# frozen_string_literal: true
module ChiburuPrototype
  class WatGenerator
    alias_method :admit_root_self_before_app_proc, :admit_proc_root_self!
    def admit_proc_root_self!(closure,seen=Set.new)
      return admit_root_self_before_app_proc(closure,seen) unless @app_instance_profile
      saved=@object_by_id[closure['id']]
      if saved && saved['kind']=='Closure'
        receiver=@object_by_id.fetch(saved.fetch('self').fetch('ref'))
        raise Unsupported,'Proc lexical self has no reached instance context' unless receiver['kind']=='Instance' && @instance_layouts.key?(receiver['id']) && @instance_receivers.key?(closure.fetch('irep'))
      elsif closure['runtime']
        context=closure.fetch('defining_context')
        owner=context[:proc_object] || context[:saved_block] || context.dig(:literal_owner_context,:proc_object)
        return admit_proc_root_self!(@saved_closures.fetch(owner),seen) if owner
        raise Unsupported,'request Proc lexical self has no reached instance context' unless @instance_receivers.key?(context.fetch(:irep))
      else
        raise Unsupported,'Proc lexical self identity is unproved'
      end
    end
    alias_method :instance_type_entry_before_app_proc, :instance_type_entry
    def instance_type_entry(record,entry)
      return instance_type_entry_before_app_proc(record,entry) unless @app_instance_profile && proc_function?(record['id'])
      name="App_block_#{record['id']}"
      entry.merge!(@instance_type_entries.fetch(name,{}))
    end
    alias_method :request_proc_descriptor_before_app_namespace, :request_proc_descriptor
    def request_proc_descriptor(record,instruction,context=capture_analysis_context)
      raise Unsupported,'Proc analysis context namespace exhausted' if @app_instance_profile && @request_proc_descriptors.length>=1_000_000
      request_proc_descriptor_before_app_namespace(record,instruction,context)
    end
    alias_method :capture_variants_before_app_instances, :capture_analysis_variants
    def capture_analysis_variants(analysis,incoming,arguments,record,ins)
      variants=capture_variants_before_app_instances(analysis,incoming,arguments,record,ins)
      return variants unless @app_instance_profile
      variants.each do |variant|
        producer_id=variant[:payload]['source_producers'].first['irep_id']
        producer=@ireps.fetch(producer_id)
        fields=instructions(producer).filter_map{|operation|operation['instance_ivar'] if operation['op']=='INSTANCESETIV'}.uniq
        outcomes=analysis.fetch(:exit_values).select{|exit|exit[:outcome].kind==variant[:kind]}.map{|exit|exit[:outcome]}
        if @app_receiver_contexts[producer_id]&.fetch('method')=='initialize' && variant[:kind]=='NORMAL'
          receiver_ids=arguments[0]&.points_to || []
          receiver_ids.each do |oid|
            next unless @object_by_id.fetch(oid)['kind']=='Instance'
            @instance_layouts.fetch(oid)['slots'].each do |slot|
              key=[:instance_content,oid,slot]
              paths=outcomes.flat_map{|outcome|outcome.state.fetch(:capture_writes,[[]])}
              must_write=!paths.empty? && paths.all?{|path|path.any?{|write|write['binding']==key}}
              next if must_write
              old=variant[:payload]['capture_cells'][key] || CellFact.new(types:TypeSet.new([]))
              nil_value=CellFact.new(types:TypeSet.new([:nil]),literals:[nil],expressions:[{'literal'=>nil,'type'=>'nil'}])
              variant[:payload]['capture_cells'][key]=old.join(nil_value)
            end
          end
        end
        entry=@capture_context_inputs.dig(analysis[:capture_context_key],:ivars) || {}
        @instance_type_keys.each do |(oid,selector),key|
          next if oid<0
          final=outcomes.filter_map{|outcome|outcome.state[:facts][key]&.first}.reduce{|left,right|left.union(right)}
          next unless final && !final.atoms.empty? && final!=entry[key]&.first
          fields << {'object_id'=>oid,'name'=>selector}
        end
        fields=fields.uniq{|field|[field['object_id'],field['name']]}
        locations=fields.map{|field|['Instance.ivar',field['object_id'],field['name'],@instance_type_keys.fetch([field['object_id'],field['name']])]}
        (@app_collection_fact_keys || {}).each do |(kind,oid,selector),key|
          final=outcomes.filter_map{|outcome|outcome.state[:facts][key]&.first}.reduce{|left,right|left.union(right)}
          locations << [kind,oid,selector,key] if final && !final.atoms.empty? && final!=entry[key]&.first
        end
        variant[:payload]['content_facts']=locations.filter_map do |kind,oid,selector,key|
          types=outcomes.filter_map{|outcome|outcome.state[:facts][key]&.first}.reduce{|left,right|left.union(right)}
          {'kind'=>kind,'object_id'=>oid,'selector'=>selector,'types'=>types.to_s} if types
        end
      end
      variants
    end
    def app_capture_apply_content(record,ins,facts,payloads)
      binding=ins['app_receiver_binding'] || (ins['splat_scalar_call'] && {'object_ids'=>[]}) || (proc_call_binding(record,ins) && app_proc_receiver_binding(proc_call_binding(record,ins)))
      return unless binding
      items=Array(payloads).flat_map{|payload|Array(payload['content_facts'])}.group_by{|item|[item['kind'],item['object_id'],item['selector']]}
      items.each do |(kind,oid,selector),alternatives|
        incoming=alternatives.map{|item|TypeSet.new(item['types'].split('|'))}.reduce{|left,right|left.union(right)}
        ids=oid<0 && kind=='Instance.ivar' ? binding.fetch('object_ids') : [oid]
        ids.each do |actual|
          key=kind=='Instance.ivar' ? @instance_type_keys.fetch([actual,selector]) : @app_collection_fact_keys.fetch([kind,actual,selector])
          old=facts[key]&.first || TypeSet.new([])
          types=ids.length>1 || app_allocation_many?(actual) ? old.union(incoming) : incoming
          facts[key]=[types,"capture-content-call:#{ins['pc']}:#{key}"]
        end
      end
    end
    alias_method :capture_call_transfers_before_app_instances, :capture_call_transfers
    def capture_call_transfers(record,ins,cells,arguments,context,ivars=nil)
      if @app_instance_profile && ivars
        proc_transfer_bindings(record,ins,context).each do |proc_binding|
          binding=app_proc_receiver_binding(proc_binding)
          id=binding.fetch('target_irep');name="App_block_#{id}"
          target=@instance_receivers.fetch(id).fetch('object_id')
          input=ivars.transform_values(&:dup)
          @instance_layouts.fetch(target)['slots'].each do |slot|
            types=binding['object_ids'].map{|oid|ivars.fetch(@instance_type_keys.fetch([oid,slot])).first}.reduce{|left,right|left.union(right)}
            input[@instance_type_keys.fetch([target,slot])]=[types,"proc-self-entry:#{id}:#{slot}"]
          end
          prior=@app_actual_type_entries.include?(name) ? @instance_type_entries[name] : nil
          @app_actual_type_entries << name
          @instance_type_entries[name]=prior ? join_register_facts(prior,input,ins['pc']) : input
        end
      end
      capture_call_transfers_before_app_instances(record,ins,cells,arguments,context,ivars)
    end
    # Reuse the Cell lane for object content. Keys identify abstract storage
    # locations; runtime instance pointers and physical layouts are unchanged.
    alias_method :capture_entry_before_instance_content, :capture_type_entry
    def capture_type_entry(record,facts,phase)
      domain=capture_entry_before_instance_content(record,facts,phase)
      return domain unless @app_instance_profile && capture_enabled?
      if record['id']==@methods['App#call']
        @instance_type_keys.each do |(oid,slot),_key|
          next if oid<0
          object=@object_by_id.fetch(oid)
          value=object.fetch('ivars',{})[slot]
          heap=@app_allocated_objects.key?(oid) ? HeapFact.new(type:'',literals:[],points_to:[],versions:['unallocated-site']) : heap_fact_for_snapshot_value(value)
          domain[:cells][[:instance_content,oid,slot]] ||= CellFact.new(types:TypeSet.new(heap.type.split('|')),literals:heap.literals,points_to:heap.points_to,expressions:heap.type.empty? ? [] : [{'literal'=>value,'type'=>heap.type}])
        end
      end
      domain
    end
    alias_method :capture_after_before_instance_content, :capture_type_after
    def capture_type_after(record,ins,facts,domain,literals)
      if @app_instance_profile && capture_enabled? && %w[INSTANCEGETIV INSTANCESETIV].include?(ins['op'])
        field=ins.fetch('instance_ivar');ids=domain[:capture_values][0]&.points_to || []
        if ins['op']=='INSTANCESETIV' && !ids.empty?
          value=domain[:capture_values].fetch(ins['args'][0])
          ids.each do |oid|
            key=[:instance_content,oid,field['name']]
            old=domain[:cells][key]
            stored=ids.one? && !app_allocation_many?(oid) ? value : (old ? old.join(value) : value)
            capture_record_write(domain,key,record,ins,stored)
            domain[:capture_writes].each do |path|
              path.last['cardinality']=app_allocation_many?(oid) ? 'abstract-site-many' : 'abstract-site-one'
              path.last['update_strength']=ids.one? && !app_allocation_many?(oid) ? 'strong-single-site' : 'weak-site-join'
            end
          end
        end
        return if ins['op']=='INSTANCEGETIV' && domain[:capture_values][ins['args'][0]]&.expressions&.any?{|expression|expression['instance_content_read']}
      end
      capture_after_before_instance_content(record,ins,facts,domain,literals)
    end
    alias_method :capture_type_before_app_instances, :capture_type_before
    def capture_type_before(record,ins,facts,domain,phase,last:)
      if @app_instance_profile && capture_enabled? && ins['op']=='INSTANCEGETIV'
        field=ins.fetch('instance_ivar');ids=domain[:capture_values][0]&.points_to || []
        values=ids.map{|oid|domain[:cells][[:instance_content,oid,field['name']]]}
        if !values.empty? && values.all? && values.none?{|value|value.types.atoms.empty?}
          value=values.reduce{|left,right|left.join(right)}
          value=CellFact.new(types:value.types,literals:value.literals,points_to:value.points_to,versions:value.versions,expressions:[{'instance_content_read'=>[record['id'],ins['pc']]}])
          domain[:capture_values][ins['args'][0]]=value
          facts[ins['args'][0]]=[value.types,"instance-content-read:#{ins['pc']}"]
          return true
        end
      end
      if @app_instance_profile && ins['app_receiver_binding']
        instance_type_call(record,ins,facts)
      end
      if @app_instance_profile && (proc_binding=proc_call_binding(record,ins))
        binding=app_proc_receiver_binding(proc_binding)
        id=binding.fetch('target_irep');name="App_block_#{id}"
        target=@instance_receivers.fetch(id).fetch('object_id')
        input=facts.select{|key,_|app_type_location_key?(key)}.transform_values(&:dup)
        @instance_layouts.fetch(target)['slots'].each do |slot|
          types=binding['object_ids'].map{|oid|facts.fetch(@instance_type_keys.fetch([oid,slot])).first}.reduce{|left,right|left.union(right)}
          input[@instance_type_keys.fetch([target,slot])]=[types,"proc-self-entry:#{id}:#{slot}"]
        end
        prior=@app_actual_type_entries.include?(name) ? @instance_type_entries[name] : nil
        @app_actual_type_entries << name
        @instance_type_entries[name]=prior ? join_register_facts(prior,input,ins['pc']) : input
      end
      handled=capture_type_before_app_instances(record,ins,facts,domain,phase,last:last)
      if @app_instance_profile && handled && (ins['app_receiver_binding'] || ins['splat_scalar_call'])
        available=control_payload_variants(record,ins,phase:phase)
        normal=available.select{|variant|variant[:kind]=='NORMAL'}.map{|variant|variant[:payload]}
        app_capture_apply_content(record,ins,facts,normal)
        unless normal.empty?
          if (site=ins['app_new_site'])
            value=CellFact.new(types:TypeSet.new([:instance]),points_to:[site['site_id']],expressions:[{'allocation_site'=>site['site_id']}])
            domain[:capture_values][ins['args'][0]]=value
            facts[ins['args'][0]]=[value.types,"new-instance:#{ins['pc']}"]
          end
        end
      end
      handled
    end
    alias_method :capture_type_edge_before_app_instances, :capture_type_edge
    def capture_type_edge(record,ins,transfer,facts,domain,payloads,phase)
      result=capture_type_edge_before_app_instances(record,ins,transfer,facts,domain,payloads,phase)
      app_capture_apply_content(record,ins,facts,payloads) if @app_instance_profile
      result
    end
    def app_proc_receiver_binding(binding)
      if binding['helper']
        caller,pc=binding.fetch('site')
        actual=@app_call_bindings[[caller,pc]]
        ids=actual ? actual.fetch('object_ids') : @instance_receivers.fetch(caller).fetch('object_ids')
        return {'object_ids'=>ids,'target_irep'=>binding.fetch('irep_id'),'proof'=>'method receiver; distinct from passed Proc lexical self'}
      end
      closure=@saved_closures.fetch(binding.fetch('closure_id'))
      if closure['runtime']
        parent=closure.fetch('defining_context')
        owner=parent[:proc_object] || parent[:saved_block] || parent.dig(:literal_owner_context,:proc_object)
        return app_proc_receiver_binding(binding.merge('closure_id'=>owner)) if owner
        ids=@instance_receivers.fetch(parent.fetch(:irep)).fetch('object_ids')
      else
        ids=[closure.fetch('self').fetch('ref')]
      end
      {'object_ids'=>ids,'target_irep'=>binding.fetch('irep_id'),'proof'=>'Closure lexical self; runtime dispatcher loads field40'}
    end
  end
end
