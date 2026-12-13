# frozen_string_literal: true
require_relative 'lexical_super_runtime'; require_relative 'emission_ir'; require_relative 'module_ir_wat_writer'; require_relative 'direct_dispatch_wat_writer'; require_relative 'irep_control_ir'; require_relative 'irep_value_ir'; require_relative 'irep_flow_ir'; require_relative 'irep_body_ir'; require_relative 'irep_frame_ir'; require_relative 'shared_frame_ir'; require_relative 'frame_transfer_ir'; require_relative 'coroutine_ir'; require_relative 'vm_interpreter_ir'; require_relative 'vm_dispatch_ir'; require_relative 'source_site_ir'; require_relative 'irep_leaf_ir'; require_relative 'vm_call_origin_ir'; require_relative 'event_finish_ir'; require_relative 'assembly_render_session'; require_relative 'aot_body_compatibility_report'; require_relative 'full_direct_assembly_audit_ir'
require_relative 'module_assembly_ir'
require 'digest'
require 'json'
require 'timeout'
require_relative 'wat_generator'
require_relative 'wat_feature_pruner'
require_relative 'wat_domain_pruner'
require_relative 'wat_fixed_point_pruner'
require_relative 'array_operations'
require_relative 'generic_reachability'
require_relative 'generic_array_snapshot'
require_relative 'symbol_labels'
require_relative 'defined_query_reachability_guard'
require_relative 'execution_reachability_proof'
require_relative 'class_scoped_retention_proof'
require_relative 'primitive_call_free_retention_proof'
require_relative 'core_semantic_upgrade'
module ChiburuPrototype
  # Executes normalized RITE in Wasm. The default path does not call the
  # application type, points-to, reachability or effect solvers. The opt-in
  # demand_guarded retention mode runs an isolated advisory analysis that never
  # authorizes deletion. Host supplies only the existing ABI.
  class GenericGenerator < WatGenerator; attr_reader :emission_ir, :emission_memory, :module_assembly_ir
    OPCODES = %w[NOP MOVE LOADI8 LOADINEG LOADI__1 LOADI_0 LOADI_1 LOADI_2 LOADI_3 LOADI_4 LOADI_5 LOADI_6 LOADI_7 LOADI16 LOADI32 LOADSYM LOADNIL LOADSELF LOADTRUE LOADFALSE GETIV SETIV GETCONST GETIDX GETIDX0 SETIDX JMP JMPIF JMPNOT JMPUW SSEND SSEND0 SSENDB SEND SEND0 SENDB ENTER RETURN RETSELF RETNIL RETTRUE RETFALSE ADD ADDI ADDILV SUB SUBI SUBILV EQ LT LE GT GE STRING STRCAT ARRAY ARRAY2 HASH EXCEPT RESCUE RAISEIF MATCHERR KARG KEY_P KEYEND BLOCK BLKPUSH BLKCALL GETUPVAR SETUPVAR RETURN_BLK BREAK STOP DEBUG MUL DIV JMPNIL LOADL RANGE_INC RANGE_EXC ARYCAT ARYPUSH ARYSPLAT GETGV SETGV LAMBDA HASHADD HASHCAT INTERN AREF ASET APOST GETCV SETCV OCLASS CLASS MODULE EXEC METHOD DEF TDEF SDEF SCLASS TCLASS ALIAS UNDEF SUPER GETMCNST SETCONST SETMCNST ARGARY SYMBOL GETSV SETSV CORECALL CORESELF FIXEDCALL FIXEDSELF FIXEDCALLB FIXEDSELFB].freeze
    FULL_DIRECT_OBJECT_KINDS=%w[Instance ClassRef String Array Float Hash VisibilityScope Env Closure Cell Mutex].freeze
    FULL_DIRECT_VM_EXEC_CONSUMERS=%w[vm_send vm_object_exec_method vm_object_exec_body vm_object_eval vm_object_call_closure vm_object_class_new vm_resume].freeze
    def initialize(snapshot, specialize: false, trim: false, reachability: false, retention_mode:'closed', full_direct:false, full_retention:'all_saved', full_direct_body_sharing:false, full_direct_readonly_table_sharing:false, full_direct_continuation_boundary_compression:false, full_direct_pure_pc_update_elision:false, full_direct_i32_constant_fold:false, full_direct_dispatch_table:false, full_direct_event_outlining:false, core_semantic_upgraded:false)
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
      snapshot=CoreSemanticUpgrade.apply(snapshot) if ENV['CHIBURU_CORE_SEMANTIC_UPGRADE']=='1' && !core_semantic_upgraded
      snapshot=PackFormatSpecialization.apply(snapshot)
      @saved_snapshot_irep_ids=snapshot.fetch('ireps').map{|record|record.fetch('id')}.to_set
      @saved_snapshot_method_names=snapshot.fetch('methods').keys.to_set
      @snapshot=Marshal.load(Marshal.dump(snapshot));install_core_library!;normalize_legacy_snapshot!;@ireps=@snapshot.fetch('ireps');@specialize=specialize;@trim=trim
      if full_direct
        unsupported_kinds=@snapshot.fetch('objects',[]).map{|object|object['kind']}.uniq-FULL_DIRECT_OBJECT_KINDS
        raise Unsupported,"full direct unsupported snapshot object kind #{unsupported_kinds.first}" unless unsupported_kinds.empty?
      end
      @symbols=(@snapshot.fetch('symbols',[]).map{|e|e['name']}+@ireps.flat_map{|r|r['symbols']}+@ireps.flat_map{|r|r.fetch('local_names',[]).compact}+%w[req opt rest key keyreq keyrest block curry call new initialize read write delete + - == < <= > >= [] []= to_s label length size bytesize raise public_send send is_a? nil? message equal? class freeze frozen? first last clear delete_at pop at slice __send__ push << append prepend concat replace initialize_copy unshift shift block_given? * / <=> lock unlock try_lock locked? owned? magnitude truncate]).uniq
      @symbols |= Array(@snapshot.dig('source_loader','query_sites')).flat_map { |site| [site['instance_variable'],site['class_variable']].compact } if full_direct; @symbol_ids=@snapshot.fetch('symbols',[]).to_h{|e|[e['name'],e['id']]}
      (@symbols+@snapshot['classes'].keys).uniq.each{|name|@symbol_ids[name] ||= (@symbol_ids.values.max||0)+1}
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
      @symbols.each{|name|@symbol_ids[name] ||= (@symbol_ids.values.max||0)+1}
      @ivars=(@snapshot['objects'].select{|o|o['kind']=='Instance'}.flat_map{|o|o['ivars'].keys}+@symbols.grep(/^@/)).uniq.sort
      @snapshot['classes']=@snapshot['classes'].dup
      %w[Symbol NilClass TrueClass FalseClass Exception StandardError ScriptError SyntaxError LoadError NotImplementedError NameError RuntimeError ArgumentError NoMethodError TypeError ThreadError LocalJumpError FrozenError IndexError KeyError UncaughtThrowError RangeError ZeroDivisionError StopIteration NoMatchingPatternError Proc Enumerator Mutex].each do |name|
        next if @snapshot['classes'][name]
        @snapshot['classes'][name]={'id'=>@snapshot['classes'].values.map{|c|c['id']}.max+1,'super'=>@snapshot['classes'].dig(%w[Symbol NilClass TrueClass FalseClass Exception Proc Enumerator].include?(name) ? 'Object' : name=='StandardError' ? 'Exception' : 'StandardError','id'),'builtin'=>true}
      end
      @snapshot['classes']['KeyError']['super']=@snapshot['classes']['IndexError']['id'] if @snapshot['classes']['KeyError']['builtin']
      {'ScriptError'=>'Exception','SyntaxError'=>'ScriptError','LoadError'=>'ScriptError','NotImplementedError'=>'ScriptError','NameError'=>'StandardError','NoMethodError'=>'NameError','UncaughtThrowError'=>'ArgumentError','NoMatchingPatternError'=>'StandardError'}.each{|name,parent|@snapshot['classes'][name]['super']=@snapshot['classes'][parent]['id'] if @snapshot['classes'][name]['builtin']}
      @snapshot['classes']['ThreadError']['super']=@snapshot['classes']['StandardError']['id'] if @snapshot['classes']['ThreadError']['builtin']
      @snapshot['classes']['Mutex']['super']=@snapshot['classes']['Object']['id'] if @snapshot['classes']['Mutex']['builtin']
      %w[Array Hash].each do |name|
        @snapshot['classes'][name]['id']=@snapshot['classes'].values.map{|c|c['id']}.max+1 if @snapshot['classes'][name]['id']==0
      end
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
      @restored=GenericArraySnapshot.new(@snapshot,instance_layouts:@runtime_layouts)
      @snapshot['classes']['Range'] ||= {'id'=>@snapshot['classes'].values.map{|c|c['id']}.max+1,'super'=>1,'builtin'=>true}
      reach=GenericReachability.new(CoreFixedBindings.analysis_snapshot(@snapshot),supported_opcodes:OPCODES)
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
    end
    def generic_collection_runtime_wat
      @native_collection_gap=true
      app_collection_runtime_wat






    end
    def generic_value_runtime_wat
      @native_generic_array=true; wat=value_runtime_wat



      wat+"\n"+GenericRuntimeNativeIR.write_array_abi_fields
    end
    def install_core_library!
      core=@snapshot.delete('core_library')
      return unless core
      offset=@snapshot.fetch('ireps').length
      records=Marshal.load(Marshal.dump(core.fetch('ireps')))
      records.each do |r|
        r['id']+=offset
        r['children']=r.fetch('children',[]).map{|id|id+offset}
      end
      # Link the imported initialization scope; existing child indices stay intact.
      @snapshot['ireps'][0]['children'] << offset
      @snapshot['ireps'].concat(records)
      @array_enum_step_targets={}
      @snapshot['native_enum_step_definitions']={}
      core.fetch('methods').each do |name,id|
        next unless name.start_with?('Array#','Range#','Hash#','String#')
        @core_array_equal_irep=id+offset if name=='Array#==' && !@snapshot['methods'].key?(name)
        if name.start_with?('Array#','String#') && !@snapshot['methods'].key?(name)
          @array_enum_step_targets[name.split('#',2).last]=id+offset
          @snapshot['native_enum_step_definitions'][name]=id+offset if NativeValues::ENUM_STEP_METHODS.include?(name.split('#',2).last)
        end
        @snapshot['methods'][name] ||= id+offset
      end
    end

    def run_demand_guarded_advisory!(structural_proof)
      # This isolated analysis can explain why the structural proof retains a
      # body, but it never changes @active_ids. Structural closure remains the
      # sole deletion authority until demand completeness is independently
      # certified for the complete method world.
      require_relative '../source-loader/demand_invocation_facts'
      step_budget=Integer(ENV.fetch('CHIBURU_DEMAND_GUARD_STEPS','4096'))
      budget=Float(ENV.fetch('CHIBURU_DEMAND_GUARD_SECONDS','15'))
      raise ArgumentError,'demand guard step budget must be positive' unless step_budget.positive?
      raise ArgumentError,'demand guard wall-clock budget must be finite and positive' unless budget.finite? && budget.positive?
      analysis=CoreFixedBindings.analysis_snapshot(Marshal.load(Marshal.dump(@snapshot)))
      records=analysis.fetch('ireps').map{|record|record.fetch('id')}
      entry=GenericReachability.new(analysis,supported_opcodes:OPCODES).resolve_entry
      raise Unsupported,'demand advisory entry method cannot be resolved' unless entry
      analyzer=DemandInvocationFacts.new(analysis,records,entry,
        step_budget:step_budget,control_effects:true)
      roots=analyzer.root_execution_ids(entry)
      started=Process.clock_gettime(Process::CLOCK_MONOTONIC)
      reached=nil; summaries=nil; history=nil; error=nil
      begin
        reached,summaries,history=Timeout.timeout(budget){analyzer.solve_types(roots,{})}
      rescue StandardError => exception
        error={ 'class'=>exception.class.name, 'message'=>exception.message,
          'location'=>exception.backtrace&.first }
      end
      # Demand candidates are intentionally advisory. The extra audit catches
      # obvious unknown/pending facts and opaque sends; even a clean result is
      # not allowed to remove a structural root or child edge.
      tree=if summaries
        JSON.parse(JSON.generate(analyzer.tree(summaries,flow:true)))
      else
        {}
      end
      blockers=[]
      blockers << 'demand fixed point did not converge' unless analyzer.prototype_manifest&.dig('fixed_point','converged')
      blockers << 'demand invocation was refused' if analyzer.first_failed_invocation
      blockers << 'demand analysis timed out or raised' if error
      blockers << 'demand summary contains unknown or pending facts' if demand_tree_incomplete?(tree)
      blockers << 'demand analysis step budget exceeded' if analyzer.instance_variable_get(:@analysis_steps).to_i > step_budget
      structural=structural_proof.fetch('retained_ireps').to_set
      demand_reached=Array(reached).to_set
      advisory_candidates=blockers.empty? ? (records.to_set-demand_reached).to_a.sort : []
      # Reason ledger is deliberately scoped to structural roots and closure:
      # candidates removable by the existing proof are already approved there;
      # candidates demanded analysis would remove but structural retains stay.
      structural_roots=Array(structural_proof['roots']).to_set
      edge_rows=Array(structural_proof['child_edges']).filter_map do |edge|
        if edge.is_a?(Hash)
          [edge['parent']||edge['from'],edge['child']||edge['to']]
        elsif edge.is_a?(Array) && edge.length>=2
          edge.first(2)
        end
      end
      structural_children=edge_rows.group_by(&:first).transform_values{|edges|edges.map(&:last).uniq}
      denied=advisory_candidates.select{|id|structural.include?(id)}.map do |id|
        reasons=[]
        reasons << 'rooted by structural execution metadata' if structural_roots.include?(id)
        parents=structural_children.filter_map{|parent,children|parent if children.include?(id)}
        reasons << "child of retained structural IREP(s) #{parents.sort.join(',')}" unless parents.empty?
        reasons << 'retained by conservative structural closure' if reasons.empty?
        {'irep'=>id,'reasons'=>reasons}
      end
      structurally_removed=Array(structural_proof['candidate_removed_ireps']).sort
      ledger_limit=128
      reached_ids=Array(reached).sort
      structurally_denied_ids=advisory_candidates.select{|id|structural.include?(id)}.sort
      already_structurally_removed=advisory_candidates-structural.to_a
      @demand_guarded_manifest={
        'version'=>'demand-guarded-retention-v1','compiler_connected'=>true,
        'pruning_authorized'=>{'scope'=>'structural_proof_only','demand_invocation'=>false},
        'demand_status'=>blockers.empty? ? 'fixed_point_uncertified' : 'analysis-incomplete-not-proposed',
        'demand_fixed_point_converged'=>!!analyzer.prototype_manifest&.dig('fixed_point','converged'),
        'demand_summary_audit_passed'=>blockers.empty?,'demand_blockers'=>blockers,
        'demand_pruning_certified'=>false,
        'first_failed_invocation'=>analyzer.first_failed_invocation&.slice('reason','irep','pc','method'),
        'demand_error'=>error,'demand_roots'=>roots,'demand_reached_ireps'=>reached_ids.first(ledger_limit),
        'demand_reached_irep_count'=>reached_ids.length,
        'demand_advisory_candidate_removed_ireps'=>advisory_candidates.first(ledger_limit),
        'demand_advisory_candidate_removed_count'=>advisory_candidates.length,
        'structural_approved_removed_ireps'=>structurally_removed,
        'demand_candidates_denied'=>denied.first(ledger_limit),
        'demand_candidates_denied_count'=>structurally_denied_ids.length,
        'demand_candidates_already_structurally_removed'=>already_structurally_removed.first(ledger_limit),
        'demand_candidates_already_structurally_removed_count'=>already_structurally_removed.length,
        'ledger_limit'=>ledger_limit,
        'retained_ireps'=>structural_proof.fetch('retained_ireps'),
        'analysis_steps'=>analyzer.instance_variable_get(:@analysis_steps).to_i,
        'elapsed_seconds'=>Process.clock_gettime(Process::CLOCK_MONOTONIC)-started,
        'step_budget'=>step_budget,
        'wall_clock_budget_seconds'=>budget,
        'structural_retention_basis'=>structural_proof['retention_basis']
      }
    end

    def demand_tree_incomplete?(value)
      case value
      when Hash
        return true if %w[unknown pending incomplete].include?(value['state'].to_s)
        return true if value['unknown']==true || value['pending']==true
        value.any?{|key,child|key=='targets' && child==[] || demand_tree_incomplete?(child)}
      when Array then value.any?{|child|demand_tree_incomplete?(child)}
      else false
      end
    end

    def validate_structural_selection!
      ids=@active_ids.to_set
      available=@ireps.map{|record|record.fetch('id')}.to_set
      raise Unsupported,'structural selection contains unknown IREP IDs' unless ids.subset?(available)
      required_methods=@snapshot.fetch('methods',{}).values+@snapshot.fetch('core_methods',{}).values
      raise Unsupported,'structural selection removed a method body' unless required_methods.all?{|id|ids.include?(id)}
      @snapshot.fetch('objects',[]).each do |object|
        if object['kind']=='Closure'
          raise Unsupported,'structural selection removed a saved Closure body' unless ids.include?(object.fetch('irep'))
        end
        descriptor=object['method_value']
        if descriptor.is_a?(Hash) && descriptor['irep'].is_a?(Integer) && descriptor['irep']>=0
          raise Unsupported,'structural selection removed a saved method-value body' unless ids.include?(descriptor['irep'])
        end
      end
      @snapshot.fetch('core_fixed_definitions',{}).each_value do |row|
        raise Unsupported,'structural selection removed a fixed-operation body' unless ids.include?(row.fetch('id'))
      end
      @ireps.each do |record|
        next unless ids.include?(record.fetch('id'))
        record.fetch('children',[]).each do |child|
          raise Unsupported,"structural selection removed child IREP #{child} from #{record['id']}" unless ids.include?(child)
        end
        record.fetch('instructions',[]).each do |instruction|
          target=instruction.dig('core_fixed','id')
          raise Unsupported,"structural selection removed fixed target #{target}" if target && !ids.include?(target)
        end
      end
      source=@snapshot.fetch('source_loader',{})
      roots=source.fetch('source_roots',{})
      if %w[structural_autoload demand_guarded].include?(@full_retention)
        autoload_proof=@structural_retention_manifest.fetch('autoload_root_ledger')
        raise Unsupported,'semantic autoload ledger policy mismatch' unless autoload_proof['policy']=='semantic' && autoload_proof['complete']
        ledger=Array(autoload_proof['ledger'])
        descriptors=Array(source['autoloads'])
        expected=descriptors.map do |row|
          [row['owner'],row['name'],row['feature'],row['path'],row['resolution']]
        end.tally
        actual=ledger.map do |row|
          [row['owner'],row['name'],row['feature'],row['path'],row['resolution']]
        end.tally
        raise Unsupported,'semantic autoload ledger does not exactly cover source descriptors' unless actual==expected
        listed_values=Array(autoload_proof['retained_target_ireps'])
        raise Unsupported,'semantic autoload retained targets are not canonical integer IDs' unless listed_values.all?{|id|id.is_a?(Integer)&&id>=0}
        listed=listed_values.uniq.to_set
        row_targets=ledger.filter_map do |row|
          next unless row['retained'] && row['target_irep']
          raise Unsupported,'semantic autoload row target is not a canonical integer ID' unless row['target_irep'].is_a?(Integer)&&row['target_irep']>=0
          row['target_irep']
        end.uniq.to_set
        raise Unsupported,'semantic autoload retained target list differs from ledger rows' unless row_targets==listed
        unless listed.all?{|id|ids.include?(id)}
          raise Unsupported,'structural selection removed a ledger-retained autoload target'
        end
        ledger.each do |row|
          raise Unsupported,'semantic autoload row lacks Boolean retained flag' unless [true,false].include?(row['retained'])
          raise Unsupported,'semantic autoload row lacks string reasons' unless row['reasons'].is_a?(Array) && row['reasons'].all?{|reason|reason.is_a?(String)}
          descriptor=descriptors.find do |item|
            [item['owner'],item['name'],item['feature'],item['path'],item['resolution']]==
              [row['owner'],row['name'],row['feature'],row['path'],row['resolution']]
          end
          raise Unsupported,'semantic autoload row does not match descriptor' unless descriptor
          expected_target=if descriptor['resolution']=='ruby' && descriptor['path']
            canonical=roots[descriptor['path']]
            raise Unsupported,"semantic autoload source root is not a canonical integer: #{descriptor['path']}" unless canonical.is_a?(Integer) && canonical>=0
            canonical
          end
          raise Unsupported,"semantic autoload target ID mismatch for #{row['path']}" unless row['target_irep']==expected_target
          expected_retained=expected_target && ids.include?(expected_target)
          raise Unsupported,"semantic autoload retained flag disagrees with active set for #{row['path']}" unless row['retained']==!!expected_retained
        end
      else
        Array(source['autoloads']).each do |autoload|
          next unless autoload['resolution']=='ruby' && autoload['path'] && roots.key?(autoload['path'])
          id=roots.fetch(autoload['path']).to_i
          raise Unsupported,"structural selection removed pending autoload root #{autoload['path']}" unless ids.include?(id)
        end
      end
      true
    end

    def validate_primitive_call_free_selection!
      ids=@active_ids.to_set
      available=@ireps.map{|record|record.fetch('id')}.to_set
      baseline=@class_scoped_baseline_ids.to_set
      raise Unsupported,'primitive selection contains an unknown IREP ID' unless ids.subset?(available)
      raise Unsupported,'primitive selection escapes structural baseline' unless ids.subset?(baseline)
      entry=@primitive_call_free_retention_manifest.fetch('entry_irep')
      raise Unsupported,'primitive selection removed the exact root entry IREP' unless ids.include?(entry)
      owners=@class_scoped_owner_names
      @snapshot.fetch('methods',{}).each do |selector,id|
        owner=selector.split('#',2).first
        if owners.include?(owner)
          raise Unsupported,"primitive selection removed mapping body for preserved owner #{selector}" unless id.is_a?(Integer) && ids.include?(id)
        end
      end
      @snapshot.fetch('objects',[]).each do |object|
        if object['kind']=='Closure'
          raise Unsupported,'primitive selection removed a saved Closure root' unless ids.include?(object.fetch('irep'))
        end
        descriptor=object['method_value']
        if descriptor.is_a?(Hash) && descriptor['irep'].is_a?(Integer) && descriptor['irep']>=0
          raise Unsupported,'primitive selection removed a saved Method-value root' unless ids.include?(descriptor['irep'])
        end
      end
      @snapshot.fetch('core_fixed_definitions',{}).each_value do |row|
        raise Unsupported,'primitive selection removed a fixed helper root' unless ids.include?(row.fetch('id'))
      end
      @snapshot.fetch('native_enum_step_definitions',{}).each_value do |id|
        raise Unsupported,'primitive selection removed a native enumerator helper root' unless ids.include?(id)
      end
      @ireps.each do |record|
        next unless ids.include?(record.fetch('id'))
        record.fetch('children',[]).each do |child|
          raise Unsupported,"primitive selection removed child IREP #{child} from #{record['id']}" unless ids.include?(child)
        end
        record.fetch('instructions',[]).each do |instruction|
          target=instruction.dig('core_fixed','id')
          raise Unsupported,"primitive selection removed fixed target #{target}" if target && !ids.include?(target)
        end
      end
      true
    end

    def full_direct_vm_exec_consumer_audit(wat)
      # Stream WAT lexical tokens and inspect only named function scopes. This
      # avoids constructing a second full token array and AST for multi-megabyte
      # generated modules while still ignoring comments and string contents.
      consumers=Hash.new(0);owner=nil;cursor=0
      marker=/;;|;\(|"|^[ \t]*\(func\b|\$vm_exec/m
      while (match=marker.match(wat,cursor))
        token=match[0];position=match.begin(0);cursor=match.end(0)
        case token
        when ';;'
          cursor=(wat.index("\n",cursor) || wat.bytesize)
        when ';('
          depth=1
          while depth>0
            comment=/;\(|;\)/.match(wat,cursor)
            raise Unsupported,'unterminated WAT block comment during IREP consumer audit' unless comment
            cursor=comment.end(0)
            depth+=1 if comment[0]==';('
            depth-=1 if comment[0]==';)'
          end
        when '"'
          quote=cursor
          loop do
            quote=wat.index('"',quote)
            raise Unsupported,'unterminated WAT string during IREP consumer audit' unless quote
            backslashes=0;back=quote-1
            while back>=0 && wat.getbyte(back)==92;backslashes+=1;back-=1;end
            if backslashes.even?
              cursor=quote+1
              break
            end
            quote+=1
          end
        else
          if token.lstrip.start_with?('(func')
            function_pos=position+token.index('(')
            declaration=wat.byteslice(function_pos,256).match(/\A\(func\s+(\$[^\s()]+)?/)
            owner=declaration && declaration[1] ? declaration[1].delete_prefix('$') : '(anonymous function)'
          else
            following=wat.getbyte(match.end(0))
            next if following && ((following>=48&&following<=57)||(following>=65&&following<=90)||(following>=97&&following<=122)||[36,45,46,95].include?(following))
            before=wat.byteslice([0,position-64].max, [64,position].min)
            next unless before.match?(/\((?:call|return_call)\s+\z/)
            raise Unsupported,'full direct IREP consumer audit found vm_exec call outside a named function' unless owner
            consumers[owner]+=1
          end
        end
      end
      unexpected=consumers.keys-FULL_DIRECT_VM_EXEC_CONSUMERS
      raise Unsupported,"full direct IREP consumer audit found unknown vm_exec callers: #{unexpected.sort.join(',')}" unless unexpected.empty?
      source_paths=%w[exception_runtime_ir.rb proc_runtime_ir.rb backref_ir.rb event_finish_ir.rb vm_call_origin_ir.rb irep_leaf_ir.rb source_site_ir.rb vm_dispatch_ir.rb irep_operand_ir.rb vm_interpreter_ir.rb native_continuation_ir.rb generic_runtime.wat vm_object_parity.wat enumerator_continuation.wat frame_transfer_ir.rb coroutine_ir.rb shared_frame_ir.rb irep_flow_ir.rb module_ir.rb generic_generator.rb core_operations_runtime.rb core_fixed_bindings.rb closure_class_contract.rb closure_snapshot.rb ../../capture/native_release.rb app_instances.rb app_instance_runtime.folded-ir.json app_iteration_native_ir.rb app_native_acceptance_runtime_ir.rb app_singleton_runtime.folded-ir.json cell_capture_runtime_ir.rb core_operations_runtime_ir.rb enumerator_continuation_runtime_ir.rb generic_builtins_ir.rb generic_runtime_ir.rb generic_runtime_native_ir.rb graph_hash_set.folded-ir.json host_codec_native_ir.rb lexical_super_native_ir.rb native_callback_continuation_builtins_ir.rb native_collection_runtime_ir.rb native_folded_recipe_ir.rb native_instruction_tree_adapter.rb native_ir/folded/app_iteration_runtime.json native_ir/folded/array_initialize_aot_runtime.json native_ir/folded/base64_kernel.json native_ir/folded/binary_float_kernel.json native_ir/folded/binary_integer_kernel.json native_ir/folded/core_operations_runtime.json native_ir/folded/float_text_runtime.json native_ir/folded/generic_app_call.json native_ir/folded/generic_array_value.json native_ir/folded/generic_runtime_core.json native_ir/folded/generic_runtime_execution.json native_ir/folded/generic_runtime_symbol_helpers.json native_ir/folded/generic_runtime_vm_send.json native_ir/folded/native_value_runtime.json native_ir/folded/object_shell_saved.json native_ir/folded/vm_base64_codec.json native_ir/folded/vm_collection_parity.json native_ir/folded/vm_entry_ext.json native_ir/folded/vm_enumerator_parity.json native_ir/folded/vm_format_decimal.json native_ir/folded/vm_integer_codec.json native_ir/folded/vm_scalar_parity.json native_ir/generic_runtime_shell.wat native_ir/host_codec_entry.json native_ir/object_builtin_recipes.json native_ir/string_numeric/app_scalar_runtime.json native_ir/string_numeric/arithmetic_runtime.json native_ir/string_numeric/base64_kernel.json native_ir/string_numeric/binary_float_kernel.json native_ir/string_numeric/binary_integer_kernel.json native_ir/string_numeric/core_api_v46.json native_ir/string_numeric/float_text_runtime.json native_ir/string_numeric/folded_base64_aot_adapters.json native_ir/string_numeric/folded_binary_float_aot_adapters.json native_ir/string_numeric/folded_binary_integer_aot_adapters.json native_ir/string_numeric/folded_core_api_v46.json native_ir/string_numeric/folded_float_text_runtime.json native_ir/string_numeric/folded_string_case_runtime.json native_ir/string_numeric/folded_string_encode_runtime.json native_ir/string_numeric/folded_string_runtime.json native_ir/string_numeric/folded_string_split_aot.json native_ir/string_numeric/folded_string_web_aot.json native_ir/string_numeric/integer_chr_encoding.json native_ir/string_numeric/string_case_runtime.json native_ir/string_numeric/string_runtime.json native_ir/string_numeric/string_split_aot.json native_ir/string_numeric/string_web_aot.json native_ir/string_numeric/vm_base64_codec.json native_ir/string_numeric/vm_format_decimal.json native_ir/string_numeric/vm_integer_codec.json native_ir/string_numeric/vm_scalar_parity.json native_static_runtime_ir.rb native_template_ir.rb native_templates/collections/array_equality_aot.json native_templates/collections/array_join_aot.json native_templates/collections/folded/app_collections_runtime.json native_templates/collections/folded/array_callback_constructors.json native_templates/collections/folded/array_completion_runtime.json native_templates/collections/folded/array_equality_aot.json native_templates/collections/folded/array_join_aot.json native_templates/collections/folded/generic_hash_runtime.json native_templates/collections/folded/hash_access_runtime.json native_templates/collections/folded/hash_api_runtime.json native_templates/collections/folded/hash_core_storage.json native_templates/collections/folded/hash_equal_runtime.json native_templates/collections/folded/hash_format_runtime.json native_templates/collections/folded/hash_iteration_runtime.json native_templates/collections/folded/hash_key_runtime.json native_templates/collections/hash_api_runtime.json native_templates/collections/hash_core_storage.json native_templates/collections/hash_format_runtime.json native_templates/collections/hash_iteration_runtime.json native_templates/collections/hash_key_runtime.json native_templates/core/app_call_wrapper.json native_templates/core/value_runtime_v3.json native_templates/core/value_runtime_v4.json native_value_builtins_ir.rb native_value_runtime_ir.rb native_value_templates_ir.rb native_value_vm_send_ir.rb object_builtin_native_ir.rb object_native_ir.rb object_reflection_native_ir.rb object_shell_native_ir.rb object_vm_send_ir.rb proc_closure_runtime_ir.rb proc_return_control_ir.rb return_control_ir.rb string_numeric_native_ir.rb string_runtime_builtins_ir.rb vcall_wrapper.folded-ir.json vm_collection_parity_ir.rb vm_execution_builtins_ir.rb vm_execution_native_ir.rb vm_object_parity.folded-ir.json vm_object_parity.native-ir.json vm_regexp_builtins_ir.rb vm_scalar_parity_native_ir.rb vm_time_parity_ir.rb wat_app_call_wrapper_ir.rb wat_base_runtime_ir.rb native_ir/native_function_signatures.json module_assembly_ir.rb native_ir/module_global_bridge.json host_entry_assembly_ir.rb assembly_pruner_ir.rb vm_module_assembly_ir.rb sparse_data_ir.rb sparse_data_segments.rb i32_constant_fold_ir.rb function_analysis_ir.rb runtime_section_emission.rb runtime_main_plan.rb continuation_site_effects_ir.rb irep_continuation_placement_ir.rb runtime_field_section.rb assembly_render_session.rb full_direct_assembly_audit_ir.rb aot_body_compatibility_report.rb]
      {
        'approved_calling_functions'=>FULL_DIRECT_VM_EXEC_CONSUMERS,
        'observed_calling_functions'=>consumers.keys.sort,
        'call_counts'=>consumers.sort.to_h,
        'source_sha256'=>source_paths.to_h do |name|
          ["lib/#{name}",Digest::SHA256.file(File.join(__dir__,name)).hexdigest]
        end,
        'id_sources'=>{
          'method_lookup'=>'snapshot app/core method bodies; all are structural roots',
          'saved_callable'=>'Closure.irep and method_value.irep bodies; structural roots',
          'definition_children'=>'all normalized RITE children retained from every active IREP',
          'fixed_core'=>'instruction core_fixed.id targets and core_fixed_definitions bodies are roots',
          'pending_autoload'=>'resolved pending source_loader autoload path to source_roots IREP',
          'home_scope'=>'return_home/break_home scope_irep remains in the full snapshot and is metadata only'
        }
      }
    end
    def normalize_legacy_snapshot!
      return unless @snapshot['schema_version']==2
      @snapshot.merge!('schema_version'=>4,'object_graph_codec'=>ObjectGraph::VERSION,'object_graph_contract'=>ObjectGraph.contract,'symbols'=>[],'shapes'=>[])
      shapes={}
      @snapshot['objects'].each do |object|
        object['frozen']=false unless object.key?('frozen')
        if object['kind']=='Instance'
          slots=object.fetch('ivars').keys.sort
          id=shapes[slots] ||= shapes.length+1
          object['shape_id']=id
        elsif object['kind']=='Hash'
          {'default'=>nil,'default_proc'=>nil,'default_mode'=>'value','compare_by_identity'=>false}.each{|k,v|object[k]=v unless object.key?(k)}
        end
      end
      @snapshot['shapes']=shapes.map{|slots,id|{'id'=>id,'ivars'=>slots}}
    end
    def literal_leaf?(r)
      ins=r['instructions']
      return false unless ins.first['op']=='ENTER' && ins.first['args'][0]==0 && ins.last['op']=='RETURN'
      defined=[]
      ins[1...-1].each do |i|
        a,b=i['args']
        if i['op']=='MOVE'
          return false unless defined.include?(b)
        elsif !%w[STRING LOADNIL LOADTRUE LOADFALSE LOADI8 LOADI_0 LOADI_1 LOADI_2 LOADI_3 LOADI_4 LOADI_5 LOADI_6 LOADI_7].include?(i['op'])
          return false
        end
        defined<<a
      end
      defined.include?(ins.last['args'][0])
    end
    def blob(bytes)
      at=@cursor; @emission_ir ||= EmissionIR::Document.new; @last_ir_data=@emission_ir.add_data(at,bytes); @data<<@last_ir_data.to_wat; @cursor=(at+bytes.bytesize+7)&~7; at
    end
    def record_table_blob(bytes)
      return blob(bytes) unless @trim
      # Preserve IDs, addresses and allocation size. Fresh Wasm memory is
      # zero-filled; initialize only runs that contain retained descriptors.
      at=@cursor;runs=[];start=nil
      @record_data.each_with_index do |record,index|
        if record.bytes.any?{|byte|byte!=0}
          start ||= index
        elsif start
          runs<<[start,index];start=nil
        end
      end
      runs<<[start,@record_data.length] if start
      # Segment overhead can exceed zero padding when nearly all code is kept.
      sparse_cost=runs.sum{|first,last|(last-first)*32+16}
      return blob(bytes) if sparse_cost>=bytes.bytesize
      runs.each do |first,last|
        @cursor=at+first*32
        blob(bytes.byteslice(first*32,(last-first)*32))
      end
      @cursor=(at+bytes.bytesize+7)&~7
      at
    end
    def readonly_table_blob(kind, bytes, irep_id)
      stats=@readonly_table_stats.fetch(kind)
      stats['references']+=1
      stats['input_bytes']+=bytes.bytesize
      cache=@readonly_table_caches.fetch(kind)
      pointer=if @full_direct_readonly_table_sharing && cache.key?(bytes)
        cache.fetch(bytes)
      else
        allocated=blob(bytes)
        stats['allocations']+=1
        stats['allocated_bytes']+=bytes.bytesize
        cache[bytes.dup.freeze]=allocated if @full_direct_readonly_table_sharing
        allocated
      end
      @readonly_table_pointer_ids.fetch(kind)[irep_id]=pointer
      @readonly_table_content_ids.fetch(kind)[irep_id]=bytes.dup.freeze
      pointer
    end
    def readonly_table_sharing_manifest
      tables=@readonly_table_stats.to_h do |kind,stats|
        row=stats.merge('saved_bytes'=>stats['input_bytes']-stats['allocated_bytes'])
        row['shared_content_groups']=@readonly_table_content_ids.fetch(kind).group_by{|_id,content|content}.values.select{|group|group.length>1 && !group.first.last.empty?}.map do |group|
          ids=group.map(&:first).sort
          pointers=ids.map{|id|@readonly_table_pointer_ids.fetch(kind).fetch(id)}.uniq
          raise Unsupported,"#{kind} identical table contents have different pointers" unless pointers.length==1
          {'irep_ids'=>ids,'byte_length'=>group.first.last.bytesize,'sha256'=>Digest::SHA256.hexdigest(group.first.last),'pointer'=>pointers.first}
        end.sort_by{|group|group.fetch('irep_ids').first} if @full_direct_readonly_table_sharing
        [kind,row]
      end
      {'enabled'=>@full_direct_readonly_table_sharing,
       'scope'=>'exact byte-identical symbol ID and catch-handler tables only',
       'generic_blob_pool_heap_descriptor_sharing'=>false,
       'tables'=>tables,
       'cache_keys'=>'exact binary byte strings, separate cache per table kind'}
    end
    def record_bytes(r)
      ins=r['instructions'];pcs=ins.each_with_index.to_h{|i,n|[i['pc'],n]};pcs[r['ilen']]=ins.length
      symbols=readonly_table_blob('symbols',r['symbols'].map{|s|@symbol_ids.fetch(s)}.pack('V*'),r['id'])
      pools=blob(r['pool'].map{|p|if p.key?('float_bits');at=blob([12,1,cid('Float'),8,0,0,1].pack('V4Q<V2')+[p.fetch('float_bits')].pack('Q<'));raw=[at].pack('Q<');elsif p.key?('integer');n=p.fetch('integer');if n>=-(2**60) && n<2**60;raw=[(n*8+1)&(2**64-1)].pack('Q<');elsif @retention_mode=='all_saved';raw=[0].pack('Q<');else;raise Unsupported,'integer pool outside int61';end;else;raw=[p.fetch('bytes','')].pack('H*');end;[blob(raw),raw.bytesize].pack('V2')}.join)
      catches=readonly_table_blob('catches',r.fetch('catch_handlers',[]).map{|h|[h['type'],pcs.fetch(h['begin']),pcs.fetch(h['end']),pcs.fetch(h['target'])].pack('V4')}.join,r['id'])
      rows=record_bytes_for_instructions(r).map{|row|row.pack('V4')}.join
      code=@compiled.key?(r['id']) ? 0 : blob(rows)
      [r['nregs'],@full_direct ? 0 : ins.length,code,catches,r.fetch('catch_handlers',[]).length,pools,symbols,r['instructions'].first['args'][0]||0].pack('V8')
    end
    def sid(name) = "(i32.const #{@symbol_ids.fetch(name)})"
    def cid(name) = @snapshot['classes'].dig(name,'id') || 0
    def reg(n) = "(i64.load (i32.add (local.get $regs) (i32.mul #{n} (i32.const 8))))"
    def put(n,v) = "(i64.store (i32.add (local.get $regs) (i32.mul #{n} (i32.const 8))) #{v})"
    def a = '(local.get $a)'
    def b = '(local.get $b)'
    def c = '(local.get $c)'
    def generate
      previous_render_session=Thread.current[ModuleIR::AssemblyRenderSession::KEY]; Thread.current[ModuleIR::AssemblyRenderSession::KEY]=ModuleIR::AssemblyRenderSession.new
      @module_assembly_ir=nil
      previous_assembly_catalog=ModuleIR::AssemblyCatalog.current
      previous_field_sections=Thread.current[ModuleIR::AssemblyCatalog::PURE_KEY]
      Thread.current[ModuleIR::AssemblyCatalog::PURE_KEY]=true
      # Every selected execution strategy shares explicitly ordered IR.
      @module_assembly_catalog=nil
      Thread.current[ModuleIR::AssemblyCatalog::KEY]=nil
      @aot_control_irs={}; @aot_body_irs={}; @aot_frame_irs={}; @aot_function_irs={}
      previous_runtime_plan_only=@runtime_plan_only
      @runtime_plan_only=true
      begin
        runtime_template # Populate the plan without serializing its compatibility shell.
      ensure
        @runtime_plan_only=previous_runtime_plan_only
      end
      lexical=ModuleIR::AssemblyCatalog.capture_section { LexicalSuperRuntime.helper_fields(snapshot:@snapshot,offsets:@restored.offsets,symbols:@symbol_ids) }
      @runtime_main_plan.append_section(lexical)
      # Allocate the dispatch error literal at its historical position, before
      # late native producers allocate their data. Bind the final alias-aware
      # dispatcher only after AOT compilation below.
      full_direct_dispatch_ir if @full_direct
      @runtime_main_plan.bind_native_slots(self)
      if @full_direct
        prepare_full_direct_site_handlers
        handlers=''
      else
        vm_dispatch_handlers(serialize:false) # Build the retained interpreter without compatibility text.
      end
      if @retention_mode=='all_saved'
        @manifest['blocked_runtime_sites']=@blocked_runtime_sites.map{|row|runtime_site_manifest(row)}
        @manifest['lowered_runtime_sites']=@lowered_runtime_sites.map{|row|runtime_site_manifest(row)}
        @manifest['conditionally_unsupported_query_semantics']=['native respond_to? override','respond_to_missing? hook','protected method visibility','missing method']
        @manifest['supported_query_conditions']=['exact validated defined_method_call site','receiver_kind local','literal method/token/kind arguments match','public method lookup returns method','public native method confirmed by vm_object_respond_to','private or undef lookup returns nil','receiver evaluation GuestRaised becomes nil']
      end
      aot_fields=@full_direct ? full_direct_aot_fields : @compiled.values.map{|r|@method_aot ? aot_method_field(r) : aot_leaf_field(r)}.freeze
      if @full_direct_continuation_boundary_compression
        @manifest['full_direct_continuation_boundary_compression']={
          'enabled'=>true,'applies_only_when_enumerator_continuation_is_enabled'=>true,
          'classification'=>'existing entry/branch/ENTER/terminal/catch boundaries plus every exact-site handler and generated body containing vm_replay, a status write, PC/frame-position access, control transfer, or helper call',
          'per_irep'=>@continuation_boundary_ledger.sort_by{|row|row['irep_id']},
          'instruction_count'=>@continuation_boundary_ledger.sum{|row|row['instruction_count']},
          'old_boundary_count'=>@continuation_boundary_ledger.sum{|row|row['old_boundary_count']},
          'new_boundary_count'=>@continuation_boundary_ledger.sum{|row|row['new_boundary_count']},
          'opcode_rows_changed'=>false,'irep_ids_or_descriptor_metadata_changed'=>false
        }
      end
      if @full_direct_pure_pc_update_elision
        rows=@pure_pc_update_ledger.sort_by{|row|row['irep_id']}
        @manifest['full_direct_pure_pc_update_elision']={
          'enabled'=>true,'opcode_whitelist'=>%w[NOP MOVE LOADI8 LOADINEG LOADI__1 LOADI_0 LOADI_1 LOADI_2 LOADI_3 LOADI_4 LOADI_5 LOADI_6 LOADI_7 LOADI16 LOADI32 LOADSYM LOADNIL LOADSELF LOADTRUE LOADFALSE],
          'condition'=>'generated body has no call, replay, status write, PC/at access, control transfer, or exact runtime site; final instruction of a block remains unchanged',
          'per_irep'=>rows,'elided_instruction_count'=>rows.sum{|row|row['elided_instruction_indices'].length},
          'vm_step_updates_preserved'=>true,'record_and_symbol_metadata_changed'=>false
        }
      end
      @manifest['full_direct_event_outlining']=@full_direct_event_outline_stats.merge(
        'scope'=>'AOT method event-exit suffix only',
        'shared_helper'=>'vm_aot_finish_event',
        'suspension_status7_path_present'=>!!@enum_continuation,
        'per_invocation_cost'=>'one direct helper call at method event exit; no extra calls per bytecode instruction',
        'preserved_semantics'=>['status 7 suspension frame serialization','frame unwind/event behavior','resumption to the same local run loop','final status/value/target results'],
        'unchanged_metadata'=>['IREP IDs','descriptor metadata','opcode rows','reachability']) if @full_direct_event_outlining




      if !@full_direct
        interpreter=ModuleIR::VMAssemblyFunction.new(frame:@vm_interpreter_ir,sites:@source_site_irs,
          call_origin:@vm_call_origin_ir,dispatch:@vm_dispatch_ir,function:@vm_interpreter_function_ir)


        @runtime_main_plan.bind(:vm_interpreter,[ModuleIR::AssemblyField.new(:interpreter,interpreter)])
      end

      @runtime_main_plan.bind(:vm_interpreter,[ModuleIR::AssemblyField.new(:dispatch,full_direct_dispatch_ir,id:'vm_exec_object_body')]) if @full_direct
      # Artifact metrics use serialization of the completed plan, never template
      # marker replacement or text slicing to select executable fields.
      body=@full_direct ? assembly_section_bytesize(@runtime_main_plan.fields) : 0
      # Extension runtime builders may append literal/data blobs. Materialize
      # every fragment exactly once before fixing the heap base and memory size.
      value_wat=ModuleIR::AssemblyCatalog.capture_section { generic_value_runtime_wat }
      collection_fields=collection_assembly_fields
      scalar_fields=StringNumericNativeIR.app_scalar_runtime_fields(records:true).map { |record| ModuleIR::AssemblyField.new(:native,record) }
      shared_fields=@method_aot ? shared_frame_irs.values.map { |ir| ModuleIR::AssemblyField.new(:shared,ir) } : []
      collection_bytes=@full_direct ? assembly_section_bytesize(collection_fields) : 0
      scalar_bytes=@full_direct ? assembly_section_bytesize(scalar_fields) : 0
      # SharedFrame binds lexical-super preservation before WAT emission.
      if @full_direct_event_outlining
        @event_finish_ir=ModuleIR::EventFinish.new(continuation:!!@enum_continuation)
        shared_fields << ModuleIR::AssemblyField.new(:shared,@event_finish_ir)
      end
      shared_method_bytes=@full_direct ? assembly_section_bytesize(shared_fields) : 0
      @dispatch_table_manifest=full_direct_dispatch_ir.manifest if @full_direct_dispatch_table
      heap=(@cursor+7)&~7
      @emission_memory=ModuleIR::Memory.new(id:'linear_memory',minimum:[(heap+65535)/65536,2].max,maximum:@emission_memory_max_pages || 16)
      fields=native_imports_ir.map { |entry| ModuleIR::AssemblyField.new(:import,entry) }
      fields << ModuleIR::AssemblyField.new(:memory,@emission_memory,exports:['memory'])
      fields << ModuleIR::AssemblyField.new(:global,ModuleIR::Global.new(id:'heap',type: :i32,mutable:true,value:heap))
      fields << ModuleIR::AssemblyField.new(:global,ModuleIR::Global.new(id:'next_object_id',type: :i64,mutable:true,value:@snapshot['objects'].map { |object| object['id'] }.max+1))
      if @full_direct_dispatch_table
        plan=full_direct_dispatch_ir
        type,table=plan.table_definitions(maximum:nil)
        fields << ModuleIR::AssemblyField.new(:type,type)
        fields << ModuleIR::AssemblyField.new(:table,table)
        fields << ModuleIR::AssemblyField.new(:dispatch_unknown,plan) if plan.holes.positive?
      end
      segments=@restored.segments+@emission_ir.data.map { |segment| [segment.address,segment.bytes] }
      segments.each_with_index do |(address,bytes),index|
        segment=ModuleIR::Data.new(id:"module_data_#{index}",memory:ModuleIR::Ref.new(:memory,'linear_memory'),address:address,bytes:bytes)
        fields << ModuleIR::AssemblyField.new(:data,segment)
      end
      fields.concat(value_wat.checked_fields)
      fields.concat(collection_fields).concat(scalar_fields).concat(shared_fields)
      fields.concat(aot_assembly_fields)
      fields.concat(@runtime_main_plan.fields)
      @module_assembly_ir=ModuleIR::Assembly.new(fields)
      @module_assembly_ir,@module_assembly_completion_manifest=@module_assembly_ir.cleanup_completion_data(@completion_text_addresses.to_a) unless @trim
      writer=ModuleIR::AssemblyWatWriter.new; wat=nil
      @manifest['module_assembly_ir']=@module_assembly_ir.summary.merge(@runtime_main_plan.manifest)
      @manifest['full_direct_dispatch_table']=@dispatch_table_manifest if @dispatch_table_manifest
      if @full_direct_i32_constant_fold
        require_relative 'i32_constant_fold_ir'
        folder=ModuleIR::I32ConstantFold.new
        before=writer.assembly_bytesize(@module_assembly_ir)
        @module_assembly_ir=folder.assembly(@module_assembly_ir)
        record_i32_constant_fold(folder.counts,before:before,after:writer.assembly_bytesize(@module_assembly_ir),phase:'final_module')
      end
      @manifest['full_direct_i32_constant_fold']=@i32_constant_fold_stats.merge('enabled'=>true,
        'semantics'=>'i32 addition/multiplication modulo 2^32; only both-literal operands folded') if @full_direct_i32_constant_fold
      @manifest['vm_features']={'trimmed'=>@trim,'retained_opcodes'=>@trim ? OPCODES & @required_opcodes : OPCODES,'removed_opcodes'=>@trim ? OPCODES-@required_opcodes : [],'retained_builtins'=>@emitted_builtins,'dynamic_method_names'=>@dynamic_names,'retention'=>'all captured classes/heap retained; methods/RITE selected by conservative name closure; opcode union of retained unspecialized records; dynamic send retains every builtin'}
      if @trim
        require_relative 'assembly_pruner_ir'
        pruner=ModuleIR::AssemblyPruner.new(functions:ArrayOperations::FUNCTIONS)
        domain=nil
        if ENV['CHIBURU_NATIVE_NAME_PRUNING']!='off' && !@dynamic_names && @reachability_manifest['fallback'].nil?
          internal,_unknown=pruner.literals(@module_assembly_ir,'vm_send',argument:1)
          aliases=@snapshot.fetch('method_native_aliases',{}).values.filter_map { |v| @symbol_ids[v['name']] }
          domain=(@required_builtins.filter_map { |name| @symbol_ids[name] }+internal+aliases).uniq
          @manifest['vm_features']['native_name_domain']=domain.map { |id| @symbol_ids.key(id) }.compact.sort
        end
        @module_assembly_ir=pruner.prune(@module_assembly_ir,native_domain:domain)
        # Legacy time imports are inserted only when a retained body calls one.
        time_used=@module_assembly_ir.definitions.grep(ModuleIR::Function).any? do |function|
          found=false
          function.each_instruction { |i| found=true if i.arguments.grep(ModuleIR::Ref).any? { |r| r.kind==:function && r.id.start_with?('vm_time_') } }
          found
        end
        unless time_used
          unused_imports=@module_assembly_ir.definitions.grep(ModuleIR::Function).select { |f| f.import && f.id.start_with?('vm_time_') }.map { |f| '$'+f.id }
          pruner.manifest['roots']-=unused_imports
          @module_assembly_ir=ModuleIR::Assembly.new(@module_assembly_ir.fields.reject { |field| field.style==:import && field.definition.id.start_with?('vm_time_') })
        end
        @module_assembly_ir,@module_assembly_completion_manifest=@module_assembly_ir.cleanup_completion_data(@completion_text_addresses.to_a)
        @manifest['vm_features'].merge!(pruner.manifest)
        @manifest['module_assembly_ir']=@module_assembly_ir.summary.merge(@runtime_main_plan.manifest)
      end
      if ENV.fetch('CHIBURU_EMPTY_DATA_STRIP','1')=='1'
        @module_assembly_ir,@manifest['empty_data_segments']=@module_assembly_ir.remove_empty_data
        @manifest['module_assembly_ir']=@module_assembly_ir.summary.merge(@runtime_main_plan.manifest)
      end
      wat=writer.write(@module_assembly_ir)
      if @full_direct
        emitted_ids=@compiled.keys.to_set
        expected_ids=@active_ireps.map{|record|record.fetch('id')}.to_set
        raise Unsupported,'full direct IREP coverage mismatch' unless emitted_ids==expected_ids
        descriptor_rows=@record_data.map{|record|record.unpack('V8')}
        raise Unsupported,'full direct descriptor table contains executable instruction rows' unless descriptor_rows.all?{|row|row[1]==0&&row[2]==0}
        expected_emitted=@full_direct_body_sharing ? @emitted_aot_ids : emitted_ids.to_a
        assembly_audit=full_direct_assembly_audit_ir(@module_assembly_ir,expected_emitted)
        @manifest['full_direct_ir_audit']=assembly_audit.summary
        raise Unsupported,'full direct runtime marker unexpectedly emitted' if @data.any?{|segment|segment.include?('CHIBURU_RITE_RUNTIME_V1')}
        if @full_direct_body_sharing
          raise Unsupported,'full direct body-sharing alias coverage mismatch' unless @aot_aliases.keys.to_set==emitted_ids && @aot_aliases.values.all?{|id|expected_emitted.include?(id)}
          dispatcher_audit=assembly_audit.dispatcher_audit
          @manifest['full_direct_dispatch_table']['dispatcher_audit']=dispatcher_audit if @full_direct_dispatch_table
          @body_sharing_manifest['dispatcher_audit']=dispatcher_audit.merge('direct_dispatcher'=>'vm_exec_object_body')
          @body_sharing_manifest['original_id_argument_preserved']={'vm_exec_object_body'=>true}
          @manifest['full_direct_certificate_body_sharing']={
            'enabled'=>true,
            'logical_irep_count'=>@aot_aliases.length,
            'unique_emitted_function_count'=>@emitted_aot_ids.length,
            'alias_map_sha256'=>Digest::SHA256.hexdigest(JSON.generate(@aot_aliases.sort.to_h)),
            'canonical_body_sha256'=>@body_sharing_manifest.fetch('emitted_function_body_sha256'),
            'original_id_argument_preserved'=>@body_sharing_manifest.fetch('original_id_argument_preserved'),
            'dispatcher_audit'=>@body_sharing_manifest.fetch('dispatcher_audit')
          }
          @manifest['full_direct_body_sharing']=@body_sharing_manifest
        end
        if @full_direct_dispatch_table && !@full_direct_body_sharing
          @manifest['full_direct_dispatch_table']['dispatcher_audit']=assembly_audit.dispatcher_audit
        end
        consumer_audit_started=Process.clock_gettime(Process::CLOCK_MONOTONIC)
        runtime_surface_bytes=body+value_wat.bytesize+collection_bytes+scalar_bytes+shared_method_bytes
        consumer_audit=full_direct_vm_exec_consumer_audit_ir(@module_assembly_ir)
        consumer_audit['elapsed_seconds']=Process.clock_gettime(Process::CLOCK_MONOTONIC)-consumer_audit_started
        consumer_audit['audited_runtime_surface_bytes']=runtime_surface_bytes
        consumer_audit['direct_aot_body_bytes']=ModuleIR::AssemblyWatWriter.new.section_bytesize(aot_fields)
        certificate_version=@full_direct_body_sharing ? 'direct-ireps-v1+structural-body-sharing-v1' : 'direct-ireps-v1'
        certificate_version+='+dispatch-table-v1' if @full_direct_dispatch_table
        certificate_version+='+readonly-tables-v1' if @full_direct_readonly_table_sharing
        @manifest['full_direct_certificate']={
          'certificate_version'=>certificate_version,
          'coverage_irep_ids'=>emitted_ids.to_a.sort,
          'record_count'=>expected_ids.length,
          'emitted_function_count'=>@full_direct_body_sharing ? @emitted_aot_ids.length : emitted_ids.length,
          'logical_emitted_irep_count'=>emitted_ids.length,
          'opcode_row_bytes'=>0,
          'descriptor_instruction_count_nonzero'=>0,
          'descriptor_instruction_pointer_nonzero'=>0,
          'descriptor_table_sha256'=>Digest::SHA256.hexdigest(@record_data.join),
          'dispatcher_has_opcode_loop'=>false,
          'dispatcher_has_opcode_fetch'=>false,
          'compiled_bodies_have_opcode_fetch_or_dispatch'=>false,
          'generic_fallback_counter_increment_count'=>0,
          'rite_runtime_marker_emitted'=>false,
          'unknown_id_behavior'=>'NotImplementedError',
          'late_rite_loading'=>false,
          'guarded_runtime_sites'=>@blocked_runtime_sites.map{|row|runtime_site_manifest(row)},
          'lowered_guarded_sites'=>@lowered_runtime_sites.map{|row|runtime_site_manifest(row)},
          'structurally_removed_guarded_sites'=>Array(@structurally_removed_runtime_sites).map{|row|runtime_site_manifest(row)},
          'unsupported_direct_opcode_sites'=>Array(@full_direct_unsupported_opcodes),
          'lowered_direct_opcode_sites'=>Array(@full_direct_lowered_opcodes),
          'snapshot_object_kinds'=>@snapshot.fetch('objects',[]).map{|object|object['kind']}.uniq.sort,
          'supported_native_object_kinds'=>FULL_DIRECT_OBJECT_KINDS
        }
        if @full_direct_readonly_table_sharing
          tables=@manifest_readonly_table_sharing.fetch('tables')
          @manifest['full_direct_certificate']['readonly_table_sharing']={
            'enabled'=>true,
            'manifest_sha256'=>Digest::SHA256.hexdigest(JSON.generate(@manifest_readonly_table_sharing)),
            'saved_payload_bytes'=>tables.values.sum{|table|table.fetch('saved_bytes')},
            'shared_content_group_counts'=>tables.transform_values{|table|table.fetch('shared_content_groups').length},
            'contents_exact'=>true,
            'table_kinds'=>%w[symbols catches]
          }
        end
        @manifest['full_direct_certificate']['vm_exec_consumers']=consumer_audit
        if @structural_retention_manifest
          @manifest['structural_full_retention']['active_guarded_sites']=(@blocked_runtime_sites+@lowered_runtime_sites).map{|row|runtime_site_manifest(row)}
          @manifest['structural_full_retention']['guarded_sites_in_removed_ireps']=Array(@structurally_removed_runtime_sites).map{|row|runtime_site_manifest(row)}
        end
      end
      if @module_assembly_ir && !@full_direct
        @manifest['vm_ir_coverage']={'opcode_kinds'=>OPCODES.length,'selected_opcode_kinds'=>@vm_dispatch_ir.operations.length,
          'interpreter_functions'=>1,'assembled_functions'=>@module_assembly_ir.summary.fetch('functions'),
          'opaque_executable_fields'=>0,'trim_backend'=>@trim ? 'module_ir_pruning' : 'not_requested',
          'producer_text_bridge_remaining'=>false,'scope'=>'this selected VM configuration; Ruby semantic coverage is separate'}
      end
      if @module_assembly_ir
        require_relative 'host_entry_assembly_ir'
        wat=ModuleIR::AssemblyEmission.new(wat,assembly:@module_assembly_ir)
      end
      @manifest['artifact_rendering']=Thread.current[ModuleIR::AssemblyRenderSession::KEY].stats.dup
      wat
    ensure
      Thread.current[ModuleIR::AssemblyRenderSession::KEY]=previous_render_session
      Thread.current[ModuleIR::AssemblyCatalog::KEY]=previous_assembly_catalog
      Thread.current[ModuleIR::AssemblyCatalog::PURE_KEY]=previous_field_sections
      @module_assembly_catalog=nil
    end
    def all_saved_query_handlers
      return '' unless @retention_mode=='all_saved'
      source=@snapshot.fetch('source_loader',{})
      rows=Array(source['query_sites'])+Array(source['initialization_only_api_sites'])+Array(source['environment_sites'])+@wide_integer_load_sites
      supported=rows.select{|row|(row['kind']=='defined_method_call'&&row['receiver_kind']=='local') || row['kind']=='regexp_literal'}
      @blocked_runtime_sites=rows-supported
      @lowered_runtime_sites=supported
      supported.map{|row|row['kind']=='regexp_literal' ? all_saved_regexp_literal_handler(row) : all_saved_local_method_handler(row)}.join("\n")+
        @blocked_runtime_sites.map{|row|all_saved_unsupported_handler(row)}.join("\n")
    end
    def prepare_full_direct_site_handlers
      source=@snapshot.fetch('source_loader',{})
      rows=Array(source['query_sites'])+Array(source['initialization_only_api_sites'])+Array(source['environment_sites'])+@wide_integer_load_sites
      active_ids=@active_ireps.map{|record|record['id']}.to_set
      @structurally_removed_runtime_sites=rows.reject{|row|active_ids.include?(row['irep'])}
      rows=rows.select{|row|active_ids.include?(row['irep'])}
      defined_operands=%w[defined_instance_variable defined_class_variable]
      supported=rows.select{|row|(row['kind']=='defined_method_call'&&row['receiver_kind']=='local') || row['kind']=='regexp_literal' || defined_operands.include?(row['kind'])}
      @blocked_runtime_sites=rows-supported
      @lowered_runtime_sites=supported
      @full_direct_site_handlers={}
      rows.each do |row|
        key=[row.fetch('irep'),row.fetch('pc')]
        raise Unsupported,"full direct duplicate guarded site IREP#{key[0]} PC#{key[1]}" if @full_direct_site_handlers.key?(key)
        code=if row['kind']=='regexp_literal'
          all_saved_regexp_literal_handler(row)
        elsif row['kind']=='defined_method_call' && row['receiver_kind']=='local'
          all_saved_local_method_handler(row)
        elsif defined_operands.include?(row['kind'])
          all_saved_defined_operand_handler(row)
        else
          all_saved_unsupported_handler(row)
        end
        @full_direct_site_handlers[key]=code
      end
    end
    def all_saved_defined_operand_handler(row)
      record=@ireps.find{|item|item['id']==row.fetch('irep')}
      ins=record&.fetch('instructions')&.find{|item|item['pc']==row.fetch('pc')}
      raise Unsupported,'all_saved defined operand site does not match an instruction' unless ins
      kind=row.fetch('kind')
      operand_key=kind=='defined_instance_variable' ? 'instance_variable' : 'class_variable'
      operand=row.fetch(operand_key)
      token=row.fetch('token')
      raise Unsupported,'all_saved defined operand is not a valid literal' unless operand.is_a?(String) && token.match?(/\A[0-9a-f]{12}\z/)
      valid_name=kind=='defined_instance_variable' ? operand.match?(/\A@(?:[\p{L}_][\p{L}\p{M}\p{N}_]*)\z/u) : operand.match?(/\A@@(?:[\p{L}_][\p{L}\p{M}\p{N}_]*)\z/u)
      raise Unsupported,'all_saved defined operand name is invalid' unless valid_name
      a,symbol_index,c=ins.fetch('args')
      selector=record.fetch('symbols').fetch(symbol_index)
      expected_selector=row.fetch('synthetic_name')
      prefix=kind=='defined_instance_variable' ? DefinedConstantLowering::INSTANCE_VARIABLE_API_PREFIX : DefinedConstantLowering::CLASS_VARIABLE_API_PREFIX
      raise Unsupported,'all_saved defined operand RITE layout mismatch' unless ins['op']=='SSEND' && c==2 && selector==expected_selector && selector.start_with?(prefix)
      instruction_index=record.fetch('instructions').index(ins)
      bindings={a:a,operand:source_site_string(operand),token:source_site_string(token)}
      mismatch="NotImplementedError: source-lowered #{kind} arguments mismatch at IREP#{row.fetch('irep')} RITE-PC#{row.fetch('pc')}"
      bindings[:failure]=source_site_string(mismatch)
      bindings[:exception_class]=cid('NotImplementedError')
      bindings[:text]=source_site_string(kind=='defined_instance_variable' ? 'instance-variable' : 'class variable')
      bindings[:name_symbol]=@symbol_ids.fetch(operand)
      emit_source_site(kind.to_sym,row,instruction_index,bindings)
    end

























    def all_saved_regexp_literal_handler(row)
      record=@ireps.find{|item|item['id']==row.fetch('irep')}
      ins=record&.fetch('instructions')&.find{|item|item['pc']==row.fetch('pc')}
      raise Unsupported,'all_saved regexp literal site does not match an instruction' unless ins
      a,selector_index,c=ins.fetch('args');selector=record.fetch('symbols').fetch(selector_index)
      token=row.fetch('token');options=row.fetch('options')
      raise Unsupported,'all_saved regexp literal has invalid token/options' unless token.match?(/\A[0-9a-f]{16}\z/) && options.is_a?(Integer) && options>=0 && options<=255
      raise Unsupported,'all_saved regexp literal instruction mismatch' unless ins['op']=='SSEND' && selector==row.fetch('synthetic_name') && c==3
      instruction_index=record.fetch('instructions').index(ins)
      bindings={a:a,options:options,token:source_site_string(token),url:source_site_string('regexp://metadata')}
      bindings[:failure]=source_site_string('NotImplementedError: source-lowered regexp literal arguments mismatch')
      bindings[:exception_class]=cid('NotImplementedError')
      bindings[:regexp_class]=cid('Regexp')
      bindings[:source_symbol]=@symbol_ids.fetch('@source');bindings[:options_symbol]=@symbol_ids.fetch('@options')
      emit_source_site(:regexp_literal,row,instruction_index,bindings)
    end























    def all_saved_unsupported_handler(row)
      irep=row.fetch('irep');record=@ireps.find{|item|item['id']==irep};instruction_index=record&.fetch('instructions')&.index{|item|item['pc']==row.fetch('pc')}
      raise Unsupported,'all_saved blocked site does not match an instruction' unless instruction_index
      message="NotImplementedError: source-lowered #{row['kind']} is unsupported at #{row['source_path']}:#{row['line']}"
      emit_source_site(:unsupported,row,instruction_index,{failure:source_site_string(message),exception_class:cid('NotImplementedError')})
    end

    def all_saved_local_method_handler(row)
      record=@ireps.find{|item|item['id']==row.fetch('irep')}
      ins=record.fetch('instructions').find{|item|item['pc']==row.fetch('pc')}
      instruction_index=record.fetch('instructions').index(ins)
      a,_b,c=ins.fetch('args')
      method=row.fetch('method');token=row.fetch('token')
      raise Unsupported,'all_saved local method query requires a block send' unless %w[SENDB SSENDB].include?(ins['op'])
      raise Unsupported,'all_saved local method query RITE arity mismatch' unless AppKeywordEntry.decode_call(c)[:positional_count]==3
      bindings={a:a,c:c,method:source_site_string(method),token:source_site_string(token),local:source_site_string('local'),text:source_site_string('method')}
      bindings[:method_symbol]=@symbol_ids.fetch(method);bindings[:call_symbol]=call_symbol
      suffix=" at IREP#{row.fetch('irep')} RITE-PC#{row.fetch('pc')} #{method}"
      bindings[:hook]=source_site_string("NotImplementedError: missing-method query is unsupported#{suffix}")
      bindings[:protected]=source_site_string("NotImplementedError: protected method query is unsupported#{suffix}")
      bindings[:exception_class]=cid('NotImplementedError')
      bindings[:failure]=source_site_string('NotImplementedError: source-lowered query argument mismatch')
      raise Unsupported,'all_saved local method query block register layout mismatch' unless c==3
      bindings[:argument_error_class]=cid('ArgumentError')
      emit_source_site(:local_method,row,instruction_index,bindings)
    end















    def runtime_site_manifest(row)
      record=@ireps.find{|item|item['id']==row['irep']}
      index=record&.fetch('instructions')&.index{|instruction|instruction['pc']==row['pc']}
      raise Unsupported,'all_saved runtime site does not match an instruction' unless index
      instruction=record['instructions'][index]
      row.slice('kind','irep','pc','source_path','line','pool_index').merge('instruction_index'=>index,'rite_opcode'=>instruction['op'],'selector'=>%w[SEND SEND0 SENDB SSEND SSEND0 SSENDB].include?(instruction['op']) ? record['symbols'][instruction['args'][1]] : nil)
    end
    def records = @records
    def method_table = @method_table
    def method_count = @methods.length
    def class_table = @class_table
    def class_count = @snapshot['classes'].length
    def field_count = @ivars.length
    def instance_payload = @ivars.length*8+8*((@ivars.length+63)/64)
    def instance_payload_plus_header = instance_payload+32
    def instance_presence = 32+@ivars.length*8
    def root = @restored.offsets.fetch(@snapshot['root_app_id'])
    def error_pointer = @error_text
    def error_length = @error_length
    def integer_class = cid('Integer')
    def frozen_error_class = cid('FrozenError')
    def index_error_class = cid('IndexError')
    def type_error_class = cid('TypeError')
    def array_class = cid('Array')
    def hash_class = cid('Hash')
    def hash_setter_symbol = @symbol_ids.fetch('[]=')
    def exception_class = cid('Exception')
    def string_class = cid('String')
    def runtime_error_class = cid('RuntimeError')
    def argument_error_class = cid('ArgumentError')
    def method_error_class = cid('NoMethodError')
    def local_jump_class = cid('LocalJumpError')
    def call_symbol = @symbol_ids.fetch('call')
    def initialize_symbol = @symbol_ids.fetch('initialize')
    def value_runtime_wat = super






    def name_table = @name_table
    def name_count = @runtime_name_count
    def constants
      scalars=@snapshot.fetch('scalar_constants',{}).filter_map{|name,_|id=@symbol_ids[name];id && "(if (i32.eq (local.get $name) (i32.const #{id})) (then (return (i64.const #{scalar_constant_bits(name)}))))"}.join("\n")
      scalars + @snapshot['classes'].filter_map{|name,data| id=@symbol_ids[name];id && "(if (i32.eq (local.get $name) (i32.const #{id})) (then (local.set $class (i32.const #{data['id']}))))"}.join("\n")
    end

    # Fold only literal i32 add/mul expressions. WebAssembly i32 arithmetic
    # wraps modulo 2^32, so reducing both operands/results to a signed i32 is
    # exactly equivalent, including overflow cases.
    def builtins
      result=lambda{|expr|"(return (i32.const 0) #{expr} (i64.const 0))"}
      @emitted_builtins=[]
      arm=lambda{|name,body|next '' if @trim && !@dynamic_names && !@required_builtins.include?(name);@emitted_builtins<<name;"(if (i32.eq (local.get $name) #{sid(name)}) (then #{body}))"}
      arg='(i64.load (local.get $argv))'
      code=[]
      %w[call === yield].each do |selector|
      code<<arm.call(selector,"(if (i32.eq (local.get $kind) (i32.const 10)) (then (return (call $vm_exec (i32.load offset=32 (local.get $p)) (i64.load offset=40 (local.get $p)) (local.get $argv) (local.get $argc) (i64.const 0) (i32.wrap_i64 (i64.load offset=48 (local.get $p))) (i32.and (i32.load offset=36 (local.get $p)) (i32.const 1))))))")
      end
      code<<arm.call('to_proc',"(if (i32.eq (local.get $kind) (i32.const 10)) (then #{result.call('(local.get $self)')}))")
      %w[send public_send __send__].each{|name|code<<arm.call(name,"(if (i32.eqz (i32.and (local.get $argc) (i32.const 15))) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) (return (call $vm_send (local.get $self) (call $vm_name #{arg}) (i32.add (local.get $argv) (i32.const 8)) (i32.sub (local.get $argc) (i32.const 1)) (local.get $parent) (local.get $block)))")}
      mutex_initializer_guard=@snapshot['classes'].key?('Mutex') ? "(if (i32.and (i32.lt_s (local.get $id) (i32.const 0)) (i32.and (i32.gt_u (local.get $argc) (i32.const 0)) (call $vm_class_descendant (i32.load offset=32 (local.get $p)) (i32.const #{cid('Mutex')})))) (then (return (i32.const 1) (call $vm_native_mutex_arity_error (local.get $argc)) (i64.const 0))))" : ''
      code<<arm.call('new',"(if (i32.and (i32.eq (local.get $kind) (i32.const 11)) (i32.ne (i32.and (call $vm_object_class_flags (i32.load offset=32 (local.get $p))) (i32.const 2)) (i32.const 0))) (then (return (i32.const 1) (call $vm_error (i32.const #{type_error_class})) (i64.const 0)))) (if (i32.and (i32.eq (local.get $kind) (i32.const 11)) (call $vm_object_class_has_base (i32.load offset=32 (local.get $p)) (i32.const #{array_class}))) (then (call $vm_array_new (local.get $argv) (local.get $argc) (local.get $block)) (local.set $t) (local.set $v) (local.set $s) (if (local.get $s) (then (return (local.get $s) (local.get $v) (local.get $t)))) (i32.store offset=8 (i32.wrap_i64 (local.get $v)) (i32.load offset=32 (local.get $p))) #{result.call('(local.get $v)')})) (if (i32.eq (local.get $kind) (i32.const 11)) (then (local.set $v (call $vm_instance (i32.load offset=32 (local.get $p)))) (local.set $id (call $vm_lookup (i32.load offset=32 (local.get $p)) (i32.const #{initialize_symbol}))) #{mutex_initializer_guard} (if (i32.ge_s (local.get $id) (i32.const 0)) (then (call $vm_exec (local.get $id) (local.get $v) (local.get $argv) (local.get $argc) (local.get $block) (i32.const 0) (i32.const 1)) (local.set $t) (local.set $init_value) (local.set $s) (if (local.get $s) (then (return (local.get $s) (local.get $init_value) (local.get $t)))))) (if (i32.and (i32.lt_s (local.get $id) (i32.const 0)) (i32.eq (call $vm_kind (local.get $v)) (i32.const 2))) (then (global.set $vm_object_allow_private (i32.const 1)) (call $vm_send (local.get $v) (i32.const #{initialize_symbol}) (local.get $argv) (local.get $argc) (local.get $parent) (local.get $block)) (local.set $t) (local.set $init_value) (local.set $s) (if (local.get $s) (then (return (local.get $s) (local.get $init_value) (local.get $t)))))) #{result.call('(local.get $v)')}))")
      code<<arm.call('initialize',"(if (i32.eq (local.get $kind) (i32.const 2)) (then (if (i32.and (i32.load offset=4 (local.get $p)) (i32.const 1)) (then (return (i32.const 1) (call $vm_error (i32.const #{frozen_error_class})) (i64.const 0)))) (return (call $vm_array_initialize (local.get $argv) (local.get $argc) (local.get $block) (local.get $self)))))")
      code<<arm.call('block_given?',result.call('(select (i64.const 6) (i64.const 2) (call $vm_lexical_block_given (local.get $parent)))'))
      %w[push << append prepend concat replace initialize_copy unshift shift].each do |name|
        op=ArrayOperations.change(name)
        arity=name=='<<' ? "(if (i32.ne (local.get $argc) (i32.const 1)) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0))))" : ''
        code<<arm.call(name,"#{arity} (if (i32.eq (local.get $kind) (i32.const 2)) (then (return (call $vm_array_change (i32.const #{op}) (local.get $self) (local.get $argv) (local.get $argc)))))")
      end
      code<<arm.call('class',result.call("(call $vm_class_value (call $vm_class (local.get $self)))"))
      code<<arm.call('freeze',"(if (local.get $p) (then (i32.store offset=4 (local.get $p) (i32.or (i32.load offset=4 (local.get $p)) (i32.const 1))))) #{result.call('(local.get $self)')}")
      code<<arm.call('frozen?',result.call('(select (i64.const 6) (i64.const 2) (if (result i32) (local.get $p) (then (i32.and (i32.load offset=4 (local.get $p)) (i32.const 1))) (else (i32.const 1))))'))
      encode_bang_message='String#encode! options or non-UTF-8 encodings are outside the supported no-transcode profile';encode_bang_at=blob(encode_bang_message.b)
      unsupported_return="(return (i32.const 1) (call $vm_exception_new (i32.const #{cid('NotImplementedError')}) (call $string_copy (i32.const #{encode_bang_at}) (i32.const #{encode_bang_message.bytesize})) (i32.const 1) (i64.const 0) (i64.const 0)) (i64.const 0))"
      frozen_return="(return (i32.const 1) (call $vm_error (i32.const #{frozen_error_class})) (i64.const 0))"
      encode_body="(if (i32.eq (local.get $kind) (i32.const 1)) (then (if (local.get $argc) (then #{unsupported_return})) (if (i32.and (i32.load offset=4 (local.get $p)) (i32.const 1)) (then #{frozen_return})) (if (i32.and (i32.load offset=4 (local.get $p)) (i32.const 12)) (then #{unsupported_return})) (return (i32.const 0) (local.get $self) (i64.const 0))))"
      code<<arm.call('encode!',encode_body)
      %w[first last at slice clear delete_at pop].each do |name|
        code<<arm.call(name,"(if (i32.eq (local.get $kind) (i32.const 2)) (then (return (call $vm_array_builtin (i32.const #{ArrayOperations.read(name)}) (local.get $self) (local.get $argv) (local.get $argc)))))")
      end
      code<<arm.call('read',"(if (i32.and (i32.eq (local.get $kind) (i32.const 11)) (i32.eq (i32.load offset=32 (local.get $p)) (i32.const #{cid('Host')}))) (then (return (call $host_read (i32.const 1) #{arg}))))")
      code<<arm.call('raise',"(local.set $v #{arg}) (if (i32.and (i64.ne (local.get $v) (i64.const 0)) (i64.eq (i64.and (local.get $v) (i64.const 7)) (i64.const 0))) (then (if (i32.eq (i32.load (i32.wrap_i64 (local.get $v))) (i32.const 7)) (then (return (i32.const 1) (local.get $v) (i64.const 0)))) (if (i32.eq (i32.load (i32.wrap_i64 (local.get $v))) (i32.const 11)) (then (local.set $id (i32.load offset=32 (i32.wrap_i64 (local.get $v)))) (local.set $v (if (result i64) (i32.ge_u (local.get $argc) (i32.const 2)) (then (call $new_runtime_error (i64.load offset=8 (local.get $argv)))) (else (call $vm_error (local.get $id))))) (i32.store offset=8 (i32.wrap_i64 (local.get $v)) (local.get $id)) (return (i32.const 1) (local.get $v) (i64.const 0)))))) (return (i32.const 1) (call $new_runtime_error (local.get $v)) (i64.const 0))")
      code<<arm.call('equal?',result.call("(select (i64.const 6) (i64.const 2) (i64.eq (local.get $self) #{arg}))"))
      code<<arm.call('+',result.call("(call $vm_add (local.get $self) #{arg})"))
      code<<arm.call('*',result.call("(call $vm_int_multiply (local.get $self) #{arg})"))
      code<<arm.call('<=>',result.call("(call $vm_scalar_compare (local.get $self) #{arg})"))
      code<<arm.call('-',result.call("(call $int_sub (local.get $self) #{arg})"))
      code<<arm.call('==',"(if (i32.eq (local.get $kind) (i32.const 11)) (then #{result.call("(call $vm_class_eq (local.get $self) #{arg})")})) (if (i32.and (i32.eq (local.get $kind) (i32.const 10)) (i32.eq (call $vm_kind #{arg}) (i32.const 10))) (then #{result.call("(select (i64.const 6) (i64.const 2) (i32.and (i32.and (i32.eq (i32.load offset=32 (local.get $p)) (i32.load offset=32 (i32.wrap_i64 #{arg}))) (i64.eq (i64.load offset=40 (local.get $p)) (i64.load offset=40 (i32.wrap_i64 #{arg})))) (i32.eq (i32.load offset=48 (local.get $p)) (i32.load offset=48 (i32.wrap_i64 #{arg})))) )")})) #{result.call("(call $value_eq (local.get $self) #{arg})")}")
      code<<arm.call('===',"(if (i32.ne (local.get $kind) (i32.const 11)) (then (return (call $vm_send (local.get $self) #{sid('==')} (local.get $argv) (local.get $argc) (local.get $parent) (i64.const 0)))))")
      code<<arm.call('hash',"(if (i32.eq (local.get $kind) (i32.const 10)) (then #{result.call("(i64.or (i64.shl (i64.extend_i32_u (i32.xor (i32.xor (i32.load offset=32 (local.get $p)) (i32.mul (i32.load offset=48 (local.get $p)) (i32.const 97))) (i32.load offset=40 (local.get $p)))) (i64.const 3)) (i64.const 1))")}))")
      %w[< <= > >=].each_with_index{|name,n|code<<arm.call(name,result.call("(call $vm_compare (i32.const #{n}) (local.get $self) #{arg})"))}
      code<<arm.call('[]',"(if (i32.and (i32.eq (local.get $kind) (i32.const 11)) (call $vm_object_class_has_base (i32.load offset=32 (local.get $p)) (i32.const #{array_class}))) (then (local.set $v (call $new_array (local.get $argc))) (i32.store offset=8 (i32.wrap_i64 (local.get $v)) (i32.load offset=32 (local.get $p))) (memory.copy (call $vm_array_data (local.get $v)) (local.get $argv) (i32.mul (local.get $argc) (i32.const 8))) #{result.call('(local.get $v)')})) (if (i32.eq (local.get $kind) (i32.const 2)) (then (return (call $vm_array_builtin (i32.const #{ArrayOperations.read('[]')}) (local.get $self) (local.get $argv) (local.get $argc))))) #{result.call("(call $index_get (local.get $self) #{arg})")}")
      code<<arm.call('[]=','(if (i32.and (i32.eq (local.get $kind) (i32.const 2)) (i32.and (i32.load offset=4 (local.get $p)) (i32.const 1))) (then (return (i32.const 1) (call $vm_error (i32.const '+cid('FrozenError').to_s+')) (i64.const 0)))) '+result.call("(call $index_set (local.get $self) #{arg} (i64.load offset=8 (local.get $argv)))"))
      code<<arm.call('to_s',"(if (i64.eq (i64.and (local.get $self) (i64.const 7)) (i64.const 1)) (then #{result.call('(call $app_integer_to_s (local.get $self))')})) (if (i32.eq (local.get $kind) (i32.const 1)) (then #{result.call('(local.get $self)')}))")
      %w[length size bytesize].each{|name|code<<arm.call(name,"(if (i32.or (i32.eq (local.get $kind) (i32.const 1)) (i32.or (i32.eq (local.get $kind) (i32.const 2)) (i32.eq (local.get $kind) (i32.const 3)))) (then #{result.call('(i64.or (i64.shl (i64.extend_i32_u (i32.load offset=32 (local.get $p))) (i64.const 3)) (i64.const 1))')}))")}
      code<<arm.call('is_a?',result.call("(select (i64.const 6) (i64.const 2) (call $vm_is_a (local.get $self) #{arg}))"))
      code<<arm.call('nil?',result.call('(select (i64.const 6) (i64.const 2) (i64.eqz (local.get $self)))'))
      code<<arm.call('message',"(if (i32.or (i32.eq (local.get $kind) (i32.const 7)) (i32.eq (local.get $kind) (i32.const 6))) (then #{result.call('(i64.load offset=32 (local.get $p))')}))")
      code.join("\n")
    end
    def call_result(name,receiver,args,count,store:true)
      "(call $vm_send #{receiver} #{sid(name)} #{args} (i32.const #{count}) (local.get $frame) (i64.const 0)) (local.set $target) (local.set $value) (local.set $status) (if (local.get $status) (then (br $event))) #{store ? put(a,'(local.get $value)') : ''}"
    end
    def handler(op)
      case op
      when 'FIXEDCALL','FIXEDSELF','FIXEDCALLB','FIXEDSELFB'
        receiver=op.include?('SELF') ? '(local.get $self)' : reg(a)
        block=op.end_with?('B') ? reg('(i32.add (local.get $a) (i32.add (i32.const 1) (local.get $c)))') : '(i64.const 0)'
        "(call $core_fixed_send #{b} #{receiver} (i32.add (local.get $regs) (i32.mul (i32.add #{a} (i32.const 1)) (i32.const 8))) #{c} #{block}) (local.set $target) (local.set $value) (local.set $status) (if (local.get $status) (then (br $event))) #{put(a,'(local.get $value)')}"
      when 'CORECALL','CORESELF'
        receiver=op=='CORESELF' ? '(local.get $self)' : reg(a)
        args="(i32.add (local.get $regs) (i32.mul (i32.add #{a} (i32.const 1)) (i32.const 8)))"
        "(call $core_internal_send #{b} #{receiver} #{args} #{c} (local.get $frame)) (local.set $target) (local.set $value) (local.set $status) (if (local.get $status) (then (br $event))) #{put(a,'(local.get $value)')}"
      when 'NOP','DEBUG','STOP' then ''
      when 'MOVE' then put(a,reg(b))
      when 'LOADSELF' then put(a,'(local.get $self)')
      when 'LOADNIL','LOADTRUE','LOADFALSE' then put(a,"(i64.const #{ {'LOADNIL'=>0,'LOADTRUE'=>6,'LOADFALSE'=>2}[op]})")
      when /^LOADI_([0-7])$/ then put(a,"(i64.const #{Regexp.last_match(1).to_i*8+1})")
      when 'LOADI__1' then put(a,'(i64.const -7)')
      when 'LOADI8','LOADINEG','LOADI16','LOADI32'
        n=op=='LOADI32' ? '(i32.or (i32.shl (local.get $b) (i32.const 16)) (local.get $c))' : op=='LOADI16' ? '(i32.shr_s (i32.shl (local.get $b) (i32.const 16)) (i32.const 16))' : b
        n="(i32.sub (i32.const 0) #{n})" if op=='LOADINEG';put(a,"(i64.or (i64.shl (i64.extend_i32_s #{n}) (i64.const 3)) (i64.const 1))")
      when 'LOADL' then put(a,'(i64.load (i32.load (i32.add (i32.load offset=20 (local.get $desc)) (i32.mul (local.get $b) (i32.const 8)))))')
      when 'LOADSYM' then put(a,'(i64.or (i64.shl (i64.extend_i32_u (i32.load (i32.add (i32.load offset=24 (local.get $desc)) (i32.mul (local.get $b) (i32.const 4))))) (i64.const 3)) (i64.const 3))')
      when 'STRING' then put(a,'(call $vm_string (local.get $desc) (local.get $b))')
      when 'GETIV' then put(a,"(i64.load offset=32 (i32.add (i32.wrap_i64 (local.get $self)) (i32.mul #{b} (i32.const 8))))")
      when 'SETIV' then "(if (i32.and (i32.load offset=4 (i32.wrap_i64 (local.get $self))) (i32.const 1)) (then unreachable)) (i64.store offset=32 (i32.add (i32.wrap_i64 (local.get $self)) (i32.mul #{b} (i32.const 8))) #{reg(a)}) (call $vm_define_ivar (local.get $self) #{b})"
      when 'GETIDX','GETIDX0'
        key=op=='GETIDX0' ? '(i64.const 1)' : reg('(i32.add (local.get $a) (i32.const 1))')
        receiver=reg(op=='GETIDX0' ? b : a)
        native_hash="(call $vm_native_hash_get #{receiver} #{key} (local.get $frame)) (local.set $target) (local.set $value) (local.set $status) (if (local.get $status) (then (br $event))) #{put(a,'(local.get $value)')}"
        fallback='(local.set $scratch (call $alloc (i32.const 8))) '+"(i64.store (local.get $scratch) #{key}) "+call_result('[]',receiver,'(local.get $scratch)',1)
        "(if (i32.eq (call $vm_kind #{receiver}) (i32.const 3)) (then #{native_hash}) (else (if (i32.and (i32.eq (call $vm_kind #{receiver}) (i32.const 2)) (i64.eq (i64.and #{key} (i64.const 7)) (i64.const 1))) (then #{put(a,"(call $app_array_get #{receiver} #{key})")}) (else #{fallback}))))"
      when 'SETIDX'
        args='(i32.add (local.get $regs) (i32.mul (i32.add (local.get $a) (i32.const 1)) (i32.const 8)))'
        condition="(i32.or (i32.eq (call $vm_kind #{reg(a)}) (i32.const 3)) (i32.and (i32.eq (call $vm_kind #{reg(a)}) (i32.const 2)) (i64.eq (i64.and #{reg('(i32.add (local.get $a) (i32.const 1))')} (i64.const 7)) (i64.const 1))))"
        native="(call $vm_index_set_dispatch #{reg(a)} #{args} (i32.const 2)) (local.set $target) (local.set $value) (local.set $status) (if (local.get $status) (then (br $event))) #{put(a,'(local.get $value)')}"
        "(if #{condition} (then #{native}) (else #{call_result('[]=',reg(a),args,2,store:true)}))"
      when 'JMP' then '(local.set $pc (local.get $a))'
      when 'JMPNIL' then "(if (i64.eqz #{reg(a)}) (then (local.set $pc (local.get $b))))"
      when 'JMPIF','JMPNOT' then "(if #{op=='JMPIF' ? '(i32.eqz ' : ''}(call $false_value #{reg(a)})#{op=='JMPIF' ? ')' : ''} (then (local.set $pc (local.get $b))))"
      when 'JMPUW' then '(local.set $status (i32.const 5)) (local.set $target (i64.extend_i32_u (local.get $a))) (br $event)'
      when 'RETURN','RETSELF','RETNIL','RETTRUE','RETFALSE','RETURN_BLK','BREAK'
        value=case op;when 'RETURN','RETURN_BLK','BREAK' then reg(a);when 'RETSELF' then '(local.get $self)';else "(i64.const #{ {'RETNIL'=>0,'RETTRUE'=>6,'RETFALSE'=>2}[op]})";end
        status=%w[RETURN_BLK BREAK].include?(op) ? (op=='RETURN_BLK' ? 2 : 3) : 6
        "(local.set $value #{value}) (local.set $status (i32.const #{status})) #{status==2 ? '(local.set $target (i64.extend_i32_u (if (result i32) (i32.or (local.get $strict) (i32.eqz (local.get $lexical))) (then (local.get $frame)) (else (call $vm_lexical_root (local.get $lexical))))))' : ''} (br $event)"
      when 'ENTER' then '(if (i32.ne (call $vm_enter (local.get $desc) (local.get $regs) (local.get $argv) (local.get $argc) (local.get $strict) (i64.load offset=24 (local.get $frame))) (i32.const 0)) (then (local.set $status (i32.const 1)) (local.set $value (call $vm_error (i32.const '+argument_error_class.to_s+'))) (br $event))) (local.set $pc (i32.add (local.get $pc) (call $vm_optional_count (local.get $desc) (local.get $argc))))'
      when 'SEND','SEND0','SSEND','SSEND0','SSENDB','SENDB','BLKCALL'
        receiver=op.start_with?('SSEND') ? '(local.get $self)' : reg(a)
        sym=op=='BLKCALL' ? sid('call') : '(i32.load (i32.add (i32.load offset=24 (local.get $desc)) (i32.mul (local.get $b) (i32.const 4))))'
        argc=%w[SEND0 SSEND0].include?(op) ? '(i32.const 0)' : op=='BLKCALL' ? b : c
        "#{op=='BLKCALL' ? "(if (i64.eq #{receiver} (i64.const 0)) (then (local.set $status (i32.const 1)) (local.set $value (call $vm_error (i32.const #{local_jump_class}))) (br $event)))" : ''} (call $vm_send #{receiver} #{sym} (i32.add (local.get $regs) (i32.mul (i32.add #{a} (i32.const 1)) (i32.const 8))) #{argc} (local.get $frame) #{%w[SSENDB SENDB].include?(op) ? reg('(i32.add (local.get $a) (i32.add (i32.const 1) (i32.add (i32.and (local.get $c) (i32.const 15)) (if (result i32) (i32.eq (i32.and (local.get $c) (i32.const 240)) (i32.const 240)) (then (i32.const 1)) (else (i32.mul (i32.and (i32.shr_u (local.get $c) (i32.const 4)) (i32.const 15)) (i32.const 2)))))))') : '(i64.const 0)'}) (local.set $target) (local.set $value) (local.set $status) (if (local.get $status) (then (br $event))) #{put(a,'(local.get $value)')}"
      when 'DIV'
        right=reg('(i32.add (local.get $a) (i32.const 1))')
        "(if (i32.and (i64.eq (i64.and #{reg(a)} (i64.const 7)) (i64.const 1)) (i64.eq (i64.and #{right} (i64.const 7)) (i64.const 1))) (then (call $vm_integer_divide #{reg(a)} #{right}) (local.set $target) (local.set $value) (local.set $status) (if (local.get $status) (then (br $event))) #{put(a,'(local.get $value)')}) (else #{call_result('/',reg(a),'(i32.add (local.get $regs) (i32.mul (i32.add (local.get $a) (i32.const 1)) (i32.const 8)))',1)}))"
      when 'MUL' then call_result('*',reg(a),'(i32.add (local.get $regs) (i32.mul (i32.add (local.get $a) (i32.const 1)) (i32.const 8)))',1)
      when 'ADD','STRCAT','SUB','EQ','LT','LE','GT','GE','ADDI','ADDILV','SUBI','SUBILV'
        name=case op;when 'EQ' then '==';when 'LT' then '<';when 'LE' then '<=';when 'GT' then '>';when 'GE' then '>=';when /^SUB/ then '-';else '+';end
        if op.end_with?('I','ILV')
          "(local.set $scratch (call $alloc (i32.const 8))) (i64.store (local.get $scratch) (i64.or (i64.shl (i64.extend_i32_u #{op.end_with?('ILV') ? c : b}) (i64.const 3)) (i64.const 1))) "+call_result(name,reg(a),'(local.get $scratch)',1)
        else
          call_result(name,reg(a),'(i32.add (local.get $regs) (i32.mul (i32.add (local.get $a) (i32.const 1)) (i32.const 8)))',1)
        end
      when 'ARRAY','ARRAY2','HASH'
        count=op=='ARRAY2' ? c : b;first=op=='ARRAY2' ? b : a
        "(local.set $value (call $#{op=='HASH' ? 'new_hash' : 'new_array'} #{count})) (memory.copy #{op=='HASH' ? '(i32.add (i32.wrap_i64 (local.get $value)) (i32.const 40))' : '(call $vm_array_data (local.get $value))'} (i32.add (local.get $regs) (i32.mul #{first} (i32.const 8))) (i32.mul #{count} (i32.const #{op=='HASH' ? 16 : 8}))) #{put(a,'(local.get $value)')}"
      when 'EXCEPT' then '(local.set $pending (i32.add (i32.load offset=16 (local.get $frame)) (i32.mul (local.get $c) (i32.const 24)))) '+put(a,'(if (result i64) (i32.load (local.get $pending)) (then (i64.load offset=8 (local.get $pending))) (else (i64.const 0)))')+' (if (i32.eq (i32.load (local.get $pending)) (i32.const 1)) (then (i32.store (local.get $pending) (i32.const 0))))'
      when 'RAISEIF' then '(local.set $pending (i32.add (i32.load offset=16 (local.get $frame)) (i32.mul (local.get $c) (i32.const 24)))) (local.set $status (i32.load (local.get $pending))) (local.set $value (i64.load offset=8 (local.get $pending))) (local.set $target (i64.load offset=16 (local.get $pending))) (i32.store (local.get $pending) (i32.const 0)) '+"(if (i32.and (i32.eqz (local.get $status)) (i64.ne #{reg(a)} (i64.const 0))) (then (local.set $status (i32.const 1)) (local.set $value #{reg(a)}) (local.set $target (i64.const 0)))) (if (local.get $status) (then (br $event)))"
      when 'MATCHERR' then "(if (i32.or (i64.eqz #{reg(a)}) (i64.eq #{reg(a)} (i64.const 2))) (then (local.set $status (i32.const 1)) (local.set $value (call $vm_exception_new (i32.const #{cid('NoMatchingPatternError')}) (call $string_copy (i32.const #{@pattern_error_text}) (i32.const 19)) (i32.const 1) (i64.const 0) (i64.const 0))) (local.set $target (i64.const 0)) (br $event)))"
      when 'RESCUE' then put(b,"(select (i64.const 6) (i64.const 2) (call $vm_is_a #{reg(a)} #{reg(b)}))")
      when 'GETCONST' then put(a,'(call $vm_constant (i32.load (i32.add (i32.load offset=24 (local.get $desc)) (i32.mul (local.get $b) (i32.const 4)))))')
      when 'KARG','KEY_P'
        check=op=='KARG' ? '(if (i64.eqz (call $vm_keyword (local.get $desc) (local.get $regs) (local.get $b) (i32.const 0))) (then (local.set $status (i32.const 1)) (local.set $value (call $vm_error (i32.const '+argument_error_class.to_s+'))) (br $event))) ' : ''
        check+put(a,"(call $vm_keyword (local.get $desc) (local.get $regs) (local.get $b) (i32.const #{op=='KARG' ? 1 : 0}))")
      when 'KEYEND' then '(if (call $vm_keywords_left (local.get $desc) (local.get $regs)) (then (local.set $status (i32.const 1)) (local.set $value (call $vm_error (i32.const '+argument_error_class.to_s+'))) (br $event)))'
      when 'BLOCK' then put(a,'(call $vm_closure (local.get $b) (local.get $self) (local.get $frame))')
      when 'BLKPUSH' then put(a,'(if (result i64) (i32.eqz (i32.and (local.get $b) (i32.const 15))) (then (local.get $block)) (else (call $vm_enclosing_block (local.get $lexical) (local.get $b))))')
      when 'GETUPVAR' then put(a,'(call $vm_upvar (local.get $lexical) (local.get $b) (local.get $c))')
      when 'SETUPVAR' then "(call $vm_set_upvar (local.get $lexical) (local.get $b) (local.get $c) #{reg(a)})"
      else 'unreachable'
      end
    end
    # Residual compilation shares VM values, frames and events. No type proof is
    # needed: dynamic operations still use the very same runtime helpers.
    def runtime_template
      GenericRuntimeNativeIR.template(self,compatibility:!@runtime_plan_only)
    end
    def vm_interpreter_ir = @vm_interpreter_ir

















    def aot_control_irs = (@aot_control_irs || {}).dup.freeze
    def native_imports_ir
      [ModuleIR::Function.new(id:'host_read',params:%i[i32 i64],results:%i[i32 i64 i64],import:['tiny_host','call'])]
    end
    def full_direct_dispatch_ir
      message=ModuleIR::DirectDispatch::MESSAGE
      pointer=@full_direct_unknown_id_pointer ||= blob(message.b)
      ModuleIR::DirectDispatch.new(ids:@compiled.keys, aliases:@aot_aliases || {},
        table:!!@full_direct_dispatch_table, message_address:pointer,
        exception_class:cid('NotImplementedError'))
    end
    def full_direct_dispatch_function(function_name:'$vm_exec')
      ModuleIR::DirectDispatchWatWriter.new(full_direct_dispatch_ir).function(id:function_name.delete_prefix('$'))
    end
    def full_direct_dispatch_table_wat
      return '' unless @full_direct_dispatch_table
      dispatch=full_direct_dispatch_ir
      @dispatch_table_manifest=dispatch.manifest
      ModuleIR::DirectDispatchWatWriter.new(dispatch).table
    end
    def aot_assembly_fields
      ids=@full_direct ? @emitted_aot_ids : @compiled.keys
      ids.map do |id|
        function=@aot_function_irs.fetch(id)
        raise ModuleIR::Invalid,'AOT function identity mismatch' unless function.id=="vm_aot_#{id}"
        if @full_direct || @method_aot
          ModuleIR::AssemblyField.new(:frame,@aot_frame_irs.fetch(id),definition:function,id:function.id)
        else
          ModuleIR::AssemblyField.new(:leaf,@aot_leaf_irs.fetch(id),definition:function)
        end
      end
    end
    def record_i32_constant_fold(counts,before:,after:,phase:)
      counts.each { |key,value| @i32_constant_fold_stats[key]=@i32_constant_fold_stats.fetch(key,0)+value }
      @i32_constant_fold_stats['passes']+=1
      @i32_constant_fold_stats['folded_expression_count']=@i32_constant_fold_stats['i32_add']+@i32_constant_fold_stats['i32_mul']
      @i32_constant_fold_stats['backend']='module_ir_i32_constant_fold'
      stats=(@i32_constant_fold_stats['phases'][phase]||={'i32_add'=>0,'i32_mul'=>0,'bytes_before'=>0,'bytes_after'=>0,'passes'=>0})
      counts.each { |key,value| stats[key]+=value }
      stats['bytes_before']+=before;stats['bytes_after']+=after;stats['passes']+=1
    end
    # Explicit compatibility adapters; production assembly retains fields.
    def fold_i32_aot_function(id,text)
      field=fold_i32_aot_field(id,before_bytes:text.bytesize)
      ModuleIR::AssemblyWatWriter.new.write_field(field)
    end
    def fold_i32_aot_field(id,before_bytes:nil)
      require_relative 'i32_constant_fold_ir'
      original=ModuleIR::AssemblyField.new(:frame,@aot_frame_irs.fetch(id),id:"vm_aot_#{id}")
      writer=ModuleIR::AssemblyWatWriter.new
      before_bytes ||= writer.write_field(original).bytesize
      folder=ModuleIR::I32ConstantFold.new
      field=folder.field(original)
      @aot_frame_irs[id]=field.value
      @aot_body_irs[id]=field.value.body
      @aot_function_irs[id]=field.definition
      record_i32_constant_fold(folder.counts,before:before_bytes,after:writer.write_field(field).bytesize,phase:'aot_functions')
      field
    end
    def full_direct_aot_functions
      writer=ModuleIR::AssemblyWatWriter.new
      full_direct_aot_fields.map { |field|writer.write_field(field) }.join("\n")
    end
    def full_direct_aot_fields
      pairs=@compiled.keys.map do |id|
        field=aot_method_field(@compiled.fetch(id))
        field=fold_i32_aot_field(id) if @full_direct_i32_constant_fold
        [id,field]
      end
      unless @full_direct_body_sharing
        @aot_aliases=pairs.to_h{|id,_|[id,id]}
        @emitted_aot_ids=pairs.map(&:first)
        @full_direct_event_outline_stats['physical_function_count']=pairs.length if @full_direct_event_outlining
        return pairs.map(&:last).freeze
      end
      unique,aliases=deduplicate_full_direct_functions(pairs)
      @aot_aliases=aliases
      @emitted_aot_ids=unique.map(&:first)
      @full_direct_event_outline_stats['physical_function_count']=unique.length if @full_direct_event_outlining
      fields=unique.map(&:last).freeze
      # Historical manifest digests are output-format compatibility records,
      # never the equality key or evidence used by body sharing.
      hashes=ModuleIR::AOTBodyCompatibilityReport.new(fields).body_sha256
      @body_sharing_manifest={'enabled'=>true,'comparison'=>'exact typed function equality excluding definition name and origin metadata','backend'=>'module_ir_function_semantics','logical_irep_count'=>pairs.length,'emitted_function_count'=>unique.length,'shared_irep_count'=>pairs.length-unique.length,'irep_to_function_id'=>aliases.sort.to_h{|id,target|[id.to_s,target]},'emitted_function_body_sha256'=>hashes,'original_descriptor_ids_preserved'=>true,'metadata_tables_rewritten'=>false}
      fields
    end
    def deduplicate_full_direct_functions(pairs)
      require_relative 'function_analysis_ir'
      canonical={};aliases={};unique=[]
      pairs.each do |id,body|
        function=@aot_function_irs.fetch(id)
        raise Unsupported,'AOT function identity mismatch' unless function.id=="vm_aot_#{id}"
        key=ModuleIR::FunctionSemantics.key(function)
        target=canonical[key]
        if target
          aliases[id]=target
        else
          canonical[key]=id;aliases[id]=id;unique << [id,body]
        end
      end
      [unique,aliases]
    end
    def full_direct_assembly_audit_ir(assembly,physical_ids)
      ModuleIR::FullDirectAssemblyAudit.new(assembly,logical_ids:@compiled.keys,physical_ids:physical_ids,
        aliases:@aot_aliases,table:!!@full_direct_dispatch_table)
    rescue ModuleIR::Invalid => error
      raise Unsupported,error.message
    end
    def full_direct_vm_exec_consumer_audit_ir(assembly)
      require_relative 'function_analysis_ir'
      counts=ModuleIR::FunctionCalls.counts(assembly.definitions.grep(ModuleIR::Function),target:'vm_exec')
      unexpected=counts.keys-FULL_DIRECT_VM_EXEC_CONSUMERS
      raise Unsupported,"full direct IREP consumer audit found unknown vm_exec callers: #{unexpected.sort.join(',')}" unless unexpected.empty?
      # Reuse the pinned provenance inventory, with no executable text input.
      full_direct_vm_exec_consumer_audit('').merge('observed_calling_functions'=>counts.keys,
        'call_counts'=>counts,'backend'=>'module_ir_function_calls')
    end
    def full_direct_body_sharing_dispatch_audit(wat,object_dispatch,aliases)
      direct_branches=object_dispatch.scan(/\(if \(i32\.eq \(local\.get \$id\) \(i32\.const (\d+)\)\) \(then \(return \(call \$vm_aot_(\d+) \(local\.get \$id\)/).to_h{|id,function_id|[id.to_i,function_id.to_i]}
      raise Unsupported,'full direct shared dispatcher branch/alias map mismatch' unless direct_branches==aliases
      all_calls=wat.scan(/\((?:call|return_call) \$vm_aot_\d+\b/).length
      id_calls=wat.scan(/\((?:call|return_call) \$vm_aot_\d+ \(local\.get \$id\)/).length
      raise Unsupported,'full direct shared output has an unaudited AOT callsite' unless all_calls==aliases.length && id_calls==all_calls
      {'logical_id_branches'=>direct_branches.length,'aot_calls_with_original_id'=>id_calls,'all_direct_aot_calls'=>all_calls,'no_additional_aot_callers'=>true}
    end
    def full_direct_event_finish_helper_wat
      @event_finish_ir=ModuleIR::EventFinish.new(continuation:!!@enum_continuation)
      ModuleIR::SharedFrameWatWriter.new.write(@event_finish_ir)
    end














    def full_direct_dispatch_table_audit(dispatch,aliases,wat)
      raise Unsupported,'full direct table dispatcher lacks call_indirect' unless dispatch.include?('(call_indirect (type $vm_aot_type)')
      raise Unsupported,'full direct table dispatcher has additional indirect callsites' unless dispatch.scan('(call_indirect ').length==1
      raise Unsupported,'full direct table dispatcher does not pass the original IREP id and all runtime arguments' unless dispatch.include?('(local.get $id) (local.get $self) (local.get $argv) (local.get $argc) (local.get $block) (local.get $lexical) (local.get $strict)')
      raise Unsupported,'full direct table dispatcher lacks unsigned bounds guard' unless dispatch.include?('(i32.ge_u (i32.sub (local.get $id)')
      raise Unsupported,'full direct table dispatcher contains direct AOT calls' if dispatch.match?(/\((?:call|return_call) \$vm_aot_\d+/)
      ids=@compiled.keys.sort;minimum=ids.first||0;maximum=ids.last||-1
      expected=(minimum..maximum).map{|id|target=@compiled.key?(id) ? (aliases&.fetch(id,id) || id) : nil;target ? "$vm_aot_#{target}" : '$vm_aot_unknown'}
      element="(elem (i32.const 0) #{expected.join(' ')})"
      raise Unsupported,'full direct table element slots do not match exact alias map' unless wat.include?(element)
      raise Unsupported,'full direct table declaration has wrong slot count' unless wat.include?("(table $vm_aot_table #{expected.length} funcref)")
      raise Unsupported,'full direct table slot manifest mismatch' unless @dispatch_table_manifest.fetch('slot_targets')==expected
      direct_calls=wat.scan(/\((?:call|return_call) \$vm_aot_\d+/).length
      raise Unsupported,'full direct table mode has unaudited direct AOT callsites' unless direct_calls.zero?
      indirect_calls=wat.scan(/\((?:call|return_call)_indirect \(type \$vm_aot_type\)/).length
      raise Unsupported,"full direct table mode has an unexpected number of indirect AOT callsites: #{indirect_calls}" unless indirect_calls==1
      holes=expected.count('$vm_aot_unknown')
      raise Unsupported,'full direct table does not safely fill sparse IREP ids' if holes.positive? && (!@dispatch_table_manifest.fetch('slot_targets').include?('$vm_aot_unknown') || !wat.include?('(func $vm_aot_unknown'))
      {'logical_id_slots'=>ids.length,'table_slot_count'=>expected.length,'hole_count'=>holes,'direct_aot_callsite_count'=>direct_calls,'indirect_aot_callsite_count'=>indirect_calls,
       'slot_alias_map_sha256'=>Digest::SHA256.hexdigest(JSON.generate(expected)),
       'original_id_argument_preserved'=>true,'negative_and_out_of_range_ids'=> 'NotImplementedError','hole_behavior'=>'NotImplementedError'}
    end
    def frame_transfer_irs
      ids=@enum_continuation ? ModuleIR::FrameTransfer::SIGNATURES.keys : ['vm_unwind']
      ids.to_h { |id| [id,ModuleIR::FrameTransfer.new(id,lexical_super:!!@enum_continuation,collection_enum:!!@collection_enum_support,native_callbacks:defined?(NativeCallbackContinuation) && self.class.ancestors.include?(NativeCallbackContinuation) ? true : false)] }.freeze
    end
    def frame_transfer_unwind = ModuleIR::SharedFrameWatWriter.new.write(frame_transfer_irs.fetch('vm_unwind'))
    def coroutine_irs
      return {}.freeze unless @enum_continuation
      ModuleIR::Coroutine::SIGNATURES.keys.to_h { |id| [id,ModuleIR::Coroutine.new(id,symbols:@symbol_ids,collection_enum:!!@collection_enum_support)] }.freeze
    end
    def continuation_runtime_ir
      return [].freeze unless @enum_continuation
      (ModuleIR::Coroutine.globals+frame_transfer_irs.reject { |id,_| id == 'vm_unwind' }.values.map(&:function)+coroutine_irs.values.map(&:function)).freeze
    end
    def continuation_runtime_wat
      if ModuleIR::AssemblyCatalog.section_capture?
        fields=ModuleIR::Coroutine.globals.map { |global| ModuleIR::AssemblyField.new(:global,global) }
        helpers=frame_transfer_irs.reject { |id,_| id=='vm_unwind' }.values+coroutine_irs.values
        fields+=helpers.map { |helper| ModuleIR::AssemblyField.new(:shared,helper) }
        return ModuleIR::AssemblyCatalog.section(fields)+"\n"
      end
      globals=ModuleIR::Coroutine.globals.map { |g| "(global $#{g.id} (mut #{g.type}) (#{g.type}.const #{g.value}))" }
      helpers=frame_transfer_irs.reject { |id,_| id == 'vm_unwind' }.values+coroutine_irs.values
      (globals+helpers.map { |ir| ModuleIR::SharedFrameWatWriter.new.write(ir) }).join("\n")+"\n"
    end
    def shared_frame_irs
      ModuleIR::SharedFrame::SIGNATURES.keys.to_h { |id| [id,ModuleIR::SharedFrame.new(id,lexical_super:!!@enum_continuation)] }.freeze
    end
    # Runtime section order is authored here, independent of serialized text.
    def collection_assembly_fields
      @native_collection_gap=true
      records=ModuleIR::NativeCollectionRuntimeIR.write_app_collection_runtime_fields(self,records:true)
      unless method(:app_hash_runtime_wat).owner==AppCollections
        records+=ModuleIR::NativeCollectionRuntimeIR.write_app_hash_overlay_fields(self,records:true)
      end
      records+=ModuleIR::NativeCollectionRuntimeIR.array_runtime_lowering_records
      records.map { |record| ModuleIR::AssemblyField.new(:native,record) }
    end
    def assembly_section_bytesize(fields)
      ModuleIR::AssemblyCatalog.without_capture { ModuleIR::AssemblyWatWriter.new.section_bytesize(fields) }
    end
    def assembly_section_wat(fields)
      writer=ModuleIR::AssemblyWatWriter.new
      ModuleIR::AssemblyCatalog.without_capture { fields.map { |field| writer.write_field(field) }.join("\n") }
    end
    def shared_method_runtime
      shared_frame_irs.values.map { |ir| ModuleIR::SharedFrameWatWriter.new.write(ir) }.join
    end
    def bounded_method?(r)
      r['instructions'].length <= 64 && r['instructions'].all?{|i|OPCODES.include?(i['op'])}
    end
    def aot_frame_irs = (@aot_frame_irs || {}).dup.freeze
    def aot_function_irs = (@aot_function_irs || {}).dup.freeze
    def aot_body_irs = (@aot_body_irs || {}).dup.freeze
    def aot_enter_ir_enabled? = defined?(VmExecutionExt) && self.class.ancestors.include?(VmExecutionExt)
    def aot_send_ir_enabled?
      defined?(NativeValueRuntime) && defined?(VmObjectParity) &&
        self.class.ancestors.include?(NativeValueRuntime) && self.class.ancestors.include?(VmObjectParity)
    end
    def aot_send_ir_bindings
      {continuation:!!@enum_continuation,argument_error_class:argument_error_class,
       type_error_class:type_error_class,local_jump_class:local_jump_class,call_symbol:call_symbol}
    end
    def aot_storage_ir_enabled? = defined?(ArrayCompletionRuntime) && self.class.ancestors.include?(ArrayCompletionRuntime)
    def aot_runtime_ir_binding(kind,name)
      case kind
      when :symbol then @symbol_ids.fetch(name)
      when :class then cid(name)
      when :method then public_send(name)
      when :field then instance_variable_get("@#{name}")
      else raise ModuleIR::Invalid,"unknown runtime binding #{kind}"
      end
    end
    def aot_bound_handler(op,operands,origin:)
      if ModuleIR::IREPRuntime.supported?(op) && aot_send_ir_enabled?
        return ModuleIR::IREPRuntimeWatWriter.new.write(ModuleIR::IREPRuntime.new(op,operands,bindings:method(:aot_runtime_ir_binding),continuation:!!@enum_continuation,origin:origin))
      end
      if ModuleIR::IREPStorage.supported?(op) && aot_storage_ir_enabled?
        return ModuleIR::IREPFlowWatWriter.new.write(ModuleIR::IREPStorage.new(op,operands,continuation:!!@enum_continuation,origin:origin))
      end
      if ModuleIR::IREPSend.supported?(op) && aot_send_ir_enabled?
        return ModuleIR::IREPSendWatWriter.new.write(ModuleIR::IREPSend.new(op,operands,**aot_send_ir_bindings,origin:origin))
      end
      if op=='ENTER' && aot_enter_ir_enabled?
        return ModuleIR::IREPFlowWatWriter.new.write(ModuleIR::IREPEnter.new(op,operands,argument_error_class:argument_error_class,origin:origin))
      end
      if ModuleIR::IREPFlow.supported?(op)
        return ModuleIR::IREPFlowWatWriter.new.write(ModuleIR::IREPFlow.new(op,operands,origin:origin))
      end
      if ModuleIR::IREPValue.supported?(op)
        return ModuleIR::IREPValueWatWriter.new.write(ModuleIR::IREPValue.new(op,operands,origin:origin))
      end
      body=handler(op)
      %w[a b c].zip(operands).each{|key,value|body=body.gsub("(local.get $#{key})", "(i32.const #{value})")}
      body
    end
    def aot_continuation_effects(op,body,site,site_ir:nil,failure:false)
      unless site.empty?
        require_relative 'continuation_site_effects_ir'
        effects=aot_continuation_effects(op,nil,'',failure:failure)
        return ModuleIR::ContinuationSiteEffects.merge(effects,site_ir)
      end
      if failure
        require_relative 'continuation_site_effects_ir'
        return ModuleIR::RuntimeFailure.new(exception_class:0,address:0,length:0).continuation_effects
      end
      if site.empty? && ModuleIR::IREPRuntime.supported?(op) && aot_send_ir_enabled?
        @irep_continuation_effects ||= {}
        return @irep_continuation_effects[[op,!!@enum_continuation]] ||= ModuleIR::IREPRuntime.new(op,[0,0,0],bindings:->(*){0},continuation:!!@enum_continuation).continuation_effects
      end
      if site.empty? && ModuleIR::IREPStorage.supported?(op) && aot_storage_ir_enabled?
        @irep_continuation_effects ||= {}
        return @irep_continuation_effects[[op,!!@enum_continuation]] ||= ModuleIR::IREPStorage.new(op,[0,0,0],continuation:!!@enum_continuation).continuation_effects
      end
      if site.empty? && ModuleIR::IREPSend.supported?(op) && aot_send_ir_enabled?
        @irep_continuation_effects ||= {}
        key=[op,!!@enum_continuation]
        return @irep_continuation_effects[key] ||= ModuleIR::IREPSend.new(op,[0,0,0],continuation:!!@enum_continuation,
          argument_error_class:0,type_error_class:0,local_jump_class:0,call_symbol:0).continuation_effects
      end
      if site.empty? && op=='ENTER' && aot_enter_ir_enabled?
        @irep_continuation_effects ||= {}
        return @irep_continuation_effects[op] ||= ModuleIR::IREPEnter.new(op,[0,0,0],argument_error_class:0).continuation_effects
      end
      if site.empty? && (ModuleIR::IREPValue.supported?(op) || ModuleIR::IREPFlow.supported?(op))
        @irep_continuation_effects ||= {}
        return @irep_continuation_effects[op] ||= if ModuleIR::IREPFlow.supported?(op)
          ModuleIR::IREPFlow.new(op,[0,0,0]).continuation_effects
        else
          {replay:false,status:false,position:false,transfer:false,call:false,run:false}.freeze
        end
      end
      raise ModuleIR::Invalid,"no structural continuation effects for #{op.inspect}"
    end
    def aot_method(r)
      field=aot_method_field(r,legacy:true)
      field.is_a?(String) ? field : ModuleIR::AssemblyWatWriter.new.write_field(field)
    end
    def aot_method_field(r,legacy:false)
      (@aot_body_irs ||= {}).delete(r.fetch('id'))
      (@aot_frame_irs ||= {}).delete(r.fetch('id'))
      (@aot_function_irs ||= {}).delete(r.fetch('id'))
      @aot_failure_irs={}
      rows=record_bytes_for_instructions(r); vcall_sites=aot_vcall_sites(r,rows)
      boundaries=[0]
      placements=nil
      compressed_effects=nil
      if (@enum_continuation && @full_direct_continuation_boundary_compression) || @full_direct_pure_pc_update_elision
        require_relative 'irep_continuation_placement_ir'
        placements=r['instructions'].each_with_index.map do |instruction,n|
          opcode=rows[n][0];key=[r['id'],instruction['pc']]
          site=@source_site_ir_by_location&.fetch(key,nil)
          text=@full_direct_site_handlers&.fetch(key,'') || ''
          raise ModuleIR::Invalid,'typed continuation site required' unless text.empty? || site
          failure=opcode>=OPCODES.length ? full_direct_failure_ir(r,instruction,n) : nil
          effects=aot_continuation_effects(OPCODES[opcode],nil,'',failure:!failure.nil?)
          ModuleIR::IREPContinuationPlacement.new(irep:r['id'],index:n,effects:effects,site:site)
        end.freeze
        compressed_effects=placements.map(&:effects)
        continuation_indices=placements.each_index.select do |n|
          !placements[n].site.nil? || compressed_effects[n].values.any?
        end
        boundaries.concat(continuation_indices)
        placements.each_with_index do |entry,n|
          boundaries<<n+1 if compressed_effects[n][:run]
        end
      elsif @enum_continuation
        boundaries.concat(r['instructions'].each_index.to_a)
      end
      pcs=r['instructions'].each_with_index.to_h{|i,n|[i['pc'],n]}
      control_ir=ModuleIR::IREPControl.new(r,rows:rows,continuation_entries:boundaries,opcode_names:OPCODES)
      @aot_control_irs ||= {}; @aot_control_irs[r.fetch('id')]=control_ir; starts=control_ir.starts
      pure_pc_updates=Set.new
      if @full_direct_pure_pc_update_elision
        pure_ops=%w[NOP MOVE LOADI8 LOADINEG LOADI__1 LOADI_0 LOADI_1 LOADI_2 LOADI_3 LOADI_4 LOADI_5 LOADI_6 LOADI_7 LOADI16 LOADI32 LOADSYM LOADNIL LOADSELF LOADTRUE LOADFALSE]
        placements.each_with_index do |entry,n|
          next unless n+1<r['instructions'].length && pure_ops.include?(r['instructions'][n]['op']) && entry.site.nil?
          next if compressed_effects[n].values.any?
          pure_pc_updates<<n
        end
        @pure_pc_update_ledger<<{'irep_id'=>r.fetch('id'),'instruction_count'=>r.fetch('instructions').length,
          'elided_instruction_indices'=>pure_pc_updates.to_a.sort}
      end
      if @enum_continuation && @full_direct_continuation_boundary_compression
        reasons=Hash.new{|hash,key|hash[key]=[]};reasons[0]<<'entry'
        r['instructions'].each_with_index do |instruction,n|
          op=instruction['op']
          if %w[JMP JMPIF JMPNOT JMPNIL JMPUW].include?(op)
            reasons[rows[n][%w[JMP JMPUW].include?(op) ? 1 : 2]]<<'branch-target'
            reasons[n+1]<<'branch-fallthrough'
          elsif op=='ENTER'
            optional=(instruction['args'][0] >> 13) & 31
            (n+1..n+1+optional).each{|target|reasons[target]<<'enter-alternative'}
          elsif %w[RETURN RETSELF RETNIL RETTRUE RETFALSE RETURN_BLK BREAK].include?(op)
            reasons[n+1]<<'terminal-fallthrough'
          end
          if placements
            entry=placements[n];effects=entry.effects
            reasons[n]<<'replay-call' if effects[:replay]
            reasons[n]<<'status-producer' if effects[:status]
            reasons[n]<<'exact-runtime-site' if entry.site
            reasons[n]<<'pc-or-frame-position-access' if effects[:position]
            reasons[n]<<'control-transfer' if effects[:transfer]
            reasons[n]<<'helper-call-may-resume' if effects[:call]
            reasons[n+1]<<'exact-site-fallthrough' if effects[:run]
          end
        end
        r.fetch('catch_handlers',[]).each{|handler|reasons[pcs.fetch(handler['target'])]<<'catch-target'}
        selected=reasons.select{|index,_|starts.include?(index)}.sort.to_h{|index,why|[index.to_s,why.uniq.sort]}
        @continuation_boundary_ledger<<{'irep_id'=>r.fetch('id'),'instruction_count'=>r.fetch('instructions').length,
          'old_boundary_count'=>r.fetch('instructions').length,'new_boundary_count'=>starts.length,'boundaries'=>selected}
      end
      failures={}
      if @full_direct
        control_ir.instructions.each do |instruction|
          next if ModuleIR::IREPBody.supported?(instruction[:opcode])
          full_direct_failure_ir(r,r['instructions'][instruction[:index]],instruction[:index])
          failures[instruction[:index]]=@aot_failure_irs.fetch([r['id'],instruction[:pc]])
        end
      end
      structured_body=control_ir.instructions.all? do |instruction|
        op=instruction[:opcode]
        (ModuleIR::IREPBody.supported?(op) || failures.key?(instruction[:index])) && (!ModuleIR::IREPRuntime.supported?(op) || aot_send_ir_enabled?) && (op!='ENTER' || aot_enter_ir_enabled?) &&
          (!ModuleIR::IREPSend.supported?(op) || aot_send_ir_enabled?) && (failures.key?(instruction[:index]) || OPCODES[rows[instruction[:index]][0]]==op) &&
          (!ModuleIR::IREPStorage.supported?(op) || aot_storage_ir_enabled?) &&
          ((@full_direct_site_handlers&.fetch([r['id'],instruction[:pc]],'') || '').empty? || @source_site_ir_by_location&.key?([r['id'],instruction[:pc]])) &&
          (r['instructions'][instruction[:index]].fetch('call_origin',{}).empty? || vcall_sites.include?(instruction[:index]))
      end
      if structured_body
        error_class=control_ir.instructions.any?{|i|i[:opcode]=='ENTER'} ? argument_error_class : 0
        send_bindings=control_ir.instructions.any?{|i|ModuleIR::IREPSend.supported?(i[:opcode])} ? aot_send_ir_bindings : nil
        ir=ModuleIR::IREPBody.new(control_ir,argument_error_class:error_class,elided_pc_updates:pure_pc_updates,send_bindings:send_bindings,continuation:!!@enum_continuation,runtime_bindings:method(:aot_runtime_ir_binding),failures:failures,vcall_sites:vcall_sites,sites:control_ir.instructions.filter_map { |i| site=@source_site_ir_by_location&.fetch([r['id'],i[:pc]],nil); [i[:index],site] if site }.to_h)
        @aot_body_irs ||= {}; @aot_body_irs[r.fetch('id')]=ir
        cases=nil # The retained frame renders this body at its shared output boundary.
      else
        raise ModuleIR::Invalid,'AOT assembly requires a typed instruction body' unless legacy
        labels=starts.map{|n|"$instruction_#{n}"}
        table=control_ir.dispatch_targets.map{|n|n.nil? ? '$invalid' : "$instruction_#{n}"}
        cases=control_ir.blocks.map do |block|
          first=block.fetch(:first);last=block.fetch(:finish)
          code=(first...last).map do |n|
            opcode,a,b,c=rows[n]
            body=if opcode>=OPCODES.length
              @full_direct ? full_direct_unsupported_opcode(r,r['instructions'][n],n) : raise(Unsupported,"partial AOT unsupported opcode #{r['instructions'][n]['op']}")
            else
              aot_bound_handler(OPCODES.fetch(opcode),[a,b,c],origin:{'irep_id'=>r['id'],'pc'=>r['instructions'][n]['pc']})
            end
            site=@full_direct_site_handlers&.fetch([r['id'],r['instructions'][n]['pc']],'')
            if @full_direct && body.strip=='unreachable'
              body=full_direct_unsupported_opcode(r,r['instructions'][n],n)
            end
            prefix=n==first ? '' : '(call $vm_step)'
            prefix+=" (local.set $at (i32.const #{n})) (local.set $pc (i32.const #{n+1}))" unless pure_pc_updates.include?(n)
            if vcall_sites.include?(n)
              body=ModuleIR::IREPSendWatWriter.new.write(ModuleIR::IREPSend.new(OPCODES.fetch(opcode),[a,b,c],**aot_send_ir_bindings,call_kind: :vcall))
            end





            "#{prefix} #{site} #{body}"
          end.join("\n")
          tail_index=last-1
          tail_update=pure_pc_updates.include?(tail_index) ? "(local.set $at (i32.const #{tail_index})) (local.set $pc (i32.const #{tail_index+1}))" : ''
          ") #{code} #{tail_update} (br $run)"
        end.join("\n")
        cases="(block $invalid "+labels.reverse.map{|label|"(block #{label} "}.join+"(br_table #{table.join(' ')} $invalid (local.get $pc))"+cases+")"
      end
      frame_ir=ModuleIR::IREPFrame.new(records:@records,instruction_count:r.fetch('instructions').length,
        continuation:!!@enum_continuation,full_direct:!!@full_direct,body:@aot_body_irs[r.fetch('id')],outlined:!!@full_direct_event_outlining)
      @aot_frame_irs[r.fetch('id')]=frame_ir
      @aot_function_irs[r.fetch('id')]=frame_ir.function(id:"vm_aot_#{r['id']}") if frame_ir.body
      if @full_direct_event_outlining
        @full_direct_event_outline_stats['logical_function_count']+=1
        before_bytes,after_bytes=(Thread.current[ModuleIR::AssemblyRenderSession::KEY] || ModuleIR::AssemblyRenderSession.new).event_suffix_bytes(frame_ir)
        @full_direct_event_outline_stats['suffix_bytes_before']+=before_bytes
        @full_direct_event_outline_stats['suffix_bytes_after']+=after_bytes
      end
      return ModuleIR::AssemblyField.new(:frame,frame_ir,definition:@aot_function_irs.fetch(r.fetch('id')),id:"vm_aot_#{r['id']}") if frame_ir.body
      ModuleIR::IREPFrameWatWriter.new.write(frame_ir,id:"vm_aot_#{r['id']}",cases:cases)
    end
    def full_direct_unsupported_opcode(record,instruction,index)
      ModuleIR::IREPFlowWatWriter.new.write(full_direct_failure_ir(record,instruction,index))
    end
    def full_direct_failure_ir(record,instruction,index)
      key=[record.fetch('id'),instruction.fetch('pc')]
      cache=(@aot_failure_irs ||= {})
      return cache.fetch(key) if cache.key?(key)
      origin={'irep_id'=>key[0],'pc'=>key[1]}
      row={'irep'=>record.fetch('id'),'pc'=>instruction.fetch('pc'),'opcode'=>instruction.fetch('op'),'source_path'=>record['source_location']&.first}
      @full_direct_unsupported_opcodes ||= []
      if instruction['op']=='ERR'
        pool_index=instruction.fetch('args').fetch(0)
        entry=record.fetch('pool').fetch(pool_index)
        raise Unsupported,"full direct OP_ERR pool entry is not a string at IREP#{row['irep']} PC#{row['pc']}" unless entry['type']==0 && entry['bytes'].is_a?(String)
        message=[entry.fetch('bytes')].pack('H*')
        @full_direct_lowered_opcodes ||= []
        @full_direct_lowered_opcodes << row unless @full_direct_lowered_opcodes.any?{|old|old['irep']==row['irep']&&old['pc']==row['pc']}
        return runtime_failure_ir('LocalJumpError',message,origin:origin,key:key)
      end
      @full_direct_unsupported_opcodes << row unless @full_direct_unsupported_opcodes.any?{|old|old['irep']==row['irep']&&old['pc']==row['pc']}
      message="NotImplementedError: no direct lowering for #{row['opcode']} at IREP#{row['irep']} RITE-PC#{row['pc']} #{row['source_path']}"
      runtime_failure_ir('NotImplementedError',message,origin:origin,key:key)
    end
    def runtime_failure_text(exception_class,message,origin:{},key:nil)
      ModuleIR::IREPFlowWatWriter.new.write(runtime_failure_ir(exception_class,message,origin:origin,key:key))
    end
    def runtime_failure_ir(exception_class,message,origin:{},key:nil)
      require_relative 'continuation_site_effects_ir'
      pointer=blob(message.b)
      failure=ModuleIR::RuntimeFailure.new(exception_class:cid(exception_class),address:pointer,length:message.bytesize,origin:origin)
      @aot_failure_irs[key]=failure if key
      failure
    end
    def record_bytes_for_instructions(r)
      # Use the same normalization as runtime RITE emission, without allocating
      # a second descriptor or retaining executable bytecode for compiled code.
      pcs=r['instructions'].each_with_index.to_h{|i,n|[i['pc'],n]};pcs[r['ilen']]=r['instructions'].length
      r['instructions'].each_with_index.map do |i,n|
        args=i['args'].dup;op=i['op']
        if %w[JMP JMPUW JMPIF JMPNOT JMPNIL].include?(op)
          k=%w[JMP JMPUW].include?(op) ? 0 : 1;d=args[k];d-=65536 if d>32767
          args[k]=pcs.fetch((r['instructions'][n+1]&.fetch('pc')||r['ilen'])+d)
        end
        args[1]=@ivars.index(r['symbols'][args[1]]) if %w[GETIV SETIV].include?(op)
        args[1]=r['children'].fetch(args[1]) if %w[BLOCK LAMBDA].include?(op)
        if %w[EXCEPT RAISEIF].include?(op)
          origin=op=='EXCEPT' ? i : r['instructions'].take(n).reverse.find{|old|old['op']=='EXCEPT'&&old['args'][0]==args[0]}
          owner=r.fetch('catch_handlers',[]).index{|h|origin&&h['target']==origin['pc']};args[2]=owner ? owner+1 : 0
        end
        if i['core_fixed']
          args[2]=op.end_with?('0') ? 0 : args[2]
          args[1]=i['core_fixed']['id']
          op='FIXED'+(op.start_with?('SSEND') ? 'SELF' : 'CALL')+(op.end_with?('B') ? 'B' : '')
        end
        if i['core_operation']
          args[2]=op.end_with?('0') ? 0 : args[2]
          args[1]=CoreOperations::CATALOG.keys.index(i['core_operation'])
          op=op.start_with?('SSEND') ? 'CORESELF' : 'CORECALL'
        end
        [OPCODES.index(op)||255,*args.fill(0,args.length...3).take(3).map{|v|v||0}]
      end
    end
    def aot_leaf(r)
      ModuleIR::AssemblyWatWriter.new.write_field(aot_leaf_field(r))
    end
    def aot_leaf_field(r)
      ir=ModuleIR::IREPLeaf.new(r,records:@records,argument_error_class:argument_error_class)
      (@aot_leaf_irs ||= {})[r.fetch('id')]=ir
      (@aot_function_irs ||= {})[r.fetch('id')]=ir.function
      ModuleIR::AssemblyField.new(:leaf,ir,definition:@aot_function_irs.fetch(r.fetch('id')))
    end



    def vm_dispatch_ir = @vm_dispatch_ir
    def vm_interpreter_function_ir = @vm_interpreter_function_ir
    def vm_dispatch_handlers(serialize:true)
      previous_source_sites_ir_only=@source_sites_ir_only
      @source_sites_ir_only=!serialize
      @source_site_irs=[];sites=all_saved_query_handlers; @vm_call_origin_ir=build_vm_call_origin_ir
      targets=@compiled.keys.to_h { |id| [id,@aot_aliases&.fetch(id,id) || id] }
      @vm_dispatch_ir=ModuleIR::VMDispatch.new(opcodes:OPCODES,required:@trim ? @required_opcodes.to_a : nil,
        continuation:!!@enum_continuation,send_bindings:aot_send_ir_bindings,runtime_bindings:method(:aot_runtime_ir_binding),
        targets:targets,method_aot:!!@method_aot)
      @vm_interpreter_function_ir=@vm_interpreter_ir.function(id:'vm_exec_object_body',handlers:@source_site_irs.flat_map(&:nodes)+@vm_call_origin_ir.nodes+@vm_dispatch_ir.nodes,dispatch:@vm_dispatch_ir.early_dispatch)
      return @vm_interpreter_function_ir unless serialize
      sites+ModuleIR::IREPFlowWatWriter.new.write(@vm_call_origin_ir)+ModuleIR::VMDispatchWatWriter.new.write(@vm_dispatch_ir)
    ensure
      @source_sites_ir_only=previous_source_sites_ir_only
    end

    def event_finish_ir = @event_finish_ir
    def vm_call_origin_ir = @vm_call_origin_ir
    def build_vm_call_origin_ir
      sites=Array(@active_ireps).flat_map do |record|
        rows=record_bytes_for_instructions(record)
        aot_vcall_sites(record,rows).map { |n| {irep:record.fetch('id'),at:n,opcode:OPCODES.fetch(rows[n][0])} }
      end
      ModuleIR::VMCallOrigin.new(sites:sites,send_bindings:aot_send_ir_bindings)
    end
    def aot_leaf_irs = (@aot_leaf_irs || {}).dup.freeze
    def aot_vcall_sites(record,rows=record_bytes_for_instructions(record))
      record.fetch('instructions').each_with_index.filter_map do |instruction,n|
        origin=instruction.fetch('call_origin',{})
        next unless origin['kind']=='bare_vcall' && origin['pc']==instruction['pc'] &&
          origin['selector']==record['symbols'][instruction['args'][1]] &&
          origin['source_sha256'].to_s.match?(/\A[0-9a-f]{64}\z/) && origin['line'].is_a?(Integer)
        raise Unsupported,"bare-vcall origin at IREP#{record['id']} PC#{instruction['pc']} has no unique vm_send call" unless %w[SEND0 SSEND0].include?(OPCODES[rows[n][0]])
        n
      end.freeze
    end
    def source_site_irs = (@source_site_irs || []).dup.freeze
    def source_site_string(text) = [blob(text.b),text.bytesize]
    def emit_source_site(kind,row,instruction_index,bindings)
      ir=ModuleIR::SourceSite.new(kind:kind,irep:row.fetch('irep'),at:instruction_index,bindings:bindings)
      (@source_site_irs ||= []) << ir
      (@source_site_ir_by_location ||= {})[[row.fetch('irep'),row.fetch('pc')]]=ir
      @source_sites_ir_only ? '' : ModuleIR::IREPFlowWatWriter.new.write(ir)
    end
  end
end

require_relative 'generic_runtime_native_ir'; require_relative 'generic_builtins_ir'; require_relative 'array_completion_runtime'
require_relative 'native_value_runtime'
require_relative 'string_runtime'

require_relative 'enumerator_continuation'
require_relative 'native_callback_continuation'
require_relative 'array_initialize_conversion'
require_relative 'vm_execution_ext'

require_relative 'pack_format_specialization'

require_relative 'core_operations_runtime'; require_relative 'core_operations_runtime_ir'

# The typed builtin chain's terminal implementation sits after the class and
# prepend-based runtime extensions, so each extension's `super` follows the
# dispatch order of the legacy emitter.
ChiburuPrototype::GenericGenerator.include(ChiburuPrototype::ModuleIR::GenericGeneratorBuiltinsIR) unless ChiburuPrototype::GenericGenerator.ancestors.include?(ChiburuPrototype::ModuleIR::GenericGeneratorBuiltinsIR)
ChiburuPrototype::GenericGenerator.include(ChiburuPrototype::GenericGeneratorBuiltinsIRFoldedAdapter) unless ChiburuPrototype::GenericGenerator.ancestors.include?(ChiburuPrototype::GenericGeneratorBuiltinsIRFoldedAdapter)
