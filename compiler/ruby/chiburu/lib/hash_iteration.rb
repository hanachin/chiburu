# frozen_string_literal: true
require_relative 'native_collection_runtime_ir'; module ChiburuPrototype
  class WatGenerator
    HASH_BLOCK_MODES={'each'=>0,'each_pair'=>0,'each_key'=>1,'each_value'=>2,'select'=>3,'filter'=>3,'reject'=>4,'select!'=>5,'filter!'=>5,'reject!'=>6,'delete_if'=>7,'keep_if'=>8,'transform_keys'=>9,'transform_keys!'=>10,'transform_values'=>11,'transform_values!'=>12}.freeze
    def hash_api_seed_values(record,data,receiver,seen=Set.new)
      data['object_ids'].flat_map do |oid|
        next [] if seen.include?(oid)
        seen=seen.dup.add(oid)
        object=@object_by_id.fetch(oid)
        if object['shape_identity_only']
          site=@app_collection_allocation_sites.fetch(object['allocation_site']);origin=@snapshot['ireps'][site['source_irep']]
          if site['hash_api']
            [hash_api_seed_values(origin,site['hash_api'],receiver,seen)]
          else
            Array(site['pair_registers']).map{|_,reg|app_iteration_seed_value(origin,reg,site['pc'],receiver)}
          end
        else
          object['entries'].map{|_,v|heap_fact_for_snapshot_value(v)}
        end
      end.reduce{|l,r|l.join(r)} || HeapFact.new(type:'',literals:[],points_to:[],versions:['empty-hash'])
    end
    alias_method :discover_before_hash_iteration, :app_discover_iteration!
    def app_discover_iteration!(record,ins,receiver)
      name= %w[SENDB].include?(ins['op']) && symbol(record,ins['args'][1]);mode=HASH_BLOCK_MODES[name]
      return discover_before_hash_iteration(record,ins,receiver) unless mode
      objects=hash_api_receiver_objects(record,ins,receiver)
      return discover_before_hash_iteration(record,ins,receiver) if objects.empty? || objects.any?{|o|o['kind']!='Hash'}
      raise Unsupported,"Hash##{name}: Ruby method requires Hash receiver dispatch" if instance_method_lookup('Hash',name)
      raise Unsupported,"Hash##{name}: arguments are not supported by this block form" unless ins['args'][2]==0
      definition=app_reference_definition(record,ins['args'][0]+1,ins['pc']);raise Unsupported,'Hash API requires a direct block' unless definition && definition['op']=='BLOCK'
      block=record['children'][definition['args'][1]];data={'name'=>name,'object_ids'=>objects.map{|o|o['id']},'kind'=>'Hash.entry'}
      keys=HeapFact.new(type:hash_api_key_types(data).to_s,literals:[],points_to:[],versions:['hash-key-seed'])
      values=hash_api_seed_values(record,data,receiver)
      single_key=[1,9,10].include?(mode);single_value=[2,11,12].include?(mode)
      unless single_key || single_value
        site=allocation_before_hash_api(record,{'op'=>'ARRAY','args'=>[0,0],'pc'=>-ins['pc']-1})
        site['object']['allocation_many']=true;site['hash_pair_seed']={'keys'=>keys,'values'=>values}
        pair=site['site_id'];element=HeapFact.new(type:"saved_array_#{pair}",literals:[],points_to:[pair],versions:['hash-pair-seed'])
      end
      element=keys if single_key;element=values if single_value
      data.merge!('mode'=>1,'hash_mode'=>mode,'hash_pair'=>pair,'element_seed'=>element,'key_seed'=>keys,'value_seed'=>values,'block_pc'=>definition['pc'],'block_irep'=>block,'block_register'=>ins['args'][0]+1)
      if [3,4,9,11].include?(mode)
        site=allocation_before_hash_api(record,{'op'=>'HASH','args'=>[0,0],'pc'=>-ins['pc']-1000000})
        data['hash_result']=site['site_id']
      end
      (@app_iteration_sites ||= {})[[record['id'],ins['pc']]]=data
      @app_parameter_objects[block][1] |= element.points_to.filter_map{|oid|@object_by_id[oid]}
      @hash_api_profile=true
    end
    alias_method :facts_before_hash_iteration, :prepare_app_collection_facts!
    def prepare_app_collection_facts!
      facts_before_hash_iteration
      key=@app_collection_fact_keys.values.min.to_i-1
      Array(@app_iteration_sites&.values).select{|data|data['kind']=='Hash.entry'}.each do |data|
        if (pair=data['hash_pair'])
          [0,1,'*'].each{|slot|loc=['Array.slot',pair,slot];unless @app_collection_fact_keys.key?(loc);@app_collection_fact_keys[loc]=key;key-=1;end}
        end
        if (result=data['hash_result'])
          selectors=@app_collection_fact_keys.keys.select{|kind,oid,_|kind=='Hash.entry' && data['object_ids'].include?(oid)}.map(&:last).uniq
          selectors.each{|selector|loc=['Hash.entry',result,selector];unless @app_collection_fact_keys.key?(loc);@app_collection_fact_keys[loc]=key;key-=1;end}
        end
      end
    end
    alias_method :input_before_hash_iteration, :app_iteration_current_input!
    def app_iteration_current_input!(record,ins,operation,state)
      data=ins['app_iteration'];return input_before_hash_iteration(record,ins,operation,state) unless data && data['kind']=='Hash.entry'
      values=data['object_ids'].filter_map{|oid|state[['Hash.entry',oid,'*']]}.reduce{|l,r|l.join(r)}
      keys=data['key_seed'];current=case data['hash_mode']
      when 1,9,10 then keys
      when 2,11,12 then values
      else HeapFact.new(type:"saved_array_#{data['hash_pair']}",literals:[],points_to:[data['hash_pair']],versions:['current-hash-pair'])
      end
      if data['hash_pair']
        {0=>keys,1=>values,'*'=>(values ? keys.join(values) : keys)}.each do |slot,value|
          state[['Array.slot',data['hash_pair'],slot]]=value || HeapFact.new(type:'',literals:[],points_to:[],versions:[])
        end
        state[['Array.length',data['hash_pair'],'length']]=HeapFact.new(type:'integer',literals:[2],points_to:[],versions:['pair'])
      end
      seed=data['element_seed'];proof={'phase'=>'current Hash entries at native callback boundary','element'=>current&.manifest,'object_ids'=>data['object_ids']}
      matches=current && current.type==seed.type && current.points_to.sort==seed.points_to.sort
      if data['hash_pair']
        value_seed=data['value_seed']
        matches &&= values && values.type==value_seed.type && values.points_to.sort==value_seed.points_to.sort
      end
      proof['codegen_mismatch']={'bound_type'=>seed.type,'current_type'=>current&.type,'bound_values'=>data['value_seed'].type,'current_values'=>values&.type} unless matches
      operation['iteration_input_proof']=proof
      operation['abstract_heap_read']={'locations'=>data['object_ids'].map{|oid|{'kind'=>'Hash.entry','object_id'=>oid,'selector'=>'*'}},'fact'=>values&.manifest}
    end
    alias_method :native_results_before_hash_iteration, :consume_native_break_variants
    def consume_native_break_variants(record,ins,variants)
      result=native_results_before_hash_iteration(record,ins,variants)
      data=ins['app_iteration'];return result unless data && data['kind']=='Hash.entry' && !result.equal?(UNCOMPUTED_SUMMARY)
      result.map do |variant|
        next variant unless variant[:kind]=='NORMAL' && !variant[:payload]['native_consumed_target']
        ids=data['hash_result'] ? [data['hash_result']] : data['object_ids']
        types=TypeSet.new(ids.map{|oid|saved_kind({'ref'=>oid})}+([5,6].include?(data['hash_mode']) ? [:nil] : []))
        receiver=CellFact.new(types:types,points_to:ids,expressions:[{'hash_iteration_result'=>[record['id'],ins['pc']]}])
        variant.merge(payload:variant[:payload].merge('return_type'=>types.to_s,'capture_value'=>receiver))
      end
    end
    alias_method :emit_before_hash_iteration, :emit_saved_proc_call
    def emit_saved_proc_call(record,ins,binding)
      data=ins['app_iteration'];return emit_before_hash_iteration(record,ins,binding) unless data && data['kind']=='Hash.entry'
      type,effects,code=emit_before_hash_iteration(record,ins,binding)
      code=code.sub('$app_array_iterate','$app_hash_iterate').sub('(i32.const 1))\n(local.set $target)',"(i32.const #{data['hash_mode']}))\n(local.set $target)")
      # Replace the mode argument explicitly; Ruby single-quoted text above is
      # not used as an escape-dependent protocol.
      code=code.sub("(i32.const 1))\n(local.set $target)","(i32.const #{data['hash_mode']}))\n(local.set $target)")
      ids=data['hash_result'] ? [data['hash_result']] : data['object_ids'];atoms=ids.map{|oid|saved_kind({'ref'=>oid})}
      atoms<<:nil if [5,6].include?(data['hash_mode'])
      capture_summary_candidates(record,ins).map(&:last).each do |summary|
        value=summary.dig('exits','BREAK_TO','value_type');atoms.concat(value.split('|')) if value
      end
      [normalize_typeset_kind(TypeSet.new(atoms)),effects,code]
    end
    alias_method :runtime_before_hash_iteration, :app_iteration_runtime_wat
    def app_iteration_runtime_wat
      runtime_before_hash_iteration + ModuleIR::NativeCollectionRuntimeIR.write_template('hash_iteration_runtime')
    end
  end
end
module ChiburuPrototype
  class WatGenerator
    alias_method :arguments_before_hash_pair, :app_iteration_arguments
    def app_iteration_arguments(record,ins,facts,values)
      data=ins['app_iteration'];return arguments_before_hash_pair(record,ins,facts,values) unless data && data['hash_pair']
      cells=[data['key_seed'],data['value_seed']].map do |seed|
        CellFact.new(types:TypeSet.new(seed.type.split('|')),points_to:seed.points_to,literals:seed.literals,expressions:[{'hash_pair_component'=>[record['id'],ins['pc']]}])
      end
      {1=>CellFact.new(types:TypeSet.new(["saved_array_#{data['hash_pair']}"]),points_to:[data['hash_pair']],expressions:[{'array_elements'=>cells.map(&:manifest)}])}
    end
  end
end
module ChiburuPrototype
  class WatGenerator
    alias_method :receiver_candidates_before_hash_iteration, :app_receiver_candidates
    def app_receiver_candidates(record,register,pc,receiver,seen=Set.new)
      definition=app_reference_definition(record,register,pc)
      if definition && (data=@app_iteration_sites&.[]([record['id'],definition['pc']])) && data['kind']=='Hash.entry'
        ids=data['hash_result'] ? [data['hash_result']] : data['object_ids']
        return ids.map{|oid|@object_by_id.fetch(oid)}
      end
      receiver_candidates_before_hash_iteration(record,register,pc,receiver,seen)
    end
  end
end
module ChiburuPrototype
  class WatGenerator
    alias_method :argc_before_hash_binary_block, :proc_argc
    def proc_argc(ins)
      data=ins['app_iteration'];data && [7].include?(data['hash_mode']) ? 2 : argc_before_hash_binary_block(ins)
    end
    alias_method :arguments_before_hash_binary_block, :app_iteration_arguments
    def app_iteration_arguments(record,ins,facts,values)
      data=ins['app_iteration'];return arguments_before_hash_binary_block(record,ins,facts,values) unless data && [7].include?(data['hash_mode'])
      [data['key_seed'],data['value_seed']].each_with_index.to_h do |seed,index|
        [index+1,CellFact.new(types:TypeSet.new(seed.type.split('|')),points_to:seed.points_to,literals:seed.literals,expressions:[{'hash_binary_argument'=>[record['id'],ins['pc'],index]}])]
      end
    end
  end
end
