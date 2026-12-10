# frozen_string_literal: true
module ChiburuPrototype
  class WatGenerator
    alias_method :join_before_general_values, :join_saved_candidate_kinds
    def join_saved_candidate_kinds(kinds)
      join_before_general_values(kinds)
    rescue Unsupported
      raise unless @general_dispatch_sites && !@general_dispatch_sites.empty? && !kinds.empty? && (kinds-[:integer,:string,:bool,:nil]).empty?
      TypeSet.new(kinds)
    end
    alias_method :hash_before_general_values, :saved_hash_value_type
    def saved_hash_value_type(kind,key)
      hash_before_general_values(kind,key)
    rescue Unsupported
      raise unless @general_dispatch_sites && !@general_dispatch_sites.empty? && saved_object_ids(kind).length>1
      kinds=saved_object_ids(kind).map{|oid|hash_before_general_values("saved_hash_#{oid}".to_sym,key)}
      join_saved_candidate_kinds(kinds)
    end
    def app_requires_returned_method_dispatch?
      return false unless @app.fetch('ivars',{}).values.any?{|v|v.is_a?(Hash) && @object_by_id[v['ref']]&.fetch('kind')=='Instance'}
      @snapshot.fetch('ireps').any? do |record|
        instructions(record).any? do |ins|
          next false unless %w[SEND SEND0].include?(ins['op'])
          origins=app_reaching_reference_definitions(record,ins['args'][0],ins['pc']).compact
          origins.any?{|origin|%w[SSEND SSEND0].include?(origin['op']) && @methods.key?("App##{symbol(record,origin['args'][1])}")}
        end
      end
    end
    alias_method :pure_dispatch_binding, :app_prepare_duck_binding
    def app_prepare_duck_binding(record,ins,targets)
      return pure_dispatch_binding(record,ins,targets) unless targets.all?{|o|o['kind']=='Instance'}
      found=targets.map{|o|instance_method_lookup(o['class'],symbol(record,ins['args'][1]))}
      if ins.dig('ruby_receiver_proof','arms') && found.all? && found.uniq.length>1
        return {'general'=>true,'arms'=>targets.zip(found).group_by{|o,m|[o['class'],*m]}.map{|(klass,owner,id),members|{'class'=>klass,'owner'=>owner,'target_irep'=>id,'object_ids'=>members.map{|o,_|o['id']}}},'object_ids'=>targets.map{|o|o['id']},'receiver_register'=>(ins['op'].start_with?('SSEND') ? 0 : ins['args'][0]),'method'=>symbol(record,ins['args'][1])}
      end
      return pure_dispatch_binding(record,ins,targets) if found.compact.uniq.length<2
      raise Unsupported,'duck dispatch candidate has no method' unless found.all?
      begin
        pure=pure_dispatch_binding(record,ins,targets)
        integer_fields=pure['arms'].all? do |arm|
          app_duck_fields(arm['expression']).all?{|field|arm['object_ids'].all?{|oid|@object_by_id[oid].fetch('ivars',{})[field].is_a?(Integer)}}
        end
        return pure if integer_fields
      rescue Unsupported
        # The ordinary call contract, rather than the pure-leaf expression
        # interpreter, validates the general alternatives below.
      end
      argc=%w[SEND0 SSEND0].include?(ins['op']) ? 0 : AppKeywordEntry.decode_call(ins['args'][2])[:positional_count]
      found.each do |_owner,id|
        spec=AppKeywordEntry.decode(instructions(@snapshot['ireps'][id]).first['args'][0])
        minimum=spec[:required]+spec[:post]
        raise Unsupported,'duck dispatch positional arity mismatch' unless argc>=minimum && (spec[:rest]>0 || argc<=minimum+spec[:optional])
      end
      @app_returned_reference_requested=true
      {'general'=>true,'arms'=>targets.zip(found).group_by{|o,m|[o['class'],*m]}.map{|(klass,owner,id),members|{'class'=>klass,'owner'=>owner,'target_irep'=>id,'object_ids'=>members.map{|o,_|o['id']}}},'object_ids'=>targets.map{|o|o['id']},'receiver_register'=>(ins['op'].start_with?('SSEND') ? 0 : ins['args'][0]),'method'=>symbol(record,ins['args'][1])}
    end

    def app_expand_general_dispatch!(originals)
      @general_dispatch_sites=[]
      @app_receiver_contexts.each_key do |id|
        record=@ireps[id];list=instructions(record)
        next unless list.any?{|i|i['app_general_dispatch']}
        scale=1000;temp=record['nregs'];record['nregs']+=1
        expanded=[];jump_destinations={};old_bindings=@app_call_bindings.select{|(irep,_),_|irep==id}
        old_bindings.each_key{|key|@app_call_bindings.delete(key)}
        original_source=originals[id]
        list.each_with_index do |ins,n|
          pc=ins['pc'];following=list[n+1]&.fetch('pc') || record['ilen']
          copy=Marshal.load(Marshal.dump(ins));copy['pc']=pc*scale
          if (plan=copy.delete('app_general_dispatch'))
            site={'irep'=>id,'source_pc'=>pc,'entry_pc'=>pc*scale,'method'=>plan['method'],'receiver_register'=>plan['receiver_register'],'object_ids'=>plan['object_ids'],'arms'=>plan['arms']}
            @general_dispatch_sites<<site
            plan['arms'].each_with_index do |arm,index|
              at=pc*scale+index*4
              classifier={'pc'=>at,'op'=>index==plan['arms'].length-1 ? 'APPCLASSGUARD' : 'APPCLASSIS','args'=>[temp,plan['receiver_register'],@snapshot['classes'][arm['class']]['id']],'class_name'=>arm['class']}
              if plan['singleton']
                classifier['op']=index==plan['arms'].length-1 ? 'APPMETHODGUARD' : 'APPMETHODIS'
                classifier['singleton_arm']=arm.merge('method'=>plan['method'])
              end
              classifier['general_dispatch_site']=site if index==0
              expanded<<classifier
              unless index==plan['arms'].length-1
                branch={'pc'=>at+1,'op'=>'JMPNOT','args'=>[temp,0],'class_test'=>{'receiver'=>plan['receiver_register'],'class'=>arm['class']}}
                if plan['singleton']
                  branch.delete('class_test')
                  branch['singleton_class_test']={'receiver'=>plan['receiver_register'],'class'=>arm['class']}
                end
                expanded<<branch;jump_destinations[branch['pc']]=pc*scale+(index+1)*4
              end
              alias_name=@methods.find{|name,target|target==arm['target_irep'] && name.start_with?('App#')}.first.split('#',2).last
              sym=record['symbols'].index(alias_name)||record['symbols'].length.tap{record['symbols']<<alias_name}
              binding=arm.merge('method'=>plan['method'],'receiver_register'=>plan['receiver_register'],'alias'=>alias_name,'guarded_class'=>arm['class'])
              binding['singleton_guarded']=true if plan['singleton']
              call=Marshal.load(Marshal.dump(copy));call['pc']=at+2;call['op']= %w[SEND0 SSEND0].include?(ins['op']) ? 'SSEND0' : 'SSEND';call['args'][1]=sym;call['app_receiver_binding']=binding
              expanded<<call;@app_call_bindings[[id,call['pc']]]=binding
              branch={'pc'=>at+3,'op'=>'JMP','args'=>[0]};expanded<<branch;jump_destinations[branch['pc']]=following*scale
            end
          else
            expanded<<copy
            if copy['app_duck_dispatch'] && copy['app_duck_dispatch']['receiver_read_pc']
              copy['app_duck_dispatch']['receiver_read_pc']*=scale
            end
            if %w[JMP JMPUW JMPIF JMPNOT JMPNIL].include?(ins['op'])
              jump_destinations[copy['pc']]=jump_target(ins,following)*scale
            end
            if (binding=old_bindings[[id,pc]])
              binding=binding.dup
              binding['receiver_read_pc']*=scale if binding['receiver_read_pc']
              binding['receiver_read_pcs']=binding['receiver_read_pcs'].map{|pc|pc && pc*scale} if binding['receiver_read_pcs']
              copy['app_receiver_binding']=binding;@app_call_bindings[[id,copy['pc']]]=binding
            end
          end
        end
        raise Unsupported,'general dispatch expansion exceeds source PC interval' if expanded.map{|i|i['pc']}.uniq.length!=expanded.length
        record['ilen']*=scale
        expanded.each_with_index do |ins,n|
          next unless (dest=jump_destinations[ins['pc']])
          operand=%w[JMP JMPUW].include?(ins['op']) ? 0 : 1
          ins['args'][operand]=dest-(expanded[n+1]&.fetch('pc')||record['ilen'])
          ins['aot_jump_target']=dest
        end
        record['instructions']=expanded
        record.fetch('catch_handlers',[]).each{|h|%w[begin end target].each{|key|h[key]*=scale}}
        # Keep the source catalog used by allocation/reference discovery at
        # the same PC geometry, with raw field opcodes and ordinary calls.
        source=Marshal.load(Marshal.dump(record))
        source['instructions'].each do |i|
          raw=instructions(original_source).find{|o|o['pc']*scale==i['pc']}
          i['op']=raw['op'] if raw && %w[INSTANCEGETIV INSTANCESETIV].include?(i['op'])
        end
        originals[id]=source;@snapshot['ireps'][id]=source
      end
      @app_reference_reaching_cache={}
    end

    def app_capture_receiver_value(record,ins,values)
      if (site=ins['app_new_site'])
        return CellFact.new(types:TypeSet.new([:instance]),points_to:[site['site_id']],expressions:[{'allocation_site'=>site['site_id']}])
      end
      register=ins.fetch('app_receiver_binding')['receiver_register'] || 0
      value=values[register] || CellFact.new(types:TypeSet.new([:self]),expressions:[{'argument'=>[record['id'],0]}])
      value.types.atoms==[:self] ? value.with_types(TypeSet.new([:instance])) : value
    end
    def app_class_test_wat(ins)
      receiver=get(ins['args'][1]);klass=ins['args'][2]
      check="(block (result i32) (if (i32.or (i64.eqz #{receiver}) (i64.ne (i64.and #{receiver} (i64.const 7)) (i64.const 0))) (then unreachable)) (if (i64.gt_u #{receiver} (i64.const 4294967295)) (then unreachable)) (if (i32.ne (i32.load (i32.wrap_i64 #{receiver})) (i32.const 4)) (then unreachable)) (i32.eq (i32.load offset=8 (i32.wrap_i64 #{receiver})) (i32.const #{klass})))"
      ins['op']=='APPCLASSGUARD' ? "(if (i32.eqz #{check}) (then unreachable))" : set(ins['args'][0],"(select (i64.const 6) (i64.const 2) #{check})")
    end

    alias_method :capture_after_before_class_filter, :capture_type_after
    def capture_type_after(record,ins,facts,domain,literals)
      if @app_instance_profile && ins['op']=='LOADSELF' && domain[:capture_values]&.[](0)&.types&.atoms==[:instance]
        value=domain[:capture_values][0];domain[:capture_values][ins['args'][0]]=value;facts[ins['args'][0]]=[value.types,"actual-self:#{record['id']}"];return
      end
      if %w[APPNAMEIS APPNAMEGUARD].include?(ins['op'])
        if ins['op']=='APPNAMEIS' && domain[:capture_values]
          domain[:capture_values][ins['args'][0]]=CellFact.new(types:TypeSet.new([:bool]),expressions:[{'name_test'=>{'register'=>ins['args'][1],'name'=>symbol(record,ins['args'][2])}}])
        end
        return
      end
      if %w[APPCLASSIS APPCLASSGUARD].include?(ins['op'])
        return unless domain[:capture_values]
        if ins['op']=='APPCLASSGUARD'
          app_class_filter!(domain,ins['args'][1],ins['class_name'],true)
        else
          domain[:capture_values][ins['args'][0]]=CellFact.new(types:TypeSet.new([:bool]),expressions:[{'class_test'=>{'receiver'=>ins['args'][1],'class'=>ins['class_name']}}])
        end
        return
      end
      capture_after_before_class_filter(record,ins,facts,domain,literals)
    end
    def app_class_filter!(domain,register,klass,match)
      value=domain[:capture_values]&.[](register);return true unless value
      ids=value.points_to.select{|oid|(@object_by_id[oid]&.fetch('class')==klass)==match}
      return false if !value.points_to.empty? && ids.empty?
      return true if !value.points_to.empty? && ids==value.points_to
      filtered=CellFact.new(types:value.types,literals:value.literals,points_to:ids,versions:value.versions,expressions:[{'class_filter'=>klass,'match'=>match,'sources'=>value.expressions}])
      domain[:capture_values].transform_values!{|v|v.expressions==value.expressions ? filtered : v}
      domain[:cells].transform_values!{|v|v.expressions==value.expressions ? filtered : v}
      true
    end
    alias_method :truth_before_class_filter, :capture_truth_refine
    def capture_truth_refine(last,truth,facts,domain)
      if last['class_test'] && !truth.nil?
        test=last['class_test'];return false unless app_class_filter!(domain,test['receiver'],test['class'],truth)
      end
      truth_before_class_filter(last,truth,facts,domain)
    end
    alias_method :heap_fact_before_class_filter, :capture_heap_fact
    def capture_heap_fact(fact,overrides)
      return heap_fact_before_class_filter(fact,overrides) unless fact.expressions.any?{|e|e['class_filter']}
      fact.expressions.map do |e|
        next heap_fact_before_class_filter(fact,overrides) unless e['class_filter']
        inner=capture_heap_fact(CellFact.new(types:fact.types,literals:fact.literals,points_to:fact.points_to,versions:fact.versions,expressions:e['sources']),overrides)
        ids=inner.points_to.select{|oid|(@object_by_id[oid]&.fetch('class')==e['class_filter'])==e['match']}
        CellFact.new(types:inner.types,literals:inner.literals,points_to:ids,versions:inner.versions,expressions:[e])
      end.reduce{|a,b|a.join(b)}
    end
    alias_method :instantiate_before_class_filter, :capture_instantiate_fact
    def capture_instantiate_fact(fact,cells,arguments,argument_owner: nil)
      return instantiate_before_class_filter(fact,cells,arguments,argument_owner: argument_owner) unless fact.expressions.any?{|e|e['class_filter']}
      fact.expressions.map do |e|
        next instantiate_before_class_filter(CellFact.new(types:fact.types,points_to:fact.points_to,expressions:[e]),cells,arguments,argument_owner:argument_owner) unless e['class_filter']
        inner=capture_instantiate_fact(CellFact.new(types:fact.types,literals:fact.literals,points_to:fact.points_to,versions:fact.versions,expressions:e['sources']),cells,arguments,argument_owner:argument_owner)
        ids=inner.points_to.select{|oid|(@object_by_id[oid]&.fetch('class')==e['class_filter'])==e['match']}
        CellFact.new(types:inner.types,literals:inner.literals,points_to:ids,versions:inner.versions,expressions:[e.merge('sources'=>inner.expressions)])
      end.reduce{|a,b|a.join(b)}
    end
    def app_general_dispatch_heap_proof!(ins,operation,domain,source)
      site=ins['general_dispatch_site'];return unless site
      value=domain.fetch(:capture_values,{})[site['receiver_register']]
      lanes=operation['general_dispatch_lane_proofs'] ||= {}
      lanes[source.inspect]=if !value || value.points_to.empty?
        {'uncomputed'=>true}
      else
        {'types'=>value.types.to_s,'object_ids'=>value.points_to,'candidate_ids'=>site['object_ids']}
      end
      operation['general_dispatch_proof']=if lanes.values.any?{|proof|proof['uncomputed']}
        {'uncomputed'=>true}
      else
        {'types'=>lanes.values.flat_map{|proof|proof['types'].split('|')}.uniq.sort.join('|'),
          'object_ids'=>lanes.values.flat_map{|proof|proof['object_ids']}.uniq.sort,'candidate_ids'=>site['object_ids']}
      end
    end
    alias_method :generate_before_general_dispatch, :generate
    def generate
      wat=generate_before_general_dispatch
      sites=@method_ir.values.flat_map{|m|m['operations']}.select{|o|o['general_dispatch_proof']}
      sites.each do |operation|
        proof=operation['general_dispatch_proof']
        raise Unsupported,'general dispatch current receiver proof is uncomputed' if proof['uncomputed']
        raise Unsupported,'general dispatch requires current Instance-only receiver proof' unless proof['types']=='instance'
        raise Unsupported,'general dispatch receiver outside computed candidates' unless (proof['object_ids']-proof['candidate_ids']).empty?
      end
      @manifest['general_method_dispatch']={'sites'=>@general_dispatch_sites,'proofs'=>sites,'lowering'=>'class-guarded ordinary calls; common control/type/Value/Heap transfers'} if @general_dispatch_sites && !@general_dispatch_sites.empty?
      wat
    end
  end
end
