# frozen_string_literal: true
require_relative 'app_collections'
module ChiburuPrototype
  class WatGenerator
    include AppCollections
    def prepare_app_collection_operations!(originals)
      @app_collection_profile=true
      @app_collection_write_types={}
      stable_argument_vectors=@app_receiver_contexts.keys.none? do |id|
        original=originals.fetch(id)
        instructions(original).any? do |write|
          next false if write['array_runtime_concat'] || write['array_opcode_source']
          (write['op']=='SETIDX') || (%w[SEND SEND0 SENDB SSEND SSEND0 SSENDB].include?(write['op']) && %w[<< push clear replace shift pop unshift concat delete delete_at insert []=].include?(symbol(original,write['args'][1])))
        end
      end
      @app_receiver_contexts.each do |id,context|
        record=@ireps.fetch(id);original=originals.fetch(id)
        instructions(record).each do |ins|
          prior=instructions(original).find{|candidate|candidate['pc']==ins['pc']}
          next unless prior
          next if %w[Array Hash].include?(ins.dig('app_receiver_binding','receiver_kind'))
          op=prior['op'];a,b,c=prior['args']
          name=%w[SEND SEND0].include?(op) ? symbol(original,b) : nil
          next unless %w[GETIDX GETIDX0 SETIDX].include?(op) || %w[[] []= << push].include?(name)
          read=%w[GETIDX GETIDX0].include?(op) || name=='[]'
          push=%w[<< push].include?(name) || !!ins['array_runtime_concat']
          operands=%w[GETIDX GETIDX0].include?(op) ? index_read_operands(prior) : {receiver:a,key_register:a+1}
          candidates=context['object_ids'].flat_map{|oid|app_receiver_candidates(original,operands[:receiver],prior['pc'],@object_by_id.fetch(oid))}.uniq{|obj|obj['id']}
          next if candidates.empty? || candidates.any?{|obj|!%w[Array Hash].include?(obj['kind'])}
          raise Unsupported,'collection receiver union kinds unsupported' unless candidates.map{|obj|obj['kind']}.uniq.one?
          kind=candidates.first['kind']
          if name && !ins['array_opcode_source'] && instance_method_lookup(kind,name)
            raise Unsupported,"#{kind}##{name}: Ruby definition requires collection receiver AOT dispatch"
          end
          if name && ((%w[[] << push].include?(name) && c!=1) || (name=='[]=' && c!=2))
            raise Unsupported,"#{kind}##{name}: collection AOT argument count unsupported"
          end
          ids=candidates.map{|obj|obj['id']}
          key_reg=operands[:key_register]
          key_definition=key_reg && app_reference_definition(original,key_reg,prior['pc'])
          indices=kind=='Array' && key_reg && !push ? common_literal_indices(original,key_reg,prior['pc']) : nil
          selector=if (argument=ins['finite_argument_read']) && read && kind=='Array'
            # Growing homogeneous vectors keep the established summary proof.
            # Known fixed positions retain scalar and object identity facts.
            if argument['index']>=0
              elements=context['object_ids'].flat_map{|oid|array_runtime_seed_elements(original,{'source_register'=>operands[:receiver]},prior['pc'],@object_by_id.fetch(oid))}
              atoms=elements.flat_map{|fact|fact.type.split('|')}.uniq
              argument['current_positions'] || (argument['runtime_entry'] && !argument['loose'] && (atoms.length>1 || (stable_argument_vectors && candidates.all?{|object|object['shape_identity_only'] && @ireps.any?{|writer|instructions(writer).any?{|write|write.dig('array_runtime_concat','empty_destination') && Array(write.dig('collection_operation','object_ids')).include?(object['id'])}}}))) ? argument['index'] : '*'
            else
              '*'
            end
          elsif indices && indices.length>1 && read then '*'
          elsif ins['array_runtime_suffix'] then '*'
          elsif push then (ins['array_opcode_index'] || '*')
          elsif kind=='Array'
            operands[:key_constant] || (indices&.one? ? indices.first : (key_reg ? nil : app_integer_definition(key_definition)))
          else
            key=key_definition && graph_key_definition(original,key_definition)
            if key
              key.key?('bytes') ? [key['bytes']].pack('H*') : graph_key_selector(key.key?('scalar') ? key['scalar'] : key)
            end
          end
          if kind=='Array' && read && original['aot_codec_method']=='String#unpack1'
            selector='*'
            specs=Array(@snapshot.dig('pack_format_specialization','changes')).find{|change|change['method']=='String#unpack'}&.fetch('specs',[])
            ins['dynamic_array_read']=true unless specs&.first&.first=='m'
          end
          # Dynamic reads use the shared element summary plus nil. Code generation
          # still requires an exact Integer index; no guessed element position.
          ins['dynamic_array_read']=true if selector.nil? && kind=='Array' && read
          selector='*' if selector.nil? && (kind=='Hash' || ins['dynamic_array_read'])
          ins['dynamic_hash_selector']=true if selector=='*' && kind=='Hash' && !read
          raise Unsupported,"IREP #{id} PC #{prior['pc']}: unproved collection selector" if selector.nil?
          if !read && candidates.any?{|obj|obj['frozen']}
            raise Unsupported,'write to frozen app collection'
          end
          facts=candidates.map do |obj|
            next HeapFact.new(type:'',literals:[],points_to:[],versions:['unallocated-site']) if obj['shape_identity_only']
            if kind=='Array' && indices && indices.length>1
              next indices.map{|index|heap_fact_for_snapshot_value(obj.fetch('elements')[index])}.reduce{|left,right|left.join(right)}
            end
            if kind=='Array' && ins['dynamic_array_read']
              next obj['elements'].map{|v|heap_fact_for_snapshot_value(v)}.reduce(heap_fact_for_snapshot_value(nil)){|l,r|l.join(r)}
            end
            if kind=='Hash' && selector=='*'
              next obj['entries'].map{|_,v|heap_fact_for_snapshot_value(v)}.reduce{|l,r|l.join(r)} || HeapFact.new(type:'',literals:[],points_to:[],versions:['empty-Hash'])
            end
            entry=kind=='Hash' && obj['entries'].find{|key,_|graph_key_selector(key)==selector}
            value=kind=='Array' ? (selector=='*' ? nil : obj['elements'][selector]) : (entry ? entry.last : obj['default'])
            heap_fact_for_snapshot_value(value)
          end
          seed=facts.reduce{|left,right|left.join(right)}.type
          ins['collection_operation']={'kind'=>kind=='Array' ? 'Array.slot':'Hash.entry','object_ids'=>ids,'selector'=>selector,'receiver_register'=>operands[:receiver],'key_register'=>key_reg,'key_constant'=>operands[:key_constant],'seed_type'=>seed,'push'=>push}
          ins['collection_operation']['selector_candidates']=indices if indices && indices.length>1 && read
          ins['op']=read ? 'APPGETIDX' : (push ? 'APPPUSH' : 'APPSETIDX')
          unless read
            definition=graph_local_definition(original,a+(push ? 1 : 2),prior['pc'])
            type=definition && case definition['op']
              when 'STRING' then 'string'
              when /\ALOADI/ then 'integer'
              when 'LOADTRUE','LOADFALSE' then 'bool'
              when 'LOADNIL' then 'nil'
            end
            type='instance' if definition && app_constructor_site(original,definition)
            if !type
              assigned=context['object_ids'].flat_map{|oid|app_receiver_candidates(original,a+(push ? 1 : 2),prior['pc'],@object_by_id.fetch(oid))}
              type='instance' if !assigned.empty? && assigned.all?{|object|object['kind']=='Instance'}
            end
            if !type && ins['array_opcode_source']
              definition=app_reference_definition(original,a+(push ? 1 : 2),prior['pc'])
              if definition && %w[GETIDX GETIDX0].include?(definition['op'])
                operands=index_read_operands(definition)
                key=operands[:key_constant] || app_integer_definition(app_reference_definition(original,operands[:key_register],definition['pc']))
                if key.is_a?(Integer)
                  sources=context['object_ids'].flat_map{|oid|app_receiver_candidates(original,operands[:receiver],definition['pc'],@object_by_id.fetch(oid))}
                  types=sources.filter_map do |source|
                    next unless source['kind']=='Array'
                    if !source['shape_identity_only']
                      heap_fact_for_snapshot_value(source['elements'][key]).type
                    elsif (site=@app_collection_allocation_sites[source['allocation_site']]) && (register=site.fetch('element_registers',[])[key])
                      origin=app_reference_definition(original,register,site['pc'])
                      origin && (origin['op'].start_with?('LOADI') ? 'integer' : (origin['op']=='STRING' ? 'string' : nil))
                    end
                  end
                  type=types.reduce{|left,right|TypeSet.new(left.split('|')+right.split('|')).to_s} unless types.empty?
                end
              end
            end
            if type
              ids.each do |oid|
                key=[ins['collection_operation']['kind'],oid,selector]
                @app_collection_write_types[key]=TypeSet.new((@app_collection_write_types[key].to_s.split('|')+[type]).reject{|t|t=='unknown'}).to_s
              end
            end
          end
        end
      end
      @app_receiver_contexts.each_key do |id|
        instructions(@ireps.fetch(id)).select{|ins|ins['op']=='APPGETIDX'}.each do |ins|
          data=ins['collection_operation'];hints=data['object_ids'].flat_map do |oid|
            object=@object_by_id.fetch(oid)
            existing=data['kind']=='Array.slot' && !object['shape_identity_only'] && data['selector'].is_a?(Integer) && data['selector']>=0 && data['selector']<object.fetch('elements').length
            selectors=data['selector_candidates'] || (existing ? [data['selector']] : [data['selector'],'*'].uniq)
            values=selectors.filter_map{|selector|@app_collection_write_types[[data['kind'],oid,selector]]}
            if data['kind']=='Hash.entry' && object['shape_identity_only'] && (site=@app_collection_allocation_sites[object['allocation_site']]) && site['pair_registers']
              origin=@snapshot['ireps'].fetch(site['source_irep']);creation=instructions(origin).find{|entry|entry['pc']==site['pc']}
              if creation && creation['op']=='HASH'
                creation=creation.merge('app_collection_site'=>site)
                app_collection_creation_cells(origin,creation).each do |cell|
                  next unless selectors.include?(cell['selector']) || data['selector']=='*'
                  contexts=Array(@app_receiver_contexts.dig(origin['id'],'object_ids'))
                  contexts.each do |owner|
                    fact=app_iteration_seed_value(origin,cell['register'],site['pc'],@object_by_id.fetch(owner))
                    values << fact.type unless fact.type.empty? || fact.type=='unknown'
                  end
                end
              end
            end
            values
          end
          data['provisional_type']=hints.reduce{|left,right|TypeSet.new((left.split('|')+right.split('|'))).to_s} unless hints.empty?
        end
      end
      @closure_snapshot=ClosureSnapshot.new(@snapshot,instance_layouts:(@app_physical_instance_layouts || @instance_layouts).reject{|oid,_|oid<0},collection_profile:AppCollections::VERSION)
    end

    def app_integer_definition(definition)
      return nil unless definition
      op=definition['op'];_a,b,c=definition['args']
      case op
      when 'LOADI8' then b
      when 'LOADINEG' then -b
      when 'LOADI__1' then -1
      when /\ALOADI_([0-7])\z/ then Regexp.last_match(1).to_i
      when 'LOADI16' then b>=32768 ? b-65536 : b
      when 'LOADI32' then n=(b<<16)|c;n>=2147483648 ? n-4294967296 : n
      end
    end

    def app_collection_location(ins)
      operation=ins.fetch('collection_operation');ids=operation.fetch('object_ids');selector=operation.fetch('selector')
      {'kind'=>operation['kind'],'object_ids'=>ids,'object_id'=>(ids.first if ids.one?),'selector'=>selector,'selectors'=>operation['selector_candidates'],'candidate_locations'=>ids.product(operation['selector_candidates'] || [selector]).map{|oid,slot|{'kind'=>operation['kind'],'object_id'=>oid,'selector'=>slot}},'update_strength'=>(ids.one? && selector!='*' ? 'strong':'weak'),'certainty'=>(ids.one? && selector!='*' ? 'must':'may')}.compact
    end

    def app_collection_read_type(ins,overrides)
      data=ins.fetch('collection_operation')
      overrides[ins['pc']] || data['provisional_type'] || data.fetch('seed_type')
    end

    alias_method :method_wat_before_app_collections, :method_wat
    def method_wat(name,id)
      if @app_collection_profile
        instructions(@ireps.fetch(id)).select{|ins|ins['op']=='APPGETIDX'}.each do |ins|
          data=ins['collection_operation']
          facts=data['object_ids'].product(data['selector_candidates'] || [data['selector']]).filter_map{|oid,slot|@instance_heap_entries[name][[data['kind'],oid,slot]]}
          current=facts.reduce{|left,right|left.join(right)}
          @heap_read_overrides[name][ins['pc']]=current.type if current && !current.type.empty?
        end
      end
      method_wat_before_app_collections(name,id)
    end

    alias_method :snapshot_heap_facts_before_app_collections, :snapshot_heap_facts
    def snapshot_heap_facts
      facts=snapshot_heap_facts_before_app_collections
      if @app_collection_profile
        @app_collection_write_types.each_key do |key|
          facts[key] ||= heap_fact_for_snapshot_value(key[0]=='Hash.entry' ? @object_by_id.fetch(key[1])['default'] : nil)
        end
      end
      facts
    end

    alias_method :generate_before_app_collections, :generate
    def generate
      wat=generate_before_app_collections
      if @app_collection_profile
        @manifest['methods'].each do |name,method|
          bad=method['operations'].find{|operation|operation['rite_op']=='APPGETIDX' && operation.dig('abstract_result','codegen_mismatch')}
          raise Unsupported,"#{name} PC #{bad['pc']}: app collection provisional type has no finalized current HeapFact proof" if bad
        end
        @manifest['app_collection_runtime']={'version'=>AppCollections::VERSION,'array_bytes'=>AppCollections::ARRAY_BYTES,'hash_bytes'=>AppCollections::HASH_BYTES,'length_offset'=>32,'capacity_offset'=>36,'payload_offset'=>40,'identity'=>'stable header, movable arena payload','gc'=>'none; request discard','type_finalization'=>'every provisional read checked against actual current HeapFact after interprocedural fixed point'}
      end
      wat
    end

    def app_collection_seed_locations!(state,symbolic,location)
      location.fetch('candidate_locations').each do |loc|
        key=[loc['kind'],loc['object_id'],loc['selector']]
        next if state.key?(key)
        object=@object_by_id.fetch(loc['object_id'])
        value=loc['kind']=='Hash.entry' ? object['default'] : nil
        state[key]=heap_fact_for_snapshot_value(value)
        symbolic[key]=[{'entry'=>true}]
      end
    end

    def app_collection_literal_store(base,index,expression)
      "(i64.store offset=#{index*8} (i32.load offset=40 (i32.wrap_i64 #{base})) #{expression})"
    end

    def app_replace_wat_function(wat,name,replacement)
      start=wat.index(/\(func \$#{Regexp.escape(name)}\b/)
      return wat unless start
      depth=0;quoted=false;escaped=false;finish=nil
      (start...wat.length).each do |index|
        char=wat[index]
        if quoted
          if escaped then escaped=false
          elsif char=='\\' then escaped=true
          elsif char=='"' then quoted=false
          end
        elsif char=='"' then quoted=true
        elsif char=='(' then depth+=1
        elsif char==')'
          depth-=1
          if depth==0 then finish=index+1;break;end
        end
      end
      raise Unsupported,"unbalanced app collection wrapper #{name}" unless finish
      wat[start...finish]=replacement
      wat
    end

    alias_method :prune_exact_runtime, :prune_runtime
    def prune_runtime(wat)
      return prune_exact_runtime(wat) unless @app_collection_profile
      @selected |= Components.closure(['bytes.equal'])
      wrappers={
        'new_array'=>'(func $new_array (export "new_array") (param $n i32) (result i64) (local $p i64) (local.set $p (call $app_array_new (local.get $n))) (i32.store offset=32 (i32.wrap_i64 (local.get $p)) (local.get $n)) (local.get $p))',
        'new_hash'=>'(func $new_hash (export "new_hash") (param $n i32) (result i64) (local $p i64) (local.set $p (call $app_hash_new (local.get $n) (i64.const 0) (i64.const 0) (i32.const 0))) (i32.store offset=32 (i32.wrap_i64 (local.get $p)) (local.get $n)) (local.get $p))',
        'array_get'=>'(func $array_get (param $a i64) (param $k i64) (result i64) (call $app_array_get (local.get $a) (local.get $k)))',
        'hash_get'=>'(func $hash_get (param $a i64) (param $k i64) (result i64) (call $app_hash_get (local.get $a) (local.get $k)))',
        'array_set_existing'=>'(func $array_set_existing (param $a i64) (param $k i64) (param $v i64) (result i64) (call $app_array_set (local.get $a) (local.get $k) (local.get $v)))',
        'hash_set_existing'=>'(func $hash_set_existing (param $a i64) (param $k i64) (param $v i64) (result i64) (call $app_hash_set (local.get $a) (local.get $k) (local.get $v)))',
        'index_get'=>'(func $index_get (param $a i64) (param $k i64) (result i64) (if (i32.eq (i32.load (i32.wrap_i64 (local.get $a))) (i32.const 2)) (then (return (call $app_array_get (local.get $a) (local.get $k))))) (call $app_hash_get (local.get $a) (local.get $k)))'
      }
      wrappers.each{|name,body|app_replace_wat_function(wat,name,body)}
      wat=prune_exact_runtime(wat)
      hash_get=<<~WAT
        (func $app_hash_get (param $h i64) (param $k i64) (result i64)
          (local $found i32) (local $value i64)
          (call $app_hash_lookup (local.get $h) (local.get $k))
          (local.set $value) (local.set $found)
          (if (local.get $found) (then (return (local.get $value))))
          (if (i32.ne (i32.load offset=44 (i32.wrap_i64 (local.get $h))) (i32.const 0)) (then unreachable))
          (call $app_hash_default (local.get $h)))
      WAT
      insert=wat.rindex(')');wat.insert(insert,"\n(global (export \"_app_collection_abi\") i32 (i32.const 1))\n#{app_collection_runtime_wat}\n#{hash_get}\n")
      wat
    end
  end
end
