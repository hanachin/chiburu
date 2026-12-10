# frozen_string_literal: true
require_relative 'native_collection_runtime_ir'; module ChiburuPrototype
  class WatGenerator
    HASH_API = {
      'length'=>[0,:integer], 'size'=>[0,:integer], 'empty?'=>[0,:bool],
      'key?'=>[1,:bool], 'has_key?'=>[1,:bool], 'include?'=>[1,:bool], 'member?'=>[1,:bool],
      'keys'=>[0,:array], 'values'=>[0,:array], 'to_a'=>[0,:pairs],
      'to_h'=>[0,:self], 'to_hash'=>[0,:self], 'deconstruct_keys'=>[1,:self],
      'dup'=>[0,:hash], 'clone'=>[0,:hash], 'clear'=>[0,:self],
      'delete'=>[1,:value], '__delete'=>[1,:value], 'shift'=>[0,:pair],
      'store'=>[2,:assigned], 'default'=>[-1,:default], 'default='=>[1,:assigned],
      'default_proc'=>[0,:proc], 'default_proc='=>[1,:assigned],
      'replace'=>[1,:self], 'merge'=>[-1,:hash], 'merge!'=>[-1,:self], 'update'=>[-1,:self], '__merge'=>[-1,:self],
      'compact'=>[0,:hash], 'compact!'=>[0,:nullable_self], '__compact'=>[0,:nullable_self],
      'invert'=>[0,:hash], 'rehash'=>[0,:self],
      'values_at'=>[-1,:array], 'fetch_values'=>[-1,:array], 'fetch'=>[-1,:value], 'dig'=>[-1,:value],
      'slice'=>[-1,:hash], 'except'=>[-1,:hash], '__except'=>[-1,:hash],
      'assoc'=>[1,:pair], 'rassoc'=>[1,:pair], 'key'=>[1,:key],
      '=='=>[1,:bool], 'eql?'=>[1,:bool], '<'=>[1,:bool], '<='=>[1,:bool], '>'=>[1,:bool], '>='=>[1,:bool],
      'freeze'=>[0,:self], 'frozen?'=>[0,:bool]
    }.freeze
    HASH_API_NAMES=HASH_API.keys.freeze

    alias_method :prepare_before_hash_api, :prepare_instance_receivers!
    def prepare_instance_receivers!
      requested=@snapshot['methods'].keys.any?{|key|key.start_with?('Hash#')} || @snapshot['ireps'].any?{|r|r['instructions'].any?{|i|i['op']=='HASHCAT' && last_register_def(r['instructions'],i['args'][0],i['pc'])&.fetch('op')=='HASHCAT'} || (r['symbols'] & (HASH_API_NAMES + (defined?(HASH_BLOCK_MODES) ? HASH_BLOCK_MODES.keys : []))).any? || r['instructions'].any?{|i|%w[EQ LT LE GT GE].include?(i['op']) }}
      if requested && @snapshot['schema_version']==4 && !@app_instance_profile
        @objects.each{|object|object['class'] ||= object['kind'] if %w[Array Hash].include?(object['kind'])}
        @hash_api_profile=true;@arithmetic_profile=true;prepare_singleton_catalog!
        @app_allocation_requested=true;@app_collection_requested=true;@app_returned_reference_requested=true
        lower_array_opcodes!
        prepare_app_instance_contexts!
        prepare_scalar_method_aliases!
      else
        prepare_before_hash_api
      end
    end

    def hash_api_receiver_objects(record,ins,receiver=nil)
      context=@app_receiver_contexts && @app_receiver_contexts[record['id']]
      owners=receiver ? [receiver] : Array(context && context['object_ids']).map{|id|@object_by_id.fetch(id)}
      owners.flat_map{|owner|app_receiver_candidates(record,ins['args'][0],ins['pc'],owner)}.uniq{|o|o['id']}
    end
    def hash_api_discover(record,ins,receiver=nil)
      return ins['hash_api'] if ins['hash_api']
      return nil unless %w[SEND SEND0].include?(ins['op'])
      name=symbol(record,ins['args'][1]);spec=HASH_API[name];return nil unless spec
      objects=hash_api_receiver_objects(record,ins['keyword_copy_source'] ? ins.merge('args'=>[ins['keyword_copy_source']]) : ins,receiver)
      return nil if objects.empty? || objects.any?{|o|o['kind']!='Hash'}
      return nil if objects.any?{|object|instance_method_lookup(object['class'] || 'Hash',name)} && !ins['keyword_copy_source'] && !ins['keyword_merge']
      argc=ins['op']=='SEND0' ? 0 : ins['args'][2]
      # Preserve Ruby's argument expansion and arity errors by leaving calls
      # outside this fixed-register specialization to ordinary method dispatch.
      return nil unless argc.is_a?(Integer) && argc>=0 && argc<15
      expected,result=spec
      return nil unless expected==-1 || argc==expected
      return nil if name=='default' && argc>1
      return nil if name=='fetch' && !(1..2).include?(argc)
      @hash_api_profile=true;@app_collection_requested=true
      ins['hash_api']={'name'=>name,'argc'=>argc,'result'=>result.to_s,'object_ids'=>objects.map{|o|o['id']},'receiver_register'=>ins['args'][0]}
      (@hash_api_sites ||= {})[[record['id'],ins['pc']]]=ins['hash_api']
    end
    alias_method :allocation_before_hash_api, :app_collection_allocation_site
    def app_collection_allocation_site(record,ins)
      return allocation_before_hash_api(record,ins) unless %w[SEND SEND0].include?(ins['op'])
      data=hash_api_discover(record,ins)
      return allocation_before_hash_api(record,ins) unless data && %w[array pairs pair hash].include?(data['result'])
      kind=data['result']=='hash' ? 'HASH' : 'ARRAY'
      site=allocation_before_hash_api(record,{'op'=>kind,'args'=>[ins['args'][0],0],'pc'=>ins['pc']})
      site['hash_api']=data
      site
    end
    alias_method :iteration_discovery_before_hash_api, :app_discover_iteration!
    def app_discover_iteration!(record,ins,receiver)
      hash_api_discover(record,ins,receiver)
      iteration_discovery_before_hash_api(record,ins,receiver)
    end
    alias_method :operations_before_hash_api, :prepare_app_collection_operations!
    def prepare_app_collection_operations!(originals)
      operations_before_hash_api(originals)
      @app_receiver_contexts.each_key do |id|
        instructions(@ireps.fetch(id)).each do |ins|
          ins['hash_api'] ||= @hash_api_sites&.[]([id,ins['pc']])
          next unless ins['hash_api']
          ins['op']='APPHASHAPI'
        end
      end
    end
    alias_method :facts_before_hash_api, :prepare_app_collection_facts!
    def prepare_app_collection_facts!
      facts_before_hash_api
      return unless @hash_api_profile
      key=@app_collection_fact_keys.values.min.to_i-1
      add=lambda{|loc|unless @app_collection_fact_keys.key?(loc);@app_collection_fact_keys[loc]=key;key-=1;end}
      objects=@objects.select{|o|o['kind']=='Hash'}+@app_collection_allocations.values.select{|o|o['kind']=='Hash'}
      objects.each do |object|
        oid=object['id'];add.call(['Hash.entry',oid,'*']);add.call(['Hash.default',oid,'value'])
        object.fetch('entries').each{|k,_|add.call(['Hash.entry',oid,graph_key_selector(k)])}
        @app_collection_allocation_sites.each_value do |site|
          next unless site['site_id']==oid
          origin=@ireps[site['source_irep']]
          Array(site['pair_registers']).each do |reg,_|
            d=app_reference_definition(origin,reg,site['pc']);k=d && graph_key_definition(origin,d)
            add.call(['Hash.entry',oid,(k.key?('bytes') ? [k['bytes']].pack('H*') : graph_key_selector(k.key?('scalar') ? k['scalar'] : k))]) if k
          end
        end
      end
      @app_receiver_contexts.each_key do |id|
        instructions(@ireps[id]).each do |ins|
          data=ins['hash_api'];next unless data
          source_keys=data['object_ids'].flat_map{|oid|@app_collection_fact_keys.keys.select{|kind,id,_|kind=='Hash.entry' && id==oid}.map(&:last)}.uniq
          if data['name']=='replace' || %w[merge merge! update __merge].include?(data['name'])
            (1..data['argc']).each do |i|
              hash_api_receiver_objects(@ireps[id],{'args'=>[ins['args'][0]+i],'pc'=>ins['pc']}).each do |o|
                next unless o['kind']=='Hash'
                source_keys |= @app_collection_fact_keys.keys.select{|kind,oid,_|kind=='Hash.entry' && oid==o['id']}.map(&:last)
              end
            end
          end
          targets=data['result']=='hash' ? [ins['app_collection_site']['site_id']] : data['object_ids']
          targets.each{|oid|source_keys.each{|selector|add.call(['Hash.entry',oid,selector])}}
          if (site=ins['app_collection_site']) && site['kind']=='Array'
            add.call(['Array.slot',site['site_id'],'*'])
          end
        end
      end
    end
    alias_method :heap_snapshot_before_hash_api, :snapshot_heap_facts
    def snapshot_heap_facts
      result=heap_snapshot_before_hash_api
      return result unless @hash_api_profile
      (@objects+@app_collection_allocations.values).select{|o|o['kind']=='Hash'}.each do |object|
        oid=object['id'];allocated=object['shape_identity_only']
        default=allocated ? HeapFact.new(type:'',literals:[],points_to:[],versions:['unallocated-site']) : heap_fact_for_snapshot_value(object['default'])
        result[['Hash.default',oid,'value']]=default
        values=object['entries'].map{|_,v|heap_fact_for_snapshot_value(v)}
        result[['Hash.entry',oid,'*']]=values.reduce{|l,r|l.join(r)} || HeapFact.new(type:'',literals:[],points_to:[],versions:['empty-hash'])
        @app_collection_fact_keys.each_key do |kind,id,selector|
          next unless kind=='Hash.entry' && id==oid && selector!='*'
          entry=object['entries'].find{|k,_|graph_key_selector(k)==selector}
          result[[kind,id,selector]]=allocated ? HeapFact.new(type:'',literals:[],points_to:[],versions:['unallocated-site']) : heap_fact_for_snapshot_value(entry ? entry.last : object['default'])
        end
      end
      result
    end
    def hash_api_value_types(data,state,selector='*')
      types=data['object_ids'].filter_map{|oid|state[@app_collection_fact_keys[['Hash.entry',oid,selector]]]&.first}
      types.reduce(TypeSet.new([])){|l,r|l.union(r)}
    end
    def hash_api_result_type(record,ins,state)
      data=ins['hash_api'];a=ins['args'][0]
      case data['result']
      when 'integer','bool' then TypeSet.new([data['result'].to_sym])
      when 'self' then TypeSet.new(data['object_ids'].map{|oid|saved_kind({'ref'=>oid})})
      when 'nullable_self' then TypeSet.new(data['object_ids'].map{|oid|saved_kind({'ref'=>oid})}+[:nil])
      when 'array','hash','pairs' then TypeSet.new([app_collection_creation_type(ins)])
      when 'pair' then TypeSet.new([app_collection_creation_type(ins),:nil]).union(data['name']=='shift' ? data['object_ids'].filter_map{|oid|state[@app_collection_fact_keys[['Hash.default',oid,'value']]]&.first}.reduce(TypeSet.new([])){|l,r|l.union(r)} : TypeSet.new([]))
      when 'assigned' then state.fetch(a+(data['name']=='store' ? 2 : 1)).first
      when 'default' then data['object_ids'].filter_map{|oid|state[@app_collection_fact_keys[['Hash.default',oid,'value']]]&.first}.reduce(TypeSet.new([])){|l,r|l.union(r)}
      when 'proc' then TypeSet.new([:nil])
      when 'key' then TypeSet.new([:nil]+hash_api_key_types(data).atoms)
      when 'value' then hash_api_value_types(data,state).union(TypeSet.new([:nil]))
      else raise Unsupported,"Hash API result #{data['result']}"
      end
    end
    def hash_api_key_types(data,seen=Set.new)
      types=data['object_ids'].flat_map do |oid|
        next [] if seen.include?(oid)
        seen=seen.dup.add(oid)
        obj=@object_by_id.fetch(oid)
        if obj['shape_identity_only']
          site=@app_collection_allocation_sites.fetch(obj['allocation_site']);r=@ireps[site['source_irep']]
          if site['hash_api']
            [hash_api_key_types(site['hash_api'],seen).to_s]
          else
            Array(site['pair_registers']).map{|reg,_|app_iteration_seed_value(r,reg,site['pc'],@app).type}
          end
        else
          obj['entries'].map{|key,_|heap_fact_for_snapshot_value(key).type}
        end
      end
      TypeSet.new(types.flat_map{|type|type.split('|')})
    end
    alias_method :capture_before_hash_api, :capture_type_before
    def capture_type_before(record,ins,facts,domain,phase,last:)
      return capture_before_hash_api(record,ins,facts,domain,phase,last:last) unless ins['op']=='APPHASHAPI'
      before=facts.transform_values(&:dup);hash_api_transfer_types!(record,ins,before,facts)
      a=ins['args'][0];type=hash_api_result_type(record,ins,before);facts[a]=[type,"hash-api:#{ins['pc']}"]
      if domain[:capture_values]
        data=ins['hash_api'];source=domain[:capture_values][a+(data['name']=='store' ? 2 : 1)] if data['result']=='assigned'
        points=type.atoms.select{|atom|saved_array_kind?(atom) || saved_hash_kind?(atom) || saved_proc_kind?(atom)}.flat_map{|atom|saved_object_ids(atom)}
        domain[:capture_values][a]=source ? source.with_types(type) : CellFact.new(types:type,points_to:points,expressions:[{'hash_api_result'=>[record['id'],ins['pc']]}])
      end
      true
    end
    def hash_api_transfer_types!(record,ins,before,state)
      data=ins['hash_api'];site=ins['app_collection_site'];a=ins['args'][0]
      if site && site['kind']=='Array'
        source=data['name']=='keys' ? hash_api_key_types(data) : hash_api_value_types(data,before)
        @app_collection_fact_keys.each do |(kind,oid,selector),key|
          next unless kind=='Array.slot' && oid==site['site_id']
          state[key]=[source,"hash-view:#{ins['pc']}"]
        end
      end
      targets=site && site['kind']=='Hash' ? [site['site_id']] : data['object_ids']
      @app_collection_fact_keys.each do |(kind,oid,selector),key|
        next unless kind=='Hash.entry' && targets.include?(oid)
        type=case data['name']
        when 'clear' then TypeSet.new([:nil])
        when 'delete','__delete','shift' then (before[key]&.first || TypeSet.new([])).union(TypeSet.new([:nil]))
        when 'dup','clone','compact','compact!','__compact','slice','except','__except' then hash_api_value_types(data,before,selector)
        else next
        end
        type=TypeSet.new(type.atoms-[:nil]) if %w[compact compact! __compact].include?(data['name'])
        state[key]=[type,"hash-api-write:#{ins['pc']}"]
      end
    end
    alias_method :created_heap_before_hash_api, :app_collection_created!
    def app_collection_created!(record,ins,operation,state,symbolic,capture_before)
      return created_heap_before_hash_api(record,ins,operation,state,symbolic,capture_before) unless ins['op']=='APPHASHAPI'
      data=ins['hash_api'];site=ins['app_collection_site']
      operation['hash_api_contract']={'method'=>data['name'],'lookup'=>'sealed native Hash definition','object_ids'=>data['object_ids'],'current_heap'=>true}
      if site && site['kind']=='Array'
        facts=data['object_ids'].filter_map{|oid|state[['Hash.entry',oid,'*']]}
        source=facts.reduce{|l,r|l.join(r)} || HeapFact.new(type:'',literals:[],points_to:[],versions:['empty'])
        source=HeapFact.new(type:hash_api_key_types(data).to_s,literals:[],points_to:[],versions:['hash-keys']) if data['name']=='keys'
        @app_collection_fact_keys.each_key do |kind,oid,selector|
          next unless kind=='Array.slot' && oid==site['site_id']
          fact=selector=='*' ? source : source.join(heap_fact_for_snapshot_value(nil))
          state[[kind,oid,selector]]=fact;symbolic[[kind,oid,selector]]=[{'source_pc'=>ins['pc'],'fact'=>fact}]
        end
        loc=['Array.length',site['site_id'],'length'];state[loc]=HeapFact.new(type:'integer',literals:[],points_to:[],versions:['hash-view'])
        symbolic[loc]=[{'source_pc'=>ins['pc'],'fact'=>state[loc]}]
      end
    end
    def hash_api_wat(record,ins)
      data=ins['hash_api'];a=ins['args'][0];name=data['name'];return set(a,"(call $app_hash_copy #{get(ins['keyword_copy_source'])})") if ins['keyword_copy_source'];args=(1..data['argc']).map{|i|get(a+i)}
      helper={'length'=>'size','key?'=>'has_key','has_key?'=>'has_key','include?'=>'has_key','member?'=>'has_key','value?'=>'has_value','has_value?'=>'has_value','to_h'=>'identity','to_hash'=>'identity','deconstruct_keys'=>'identity','dup'=>'copy','clone'=>'clone','__delete'=>'delete','merge!'=>'merge_mut','update'=>'merge_mut','__merge'=>'merge_mut','__compact'=>'compact_mut','compact!'=>'compact_mut','default='=>'set_default','default_proc='=>'set_default_proc','frozen?'=>'frozen','=='=>'equal','eql?'=>'equal','<'=>'subset_strict','<='=>'subset','>'=>'superset_strict','>='=>'superset','__except'=>'except'}.fetch(name,name)
      helper='default' if name=='default'
      helper='fetch_default' if name=='fetch' && data['argc']==2
      if %w[values_at fetch_values slice except merge merge_mut].include?(helper)
        code=[]
        code<<"(local.set $tmp (i64.extend_i32_u (call $alloc (i32.const #{[args.length,1].max*8}))))"
        args.each_with_index{|arg,i|code<<"(i64.store offset=#{i*8} (i32.wrap_i64 (local.get $tmp)) #{arg})"}
        code<<set(a,"(call $app_hash_#{helper} #{get(a)} (i32.wrap_i64 (local.get $tmp)) (i32.const #{args.length}))")
        code.join("\n")
      else
        args=[] if %w[identity default].include?(helper)
        set(a,"(call $app_hash_#{helper} #{([get(a)]+args).join(' ')})")
      end
    end
  end
end
module ChiburuPrototype
  class WatGenerator
    alias_method :runtime_before_hash_api, :app_hash_runtime_wat
    def app_hash_runtime_wat
      runtime_before_hash_api + ModuleIR::NativeCollectionRuntimeIR.write_template('hash_api_runtime')
    end
  end
end
module ChiburuPrototype
  class WatGenerator
    alias_method :arithmetic_before_hash_comparison, :app_lower_arithmetic_receivers!
    def app_lower_arithmetic_receivers!(record,receiver)
      instructions(record).each do |ins|
        next unless %w[EQ LT LE GT GE].include?(ins['op'])
        objects=app_receiver_candidates(record,ins['args'][0],ins['pc'],receiver)
        next if objects.empty? || objects.any?{|o|o['kind']!='Hash'}
        name=ARITHMETIC_METHODS.fetch(ins['op']);sym=record['symbols'].index(name) || record['symbols'].length.tap{record['symbols']<<name}
        ins['hash_source_opcode']=ins['op'];ins['op']='SEND';ins['args']=[ins['args'][0],sym,1]
        compiled=@ireps.fetch(record['id']);compiled['symbols']=record['symbols'].dup
        destination=instructions(compiled).find{|i|i['pc']==ins['pc']};destination.replace(Marshal.load(Marshal.dump(ins))) if destination
      end
      @app_reference_reaching_cache={}
      arithmetic_before_hash_comparison(record,receiver)
    end
  end
end
