# frozen_string_literal: true
module ChiburuPrototype
  class WatGenerator
    alias_method :allocation_before_hash_views, :app_collection_allocation_site
    def app_collection_allocation_site(record,ins)
      site=allocation_before_hash_views(record,ins)
      data=site && site['hash_api']
      if data && data['result']=='pairs' && !site['hash_pair']
        pair=allocation_before_hash_api(record,{'op'=>'ARRAY','args'=>[0,0],'pc'=>-ins['pc']-2000000})
        pair['object']['allocation_many']=true
        site['hash_pair']=pair['site_id']
      end
      site
    end
    alias_method :facts_before_hash_views, :prepare_app_collection_facts!
    def prepare_app_collection_facts!
      facts_before_hash_views
      key=@app_collection_fact_keys.values.min.to_i-1
      @app_collection_allocation_sites.each_value do |site|
        next unless site['hash_pair']
        [0,1,'*'].each do |slot|
          loc=['Array.slot',site['hash_pair'],slot]
          unless @app_collection_fact_keys.key?(loc);@app_collection_fact_keys[loc]=key;key-=1;end
        end
      end
    end
    def hash_api_view_types(data,site,before)
      values=hash_api_value_types(data,before);keys=hash_api_key_types(data)
      if data['result']=='pairs'
        [TypeSet.new(["saved_array_#{site.fetch('hash_pair')}"]),{0=>keys,1=>values,'*'=>keys.union(values)}]
      elsif data['result']=='pair'
        [nil,{0=>keys,1=>values,'*'=>keys.union(values)}]
      else
        [data['name']=='keys' ? keys : values,nil]
      end
    end
    alias_method :types_before_hash_views, :hash_api_transfer_types!
    def hash_api_transfer_types!(record,ins,before,state)
      types_before_hash_views(record,ins,before,state)
      site=ins['app_collection_site'];data=ins['hash_api'];return unless site && site['kind']=='Array'
      outer,pair=hash_api_view_types(data,site,before)
      @app_collection_fact_keys.each do |(kind,oid,selector),key|
        next unless kind=='Array.slot'
        type=if oid==site['site_id']
          data['result']=='pair' ? pair.fetch(selector,pair['*']) : outer
        elsif oid==site['hash_pair']
          pair.fetch(selector,pair['*'])
        end
        next unless type
        type=type.union(TypeSet.new([:nil])) if oid==site['site_id'] && selector!='*' && data['result']!='pair'
        state[key]=[type,"hash-view:#{ins['pc']}"]
      end
    end
    alias_method :heap_before_hash_views, :app_collection_created!
    def app_collection_created!(record,ins,operation,state,symbolic,capture_before)
      heap_before_hash_views(record,ins,operation,state,symbolic,capture_before)
      site=ins['app_collection_site'];data=ins['hash_api'];return unless data && site && site['kind']=='Array'
      values=hash_api_fact(data,state);keys=HeapFact.new(type:hash_api_key_types(data).to_s,literals:[],points_to:[],versions:['hash-key-view'])
      pair={0=>keys,1=>values,'*'=>keys.join(values)}
      outer=data['result']=='pairs' ? HeapFact.new(type:"saved_array_#{site.fetch('hash_pair')}",literals:[],points_to:[site['hash_pair']],versions:['hash-pair-view']) : (data['name']=='keys' ? keys : values)
      @app_collection_fact_keys.each_key do |kind,oid,selector|
        next unless kind=='Array.slot'
        fact=if oid==site['site_id']
          data['result']=='pair' ? pair.fetch(selector,pair['*']) : (selector=='*' ? outer : outer.join(heap_fact_for_snapshot_value(nil)))
        elsif oid==site['hash_pair']
          pair.fetch(selector,pair['*'])
        end
        next unless fact
        loc=[kind,oid,selector];state[loc]=fact;symbolic[loc]=[{'source_pc'=>ins['pc'],'fact'=>fact}]
      end
      if site['hash_pair'] || data['result']=='pair'
        oid=site['hash_pair'] || site['site_id'];loc=['Array.length',oid,'length']
        state[loc]=HeapFact.new(type:'integer',literals:[2],points_to:[],versions:['hash-pair-length'])
        symbolic[loc]=[{'source_pc'=>ins['pc'],'fact'=>state[loc]}]
      end
    end
  end
end
module ChiburuPrototype
  class WatGenerator
    alias_method :candidates_before_hash_pair_views, :app_receiver_candidates
    def app_receiver_candidates(record,register,pc,receiver,seen=Set.new)
      definition=app_reference_definition(record,register,pc)
      native_send=definition && definition['op']=='SEND' && definition['args'][2]==1 && symbol(record,definition['args'][1])=='[]' && !instance_method_lookup('Array','[]')
      if definition && (%w[GETIDX GETIDX0].include?(definition['op']) || native_send)
        operands=native_send ? {receiver:definition['args'][0]} : ClosureValues.index_read_operands(definition['op'],definition['args'])
        collections=app_receiver_candidates(record,operands[:receiver],definition['pc'],receiver,seen)
        pairs=collections.filter_map do |collection|
          site=collection['allocation_site'] && @app_collection_allocation_sites[collection['allocation_site']]
          @object_by_id[site['hash_pair']] if site && site['hash_pair']
        end
        return pairs unless pairs.empty?
      end
      candidates_before_hash_pair_views(record,register,pc,receiver,seen)
    end
  end
end

module ChiburuPrototype
  class WatGenerator
    alias_method :index_reads_before_hash_views, :app_lower_array_index_reads!
    def app_lower_array_index_reads!(record,receiver)
      index_reads_before_hash_views(record,receiver)
      return unless @hash_api_profile
      instructions(record).each do |ins|
        next unless ins['op']=='SEND' && ins['args'][2]==1 && symbol(record,ins['args'][1])=='[]'
        objects=app_receiver_candidates(record,ins['args'][0],ins['pc'],receiver)
        next if objects.empty? || objects.any?{|o|o['kind']!='Array'} || instance_method_lookup('Array','[]')
        ins['array_send_source_opcode']='SEND';ins['op']='GETIDX';ins['args']=[ins['args'][0]]
        destination=instructions(@ireps.fetch(record['id'])).find{|i|i['pc']==ins['pc']};destination.replace(Marshal.load(Marshal.dump(ins))) if destination
        @app_reference_reaching_cache={}
      end
    end
  end
end
