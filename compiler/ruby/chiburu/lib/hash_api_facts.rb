# frozen_string_literal: true
module ChiburuPrototype
  class WatGenerator
    def hash_api_selector(record,register,pc)
      definition=app_reference_definition(record,register,pc);key=definition && graph_key_definition(record,definition)
      return nil unless key
      key.key?('bytes') ? [key['bytes']].pack('H*') : graph_key_selector(key.key?('scalar') ? key['scalar'] : key)
    end
    def hash_api_fact(data,state,selector='*',kind='Hash.entry')
      data['object_ids'].filter_map{|oid|state[[kind,oid,selector]]}.reduce{|l,r|l.join(r)} || HeapFact.new(type:'',literals:[],points_to:[],versions:[])
    end
    def hash_api_arguments(record,ins)
      a=ins['args'][0];(1..ins['hash_api']['argc']).map do |index|
        origin=@snapshot['ireps'].fetch(record['id'])
        objects=hash_api_receiver_objects(origin,{'args'=>[a+index],'pc'=>ins['pc']})
        {'object_ids'=>objects.select{|o|o['kind']=='Hash'}.map{|o|o['id']}}
      end
    end
    alias_method :hash_types_before_current_values, :hash_api_transfer_types!
    def hash_api_transfer_types!(record,ins,before,state)
      hash_types_before_current_values(record,ins,before,state)
      data=ins['hash_api'];a=ins['args'][0];name=data['name'];site=ins['app_collection_site']
      if site && site['kind']=='Hash'
        defaults=data['object_ids'].filter_map{|oid|before[@app_collection_fact_keys[['Hash.default',oid,'value']]]&.first}.reduce(TypeSet.new([])){|l,r|l.union(r)}
        defaults=TypeSet.new([:nil]) if %w[slice invert].include?(name)
        state[@app_collection_fact_keys[['Hash.default',site['site_id'],'value']]]=[defaults,"hash-copy-default:#{ins['pc']}"]
      end
      selectors=data['object_ids'].flat_map{|oid|@app_collection_fact_keys.keys.select{|kind,id,_|kind=='Hash.entry' && id==oid}.map(&:last)}.uniq
      case name
      when 'delete','__delete'
        selector=hash_api_selector(record,a+1,ins['pc'])
        if selector && data['object_ids'].one?
          oid=data['object_ids'].first;key=@app_collection_fact_keys[['Hash.entry',oid,selector]]
          state[key]=[before[@app_collection_fact_keys[['Hash.default',oid,'value']]]&.first || TypeSet.new([:nil]),"hash-delete:#{ins['pc']}"] if key
        end
      when 'default=','default_proc='
        data['object_ids'].each{|oid|state[@app_collection_fact_keys[['Hash.default',oid,'value']]]=[before.fetch(a+1).first,"hash-default:#{ins['pc']}"]}
      when 'store'
        selector=hash_api_selector(record,a+1,ins['pc'])
        data['object_ids'].each do |oid|
          @app_collection_fact_keys.each do |(kind,id,key),slot|
            next unless kind=='Hash.entry' && id==oid && (key==selector || key=='*' || !selector)
            value=before.fetch(a+2).first;prior=state[slot]&.first || TypeSet.new([])
            state[slot]=[key==selector && data['object_ids'].one? ? value : prior.union(value),"hash-store:#{ins['pc']}"]
          end
        end
      when 'replace','merge','merge!','update','__merge'
        args=hash_api_arguments(record,ins);targets=site ? [site['site_id']] : data['object_ids']
        @app_collection_fact_keys.each do |(kind,oid,selector),key|
          next unless kind=='Hash.entry' && targets.include?(oid)
          source=name=='replace' ? TypeSet.new([]) : hash_api_value_types(data,before,selector)
          args.each{|argument|source=source.union(hash_api_value_types(argument,before,selector))}
          state[key]=[source,"hash-composition:#{ins['pc']}"]
        end
      end
    end
    alias_method :hash_result_before_exact_key, :hash_api_result_type
    def hash_api_result_type(record,ins,state)
      data=ins['hash_api'];a=ins['args'][0]
      if %w[delete __delete fetch].include?(data['name']) && (selector=hash_api_selector(record,a+1,ins['pc']))
        value=hash_api_value_types(data,state,selector)
        if %w[delete __delete].include?(data['name'])
          presence=data['object_ids'].filter_map{|oid|state[@app_collection_fact_keys[['Hash.presence',oid,selector]]]&.first}.reduce(TypeSet.new([])){|l,r|l.union(r)}
          value=TypeSet.new([:nil]) if presence.atoms==[:hash_absent]
          value=value.union(TypeSet.new([:nil])) if presence.atoms.include?(:hash_absent)
        end
        if data['name']=='fetch' && data['argc']==2
          presence=data['object_ids'].map{|oid|state[@app_collection_fact_keys[['Hash.presence',oid,selector]]]&.first}
          fallback=state.fetch(a+2).first
          # A missing entry returns the explicit fallback, never Hash#default.
          if presence.any? && presence.all?{|type|type&.atoms==[:hash_absent]}
            value=fallback
          elsif !presence.any? || !presence.all?{|type|type&.atoms==[:hash_present]}
            # Entry cells include Hash#default for the absent path. fetch never
            # reads that default. Remove nil only when every complete value
            # summary proves that no stored value can itself be nil.
            summaries=data['object_ids'].map{|oid|state[@app_collection_fact_keys[['Hash.entry',oid,'*']]]&.first}
            if summaries.any? && summaries.all?{|type|type && !type.atoms.empty? && (type.atoms & [:nil,:unknown]).empty?}
              value=value.subtract(:nil)
            end
            value=value.union(fallback)
          end
        end
        return value unless value.atoms.empty?
      end
      hash_result_before_exact_key(record,ins,state)
    end
    alias_method :hash_heap_before_current_values, :app_collection_created!
    def app_collection_created!(record,ins,operation,state,symbolic,capture_before)
      return hash_heap_before_current_values(record,ins,operation,state,symbolic,capture_before) unless ins['op']=='APPHASHAPI'
      hash_heap_before_current_values(record,ins,operation,state,symbolic,capture_before)
      data=ins['hash_api'];a=ins['args'][0];name=data['name'];site=ins['app_collection_site'];original=state.dup
      write=lambda do |loc,fact|
        state[loc]=fact;symbolic[loc]=[{'source_pc'=>ins['pc'],'fact'=>fact}]
      end
      if site && site['kind']=='Hash'
        defaults=data['object_ids'].filter_map{|oid|original[['Hash.default',oid,'value']]}.reduce{|l,r|l.join(r)}
        defaults=heap_fact_for_snapshot_value(nil) if %w[slice invert].include?(name)
        write.call(['Hash.default',site['site_id'],'value'],defaults) if defaults
      end
      captured=capture_before.fetch(:capture_values,{})
      value=lambda do |reg|
        v=captured[reg];v ? HeapFact.new(type:v.types.to_s,literals:v.literals,points_to:v.points_to,versions:["hash-api:#{ins['pc']}"]) : HeapFact.new(type:'unknown',literals:[],points_to:[],versions:[])
      end
      case name
      when 'default=','default_proc='
        data['object_ids'].each{|oid|write.call(['Hash.default',oid,'value'],value.call(a+1))}
      when 'store'
        selector=hash_api_selector(record,a+1,ins['pc']);assigned=value.call(a+2)
        @app_collection_fact_keys.each_key do |kind,oid,key|
          next unless kind=='Hash.entry' && data['object_ids'].include?(oid)
          next unless key==selector || key=='*' || !selector
          old=state[[kind,oid,key]] || heap_fact_for_snapshot_value(nil)
          write.call([kind,oid,key],key==selector && data['object_ids'].one? ? assigned : old.join(assigned))
        end
      when 'clear','delete','__delete','shift','dup','clone','compact','compact!','__compact','slice','except','__except','slice!','replace','merge','merge!','update','__merge'
        targets=site && site['kind']=='Hash' ? [site['site_id']] : data['object_ids'];args=hash_api_arguments(record,ins)
        @app_collection_fact_keys.each_key do |kind,oid,selector|
          next unless kind=='Hash.entry' && targets.include?(oid)
          source=hash_api_fact(data,original,selector)
          case name
          when 'clear'
            source=hash_api_fact(data,original,'value','Hash.default')
          when 'delete','__delete'
            key=hash_api_selector(record,a+1,ins['pc'])
            source=hash_api_fact(data,original,'value','Hash.default') if key==selector
            source=source.join(heap_fact_for_snapshot_value(nil)) if selector=='*' || !key
          when 'shift'
            source=source.join(heap_fact_for_snapshot_value(nil))
          when 'compact','compact!','__compact'
            source=HeapFact.new(type:TypeSet.new(source.type.split('|')-['nil']).to_s,literals:source.literals.compact,points_to:source.points_to,versions:source.versions)
          when 'replace','merge','merge!','update','__merge'
            source=HeapFact.new(type:'',literals:[],points_to:[],versions:[]) if name=='replace'
            args.each{|argument|source=source.join(hash_api_fact(argument,original,selector))}
          end
          write.call([kind,oid,selector],source)
        end
        if site && site['kind']=='Hash'
          write.call(['Hash.default',site['site_id'],'value'],hash_api_fact(data,original,'value','Hash.default'))
        end
      end
    end
  end
end
