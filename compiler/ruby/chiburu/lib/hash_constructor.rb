# frozen_string_literal: true
module ChiburuPrototype
  class WatGenerator
    alias_method :allocation_before_hash_default_constructor, :app_collection_allocation_site
    def app_collection_allocation_site(record,ins)
      if %w[SEND SEND0].include?(ins['op']) && (ins['op']=='SEND0' || [0,1].include?(ins['args'][2])) && symbol(record,ins['args'][1])=='new'
        source=app_reference_definition(record,ins['args'][0],ins['pc'])
        if source && source['op']=='GETCONST' && symbol(record,source['args'][1])=='Hash'
          raise Unsupported,'redefined Hash#initialize requires constructor SEND dispatch' if @snapshot['methods'].key?('Hash#initialize')
          site=allocation_before_hash_default_constructor(record,ins.merge('op'=>'SEND0','args'=>ins['args'].first(2)))
          site['hash_default_register']=ins['args'][0]+1 if ins['op']=='SEND' && ins['args'][2]==1
          return site
        end
      end
      allocation_before_hash_default_constructor(record,ins)
    end
    alias_method :types_before_hash_default_constructor, :app_collection_created_types!
    def app_collection_created_types!(record,ins,before,state)
      types_before_hash_default_constructor(record,ins,before,state)
      site=ins['app_collection_site'];register=site && site['hash_default_register'];return unless register
      type=before.fetch(register).first
      @app_collection_fact_keys.each do |(kind,oid,selector),key|
        next unless oid==site['site_id']
        state[key]=[type,"Hash.new-default:#{ins['pc']}"] if kind=='Hash.default' || (kind=='Hash.entry' && selector!='*')
      end
    end
    alias_method :heap_before_hash_default_constructor, :app_collection_created!
    def app_collection_created!(record,ins,operation,state,symbolic,capture_before)
      heap_before_hash_default_constructor(record,ins,operation,state,symbolic,capture_before)
      site=ins['app_collection_site'];register=site && site['hash_default_register'];return unless register
      value=capture_before.fetch(:capture_values).fetch(register)
      fact=HeapFact.new(type:value.types.to_s,literals:value.literals,points_to:value.points_to,versions:['Hash.new-default'])
      @app_collection_fact_keys.each_key do |kind,oid,selector|
        next unless oid==site['site_id'] && (kind=='Hash.default' || (kind=='Hash.entry' && selector!='*'))
        loc=[kind,oid,selector];state[loc]=fact;symbolic[loc]=[{'source_pc'=>ins['pc'],'fact'=>fact}]
      end
    end
  end
end
