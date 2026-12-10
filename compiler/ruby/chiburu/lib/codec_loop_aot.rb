# frozen_string_literal: true
module ChiburuPrototype
  class WatGenerator
    # Structural return identity for the sealed codec's newly allocated Array.
    # Scalar type flow still checks the actual String receiver at the call.
    alias_method :return_objects_before_codec, :app_return_objects
    def app_return_objects(record,ins,receiver,seen=Set.new)
      if @snapshot['pack_format_specialization'] && %w[SEND SEND0].include?(ins['op']) && symbol(record,ins['args'][1])=='unpack'
        definition=app_reference_definition(record,ins['args'][0],ins['pc'])
        string=definition && definition['op']=='STRING'
        if definition && definition['op']=='SEND' && symbol(record,definition['args'][1])=='pack'
          arrays=app_receiver_candidates(record,definition['args'][0],definition['pc'],receiver,seen)
          string=!arrays.empty? && arrays.all?{|o|o['kind']=='Array' && o['class']=='Array'}
        end
        context=Array(@codec_scalar_contexts).find{|_,_,name|name=='unpack'}
        if string && context
          id,object,_=context;callee=@snapshot['ireps'][id]
          return instructions(callee).select{|ret|ret['op']=='RETURN'}.flat_map{|ret|app_receiver_candidates(callee,ret['args'][0],ret['pc'],object,seen)}.uniq{|o|o['id']}
        end
      end
      return_objects_before_codec(record,ins,receiver,seen)
    end
    alias_method :resolve_before_codec_loop, :resolve_scalar_send!
    def resolve_scalar_send!(record,ins,state)
      if @snapshot['pack_format_specialization'] && ins['op']=='GETIDX'
        a=ins['args'][0];kinds=state.dig(a,0)&.atoms
        if kinds && !kinds.empty? && kinds.all?{|kind|saved_array_kind?(kind)} && state.dig(a+1,0)&.atoms==[:integer]
          ids=kinds.flat_map{|kind|saved_object_ids(kind)}.uniq
          if ids.all?{|oid|@object_by_id[oid]['shape_identity_only'] && @app_collection_fact_keys.key?(['Array.slot',oid,'*'])}
            ins['op']='APPGETIDX';ins['dynamic_array_read']=true
            ins['collection_operation']={'kind'=>'Array.slot','object_ids'=>ids,'selector'=>'*','receiver_register'=>a,'key_register'=>a+1,'seed_type'=>'nil','push'=>false}
          end
        end
      end
      if ins['op']=='SEND0' && record['aot_codec_method']=='Array#pack' && symbol(record,ins['args'][1])=='b' && !instance_method_lookup('String','b') && state.dig(ins['args'][0],0)&.atoms==[:string]
        ins['op']='APPCODECBINARY';return
      end
      if ins['op']=='SEND'
        a=ins['args'][0];name=symbol(record,ins['args'][1]);argc=ins['args'][2]
        if record['aot_codec_method'] && name=='byteslice' && argc==2 && !instance_method_lookup('String','byteslice') && state.dig(a,0)&.atoms==[:string] && [a+1,a+2].all?{|r|state.dig(r,0)&.atoms==[:integer]}
          ins['op']='APPCODECSLICE';return
        end
        if (%w[String#unpack String#unpack1].include?(record['aot_codec_method']) || record['aot_codec_method'].to_s.start_with?('App#__chiburu_internal_base64_')) && name=='getbyte' && argc==1 && !instance_method_lookup('String','getbyte') && state.dig(a,0)&.atoms==[:string] && state.dig(a+1,0)&.atoms==[:integer]
          ins['op']='APPCODECBYTE';return
        end
        if @snapshot['pack_format_specialization'] && name=='[]' && argc==1 && !instance_method_lookup('Array','[]') && state.dig(a+1,0)&.atoms==[:integer]
          kinds=state.dig(a,0)&.atoms
          if kinds && !kinds.empty? && kinds.all?{|kind|saved_array_kind?(kind)}
            ids=kinds.flat_map{|kind|saved_object_ids(kind)}.uniq
            values=ids.filter_map{|oid|key=@app_collection_fact_keys[['Array.slot',oid,'*']];key && state[key]&.first}
            if values.length==ids.length && values.all?{|v|!v.atoms.empty?}
              ins['op']='APPGETIDX';ins['dynamic_array_read']=true
              ins['collection_operation']={'kind'=>'Array.slot','object_ids'=>ids,'selector'=>'*','receiver_register'=>a,'key_register'=>a+1,'seed_type'=>values.reduce{|l,r|l.union(r)}.union(TypeSet.new([:nil])).to_s,'push'=>false}
              return
            end
          end
        end
      end
      if ins['op']=='SEND0' && record['aot_codec_method'].to_s.start_with?('App#__chiburu_internal_base64_') && symbol(record,ins['args'][1])=='__to_str' && !instance_method_lookup('String','__to_str') && state.dig(ins['args'][0],0)&.atoms==[:string]
        # The Base64 helper's __to_str call is identity for a statically
        # proven String. Other input types keep the ordinary conversion path.
        ins['op']='MOVE'; ins['args']=[ins['args'][0],ins['args'][0]]; return
      end
      resolve_before_codec_loop(record,ins,state)
    end
  end
end
