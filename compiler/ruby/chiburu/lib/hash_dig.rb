# frozen_string_literal: true
module ChiburuPrototype
  class WatGenerator
    def hash_dig_type(record,ins,state)
      data=ins['hash_api'];raise Unsupported,'Hash#dig requires at least one key' if data['argc'].zero?
      raise Unsupported,'Hash#dig public default callback requires VM execution' if instance_method_lookup('Hash','default')
      current=TypeSet.new(data['object_ids'].map{|oid|saved_kind({'ref'=>oid})})
      steps=[]
      (1..data['argc']).each do |index|
        selector=hash_api_selector(record,ins['args'][0]+index,ins['pc'])
        raise Unsupported,'Hash#dig dynamic selectors require a broader heap read proof' unless selector
        kinds=[];next_types=[]
        current.atoms.each do |atom|
          if atom==:nil
            next_types<<:nil;next
          end
          if saved_hash_kind?(atom)
            kinds<<'Hash';saved_object_ids(atom).each do |oid|
              raise Unsupported,'Hash#dig default Proc callback remains unsupported' if hash_default_proc_objects({'object_ids'=>[oid]}).any?
              type=state[@app_collection_fact_keys[['Hash.entry',oid,selector]]]&.first
              raise Unsupported,'Hash#dig current Hash entry is uncomputed' unless type
              next_types.concat(type.atoms)
            end
          elsif saved_array_kind?(atom)
            kinds<<'Array'
            definition=app_reference_definition(record,ins['args'][0]+index,ins['pc']);offset=app_integer_definition(definition)
            raise Unsupported,'Array#dig Integer selector proof is unavailable' unless offset.is_a?(Integer)
            saved_object_ids(atom).each do |oid|
              type=state[@app_collection_fact_keys[['Array.slot',oid,offset]]]&.first
              unless type
                object=@object_by_id.fetch(oid)
                raise Unsupported,'Hash#dig current Array entry is uncomputed' if object['shape_identity_only'] || @ireps.any?{|r|instructions(r).any?{|i|i['collection_operation'] && i['collection_operation']['object_ids'].include?(oid) && %w[APPSETIDX APPPUSH].include?(i['op'])}}
                type=TypeSet.new([saved_kind(object['elements'][offset])])
              end
              next_types.concat(type.atoms)
            end
          else
            raise Unsupported,'Hash#dig scalar/custom dig dispatch requires ordinary SEND support'
          end
        end
        %w[Hash Array].each{|klass|raise Unsupported,"Hash#dig requires native #{klass}#[]/#dig lookup" if @snapshot['methods'].key?("#{klass}#[]") || (index>1 && @snapshot['methods'].key?("#{klass}#dig"))}
        steps<<kinds.uniq;current=TypeSet.new(next_types)
      end
      ins['hash_dig_steps']=steps
      current
    end
    alias_method :result_before_hash_dig, :hash_api_result_type
    def hash_api_result_type(record,ins,state)
      return hash_dig_type(record,ins,state) if ins.dig('hash_api','name')=='dig'
      result_before_hash_dig(record,ins,state)
    end
    alias_method :wat_before_hash_dig, :hash_api_wat
    def hash_api_wat(record,ins)
      return wat_before_hash_dig(record,ins) unless ins.dig('hash_api','name')=='dig'
      a=ins['args'][0];code=[]
      ins.fetch('hash_dig_steps').each_with_index do |kinds,index|
        call=if kinds.empty? then '(i64.const 0)'
        elsif kinds==['Hash'] then "(call $app_hash_get #{get(a)} #{get(a+index+1)})"
        elsif kinds==['Array'] then "(call $app_array_get #{get(a)} #{get(a+index+1)})"
        else "(if (result i64) (i32.eq (i32.load (i32.wrap_i64 #{get(a)})) (i32.const 3)) (then (call $app_hash_get #{get(a)} #{get(a+index+1)})) (else (call $app_array_get #{get(a)} #{get(a+index+1)})))"
        end
        code<<"(if (i64.ne #{get(a)} (i64.const 0)) (then #{set(a,call)}))"
      end
      code.join("\n")
    end
  end
end
