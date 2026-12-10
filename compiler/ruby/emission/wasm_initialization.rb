# frozen_string_literal: true
# Wasm ABI, symbol IDs, linear memory and descriptor tables. Extracted from
# the reviewed legacy constructor; Ruby semantics are already immutable IR.
# This method runs on the exact emitter object, without replacing any pinned
# emitter method. It never mutates prepared.program.
module ChiburuPrototype
  module WasmInitialization
    OPCODES=GenericGenerator::OPCODES
    FULL_DIRECT_OBJECT_KINDS=GenericGenerator::FULL_DIRECT_OBJECT_KINDS
    STEPS=EnumeratorContinuation::STEPS
    def initialize_wasm(prepared, image_base: 0, specialize: false, trim: false, reachability: false, retention_mode:'closed', full_direct:false, full_retention:'all_saved', full_direct_body_sharing:false, full_direct_readonly_table_sharing:false, full_direct_continuation_boundary_compression:false, full_direct_pure_pc_update_elision:false, full_direct_i32_constant_fold:false, full_direct_dispatch_table:false, full_direct_event_outlining:false, core_semantic_upgraded:false)
      raise ArgumentError,"unknown retention mode #{retention_mode}" unless %w[closed all_saved].include?(retention_mode)
      raise ArgumentError,'full direct IREP lowering requires all_saved retention' if full_direct && retention_mode!='all_saved'
      raise ArgumentError,"unknown full retention policy #{full_retention}" unless %w[all_saved structural structural_autoload demand_guarded class_scoped].include?(full_retention)
      raise ArgumentError,'structural full retention requires full direct IREP lowering' if %w[structural structural_autoload demand_guarded class_scoped].include?(full_retention) && !full_direct
      raise ArgumentError,'full direct body sharing requires full direct IREP lowering' if full_direct_body_sharing && !full_direct
      raise ArgumentError,'full direct dispatch table requires full direct IREP lowering' if full_direct_dispatch_table && !full_direct
      raise ArgumentError,'full direct event outlining requires full direct IREP lowering' if full_direct_event_outlining && !full_direct
      raise ArgumentError,'read-only table sharing requires full direct IREP lowering' if full_direct_readonly_table_sharing && !full_direct
      raise ArgumentError,'continuation boundary compression requires full direct IREP lowering' if full_direct_continuation_boundary_compression && !full_direct
      raise ArgumentError,'pure PC/at update elision requires full direct IREP lowering' if full_direct_pure_pc_update_elision && !full_direct
      raise ArgumentError,'i32 constant folding requires full direct IREP lowering' if full_direct_i32_constant_fold && !full_direct
      @saved_snapshot_irep_ids=prepared.saved_ids
      @saved_snapshot_method_names=prepared.saved_methods
      @snapshot=prepared.program.snapshot;@core_array_equal_irep=prepared.core_array_equal_irep;@array_enum_step_targets=prepared.array_enum_step_targets;@ireps=@snapshot.fetch('ireps');@specialize=specialize;@trim=trim
      if full_direct
        unsupported_kinds=@snapshot.fetch('objects',[]).map{|object|object['kind']}.uniq-FULL_DIRECT_OBJECT_KINDS
        raise Unsupported,"full direct unsupported snapshot object kind #{unsupported_kinds.first}" unless unsupported_kinds.empty?
      end
      @symbols=(@snapshot.fetch('symbols',[]).map{|e|e['name']}+@ireps.flat_map{|r|r['symbols']}+@ireps.flat_map{|r|r.fetch('local_names',[]).compact}+%w[req opt rest key keyreq keyrest block curry call new initialize read write delete + - == < <= > >= [] []= to_s label length size bytesize raise public_send send is_a? nil? message equal? class freeze frozen? first last clear delete_at pop at slice __send__ push << append prepend concat replace initialize_copy unshift shift block_given? * / <=> lock unlock try_lock locked? owned? magnitude truncate]).uniq
      @symbols |= Array(@snapshot.dig('source_loader','query_sites')).flat_map { |site| [site['instance_variable'],site['class_variable']].compact } if full_direct; @symbol_ids=@snapshot.fetch('symbols',[]).to_h{|e|[e['name'],e['id']]}
      (@symbols+prepared.symbol_classes).uniq.each{|name|@symbol_ids[name] ||= (@symbol_ids.values.max||0)+1}
      @symbols |= %w[exception name args backtrace set_backtrace proc lambda yield catch throw tag value respond_to_missing?]
      @symbols |= %w[encode! default [] []=]
      @symbols |= %w[__all_symbols __update_hash __range_initialize __symbol_text __to_int __vm_base64_encode_lines __vm_base64_encode __vm_base64_decode_text __vm_base64_decode_end __vm_float_decimal chr __vm_pack_integer __vm_unpack_integer __vm_pack_float __vm_unpack_float modulo != eql? === abs magnitude -@ +@ to_i to_int to_f floor ceil truncate round finite? infinite? nan? & | ^ ~ << >> sqrt __string_float __string_intern __string_force_encoding arity lambda? kind_of? __to_str]
      (@symbols-@symbol_ids.keys).each{|name|@symbol_ids[name]=(@symbol_ids.values.max||0)+1}
      @symbols |= @snapshot.fetch('method_native_aliases',{}).flat_map{|key,value|[key.split('#',2).last,value.fetch('name')]}
      @symbols |= (@snapshot.fetch('method_definition_names',{}).values + @snapshot.fetch('saved_method_original_names',{}).values).compact
      @symbols |= @snapshot.fetch('global_variables',{}).keys
      @symbols |= %w[flatten ! -@ begin end exclude_end? to_a to_int __to_int % dup eql? hash join inspect const_defined? include? reverse_each product permutation uniq uniq! slice! rotate! rotate fetch include? __vm_slice_bounds__ to_proc arity lambda? each each_pair each_key each_value keys values next next_values peek peek_values rewind entries]
      @symbols |= %w[__array_initialize_convert __array_initialize_convert_fill __array_initialize_native]
      @symbols |= %w[@name]
      @symbols |= NativeValues::ENUM_METHODS
      @symbols |= @snapshot.fetch('methods').keys.map{|name|name.split('#',2).last}
      @symbols |= %w[rehash compare_by_identity compare_by_identity? ruby2_keywords_hash ruby2_keywords_hash? default default= default_proc default_proc= clear shift store empty? slice slice! except __except __pat_values value? has_value? key assoc rassoc]
      @symbols |= %w[__string_try_to_str __string_succ_info __string_bytesize __string_char_slice __string_codepoint __string_utf8_chr __string_binary_copy __string_binary? __string_ascii? __string_decode __string_unicode_case __string_float __string_intern __string_length __string_byte __string_setbyte __string_slice __string_replace __string_mutable __string_add __string_chr __to_str to_str __array_enum_step __array_try_to_ary to_enum has_key? key? include? member? __delete __merge __compact dup clone to_hash to_ary to_a values_at ===]
      # defined? may name a variable that has no GETIV, SETIV or class slot.
      @symbols |= Array(@snapshot.dig('source_loader','query_sites')).filter_map do |site|
        case site['kind']
        when 'defined_instance_variable' then site.fetch('instance_variable')
        when 'defined_class_variable' then site.fetch('class_variable')
        end
      end
      @symbols.each{|name|@symbol_ids[name] ||= (@symbol_ids.values.max||0)+1}
      @ivars=(@snapshot['objects'].select{|o|o['kind']=='Instance'}.flat_map{|o|o['ivars'].keys}+@symbols.grep(/^@/)).uniq.sort
      @runtime_layouts=@snapshot['objects'].select{|o|o['kind']=='Instance'}.to_h{|o|[o['id'],ObjectGraph.instance_runtime_layout(slots:@ivars,defined:o['ivars'].keys,saved_shape_id:o.fetch('shape_id',1),runtime_shape_id:65535)]}
      @retention_mode=retention_mode
      @full_direct=!!full_direct
      @full_direct_body_sharing=!!full_direct_body_sharing
      @full_direct_readonly_table_sharing=!!full_direct_readonly_table_sharing
      @full_direct_continuation_boundary_compression=!!full_direct_continuation_boundary_compression
      @full_direct_pure_pc_update_elision=!!full_direct_pure_pc_update_elision
      @full_direct_i32_constant_fold=!!full_direct_i32_constant_fold
      @full_direct_dispatch_table=!!full_direct_dispatch_table
      @full_direct_event_outlining=!!full_direct_event_outlining
      @full_direct_event_outline_stats={'enabled'=>@full_direct_event_outlining,'logical_function_count'=>0,'suffix_bytes_before'=>0,'suffix_bytes_after'=>0}
      @i32_constant_fold_stats={'i32_add'=>0,'i32_mul'=>0,'passes'=>0,'phases'=>{}}
      @continuation_boundary_ledger=[]
      @pure_pc_update_ledger=[]
      @readonly_table_caches={'symbols'=>{},'catches'=>{}}
      @readonly_table_stats={'symbols'=>{'references'=>0,'allocations'=>0,'input_bytes'=>0,'allocated_bytes'=>0},'catches'=>{'references'=>0,'allocations'=>0,'input_bytes'=>0,'allocated_bytes'=>0}}
      @readonly_table_pointer_ids={'symbols'=>{},'catches'=>{}}
      @readonly_table_content_ids={'symbols'=>{},'catches'=>{}}
      @full_retention=full_retention
      # Leave a page for runtime data beyond the saved objects.
      @restored=GenericArraySnapshot.new(@snapshot,instance_layouts:@runtime_layouts,image_base:image_base,
        snapshot_max_bytes: VmResources::MAX_BYTES - 65_536)
      analysis_program=RubyIR::FixedAnalysisProjection.apply(prepared.program)
      RubyIR::AnalysisSession.current&.register(analysis_program)
      reach=GenericReachability.new(analysis_program.snapshot,supported_opcodes:OPCODES)
      @active_ids=retention_mode=='all_saved' ? reach.all('all_saved retention') : reachability ? reach.solve : reach.all('reachability disabled')
      user_methods=@snapshot['methods'].reject{|name,id|@snapshot.fetch('core_methods',{})[name]==id}
      internal_names=@ireps.flat_map{|r|r['instructions'].filter_map{|i|i['core_operation'] && CoreOperations::CATALOG.fetch(i['core_operation'])[1]}}
      if user_methods.keys.any?{|name|internal_names.include?(name.split('#',2).last)}
        @active_ids=reach.all('core internal operation with public override requires conservative reachability')
      end
      @reachability_manifest=reach.manifest
      if retention_mode=='all_saved'
        DefinedQueryReachabilityGuard.validate_sites!(@snapshot)
        GuestEnvironmentReachabilityGuard.validate_sites!(@snapshot)
      else
        DefinedQueryReachabilityGuard.check!(@snapshot, @reachability_manifest)
      end
      if @full_direct && %w[structural structural_autoload demand_guarded class_scoped].include?(@full_retention)
        proof=ExecutionReachabilityProof.new(@snapshot).structural_candidate(
          autoload_policy:%w[structural_autoload demand_guarded class_scoped].include?(@full_retention) ? 'semantic' : 'all_pending')
        raise Unsupported,"structural full retention proof failed: #{proof['fallback']}" unless proof['complete']
        @structural_retention_manifest=proof
        @active_ids=proof.fetch('retained_ireps').to_set
        run_demand_guarded_advisory!(proof) if @full_retention=='demand_guarded'
        validate_structural_selection!
      end
      if @full_direct && @full_retention=='class_scoped'
        @class_scoped_baseline_ids=@active_ids.dup
        @class_scoped_selection_applied=false
        @class_scoped_retention_manifest=ClassScopedRetentionProof.new(@snapshot).analyze
        @primitive_call_free_selection_applied=false
        @primitive_call_free_retention_manifest=PrimitiveCallFreeRetentionProof.new(@snapshot,
          structural_baseline_ids:@class_scoped_baseline_ids,
          class_proof:@class_scoped_retention_manifest,
          structural_manifest:@structural_retention_manifest).analyze
        candidate=@class_scoped_retention_manifest.fetch('retained_ireps',[]).to_set
        if @class_scoped_retention_manifest['complete'] && candidate.subset?(@class_scoped_baseline_ids)
          @active_ids=candidate
          @class_scoped_owner_names=@class_scoped_retention_manifest.fetch('retained_class_owners').to_set
          @class_scoped_selection_applied=true
        else
          @class_scoped_retention_manifest['complete']=false
          @class_scoped_retention_manifest['fallback'] ||= 'class proof requires an IREP outside the existing structural baseline'
          @active_ids=@class_scoped_baseline_ids
        end
        if !@class_scoped_selection_applied && @primitive_call_free_retention_manifest['compiler_selection_authorized'] == true
          primitive_candidate=@primitive_call_free_retention_manifest.fetch('retained_ireps',[]).to_set
          if primitive_candidate.subset?(@class_scoped_baseline_ids)
            @active_ids=primitive_candidate
            @class_scoped_owner_names=@primitive_call_free_retention_manifest.fetch('retained_class_owners').to_set
            @primitive_call_free_selection_applied=true
            validate_primitive_call_free_selection!
          else
            @primitive_call_free_retention_manifest['compiler_selection_authorized']=false
            @primitive_call_free_retention_manifest['complete']=false
            @primitive_call_free_retention_manifest['blockers'] << 'compiler independently rejected IREP candidate outside structural baseline'
            @active_ids=@class_scoped_baseline_ids
          end
        end
      end
      @active_ireps=@ireps.select{|r|@active_ids.include?(r['id'])}
      @active_methods=@snapshot['methods'].select{|name,id|@active_ids.include?(id) && (!@class_scoped_owner_names || @class_scoped_owner_names.include?(name.split('#',2).first))}
      @wide_integer_load_sites=if retention_mode=='all_saved'
        @ireps.flat_map do |record|
          record.fetch('pool',[]).each_with_index.flat_map do |entry,pool_index|
            value=entry['integer']
            next [] unless value && !(value>=-(2**60) && value<2**60)
            record.fetch('instructions',[]).filter_map do |instruction|
              next unless instruction['op']=='LOADL' && instruction.fetch('args')[1]==pool_index
              path=record['source_location']&.first
              {'kind'=>'integer_pool_outside_int61','irep'=>record['id'],'pc'=>instruction['pc'],'pool_index'=>pool_index,'source_path'=>path,'line'=>nil}
            end
          end
        end
      else
        []
      end
      guarded_rows=if retention_mode=='all_saved'
        source=@snapshot.fetch('source_loader',{})
        Array(source['query_sites'])+Array(source['initialization_only_api_sites'])+Array(source['environment_sites'])+@wide_integer_load_sites
      else
        []
      end
      @guarded_site_ireps=guarded_rows.filter_map{|row|row['irep']}.to_set
      @cursor=[@restored.heap_start,16384].max;@data=[];@compiled={}
      @pattern_error_text=blob('pattern not matched')
      blob('CHIBURU_RITE_RUNTIME_V1') unless @full_direct
      # A deliberately small proof: immutable instruction shape, no arguments,
      # effects, branches, calls or field reads. No sampled execution is a proof.
      @method_aot = @full_direct || (specialize && ENV['CHIBURU_PARTIAL_AOT']=='methods')
      @active_ireps.each do |r|
        eligible = @full_direct || ((@method_aot ? bounded_method?(r) : literal_leaf?(r)) && !@guarded_site_ireps.include?(r['id']))
        @compiled[r['id']]=r if (@full_direct || (specialize && @snapshot['methods'].values.include?(r['id']))) && eligible
      end
      @required_opcodes=@active_ireps.reject{|r|@compiled.key?(r['id'])}.flat_map{|r|r['instructions'].map{|i|i['op']}}.uniq
      @required_opcodes |= @active_ireps.flat_map{|r|r['instructions'].filter_map{|i|i['core_fixed'] && ('FIXED'+(i['op'].start_with?('SSEND') ? 'SELF' : 'CALL')+(i['op'].end_with?('B') ? 'B' : ''))}}
      @required_opcodes |= @active_ireps.flat_map{|r|r['instructions'].filter_map{|i|i['core_operation'] && (i['op'].start_with?('SSEND') ? 'CORESELF' : 'CORECALL')}}
      dynamic_sites=@active_ireps.flat_map do |r|
        r['instructions'].filter_map{|i|[r['id'],i['pc']] if GenericReachability::SENDS.include?(i['op']) && GenericReachability::DYNAMIC_SENDS.include?(r['symbols'][i['args'][1]])}
      end
      proof_sites=@reachability_manifest.dig('receiver_facts','sites') || []
      bounded_dynamic=dynamic_sites.filter_map do |id,pc|
        site=proof_sites.find{|s|s['irep']==id && s['pc']==pc}
        site if site && site['native_dynamic_send'] && site['dynamic_names'] && !site['dynamic_names'].empty?
      end
      @dynamic_names=bounded_dynamic.length!=dynamic_sites.length
      @required_builtins=@active_ireps.flat_map do |r|
        r['instructions'].filter_map{|i| r['symbols'][i['args'][1]] if GenericReachability::SENDS.include?(i['op'])}
      end.uniq
      @required_builtins << 'initialize' if @required_builtins.include?('new')
      @required_builtins << 'call'
      @required_builtins |= bounded_dynamic.flat_map{|site|site['dynamic_names']}
      implicit={'GETIDX'=>'[]','GETIDX0'=>'[]','SETIDX'=>'[]=','ADD'=>'+','STRCAT'=>'to_s','ADDI'=>'+','ADDILV'=>'+','SUB'=>'-','SUBI'=>'-','SUBILV'=>'-','MUL'=>'*','DIV'=>'/','EQ'=>'==','LT'=>'<','LE'=>'<=','GT'=>'>','GE'=>'>='}
      @required_builtins |= @active_ireps.flat_map{|r|r['instructions'].map{|i|i['op']}}.uniq.filter_map{|op|implicit[op]}
      # Native methods may re-enter dispatch without a SEND in their RITE.
      # Their builtins need the same callback closure as Ruby method selection.
      loop do
        expanded=@required_builtins | @required_builtins.flat_map{|name|GenericReachability::NATIVE_CALLBACKS.fetch(name,[])}
        break if expanded==@required_builtins
        @required_builtins=expanded
      end
      used_names=@trim && !@dynamic_names && !@required_builtins.include?('__all_symbols') ? (@active_ireps.flat_map{|r|r['symbols']}+@required_builtins+@snapshot.fetch('symbols',[]).map{|s|s['name']}).uniq : @symbol_ids.keys
      table_names=@symbol_ids.select{|name,_|used_names.include?(name)}
      @runtime_symbol_ids=table_names
      @runtime_name_count=table_names.length
      scoped_selection_applied=@class_scoped_selection_applied==true || @primitive_call_free_selection_applied==true
      query_adapter=@class_scoped_retention_manifest&.fetch('demand_receiver_query',{}) || {}
      receiver_query_invocations=(query_adapter['invoked_in_process']==true ? 1 : 0) +
        (query_adapter.dig('raw_app_call_query','invoked')==true ? 1 : 0)
      retention_description=if @primitive_call_free_selection_applied
        'all_saved input with approved primitive call-free owner/body selection; class and heap metadata retained'
      elsif @class_scoped_selection_applied
        'all_saved input with complete class-scoped owner/body selection; class and heap metadata retained'
      elsif retention_mode=='all_saved'
        'all_saved: every saved IREP and method retained; query semantics must be supported or trapped per exact site'
      else
        'closed snapshot method-name closure; all classes and heap objects retained; no observed-call pruning'
      end
      analysis_basis=if @primitive_call_free_selection_applied
        'PrimitiveCallFreeRetentionProof connected to exact public root entry, closed host-codec plus unconstrained app_call DemandReceiverQuery profiles, and independent structural-baseline subset check'
      elsif @class_scoped_selection_applied
        'ClassScopedRetentionProof connected to in-process DemandReceiverQuery and compiler subset check'
      elsif @class_scoped_retention_manifest
        'ClassScopedRetentionProof and DemandReceiverQuery ran diagnostically; compiler kept structural baseline because no scoped selection was authorized'
      else
        'no receiver-query class-scoped retention analysis requested'
      end
      # Name blobs are aligned to eight bytes. Their pointer's low bit stores
      # whether the Hash label needs quotes, without enlarging the name table.
      @name_table=blob(table_names.map do |name,id|
        at=blob(name.b)
        raise Unsupported,'unaligned Symbol name' unless (at&7)==0
        [id,at|(SymbolLabels.quoted?(name) ? 1 : 0),name.bytesize].pack('V3')
      end.join)
      @record_data=@ireps.map{|r|@active_ids.include?(r['id']) ? record_bytes(r) : [0,0,0,0,0,0,0,0].pack('V8')}
      @manifest_readonly_table_sharing=readonly_table_sharing_manifest
      @records=record_table_blob(@record_data.join)
      @methods=@active_methods.map{|name,id|owner,method=name.split('#',2);[@snapshot['classes'].fetch(owner)['id'],@symbol_ids.fetch(method),id].pack('V3')}
      @method_table=blob(@methods.join)
      @class_table=blob(@snapshot['classes'].values.map{|c|[c['id'],c['super']||0].pack('V2')}.join)
      @error_text=blob('generic execution error');@error_length=23
      @manifest={'execution_mode'=>specialize ? 'partial' : 'off',
        'analysis_required'=>scoped_selection_applied,
        'analysis_basis'=>analysis_basis,
        'receiver_query_invocations'=>receiver_query_invocations,
        'application_solver_calls'=>0,
        'application_solver_calls_scope'=>'legacy application/AOT solver calls; receiver-query analysis is counted separately',
        'generic_runtime'=>true,'rite_records'=>@active_ireps.length,'rite_descriptor_slots'=>@ireps.length,'reachability'=>@reachability_manifest,'partial_aot_strategy'=>@method_aot ? 'shared-value-methods' : 'literal-leaves','specialized_ireps'=>@compiled.keys,'object_offsets'=>@restored.offsets,'runtime_layouts'=>@runtime_layouts,'supported_opcodes'=>OPCODES,'retention'=>retention_description}
      @manifest['execution_mode']='full_direct_ireps' if @full_direct
      @manifest['full_direct_i32_constant_fold']=@i32_constant_fold_stats.merge('enabled'=>@full_direct_i32_constant_fold,'semantics'=>'i32 addition/multiplication modulo 2^32; only both-literal operands folded') if @full_direct_i32_constant_fold
      @manifest['full_direct_readonly_table_sharing']=@manifest_readonly_table_sharing if @full_direct_readonly_table_sharing
      if retention_mode=='all_saved' && specialize && !@full_direct
        @manifest['partial_aot_guarded_ireps_excluded']=(@guarded_site_ireps & @active_ireps.map{|record|record['id']}.to_set).to_a.sort
      end
      if retention_mode=='all_saved'
        retained_irep_ids=@active_ireps.map{|record|record['id']}.to_set
        retained_method_names=@active_methods.keys.to_set
        @manifest['all_saved_retention']={
          'source_snapshot_ireps_saved'=>@saved_snapshot_irep_ids.length,
          'source_snapshot_ireps_retained'=>(@saved_snapshot_irep_ids & retained_irep_ids).length,
          'source_snapshot_ireps_removed'=>(@saved_snapshot_irep_ids-retained_irep_ids).to_a.sort,
          'post_core_ireps_retained'=>@active_ireps.length,
          'post_core_ireps_total'=>@ireps.length,
          'source_snapshot_methods_saved'=>@saved_snapshot_method_names.length,
          'source_snapshot_methods_retained'=>(@saved_snapshot_method_names & retained_method_names).length,
          'source_snapshot_methods_removed'=>(@saved_snapshot_method_names-retained_method_names).to_a.sort,
          'post_core_methods_retained'=>@active_methods.length,
          'post_core_methods_total'=>@snapshot.fetch('methods').length
        }
      end
      if @structural_retention_manifest
        @manifest['structural_full_retention']=@structural_retention_manifest.slice(
          'version','retention_basis','roots','retained_ireps','candidate_removed_ireps',
          'retained_methods','candidate_removed_methods','removed_home_scope_roots','limitations')
        @manifest['structural_full_retention']['compiler_connected']=true
        @manifest['structural_full_retention']['complete']=true
        @manifest['structural_full_retention']['limitations']=[
          'all saved app and core method bodies are retained; no semantic method pruning',
          'all child edges are retained conservatively; opcode-specific child references are not used',
          'source, heap, class, and root metadata tables remain intact; only inactive execution descriptors are zeroed',
          'autoload roots use the manifest autoload_root_ledger policy; dynamic/loading barriers conservatively retain every pending target'
        ]
        @manifest['structural_full_retention']['autoload_policy']=@structural_retention_manifest['autoload_policy']
        @manifest['structural_full_retention']['autoload_root_ledger']=@structural_retention_manifest['autoload_root_ledger']
        method_maps=[@snapshot.fetch('methods',{}),@snapshot.fetch('core_methods',{})]
        audit_ids=@class_scoped_baseline_ids || @active_ids
        all_maps_retained=method_maps.all?{|map|map.values.all?{|id|audit_ids.include?(id)}}
        @manifest['structural_full_retention'].merge!(
          'method_maps_retained'=>all_maps_retained,
          'full_method_world_retained'=>all_maps_retained && !@class_scoped_owner_names,
          'structural_baseline_method_world_retained'=>all_maps_retained,
          'final_selected_method_world_retained'=>method_maps.all?{|map|map.all?{|name,id|!@class_scoped_owner_names || !@snapshot.fetch('classes').key?(name.split('#',2).first) || @class_scoped_owner_names.include?(name.split('#',2).first) && @active_ids.include?(id)}},
          'app_method_mapping_count'=>method_maps[0].length,
          'core_method_mapping_count'=>method_maps[1].length,
          'active_app_method_body_count'=>method_maps[0].values.uniq.count{|id|audit_ids.include?(id)},
          'active_core_method_body_count'=>method_maps[1].values.uniq.count{|id|audit_ids.include?(id)},
          'final_selected_app_method_body_count'=>method_maps[0].values.uniq.count{|id|@active_ids.include?(id)},
          'final_selected_core_method_body_count'=>method_maps[1].values.uniq.count{|id|@active_ids.include?(id)},
          'core_fixed_definition_count'=>@snapshot.fetch('core_fixed_definitions',{}).length,
          'saved_closure_body_count'=>@snapshot.fetch('objects',[]).count{|object|object['kind']=='Closure'},
          'saved_method_value_body_count'=>@snapshot.fetch('objects',[]).count{|object|descriptor=object['method_value'];descriptor.is_a?(Hash)&&descriptor['irep'].is_a?(Integer)&&descriptor['irep']>=0}
        )
      end
      @manifest['demand_guarded_retention']=@demand_guarded_manifest if @demand_guarded_manifest
      if @class_scoped_retention_manifest
        removed_emitted_mappings=@snapshot.fetch('methods',{}).keys-@active_methods.keys
        removed_emitted_bodies=(@class_scoped_baseline_ids-@active_ids).to_a.sort
        global_class_selection=@class_scoped_selection_applied==true
        @manifest['class_scoped_retention']=@class_scoped_retention_manifest.merge(
          'compiler_connected'=>global_class_selection,
          'compiler_analysis_connected'=>true,
          'candidate_selection_accepted_by_compiler'=>global_class_selection,
          'compiler_selection_applied'=>global_class_selection,
          'actual_deletion_applied'=>global_class_selection && (!removed_emitted_mappings.empty? || !removed_emitted_bodies.empty?),
          'removed_method_mappings'=>global_class_selection ? removed_emitted_mappings : [],
          'removed_method_mapping_count'=>global_class_selection ? removed_emitted_mappings.length : 0,
          'removed_irep_bodies'=>global_class_selection ? removed_emitted_bodies : [],
          'removed_irep_body_count'=>global_class_selection ? removed_emitted_bodies.length : 0,
          'separate_primitive_scope_selected'=>@primitive_call_free_selection_applied==true,
          'retained_method_mapping_count'=>@active_methods.length,
          'class_metadata_retained'=>true,'heap_metadata_retained'=>true,
          'method_mapping_filter'=>'owner and active body; shared IREP does not retain mappings for an unretained owner')
        if @primitive_call_free_retention_manifest
          primitive_removed_mappings=@snapshot.fetch('methods',{}).keys-@active_methods.keys
          primitive_removed_bodies=(@class_scoped_baseline_ids-@active_ids).to_a.sort
          removed_core_mappings=primitive_removed_mappings.select do |key|
            @snapshot.fetch('core_methods',{}).key?(key) &&
              @snapshot.fetch('methods',{})[key] == @snapshot.fetch('core_methods',{})[key]
          end
          removed_app_mappings=primitive_removed_mappings-removed_core_mappings
          @manifest['primitive_call_free_retention']=@primitive_call_free_retention_manifest.merge(
            'compiler_connected'=>@primitive_call_free_selection_applied==true,
            'compiler_selection_applied'=>@primitive_call_free_selection_applied==true,
            'actual_deletion_applied'=>@primitive_call_free_selection_applied==true && (!primitive_removed_mappings.empty? || !primitive_removed_bodies.empty?),
            'removed_method_mappings'=>@primitive_call_free_selection_applied ? primitive_removed_mappings : [],
            'removed_method_mapping_count'=>@primitive_call_free_selection_applied ? primitive_removed_mappings.length : 0,
            'removed_app_method_mappings'=>@primitive_call_free_selection_applied ? removed_app_mappings : [],
            'removed_app_method_mapping_count'=>@primitive_call_free_selection_applied ? removed_app_mappings.length : 0,
            'removed_core_method_mappings'=>@primitive_call_free_selection_applied ? removed_core_mappings : [],
            'removed_core_method_mapping_count'=>@primitive_call_free_selection_applied ? removed_core_mappings.length : 0,
            'core_mapping_count_semantics'=>'emitted snapshot.methods keys exactly matching the core_methods analysis inventory; core-only analysis rows are not counted as emitted mapping deletions',
            'removed_irep_bodies'=>@primitive_call_free_selection_applied ? primitive_removed_bodies : [],
            'removed_irep_body_count'=>@primitive_call_free_selection_applied ? primitive_removed_bodies.length : 0,
            'structural_baseline_irep_count'=>@class_scoped_baseline_ids.length,
            'selected_irep_count'=>@active_ids.length,
            'baseline_method_mapping_count'=>@snapshot.fetch('methods',{}).length,
            'selected_method_mapping_count'=>@active_methods.length,
            'class_metadata_retained'=>true,'heap_metadata_retained'=>true,
            'native_callback_contract_verified'=>@class_scoped_retention_manifest.dig('native_callback_contract','verified'),
            'native_callback_source_audit_complete'=>@class_scoped_retention_manifest.dig('native_callback_source_audit','complete'))
        end
      end
      @manifest['core_fixed_bindings']={'definitions'=>@snapshot.fetch('core_fixed_definitions',{}).length,'public_table_entries'=>@active_methods.length,'internal_public_entries'=>@active_methods.keys.count{|key|key.split('#',2).last.start_with?(CoreFixedBindings::PREFIX)},'call_sites'=>@active_ireps.sum{|r|r['instructions'].count{|i|i['core_fixed']}}}
      @manifest['pack_format_specialization']=@snapshot['pack_format_specialization'] if @snapshot['pack_format_specialization']
      @native_stop_pointer=blob('iteration reached an end'.b)
      @mutex_deadlock_pointer=blob('deadlock; recursive locking'.b)
      @mutex_unlock_pointer=blob('Attempt to unlock a mutex which is not locked'.b)
      @mutex_yield_no_block_pointer=blob('no block given'.b)
      @mutex_arity1_pointer=blob('wrong number of arguments (given 1, expected 0)'.b)
      @manifest['native_values']={'contract'=>NativeValues.contract,'callback_retention'=>prepared.saved_native_proc ? 'all saved code retained for saved NativeProc' : 'closed Enumerator callback catalog'} if prepared.native
      @manifest['mutex_value']={'contract'=>NativeValues.mutex_contract,'host_pointer'=>false,'threading'=>'single guest thread'} if prepared.mutex
      application_ids=prepared.application_ids
      sites=@reachability_manifest.dig('receiver_facts','sites')
      consumes=@active_ireps.any?{|r|r['instructions'].any?{|i|GenericReachability::SENDS.include?(i['op']) && STEPS.include?(r['symbols'][i['args'][1]])}}
      consumes ||= sites.nil? && @active_ireps.any?{|r|r['instructions'].any?{|i|GenericReachability::SENDS.include?(i['op']) && GenericReachability::DYNAMIC_SENDS.include?(r['symbols'][i['args'][1]])}}
      if sites
        consumes=sites.any? do |site|
          receiver=site['receiver_types']
          possible=receiver.nil? || receiver.any?{|f|f['class']=='Enumerator'}
          possible && (STEPS.include?(site['method']) || (site['native_dynamic_send'] && (site['dynamic_names'].nil? || (site['dynamic_names'] & STEPS).any?)))
        end
      end
      originals=@snapshot.fetch('native_enum_step_definitions',{})
      targets=sites && sites.select{|site|STEPS.include?(site['method'])}.flat_map do |site|
        names=(site['receiver_types'] || []).flat_map{|f|f['enum_methods'] || []}
        (site['enum_bound_calls'] || []).select{|target|names.include?(target['method'])}
      end
      custom=if targets && !targets.empty?
        targets.any? do |target|
          (target['receiver_types'] || []).any? do |receiver|
            klass=receiver['class'];seen=[];id=nil;key=nil
            while klass && !seen.include?(klass)
              seen<<klass;key="#{klass}##{target['method']}";id=@active_methods[key];break if id
              parent=@snapshot['classes'].dig(klass,'super');klass=@snapshot['classes'].find{|_,v|v['id']==parent}&.first
            end
            id && originals[key]!=id && target['method']!='__array_enum_step'
          end
        end
      else
        @active_methods.any?{|key,id|NativeValues::ENUM_METHODS.include?(key.split('#',2).last) && originals[key]!=id}
      end
      @enum_continuation=!!(consumes && custom)
      descriptors=(sites || []).flat_map{|site|site['receiver_types'] || []}.select{|f|f['class']=='Enumerator'}
      @enum_custom_descriptors=@enum_continuation || descriptors.any? do |f|
        ((f['enum_methods'] || [])-NativeValues::ENUM_METHODS).any? || (f['enum_receiver'] || []).any?{|r|!%w[Array Hash String].include?(r['class'])}
      end
      @enum_custom_descriptors ||= @snapshot['objects'].any?{|o|o['kind']=='Enumerator' && !NativeValues::ENUM_METHODS.include?(o['method'])}
      @enum_custom_descriptors ||= sites.nil? && @active_ireps.any?{|r|application_ids.include?(r['id']) && r['instructions'].any?{|i|GenericReachability::SENDS.include?(i['op']) && r['symbols'][i['args'][1]]=='to_enum'}}
      @manifest['enumerator_continuation']={'enabled'=>@enum_continuation,'protocol'=>'suspended RITE/AOT frame chain; no eager collection'}
      @collection_enum_support=enum_support?
      if @collection_enum_support
        @enum_custom_descriptors=true
        @enum_continuation=true
      end
    end
  end
  GenericGenerator.include(WasmInitialization)
end
