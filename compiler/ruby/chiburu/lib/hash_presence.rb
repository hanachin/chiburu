# frozen_string_literal: true
module ChiburuPrototype
  class WatGenerator
    alias_method :facts_before_hash_presence, :prepare_app_collection_facts!
    def prepare_app_collection_facts!
      facts_before_hash_presence
      return unless @hash_api_profile
      key=@app_collection_fact_keys.values.min.to_i-1
      @app_receiver_contexts.each_key do |id|
        instructions(@ireps[id]).each do |ins|
          data=ins['hash_api'];next unless data && %w[store fetch fetch_values values_at dig delete __delete key? has_key? include? member? assoc slice slice! except __except].include?(data['name'])
          count=%w[store fetch].include?(data['name']) ? 1 : data['argc']
          (1..count).each do |index|
            selector=hash_api_selector(@ireps[id],ins['args'][0]+index,ins['pc']);next unless selector
            data['object_ids'].each do |oid|
              loc=['Hash.entry',oid,selector];unless @app_collection_fact_keys.key?(loc);@app_collection_fact_keys[loc]=key;key-=1;end
            end
          end
        end
      end
      selectors=@app_collection_fact_keys.keys.select{|kind,_,selector|kind=='Hash.entry' && selector!='*'}.map(&:last).uniq
      (@objects+@app_collection_allocations.values).select{|o|o['kind']=='Hash'}.each do |o|
        selectors.each do |selector|
          loc=['Hash.entry',o['id'],selector];unless @app_collection_fact_keys.key?(loc);@app_collection_fact_keys[loc]=key;key-=1;end
        end
      end
      @app_collection_fact_keys.keys.each do |kind,oid,selector|
        next unless kind=='Hash.entry' && selector!='*'
        loc=['Hash.presence',oid,selector];unless @app_collection_fact_keys.key?(loc);@app_collection_fact_keys[loc]=key;key-=1;end
      end
    end
    alias_method :snapshot_before_hash_presence, :snapshot_heap_facts
    def snapshot_heap_facts
      result=snapshot_before_hash_presence
      return result unless @hash_api_profile
      @app_collection_fact_keys.each_key do |kind,oid,selector|
        next unless kind=='Hash.presence'
        object=@object_by_id.fetch(oid)
        present=object['entries'].any?{|k,_|graph_key_selector(k)==selector}
        result[[kind,oid,selector]]=HeapFact.new(type:object['shape_identity_only'] ? '' : (present ? 'hash_present' : 'hash_absent'),literals:[],points_to:[],versions:['hash-key-presence'])
      end
      result
    end
    alias_method :created_types_before_hash_presence, :app_collection_created_types!
    def app_collection_created_types!(record,ins,before,state)
      return if ins['op']=='APPHASHAPI'
      created_types_before_hash_presence(record,ins,before,state)
      return unless @hash_api_profile && ins['app_collection_site'] && !ins['hash_api'] && ins['app_collection_site']['kind']=='Hash'
      site=ins['app_collection_site'];selectors=app_collection_creation_cells(record,ins).map{|c|c['selector']}
      @app_collection_fact_keys.each do |(kind,oid,selector),key|
        next unless oid==site['site_id']
        state[key]=[TypeSet.new([selectors.include?(selector) ? :hash_present : :hash_absent]),'created-presence'] if kind=='Hash.presence'
        state[key]=[TypeSet.new([:nil]),'created-default'] if kind=='Hash.default'
      end
    end
    alias_method :write_types_before_hash_presence, :app_collection_type_write!
    def app_collection_type_write!(ins,state)
      write_types_before_hash_presence(ins,state)
      data=ins['collection_operation'];return unless @hash_api_profile && data['kind']=='Hash.entry'
      data['object_ids'].each do |oid|
        key=@app_collection_fact_keys[['Hash.presence',oid,data['selector']]]
        state[key]=[TypeSet.new([:hash_present]),'write-presence'] if key
        summary=@app_collection_fact_keys[['Hash.entry',oid,'*']];value=state[ins['args'][0]+2]&.first
        if summary && value;old=state[summary]&.first || TypeSet.new([]);state[summary]=[old.union(value),'hash-value-summary'];end
      end
    end
    alias_method :types_before_hash_presence, :hash_api_transfer_types!
    def hash_api_transfer_types!(record,ins,before,state)
      types_before_hash_presence(record,ins,before,state)
      data=ins['hash_api'];a=ins['args'][0];name=data['name'];targets=ins['app_collection_site'] && ins['app_collection_site']['kind']=='Hash' ? [ins['app_collection_site']['site_id']] : data['object_ids']
      @app_collection_fact_keys.each do |(kind,oid,selector),key|
        next unless kind=='Hash.presence' && targets.include?(oid)
        type=case name
        when 'clear' then TypeSet.new([:hash_absent])
        when 'delete','__delete' then hash_api_selector(record,a+1,ins['pc'])==selector ? TypeSet.new([:hash_absent]) : before[key]&.first
        when 'store' then hash_api_selector(record,a+1,ins['pc'])==selector ? TypeSet.new([:hash_present]) : before[key]&.first
        when 'dup','clone','compact','slice','except','merge','merge!','replace','update','__merge'
          names=name=='replace' ? hash_api_arguments(record,ins) : [data]+hash_api_arguments(record,ins)
          names.flat_map{|source|source['object_ids'].filter_map{|id|before[@app_collection_fact_keys[['Hash.presence',id,selector]]]&.first}}.reduce(TypeSet.new([])){|l,r|l.union(r)}
        else before[key]&.first
        end
        state[key]=[type || TypeSet.new([]),'hash-api-presence']
      end
      if %w[default= default_proc=].include?(name)
        data['object_ids'].each do |oid|
          @app_collection_fact_keys.each do |(kind,id,selector),key|
            next unless kind=='Hash.entry' && oid==id && selector!='*'
            presence=before[@app_collection_fact_keys[['Hash.presence',oid,selector]]]&.first
            state[key]=[before.fetch(a+1).first,'absent-key-default'] if presence&.atoms==[:hash_absent]
          end
        end
      end
    end
    alias_method :heap_before_hash_presence, :app_collection_created!
    def app_collection_created!(record,ins,operation,state,symbolic,capture_before)
      heap_before_hash_presence(record,ins,operation,state,symbolic,capture_before)
      return unless @hash_api_profile
      site=ins['app_collection_site'];data=ins['hash_api'];name=data && data['name'];a=ins['args'][0]
      if site && site['kind']=='Hash' && !data
        selectors=app_collection_creation_cells(record,ins).map{|c|c['selector']}
        state[['Hash.default',site['site_id'],'value']]=heap_fact_for_snapshot_value(nil)
        @app_collection_fact_keys.each_key do |kind,oid,selector|
          next unless kind=='Hash.presence' && oid==site['site_id']
          state[[kind,oid,selector]]=HeapFact.new(type:selectors.include?(selector) ? 'hash_present' : 'hash_absent',literals:[],points_to:[],versions:['created-presence'])
          symbolic[[kind,oid,selector]]=[{'source_pc'=>ins['pc'],'fact'=>state[[kind,oid,selector]]}]
        end
      elsif data
        targets=site && site['kind']=='Hash' ? [site['site_id']] : data['object_ids'];original=state.dup
        @app_collection_fact_keys.each_key do |kind,oid,selector|
          next unless kind=='Hash.presence' && targets.include?(oid)
          fact=case name
          when 'clear' then HeapFact.new(type:'hash_absent',literals:[],points_to:[],versions:['clear'])
          when 'delete','__delete' then hash_api_selector(record,a+1,ins['pc'])==selector ? HeapFact.new(type:'hash_absent',literals:[],points_to:[],versions:['delete']) : original[[kind,oid,selector]]
          when 'store' then hash_api_selector(record,a+1,ins['pc'])==selector ? HeapFact.new(type:'hash_present',literals:[],points_to:[],versions:['store']) : original[[kind,oid,selector]]
          when 'dup','clone','compact','slice','except','merge','merge!','replace','update','__merge'
            names=name=='replace' ? hash_api_arguments(record,ins) : [data]+hash_api_arguments(record,ins)
            names.flat_map{|source|source['object_ids'].filter_map{|id|original[['Hash.presence',id,selector]]}}.reduce{|l,r|l.join(r)}
          else original[[kind,oid,selector]]
          end
          next unless fact
          state[[kind,oid,selector]]=fact;symbolic[[kind,oid,selector]]=[{'source_pc'=>ins['pc'],'fact'=>fact}]
        end
        if %w[default= default_proc=].include?(name)
          targets.each do |oid|
            @app_collection_fact_keys.each_key do |kind,id,selector|
              next unless kind=='Hash.entry' && id==oid && selector!='*' && state[['Hash.presence',oid,selector]]&.type=='hash_absent'
              state[[kind,oid,selector]]=state[['Hash.default',oid,'value']];symbolic[[kind,oid,selector]]=[{'source_pc'=>ins['pc'],'fact'=>state[[kind,oid,selector]]}]
            end
          end
        end
      end
      if ins['op']=='APPSETIDX' && ins.dig('collection_operation','kind')=='Hash.entry'
        if ins['dynamic_hash_selector']
          value=capture_before.fetch(:capture_values,{})[ins['args'][0]+2]
          incoming=assigned_heap_fact(record,ins,operation)
          state.keys.each do |loc|
            next unless ins['collection_operation']['object_ids'].include?(loc[1])
            if loc[0]=='Hash.entry'
              state[loc]=state[loc].join(incoming);symbolic[loc]=[{'source_pc'=>ins['pc'],'fact'=>state[loc]}]
            elsif loc[0]=='Hash.presence'
              state[loc]=HeapFact.new(type:'hash_absent|hash_present',literals:[],points_to:[],versions:['dynamic-hash-presence']);symbolic[loc]=[{'source_pc'=>ins['pc'],'fact'=>state[loc]}]
            end
          end
        end
        ins['collection_operation']['object_ids'].each do |oid|
          loc=['Hash.presence',oid,ins['collection_operation']['selector']]
          state[loc]=HeapFact.new(type:'hash_present',literals:[],points_to:[],versions:['setidx'])
          symbolic[loc]=[{'source_pc'=>ins['pc'],'fact'=>state[loc]}]
        end
      end
    end
  end
end
module ChiburuPrototype
  class WatGenerator
    alias_method :entry_before_hash_presence, :instance_type_entry
    def instance_type_entry(record,entry)
      entry_before_hash_presence(record,entry)
      return entry unless @hash_api_profile
      @app_collection_fact_keys.each do |(kind,oid,selector),key|
        next unless %w[Hash.presence Hash.default Hash.entry].include?(kind)
        object=@object_by_id[oid];next unless object && !object['shape_identity_only']
        next if entry[key] && !entry[key].first.atoms.empty?
        type=if kind=='Hash.presence'
          object['entries'].any?{|k,_|graph_key_selector(k)==selector} ? :hash_present : :hash_absent
        elsif kind=='Hash.default'
          saved_kind(object['default'])
        elsif selector=='*'
          object['entries'].map{|_,v|saved_kind(v)}
        else
          pair=object['entries'].find{|k,_|graph_key_selector(k)==selector};saved_kind(pair ? pair.last : object['default'])
        end
        entry[key]=[TypeSet.new(Array(type)),"hash-entry:#{oid}:#{selector}"]
      end
      entry
    end
  end
end
