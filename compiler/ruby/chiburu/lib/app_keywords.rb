# frozen_string_literal: true
require_relative 'app_keyword_entry'
module ChiburuPrototype
  class WatGenerator
    def app_proven_empty_keyword_object?(object,seen=Set.new)
      return false unless object && object['kind']=='Hash' && seen.add?(object['id'])
      # A fresh empty Hash or its sealed native copies have no keyword entries.
      # Refuse any reached writer before removing the transport channel.
      mutators=%w[[]= store merge! update replace default_proc= __merge __delete]
      return false if @app_receiver_contexts.keys.any? do |id|
        record=@ireps.fetch(id)
        instructions(record).any?{|ins|ins['op']=='HASHADD' || ins['op']=='HASHCAT' || (ins['op']=='SETIDX' && !ins['array_runtime_concat'] && !ins['array_opcode_source']) || (%w[SEND SEND0 SENDB SSEND SSEND0 SSENDB].include?(ins['op']) && mutators.include?(symbol(record,ins['args'][1])))}
      end
      if object['shape_identity_only']
        site=@app_collection_allocation_sites.fetch(object['allocation_site'])
        if (api=site['hash_api'])
          return api['name']=='dup' && !api['object_ids'].empty? && api['object_ids'].all?{|oid|app_proven_empty_keyword_object?(@object_by_id[oid],seen.dup)}
        end
        record=@ireps.fetch(site['source_irep']);definition=instructions(record).find{|ins|ins['pc']==site['pc']}
        definition && definition['op']=='HASH' && site['pair_registers'].empty?
      else
        false # Saved Hashes can be changed between requests.
      end
    end
    def app_proven_empty_keyword_register?(record,register,pc,seen=Set.new)
      return false unless seen.add?([record['id'],register,pc])
      definition=app_reference_definition(record,register,pc)
      if definition && definition['op']=='SEND0' && symbol(record,definition['args'][1])=='dup' && !instance_method_lookup('Hash','dup')
        return app_proven_empty_keyword_register?(record,register,definition['pc'],seen)
      end
      origins=app_reaching_reference_definitions(record,register,pc,parameters:true)
      spec=@app_keyword_specs[record['id']]
      mutators=%w[[]= store merge! update replace default_proc= __merge __delete]
      writes=@app_receiver_contexts.keys.any?{|id|r=@ireps.fetch(id);instructions(r).any?{|i|%w[HASHADD HASHCAT].include?(i['op']) || (i['op']=='SETIDX' && !i['array_runtime_concat'] && !i['array_opcode_source']) || (%w[SEND SEND0 SENDB SSEND SSEND0 SSENDB].include?(i['op']) && mutators.include?(symbol(r,i['args'][1])))}}
      if !writes && spec && !origins.empty? && origins.all?{|origin|origin && origin['op']=='APPPARAMETER' && origin['args'][0]==(spec[:entry_keyword_slot] || spec[:keyword_slot])}
        incoming=@app_call_bindings.select{|_,binding|binding['target_irep']==record['id']}
        return false if incoming.empty?
        return incoming.all? do |(caller,at),_binding|
          call=instructions(@ireps.fetch(caller)).find{|ins|ins['pc']==at}
          call && (call['dynamic_keyword_register'] ? app_proven_empty_keyword_register?(@ireps.fetch(caller),call['dynamic_keyword_register'],at,seen.dup) : AppKeywordEntry.decode_call(call['args'][2].to_i)[:keyword_count]==0)
        end
      end
      owners=Array(@app_receiver_contexts.dig(record['id'],'object_ids')).map{|oid|@object_by_id.fetch(oid)}
      objects=owners.flat_map{|owner|app_receiver_candidates(record,register,pc,owner)}
      !objects.empty? && objects.all?{|object|app_proven_empty_keyword_object?(object)}
    end

    def prepare_app_keywords!(originals)
      @app_keyword_specs={};@app_keyword_types=Hash.new{|h,k|h[k]={}};@app_keyword_keysets=Hash.new{|h,k|h[k]=[]}
      @app_symbols=@snapshot.fetch('symbols').to_h{|entry|[entry['name'],entry['id']]}
      @app_receiver_contexts.each_key do |id|
        record=@ireps.fetch(id);enter=instructions(record).first
        if enter && enter['op']=='ENTER'
          spec=AppKeywordEntry.decode(enter['args'][0]);spec=spec.merge(entry_keyword_slot:spec[:keyword_slot],entry_block_slot:spec[:block_slot],keyword_slot:record['positional_keyword_slots'][0],block_slot:record['positional_keyword_slots'][1]) if record['positional_keyword_slots'];@app_keyword_specs[id]=spec if spec[:keywords]>0 || spec[:keyword_rest]>0
          @app_dynamic_keyword_targets ||= Set.new
        end
        instructions(record).each do |ins|
          if %w[LOADSYM KARG KEY_P APPSDEF].include?(ins['op'])
            name=symbol(record,ins['args'][1]);@app_symbols[name] ||= @app_symbols.values.max.to_i+1
          end
        end
      end
      keyword_bindings=@app_call_bindings.to_a
      @proc_channel_ids=Set.new
      proc_sites=[]
      @app_receiver_contexts.each do |id,context|
        original=originals.fetch(id)
        instructions(original).each do |source|
          next unless %w[SEND SEND0 SENDB].include?(source['op']) && %w[call []].include?(symbol(original,source['args'][1])) && !instance_method_lookup('Proc','call') && (symbol(original,source['args'][1])!='[]' || !instance_method_lookup('Proc','[]'))
          channel=AppKeywordEntry.decode_call(source['args'][2].to_i)
          definition=app_reference_definition(original,source['args'][0],source['pc'])
          if definition && definition['op']=='GETUPVAR' && (source['op']=='SENDB' || channel[:keyword_count]>0)
            captured_cells=@objects.select{|object|object['kind']=='Closure' && object['irep']==id}.filter_map do |object|
              env=@object_by_id.fetch(object.fetch('env').fetch('ref'))
              definition['args'][2].times{env=@object_by_id.fetch(env.fetch('parent').fetch('ref'))}
              env.fetch('cells').find{|entry|entry.first==definition['args'][1]}&.last&.fetch('ref')
            end
            mutable=@objects.any? do |object|
              next false unless object['kind']=='Closure' && @app_receiver_contexts.key?(object['irep'])
              instructions(originals.fetch(object['irep'])).any? do |write|
                next false unless write['op']=='SETUPVAR'
                env=@object_by_id.fetch(object.fetch('env').fetch('ref'))
                write['args'][2].times{env=@object_by_id.fetch(env.fetch('parent').fetch('ref'))}
                cell=env.fetch('cells').find{|entry|entry.first==write['args'][1]}
                cell && captured_cells.include?(cell.last.fetch('ref'))
              end
            end
            raise Unsupported,'Proc channel target stored in a mutable captured cell requires current code dispatch proof' if mutable
          end
          targets=context['object_ids'].flat_map{|oid|app_receiver_candidates(original,source['args'][0],source['pc'],@object_by_id.fetch(oid))}.uniq{|object|object['id']}
          if targets.empty? && channel[:keyword_count]>0 && !@app_call_bindings.key?([id,source['pc']])
            raise Unsupported,'Proc keyword transport requires a current closed code target'
          end
          next if targets.empty? || targets.any?{|object|object['kind']!='Closure'}
          if symbol(original,source['args'][1])=='[]'
            normalized_record=@ireps.fetch(id)
            index=normalized_record['symbols'].index('call') || normalized_record['symbols'].length.tap{normalized_record['symbols'] << 'call'}
            original['symbols'][index]='call'
            source['args'][1]=index
            normalized=instructions(normalized_record).find{|entry|entry['pc']==source['pc']}
            normalized['args'][1]=index;normalized['proc_bracket_call']=true
            saved_record=@snapshot['ireps'][id]
            saved_record['symbols'][index]='call'
            saved_source=instructions(saved_record).find{|entry|entry['pc']==source['pc']}
            saved_source['args'][1]=index if saved_source
          end
          channel=AppKeywordEntry.decode_call(source['args'][2].to_i)
          targets.map{|object|object['irep']}.uniq.each do |target|
            @proc_channel_ids.add(target) if source['op']=='SENDB' || channel[:keyword_count]>0 || @app_keyword_specs.key?(target)
            proc_sites << [id,source,target]
          end
        end
      end
      proc_sites.each do |id,source,target|
          next unless @proc_channel_ids.include?(target)
          normalized=instructions(@ireps.fetch(id)).find{|entry|entry['pc']==source['pc']}
          normalized['proc_call_channels'] ||= {'target'=>target,'targets'=>[]}
          normalized['proc_call_channels']['targets'] |= [target]
          keyword_bindings << [[id,source['pc']],{'target_irep'=>target}]
      end
      keyword_bindings.each do |(id,pc),binding|
        original=originals.fetch(id);source=instructions(original).find{|ins|ins['pc']==pc}
        raw=%w[SEND0 SSEND0].include?(source['op']) ? 0 : source['args'][2]
        call=AppKeywordEntry.decode_call(raw)
        raise Unsupported,'packed positional/keyword calls unsupported' if call[:packed_positional] || call[:packed_keywords]
        normalized=instructions(@ireps.fetch(id)).find{|ins|ins['pc']==pc}
        if source['dynamic_keyword_register']
          target=binding['target_irep']
          if !app_keyword_method?(target) || app_proven_empty_keyword_register?(original,source['dynamic_keyword_register'],pc)
            raise Unsupported,'keyword channel to positional-only method is unsupported' unless app_proven_empty_keyword_register?(original,source['dynamic_keyword_register'],pc)
            empty_source=app_reference_definition(original,source['dynamic_keyword_register'],pc)
            if empty_source && empty_source['op']=='SEND0' && symbol(original,empty_source['args'][1])=='dup'
              replacement=instructions(@ireps.fetch(id)).find{|entry|entry['pc']==empty_source['pc']}
              replacement['op']='HASH';replacement['args']=[replacement['args'][0],0]
              app_collection_allocation_site(@ireps.fetch(id),replacement)
            end
            normalized.delete('dynamic_keyword_register')
            normalized['keyword_call']={'pairs'=>[],'block_register'=>source['dynamic_block_register']} if source['dynamic_block_register']
            normalized['empty_keyword_channel']={'proof'=>'fresh empty Hash and sealed native copies','source_register'=>source['dynamic_keyword_register']}
            @app_keyword_keysets[target] << []
            next
          end
          normalized['keyword_call']={'pairs'=>[],'packed_register'=>source['dynamic_keyword_register']}
          normalized['keyword_call']['block_register']=source['dynamic_block_register'] if source['dynamic_block_register']
          @app_dynamic_keyword_targets.add(target)
        elsif call[:keyword_count]>0
          raise Unsupported,'keyword channel to positional-only method is unsupported' unless app_keyword_method?(binding['target_irep'])
          pairs=call[:keyword_count].times.map do |index|
            key_register=source['args'][0]+call[:positional_count]+1+index*2
            key=app_reference_definition(original,key_register,pc)
            raise Unsupported,'keyword key requires a proven Symbol literal' unless key && key['op']=='LOADSYM'
            name=symbol(original,key['args'][1]);@app_symbols[name] ||= @app_symbols.values.max.to_i+1
            value_register=key_register+1
            value=app_reference_definition(original,value_register,pc)
            type=value && case value['op'];when 'STRING' then 'string';when /\ALOADI/ then 'integer';when 'LOADNIL' then 'nil';when 'LOADTRUE','LOADFALSE' then 'bool';end
            @app_keyword_types[binding['target_irep']][name]=TypeSet.new((@app_keyword_types[binding['target_irep']][name]&.atoms || [])+[type]) if type
            {'name'=>name,'key_register'=>key_register,'value_register'=>value_register,'symbol_id'=>@app_symbols[name]}
          end
          normalized['keyword_call']={'pairs'=>pairs,'raw_call_operand'=>raw}
          normalized['keyword_call']['block_register']=source['args'][0]+call[:positional_count]+call[:keyword_count]*2+1 if %w[SENDB SSENDB].include?(source['op'])
          normalized['args'][2]=call[:positional_count]
          @app_keyword_keysets[binding['target_irep']] << pairs.map{|p|p['name']}.uniq
        else
          @app_keyword_keysets[binding['target_irep']] << []
        end
      end
      if @app_dynamic_keyword_targets && !@app_dynamic_keyword_targets.empty?
        @component_roots << 'string.copy';@component_roots << 'string.concat'
      end
    end
    alias_method :instance_type_entry_before_keyword_slots, :instance_type_entry
    def instance_type_entry(record,entry)
      instance_type_entry_before_keyword_slots(record,entry)
      if (spec=@app_keyword_specs && @app_keyword_specs[record['id']])
        slot=spec[:entry_keyword_slot] || spec[:keyword_slot]
        objects=@app_parameter_objects && @app_parameter_objects[record['id']][slot]
        type=objects && !objects.empty? ? objects.map{|o|"saved_hash_#{o['id']}"} : [:hash]
        entry[slot]=[TypeSet.new(type),'argument:keywords']
        entry[spec[:entry_block_slot] || spec[:block_slot]] ||= [TypeSet.new([:nil,:block]),'argument:block']
      end
    end
    def method_block_slot(record)
      return @app_keyword_specs[record['id']][:entry_block_slot] || @app_keyword_specs[record['id']][:block_slot] if @app_keyword_specs && @app_keyword_specs[record['id']]
      AppKeywordEntry.decode(instructions(record).first['args'][0])[:block_slot]
    end
    def call_block_register(ins)
      return ins['keyword_call']['block_register'] if ins.dig('keyword_call','block_register')
      call=AppKeywordEntry.decode_call(ins['args'][2].to_i)
      ins['args'][0]+(call[:packed_positional] ? 1 : call[:positional_count])+(call[:packed_keywords] ? 1 : call[:keyword_count]*2)+1
    end
    def app_keyword_method?(id) = !!(@app_keyword_specs && @app_keyword_specs.key?(id))
    def app_keyword_presence(id,name)
      if @app_dynamic_keyword_targets&.include?(id)
        proofs=@app_keyword_presence_proofs&.dig(id,name)
        return [false] if proofs && !proofs.empty? && proofs.values.all? && @app_keyword_keysets[id].none?{|keys|keys.include?(name)}
        return [true,false]
      end
      Array(@app_keyword_keysets[id]).map{|keys|keys.include?(name)}.uniq
    end
    def app_keyword_remaining(id)
      record=@ireps.fetch(id);consumed=instructions(record).select{|ins|ins['op']=='KARG'}.map{|ins|symbol(record,ins['args'][1])}
      @app_keyword_keysets[id].map{|keys|keys-consumed}
    end
    alias_method :graph_symbol_id_before_app_keywords, :graph_symbol_id
    def graph_symbol_id(name)
      return @app_symbols.fetch(name){raise Unsupported,"Symbol #{name.inspect} has no compiled intern proof"} if @app_instance_profile && @app_symbols
      graph_symbol_id_before_app_keywords(name)
    end
    def app_keyword_consumed_objects(record,ins)
      return [] unless @app_parameter_objects && (spec=@app_keyword_specs[record['id']])
      Array(@app_parameter_objects[record['id']][spec[:entry_keyword_slot] || spec[:keyword_slot]]).map{|o|o['id']}
    end
    def app_keyword_consumed_types!(record,ins,state)
      selector=['Symbol',graph_symbol_id(symbol(record,ins['args'][1]))]
      app_keyword_consumed_objects(record,ins).each do |oid|
        default=state[@app_collection_fact_keys[['Hash.default',oid,'value']]]&.first || TypeSet.new([:nil])
        raise Unsupported,'named keyword-rest consumption with non-nil Hash default is unsupported' if !default.atoms.empty? && default.atoms.any?{|atom|atom!=:nil}
        default=TypeSet.new([:nil]) if default.atoms.empty?
        if (key=@app_collection_fact_keys[['Hash.entry',oid,selector]])
          state[key]=[default,"keyword-consumed:#{ins['pc']}"]
        end
        if (key=@app_collection_fact_keys[['Hash.presence',oid,selector]])
          state[key]=[TypeSet.new([:hash_absent]),'keyword-consumed']
        end
      end
    end
    def app_keyword_consumed_heap!(record,ins,state,symbolic)
      selector=['Symbol',graph_symbol_id(symbol(record,ins['args'][1]))]
      app_keyword_consumed_objects(record,ins).each do |oid|
        default=state[['Hash.default',oid,'value']]
        default=heap_fact_for_snapshot_value(nil) if !default || default.type.empty?
        {'Hash.entry'=>default,
         'Hash.presence'=>HeapFact.new(type:'hash_absent',literals:[],points_to:[],versions:['keyword-consumed'])}.each do |kind,fact|
          key=[kind,oid,selector];next unless state.key?(key)
          state[key]=fact;symbolic[key]=[{'source_pc'=>ins['pc'],'fact'=>fact}]
        end
      end
    end
    def app_keyword_call_wat(ins)
      return ['','(i64.const 0)'] unless ins['keyword_call']
      return ['',get(ins['keyword_call']['packed_register'])] if ins['keyword_call']['packed_register']
      pairs=ins['keyword_call']['pairs']
      setup=["(local.set $call_kwargs (call $app_hash_new (i32.const #{pairs.length}) (i64.const 0) (i64.const 0) (i32.const 0)))"]
      pairs.each{|pair|setup << "(drop (call $app_hash_set (local.get $call_kwargs) (i64.const #{pair['symbol_id']*8+3}) #{get(pair['value_register'])}))"}
      [setup.join("\n"),'(local.get $call_kwargs)']
    end
    def app_keyword_entry_wat(record)
      spec=@app_keyword_specs.fetch(record['id'])
      "#{set(spec[:entry_keyword_slot] || spec[:keyword_slot],'(if (result i64) (i64.eqz (local.get $kwargs)) (then (call $app_hash_new (i32.const 0) (i64.const 0) (i64.const 0) (i32.const 0))) (else (local.get $kwargs)))')}\n#{set(spec[:entry_block_slot] || spec[:block_slot],@proc_channel_ids&.include?(record['id']) ? '(local.get $proc_passed_block)' : '(local.get $block)')}"
    end
    def app_keyword_error_key_domain!(oid,seen=Set.new)
      return if seen.include?(oid)
      visited=seen.dup.add(oid);object=@object_by_id.fetch(oid)
      object.fetch('entries',[]).each do |key,_|
        selector=graph_key_selector(key)
        raise Unsupported,'dynamic keyword errors require native scalar key inspection' if selector.is_a?(Array) && selector.first=='Identity'
      end
      @ireps.each do |record|
        instructions(record).each do |ins|
          if (data=ins['collection_operation']) && data['kind']=='Hash.entry' && data['object_ids'].include?(oid) && ins['op']=='APPSETIDX'
            selector=data['selector']
            raise Unsupported,'dynamic keyword errors require native scalar key inspection' if selector.is_a?(Array) && selector.first=='Identity'
            next if selector!='*'
            atoms=ins['keyword_key_atoms'] || []
            raise Unsupported,'dynamic keyword errors require native scalar key inspection' if atoms.empty? || (atoms-%w[string symbol integer nil bool]).any?
          end
          if (site=ins['app_collection_site']) && site['site_id']==oid && site['kind']=='Hash' && (api=ins['hash_api'])
            raise Unsupported,'dynamic keyword error key provenance is unsupported' unless %w[dup clone compact slice except __except new __hash_new].include?(api['name'])
            api['object_ids'].each{|source|app_keyword_error_key_domain!(source,visited)} unless %w[new __hash_new].include?(api['name'])
          end
          if (site=ins['app_collection_site']) && site['site_id']==oid && site['kind']=='Hash' && !ins['hash_api'] && site['pair_registers']
            app_collection_creation_cells(record,ins).each do |cell|
              selector=cell['selector']
              raise Unsupported,'dynamic keyword errors require native scalar key inspection' if selector.is_a?(Array) && selector.first=='Identity'
            end
          end
          if (api=ins['hash_api']) && api['object_ids'].include?(oid) && !ins['app_collection_site']
            if ins['keyword_merge']
              hash_api_arguments(record,ins).each{|argument|argument['object_ids'].each{|source|app_keyword_error_key_domain!(source,visited)}}
              next
            end
            raise Unsupported,'dynamic keyword error key mutation is unsupported' unless %w[clear delete __delete shift length size empty? key? has_key? include? member? [] fetch fetch_values values_at dig assoc rassoc keys values default default_proc default= default_proc= compare_by_identity? frozen? hash eql? == inspect to_s each each_pair each_key each_value].include?(api['name'])
          end
        end
      end
    end
    # Present values are separate from the default returned for absent keys.
    # Only complete native write/copy provenance can narrow that distinction.
    def app_keyword_proven_values(oid,selector,seen=Set.new)
      return TypeSet.new([]) if seen.include?(oid)
      visited=seen.dup.add(oid);object=@object_by_id.fetch(oid);values=TypeSet.new([])
      unless object['shape_identity_only']
        object.fetch('entries',[]).each do |key,value|
          values=values.union(TypeSet.new(heap_fact_for_snapshot_value(value).type.split('|'))) if graph_key_selector(key)==selector
        end
      end
      @ireps.each do |record|
        instructions(record).each do |ins|
          if (data=ins['collection_operation']) && data['kind']=='Hash.entry' && data['object_ids'].include?(oid) && ins['op']=='APPSETIDX' && [selector,'*'].include?(data['selector'])
            types=@app_collection_write_types[['Hash.entry',oid,data['selector']]]
            return nil unless types && !types.empty?
            values=values.union(TypeSet.new(types.split('|')))
          end
          if (site=ins['app_collection_site']) && site['site_id']==oid && site['kind']=='Hash'
            if (api=ins['hash_api'])
              if %w[dup clone compact slice except __except].include?(api['name'])
                api['object_ids'].each do |source|
                  inherited=app_keyword_proven_values(source,selector,visited);return nil unless inherited
                  values=values.union(inherited)
                end
              elsif !%w[new __hash_new].include?(api['name'])
                return nil
              end
            elsif site['pair_registers']
              app_collection_creation_cells(record,ins).each do |cell|
                next unless cell['selector']==selector
                definition=app_reference_definition(record,cell['register'],ins['pc'])
                atom=definition && case definition['op'];when /\ALOADI/ then :integer;when 'STRING' then :string;when 'LOADNIL' then :nil;when 'LOADTRUE','LOADFALSE' then :bool;end
                return nil unless atom
                values=values.union(TypeSet.new([atom]))
              end
            end
          end
          if (api=ins['hash_api']) && api['object_ids'].include?(oid) && !ins['app_collection_site']
            if ins['keyword_merge']
              hash_api_arguments(record,ins).each do |argument|
                argument['object_ids'].each do |source|
                  inherited=app_keyword_proven_values(source,selector,visited);return nil unless inherited
                  values=values.union(inherited)
                end
              end
              next
            end
            return nil unless %w[clear delete __delete shift length size empty? key? has_key? include? member? [] fetch fetch_values values_at dig assoc rassoc keys values default default_proc default= default_proc= compare_by_identity? frozen? hash eql? == inspect to_s each each_pair each_key each_value].include?(api['name'])
          end
        end
      end
      values
    end
    alias_method :instance_type_call_before_app_keywords, :instance_type_call
    def instance_type_call(record,ins,state)
      if ins['keyword_call']
        target=ins.fetch('app_receiver_binding').fetch('target_irep')
        if (register=ins['keyword_call']['packed_register'])
          type=state[register]&.first
          raise Unsupported,'packed keyword source requires current Hash type' unless type && type.atoms.all?{|atom|atom.to_s.start_with?('saved_hash_')}
          ids=type.atoms.flat_map{|atom|saved_object_ids(atom)}
          if @app_keyword_specs[target][:keyword_rest]==0
            %w[String Symbol Integer NilClass TrueClass FalseClass].each{|klass|raise Unsupported,'dynamic keyword error inspection is overridden' if instance_method_lookup(klass,'inspect')}
            ids.each{|oid|app_keyword_error_key_domain!(oid)}
          end
          summary=ids.filter_map{|oid|state[@app_collection_fact_keys[['Hash.entry',oid,'*']]]&.first}.reduce(TypeSet.new([])){|l,r|l.union(r)}
          names=instructions(@ireps.fetch(target)).select{|op|op['op']=='KARG'}.map{|op|symbol(@ireps.fetch(target),op['args'][1])}
          names.each do |name|
            selector=['Symbol',graph_symbol_id(name)]
            proven=ids.map{|oid|app_keyword_proven_values(oid,selector)}
            @app_keyword_presence_proofs ||= Hash.new{|h,k|h[k]=Hash.new{|t,n|t[n]={}}}
            absent=proven.all? && proven.all?{|types|types.atoms.empty?}
            site=[record['id'],ins['pc']];proofs=@app_keyword_presence_proofs[target][name]
            if proofs[site]!=absent then proofs[site]=absent;@instance_type_changed=true end
            values=proven.all? ? proven.reduce(TypeSet.new([])){|l,r|l.union(r)} : summary
            values=summary if values.atoms.empty?
            prior=@app_keyword_types[target][name];joined=prior ? prior.union(values) : values
            if prior!=joined then @app_keyword_types[target][name]=joined;@instance_type_changed=true end
          end
        end
        ins['keyword_call']['pairs'].each do |pair|
          types=state[pair['value_register']]&.first
          raise Unsupported,'keyword value has no current type fact' unless types && !types.atoms.include?(:unknown)
          prior=@app_keyword_types[target][pair['name']];joined=prior ? prior.union(types) : types
          if prior!=joined then @app_keyword_types[target][pair['name']]=joined;@instance_type_changed=true;end
        end
      end
      instance_type_call_before_app_keywords(record,ins,state)
    end
    alias_method :raise_transfer_site_before_app_keywords, :raise_transfer_site?
    def raise_transfer_site?(record,ins)
      return true if app_keyword_method?(record['id']) && ins && %w[KARG KEYEND].include?(ins['op'])
      raise_transfer_site_before_app_keywords(record,ins)
    end
    alias_method :control_payload_variants_before_app_keywords, :control_payload_variants
    def control_payload_variants(record,ins,phase: :finalized)
      if app_keyword_method?(record['id']) && ins && %w[KARG KEYEND].include?(ins['op'])
        valid=ins['op']=='KARG' ? app_keyword_presence(record['id'],symbol(record,ins['args'][1])) : (@app_dynamic_keyword_targets&.include?(record['id']) ? [true,false] : app_keyword_remaining(record['id']).map(&:empty?).uniq)
        return valid.map{|success|{kind:success ? 'NORMAL':'RAISE',target:nil,payload:success ? {'effects'=>{}} : {'provenances'=>['guest-argument-error-v1'],'value_type'=>'argument_error','effects'=>{'allocs'=>['ArgumentError','String'],'raises'=>['ArgumentError'],'control_exits'=>['RAISE']}}}}
      end
      control_payload_variants_before_app_keywords(record,ins,phase:phase)
    end
    alias_method :control_terminal_events_before_app_keywords, :control_terminal_events
    def control_terminal_events(record,last,pending,following,next_pc,phase:)
      if app_keyword_method?(record['id']) && %w[JMPIF JMPNOT].include?(last['op'])
        source=app_reference_definition(record,last['args'][0],last['pc'])
        if source && source['op']=='KEY_P'
          presence=app_keyword_presence(record['id'],symbol(record,source['args'][1]))
          if presence.length==1
            jump=last['op']=='JMPIF' ? presence.first : !presence.first
            target=jump ? jump_target(last,next_pc) : following
            return control_algebra.singleton(control_event(record,'NORMAL',origins:pending.state[:origins].to_a,destinations:[target].compact,action: :continue))
          end
        end
      end
      control_terminal_events_before_app_keywords(record,last,pending,following,next_pc,phase:phase)
    end
    alias_method :guest_exception_provenance_classes_before_app_keywords, :guest_exception_provenance_classes
    def guest_exception_provenance_classes
      mapping=guest_exception_provenance_classes_before_app_keywords
      @app_keyword_specs && !@app_keyword_specs.empty? ? mapping.merge('guest-argument-error-v1'=>'ArgumentError') : mapping
    end
    def app_keyword_error_wat(record,pc,message)
      address=literal(message.unpack1('H*'))
      "(local.set $value (call $app_argument_error (call $string_copy (i32.const #{address}) (i32.const #{message.bytesize}))))\n(local.set $status (i32.const 1)) (local.set $target (i64.const 0))\n#{emit_raise_result_dispatch(record,pc,{'provenances'=>['guest-argument-error-v1']})}\n#{emit_nonzero_result_exit(record)}"
    end
    def app_dynamic_missing_keyword_wat(record,ins)
      optional=instructions(record).select{|op|op['op']=='KEY_P'}.map{|op|symbol(record,op['args'][1])}
      names=instructions(record).select{|op|op['op']=='KARG' && op['pc']>=ins['pc']}.map{|op|symbol(record,op['args'][1])}.reject{|name|optional.include?(name)}
      names=[symbol(record,ins['args'][1])] if names.empty?
      copy=->(text){"(call $string_copy (i32.const #{literal(text.unpack1('H*'))}) (i32.const #{text.bytesize}))"}
      body=names.map do |name|
        "(call $app_hash_lookup (local.get $hash) (i64.const #{graph_symbol_id(name)*8+3})) (local.set $value) (local.set $status)
(if (i32.eqz (local.get $status)) (then
(if (local.get $count) (then (local.set $names (call $string_concat (local.get $names) #{copy.call(', ')}))))
(local.set $names (call $string_concat (local.get $names) #{copy.call(name.to_sym.inspect)}))
(local.set $count (i32.add (local.get $count) (i32.const 1)))))"
      end.join("\n")
      helper="app_missing_keywords_#{record['id']}_#{ins['pc']}"
      @dynamic_keyword_missing_helpers ||= {}
      @dynamic_keyword_missing_helpers[helper]="(func $#{helper} (param $hash i64) (result i64) (local $value i64) (local $status i32) (local $count i32) (local $names i64)
(local.set $names #{copy.call('')})
#{body}
(call $string_concat (if (result i64) (i32.eq (local.get $count) (i32.const 1)) (then #{copy.call('missing keyword: ')}) (else #{copy.call('missing keywords: ')})) (local.get $names)))"
      "(local.set $value (call $app_argument_error (call $#{helper} #{get(@app_keyword_specs.fetch(record['id'])[:keyword_slot])})))
(local.set $status (i32.const 1)) (local.set $target (i64.const 0))
#{emit_raise_result_dispatch(record,ins['pc'],{'provenances'=>['guest-argument-error-v1']})}
#{emit_nonzero_result_exit(record)}"
    end
    def dynamic_keyword_error_runtime_wat
      return '' unless @app_dynamic_keyword_targets && !@app_dynamic_keyword_targets.empty?
      copy=->(text){"(call $string_copy (i32.const #{literal(text.unpack1('H*'))}) (i32.const #{text.bytesize}))"}
      symbols=@app_symbols.map{|name,id|"(if (i64.eq (local.get $key) (i64.const #{id*8+3})) (then (return #{copy.call(name.to_sym.inspect)})))"}.join("\n")
      <<~WAT
        (func $app_keyword_key_inspect (param $key i64) (result i64)
          (local $p i32) (local $n i32) (local $i i32) (local $out i32) (local $j i32) (local $c i32)
          #{symbols}
          (if (i64.eqz (local.get $key)) (then (return #{copy.call('nil')})))
          (if (i64.eq (local.get $key) (i64.const 2)) (then (return #{copy.call('false')})))
          (if (i64.eq (local.get $key) (i64.const 6)) (then (return #{copy.call('true')})))
          (if (i64.eq (i64.and (local.get $key) (i64.const 7)) (i64.const 1)) (then (return (call $app_integer_to_s (local.get $key)))))
          (local.set $p (i32.wrap_i64 (local.get $key)))
          (if (i32.ne (i32.load (local.get $p)) (i32.const 1)) (then unreachable))
          (local.set $n (i32.load offset=32 (local.get $p)))
          (local.set $out (call $alloc (i32.add (i32.mul (local.get $n) (i32.const 6)) (i32.const 2))))
          (i32.store8 (local.get $out) (i32.const 34)) (local.set $j (i32.const 1))
          (block $done (loop $loop
            (br_if $done (i32.ge_u (local.get $i) (local.get $n)))
            (local.set $c (i32.load8_u (i32.add (i32.add (local.get $p) (i32.const 48)) (local.get $i))))
            (if (i32.or (i32.eq (local.get $c) (i32.const 34)) (i32.eq (local.get $c) (i32.const 92)))
              (then (i32.store8 (i32.add (local.get $out) (local.get $j)) (i32.const 92)) (local.set $j (i32.add (local.get $j) (i32.const 1)))))
            (if (i32.or (i32.lt_u (local.get $c) (i32.const 32)) (i32.eq (local.get $c) (i32.const 127)))
              (then
                (i32.store8 (i32.add (local.get $out) (local.get $j)) (i32.const 92)) (local.set $j (i32.add (local.get $j) (i32.const 1)))
                (if (i32.or (i32.eq (local.get $c) (i32.const 27)) (i32.or (i32.eq (local.get $c) (i32.const 13)) (i32.or (i32.eq (local.get $c) (i32.const 12)) (i32.or (i32.eq (local.get $c) (i32.const 11)) (i32.or (i32.eq (local.get $c) (i32.const 10)) (i32.or (i32.eq (local.get $c) (i32.const 9)) (i32.or (i32.eq (local.get $c) (i32.const 8)) (i32.or (i32.eq (local.get $c) (i32.const 7)) (i32.const 0)))))))))
                  (then (local.set $c (select (i32.const 97) (select (i32.const 98) (select (i32.const 116) (select (i32.const 110) (select (i32.const 118) (select (i32.const 102) (select (i32.const 114) (select (i32.const 101) (local.get $c) (i32.eq (local.get $c) (i32.const 27))) (i32.eq (local.get $c) (i32.const 13))) (i32.eq (local.get $c) (i32.const 12))) (i32.eq (local.get $c) (i32.const 11))) (i32.eq (local.get $c) (i32.const 10))) (i32.eq (local.get $c) (i32.const 9))) (i32.eq (local.get $c) (i32.const 8))) (i32.eq (local.get $c) (i32.const 7)))))
                  (else
                    (i32.store8 (i32.add (local.get $out) (local.get $j)) (i32.const 117))
                    (i32.store8 (i32.add (local.get $out) (i32.add (local.get $j) (i32.const 1))) (i32.const 48))
                    (i32.store8 (i32.add (local.get $out) (i32.add (local.get $j) (i32.const 2))) (i32.const 48))
                    (i32.store8 (i32.add (local.get $out) (i32.add (local.get $j) (i32.const 3))) (i32.add (i32.shr_u (local.get $c) (i32.const 4)) (i32.const 48)))
                    (local.set $j (i32.add (local.get $j) (i32.const 4)))
                    (local.set $c (i32.and (local.get $c) (i32.const 15)))
                    (local.set $c (i32.add (local.get $c) (select (i32.const 48) (i32.const 55) (i32.lt_u (local.get $c) (i32.const 10))))))))
              (else
                (if (i32.and (i32.eq (local.get $c) (i32.const 35)) (i32.lt_u (i32.add (local.get $i) (i32.const 1)) (local.get $n)))
                  (then
                    (if (i32.or (i32.eq (i32.load8_u (i32.add (local.get $p) (i32.add (local.get $i) (i32.const 49)))) (i32.const 123))
                          (i32.or (i32.eq (i32.load8_u (i32.add (local.get $p) (i32.add (local.get $i) (i32.const 49)))) (i32.const 36)) (i32.eq (i32.load8_u (i32.add (local.get $p) (i32.add (local.get $i) (i32.const 49)))) (i32.const 64))))
                      (then (i32.store8 (i32.add (local.get $out) (local.get $j)) (i32.const 92)) (local.set $j (i32.add (local.get $j) (i32.const 1)))))))))
            (i32.store8 (i32.add (local.get $out) (local.get $j)) (local.get $c))
            (local.set $j (i32.add (local.get $j) (i32.const 1))) (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $loop)))
          (i32.store8 (i32.add (local.get $out) (local.get $j)) (i32.const 34))
          (call $string_copy (local.get $out) (i32.add (local.get $j) (i32.const 1))))
        (func $app_unknown_keyword_message (param $hash i64) (result i64)
          (local $p i32) (local $n i32) (local $i i32) (local $message i64)
          (local.set $p (call $app_collection_ptr (local.get $hash) (i32.const 3)))
          (local.set $n (i32.load offset=32 (local.get $p)))
          (local.set $message (if (result i64) (i32.eq (local.get $n) (i32.const 1)) (then #{copy.call('unknown keyword: ')}) (else #{copy.call('unknown keywords: ')})))
          (block $done (loop $loop
            (br_if $done (i32.ge_u (local.get $i) (local.get $n)))
            (if (local.get $i) (then (local.set $message (call $string_concat (local.get $message) #{copy.call(', ')}))))
            (local.set $message (call $string_concat (local.get $message) (call $app_keyword_key_inspect (i64.load (i32.add (i32.load offset=40 (local.get $p)) (i32.mul (local.get $i) (i32.const 16)))))))
            (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $loop))) (local.get $message))
      WAT
    end
    alias_method :method_wat_before_dynamic_keyword_literals, :method_wat
    def method_wat(name,id)
      if @app_dynamic_keyword_targets && !@app_dynamic_keyword_targets.empty?
        @component_roots << 'string.copy';@component_roots << 'string.concat'
        dynamic_keyword_error_runtime_wat
      end
      method_wat_before_dynamic_keyword_literals(name,id)
    end
    alias_method :prune_runtime_before_app_keywords, :prune_runtime
    def prune_runtime(wat)
      wat=prune_runtime_before_app_keywords(wat)
      if @app_positional_error_requested || (@app_keyword_specs && !@app_keyword_specs.empty?)
        id=@snapshot.fetch('classes').fetch('ArgumentError').fetch('id')
        runtime=dynamic_keyword_error_runtime_wat+(@dynamic_keyword_missing_helpers || {}).values.join("\n")
        runtime+=<<~WAT
          (func $app_argument_error (param $message i64) (result i64) (local $p i32)
            (local.set $p (call $alloc (i32.const 40)))
            (call $init_header (local.get $p) (i32.const 7) (i32.const 8))
            (i32.store offset=8 (local.get $p) (i32.const #{id}))
            (i64.store offset=32 (local.get $p) (local.get $message)) (i64.extend_i32_u (local.get $p)))
          (func $app_keyword_take (param $h i64) (param $k i64) (result i32 i64)
            (local $p i32) (local $i i32) (local $n i32) (local $v i64) (local $base i32)
            (local.set $p (call $app_collection_ptr (local.get $h) (i32.const 3)))
            (local.set $i (call $app_hash_find (local.get $p) (local.get $k)))
            (if (i32.eqz (local.get $i)) (then (return (i32.const 0) (i64.const 0))))
            (local.set $base (i32.load offset=40 (local.get $p)))
            (local.set $i (i32.div_u (i32.sub (local.get $i) (local.get $base)) (i32.const 16)))
            (local.set $n (i32.load offset=32 (local.get $p)))
            (local.set $v (i64.load offset=8 (i32.add (local.get $base) (i32.mul (local.get $i) (i32.const 16)))))
            (memory.copy (i32.add (local.get $base) (i32.mul (local.get $i) (i32.const 16))) (i32.add (local.get $base) (i32.mul (i32.add (local.get $i) (i32.const 1)) (i32.const 16))) (i32.mul (i32.sub (i32.sub (local.get $n) (local.get $i)) (i32.const 1)) (i32.const 16)))
            (i32.store offset=32 (local.get $p) (i32.sub (local.get $n) (i32.const 1)))
            (i32.const 1) (local.get $v))
        WAT
        wat.insert(wat.rindex(')'),runtime)
      end
      wat
    end
  end
end
