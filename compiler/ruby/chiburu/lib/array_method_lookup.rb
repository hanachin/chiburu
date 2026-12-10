# frozen_string_literal: true
module ChiburuPrototype
  class WatGenerator
    alias_method :prepare_before_array_methods, :prepare_instance_receivers!
    def prepare_instance_receivers!
      if @snapshot['schema_version']==4 && %w[[] []= << push].any?{|name|instance_method_lookup('Array',name)}
        @array_method_contexts={}
        @objects.each{|object|object['class'] ||= 'Array' if object['kind']=='Array'}
        @arithmetic_profile=true;prepare_singleton_catalog!
        @app_allocation_requested=true;@app_collection_requested=true;@app_returned_reference_requested=true
        lower_array_opcodes!
        prepare_app_instance_contexts!
        prepare_scalar_method_aliases!
      else
        prepare_before_array_methods
      end
    end
    alias_method :context_target_before_array_methods, :app_context_target
    def app_context_target(record,ins,target,name)
      return context_target_before_array_methods(record,ins,target,name) unless %w[Array Hash].include?(target['kind'])
      found=instance_method_lookup(target['class'],name);return nil unless found
      owner,source_id=found
      @array_method_contexts ||= {}
      key=[target['class'],source_id]
      id=@array_method_contexts[key] ||= begin
        raise Unsupported,'Array method context budget exceeded' if @app_context_clones.length>=256
        source=@app_context_originals.fetch(source_id)
        clone=Marshal.load(Marshal.dump(source));id=@ireps.length
        clone['id']=id;clone['context_origin_irep']=source_id;clone['array_method_source']=source_id
        @app_context_originals << clone;@snapshot['ireps'] << clone;@ireps << Marshal.load(Marshal.dump(clone))
        @snapshot['ireps'].first['children'] << id
        @app_context_clones << {'irep'=>id,'source_irep'=>source_id,'caller_irep'=>record['id'],'pc'=>ins['pc'],'method'=>name,'receiver_kind'=>target['kind']}
        id
      end
      [owner,id]
    end
    def app_lower_array_self_sends!(record,receiver)
      return unless %w[Array Hash Scalar].include?(receiver['kind']) && !record['array_self_sends_normalized']
      list=instructions(record);pc_map=list.each_with_index.to_h{|ins,index|[ins['pc'],index*4]};pc_map[record['ilen']]=list.length*4
      expanded=[]
      list.each_with_index do |ins,index|
        copy=Marshal.load(Marshal.dump(ins));copy['pc']=pc_map.fetch(ins['pc'])
        if %w[JMP JMPUW JMPIF JMPNOT JMPNIL].include?(ins['op'])
          copy['aot_jump_target']=pc_map.fetch(jump_target(ins,list[index+1]&.fetch('pc') || record['ilen']))
        end
        name=%w[SSEND SSEND0].include?(ins['op']) && symbol(record,ins['args'][1])
        if name && (%w[[] []= << push length size].include?(name) || (receiver['kind']=='Scalar' && name!='raise') || instance_method_lookup(receiver['kind']=='Scalar' ? 'Array' : receiver['kind'],name) || (receiver['kind']=='Hash' && HASH_API_NAMES.include?(name)))
          expanded<<{'pc'=>copy['pc'],'op'=>'LOADSELF','args'=>[copy['args'][0]]}
          copy['pc']+=1;copy['array_self_send_source']=ins['op'];copy['op']=ins['op']=='SSEND0' ? 'SEND0' : 'SEND'
        end
        expanded<<copy
      end
      record['instructions']=expanded
      record['catch_handlers'].each{|handler|%w[begin end target].each{|key|handler[key]=pc_map.fetch(handler[key]) if handler[key]}}
      record['ilen']=pc_map.fetch(record['ilen']);record['array_self_sends_normalized']=true
      @ireps[record['id']]=Marshal.load(Marshal.dump(record));@snapshot['ireps'][record['id']]=Marshal.load(Marshal.dump(record))
      @app_reference_reaching_cache={}
    end
    def array_method_self_type(record)
      context=@app_receiver_contexts && @app_receiver_contexts[record['id']]
      return nil unless context && %w[Array Hash].include?(context['receiver_kind'])
      TypeSet.new(context['object_ids'].map{|oid|saved_kind({'ref'=>oid})})
    end
    alias_method :type_entry_before_array_methods, :instance_type_entry
    def instance_type_entry(record,entry)
      type_entry_before_array_methods(record,entry)
      type=array_method_self_type(record)
      entry[0]=[type,'array:self'] if type
      entry
    end
    alias_method :capture_entry_before_array_methods, :capture_type_entry
    def capture_type_entry(record,facts,phase)
      type=array_method_self_type(record)
      facts[0]=[type,'array:self'] if type
      capture_entry_before_array_methods(record,facts,phase)
    end
    alias_method :resolve_send_before_array_methods, :resolve_scalar_send!
    def resolve_scalar_send!(record,ins,state)
      if %w[Array Hash].include?(ins.dig('app_receiver_binding','receiver_kind'))
        binding=ins['app_receiver_binding'];type=state.dig(binding['receiver_register'] || 0,0)
        raise Unsupported,'Array Ruby SEND requires an Array receiver on every path' unless type && !type.atoms.empty? && type.atoms.all?{|atom|atom.to_s.start_with?(binding['receiver_kind']=='Hash' ? 'saved_hash_' : 'saved_array_')}
      end
      resolve_send_before_array_methods(record,ins,state)
    end
    alias_method :apply_types_before_array_methods, :instance_type_apply
    def instance_type_apply(record,ins,state,kind)
      apply_types_before_array_methods(record,ins,state,kind)
      return unless %w[Array Hash].include?(ins.dig('app_receiver_binding','receiver_kind'))
      payload=@method_summaries.dig("App_#{symbol(record,ins['args'][1])}",'exits',kind)
      Array(payload && payload['heap_transformers']).each do |transformer|
        next unless %w[Array.slot Hash.entry Hash.default Hash.presence].include?(transformer['location_kind'])
        selected=instance_selected_transformer(record,ins,transformer)
        oid=transformer['object_id'];key=@app_collection_fact_keys[[transformer['location_kind'],oid,transformer['selector']]]
        next unless key
        old=state[key]&.first || TypeSet.new([])
        types=selected['alternatives'].map{|item|item['entry'] ? old : TypeSet.new(item.fetch('type').split('|'))}.reduce{|l,r|l.union(r)}
        types=old.union(types) unless selected['certainty']=='must' && !app_allocation_many?(oid)
        state[key]=[types,"array-method-effect:#{ins['pc']}"]
      end
    end
    alias_method :receiver_binding_before_array_methods, :app_operation_receiver_binding
    def app_operation_receiver_binding(record,ins)
      binding=receiver_binding_before_array_methods(record,ins)
      context=@app_receiver_contexts[record['id']]
      if %w[Array Hash].include?(binding['receiver_kind']) && !binding['receiver_register'] && %w[Array Hash].include?(context['receiver_kind'])
        binding['object_ids']=context['object_ids']
      end
      binding
    end
  end
end
