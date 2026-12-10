# frozen_string_literal: true
require_relative 'generic_generator'
require_relative 'vm_collection_parity'
require_relative 'vm_scalar_parity'
require_relative 'vm_object_parity'
require_relative 'core_library_parity'
require_relative 'vm_time_parity'
require_relative 'vm_resources'
require_relative 'vm_regexp_parity'
require_relative 'core_library_source'
require_relative 'dynamic_send_aot_bridge'
require_relative 'method_call_lowering'
require_relative 'guest_environment_reachability_guard'
require_relative 'regexp_core_graft'
require_relative 'core_semantic_upgrade'
require_relative 'sparse_data_segments'
module ChiburuPrototype
  class ExecutionCompiler
    MODES=%w[off partial auto full].freeze
    attr_reader :manifest
    def initialize(snapshot,mode: 'auto',retention_mode:'closed',app_rite:nil,full_backend:nil,full_retention:'all_saved',full_direct_body_sharing:false,full_direct_readonly_table_sharing:false,full_direct_continuation_boundary_compression:false,full_direct_pure_pc_update_elision:false,full_direct_i32_constant_fold:false,full_direct_dispatch_table:false,full_direct_event_outlining:false,full_runtime_dependency_audit:false,full_entry_contract:'raw',full_body_release:false)
      raise ArgumentError,"unknown analysis mode #{mode}" unless MODES.include?(mode)
      raise ArgumentError,"unknown retention mode #{retention_mode}" unless %w[closed all_saved].include?(retention_mode)
      raise ArgumentError,"unknown full backend #{full_backend}" if full_backend && full_backend!='direct_ireps'
      raise ArgumentError,'full_backend is available only for full mode' if full_backend && mode!='full'
      raise ArgumentError,'full direct_ireps backend requires full/all_saved' if full_backend=='direct_ireps' && retention_mode!='all_saved'
      raise ArgumentError,'full_direct_body_sharing requires full/direct_ireps' if full_direct_body_sharing && !(mode=='full' && full_backend=='direct_ireps')
      raise ArgumentError,'full_direct_readonly_table_sharing requires full/direct_ireps' if full_direct_readonly_table_sharing && !(mode=='full' && full_backend=='direct_ireps')
      raise ArgumentError,'full_direct_continuation_boundary_compression requires full/direct_ireps' if full_direct_continuation_boundary_compression && !(mode=='full' && full_backend=='direct_ireps')
      raise ArgumentError,'full_direct_pure_pc_update_elision requires full/direct_ireps' if full_direct_pure_pc_update_elision && !(mode=='full' && full_backend=='direct_ireps')
      raise ArgumentError,'full_direct_i32_constant_fold requires full/direct_ireps' if full_direct_i32_constant_fold && !(mode=='full' && full_backend=='direct_ireps')
      raise ArgumentError,'full_direct_dispatch_table requires full/direct_ireps' if full_direct_dispatch_table && !(mode=='full' && full_backend=='direct_ireps')
      raise ArgumentError,'full_direct_event_outlining requires full/direct_ireps' if full_direct_event_outlining && !(mode=='full' && full_backend=='direct_ireps')
      raise ArgumentError,'all_saved retention is available only in off, partial, or explicit full direct_ireps mode' if retention_mode=='all_saved' && !%w[off partial].include?(mode) && full_backend!='direct_ireps'
      raise ArgumentError,"unknown full retention policy #{full_retention}" unless %w[all_saved structural structural_autoload demand_guarded class_scoped].include?(full_retention)
      raise ArgumentError,'full_runtime_dependency_audit must be true or false' unless [true, false].include?(full_runtime_dependency_audit)
      raise ArgumentError,"unknown full entry contract #{full_entry_contract}" unless %w[raw host_call_json_env].include?(full_entry_contract)
      if full_entry_contract=='host_call_json_env' && !(mode=='full' && full_backend=='direct_ireps' && retention_mode=='all_saved' && full_retention=='all_saved')
        raise ArgumentError,'host_call_json_env entry contract requires full/direct_ireps/all_saved'
      end
      if full_runtime_dependency_audit && !(mode=='full' && full_backend=='direct_ireps' && retention_mode=='all_saved' && full_retention=='all_saved')
        raise ArgumentError,'full_runtime_dependency_audit requires full/direct_ireps/all_saved and cannot be combined with deletion selection'
      end
      raise ArgumentError,'full_runtime_dependency_audit requires the untransformed emitted WAT' if full_runtime_dependency_audit && ENV['CHIBURU_SPARSE_DATA']=='1'
      raise ArgumentError,'structural full retention requires full/direct_ireps/all_saved' if %w[structural structural_autoload demand_guarded class_scoped].include?(full_retention) && !(mode=='full' && full_backend=='direct_ireps' && retention_mode=='all_saved')
      raise ArgumentError,'full_body_release must be true or false' unless [true,false].include?(full_body_release)
      if full_body_release && !(full_runtime_dependency_audit && full_entry_contract=='host_call_json_env')
        raise ArgumentError,'full_body_release requires audited host_call_json_env entry'
      end
      @full_body_release=full_body_release
      @mode=mode
      @retention_mode=retention_mode
      @full_backend=full_backend
      @full_retention=full_retention
      @full_direct_body_sharing=!!full_direct_body_sharing
      @full_direct_readonly_table_sharing=!!full_direct_readonly_table_sharing
      @full_direct_continuation_boundary_compression=!!full_direct_continuation_boundary_compression
      @full_direct_pure_pc_update_elision=!!full_direct_pure_pc_update_elision
      @full_direct_i32_constant_fold=!!full_direct_i32_constant_fold
      @full_direct_dispatch_table=!!full_direct_dispatch_table
      @full_direct_event_outlining=!!full_direct_event_outlining
      @full_runtime_dependency_audit=full_runtime_dependency_audit
      @full_entry_contract=full_entry_contract
      @core_semantic_upgrade_applied = ENV['CHIBURU_CORE_SEMANTIC_UPGRADE'] == '1'
      semantic_snapshot = @core_semantic_upgrade_applied ? CoreSemanticUpgrade.apply(snapshot) : snapshot
      @vm_snapshot=if app_rite && retention_mode=='all_saved'
        RegexpCoreGraft.apply(semantic_snapshot,app_rite)
      else
        semantic_snapshot
      end
      @snapshot=@vm_snapshot
      if Array(@vm_snapshot.dig('source_loader', 'query_sites')).any? || Array(@vm_snapshot.dig('source_loader','environment_sites')).any?
        proof = GenericReachability.new(CoreFixedBindings.analysis_snapshot(@vm_snapshot), supported_opcodes: GenericGenerator::OPCODES)
        proof.solve
        if retention_mode=='all_saved'
          DefinedQueryReachabilityGuard.validate_sites!(@vm_snapshot)
          GuestEnvironmentReachabilityGuard.validate_sites!(@vm_snapshot)
        else
          DefinedQueryReachabilityGuard.check!(@vm_snapshot, proof.manifest)
          GuestEnvironmentReachabilityGuard.check!(@vm_snapshot,proof.manifest)
        end
      end
      if %w[auto full].include?(mode) && !@full_backend
        begin
          @snapshot=MethodCallLowering.apply(CoreLibrarySource.aot_snapshot(@vm_snapshot))
        rescue Unsupported => error
          raise if mode=='full'
          @lowering_refusal=error.message
        end
      end
    end
    def generate
      if @full_backend=='direct_ireps'
        generator=GenericGenerator.new(@vm_snapshot,specialize:true,trim:false,reachability:false,retention_mode:'all_saved',full_direct:true,full_retention:@full_retention,full_direct_body_sharing:@full_direct_body_sharing,full_direct_readonly_table_sharing:@full_direct_readonly_table_sharing,full_direct_continuation_boundary_compression:@full_direct_continuation_boundary_compression,full_direct_pure_pc_update_elision:@full_direct_pure_pc_update_elision,full_direct_i32_constant_fold:@full_direct_i32_constant_fold,full_direct_dispatch_table:@full_direct_dispatch_table,full_direct_event_outlining:@full_direct_event_outlining,core_semantic_upgraded:@core_semantic_upgrade_applied)
        runtime_edge_audit=nil
        body_release=nil
        if @full_runtime_dependency_audit
          require_relative 'native_runtime_edge_audit'
          require_relative 'selector_execution_closure'
          runtime_edge_audit=NativeRuntimeEdgeAudit.audit_generator(generator, entry_contract:@full_entry_contract)
          if @full_body_release
            require_relative 'selector_body_release'
            body_release=SelectorBodyRelease.apply(generator:generator,runtime_edge_audit:runtime_edge_audit)
            if body_release['applied']
              runtime_edge_audit=NativeRuntimeEdgeAudit.audit_generator(generator,entry_contract:@full_entry_contract)
            end
          end
        else
          wat=generator.generate
        end
        selected=case @full_retention
                 when 'structural' then 'full_direct_ireps_structural'
                 when 'structural_autoload' then 'full_direct_ireps_structural_autoload'
                 when 'demand_guarded' then 'full_direct_ireps_demand_guarded'
                 when 'class_scoped' then 'full_direct_ireps_class_scoped'
                 else 'full_direct_ireps'
                 end
        selected+='_body_shared' if @full_direct_body_sharing
        selected+='_readonly_tables_shared' if @full_direct_readonly_table_sharing
        selected+='_continuation_boundaries_compressed' if @full_direct_continuation_boundary_compression
        selected+='_pure_pc_updates_elided' if @full_direct_pure_pc_update_elision
        selected+='_i32_constants_folded' if @full_direct_i32_constant_fold
        selected+='_dispatch_table' if @full_direct_dispatch_table
        selected+='_event_outlined' if @full_direct_event_outlining
        @manifest=generator.manifest.merge('execution_selection'=>{'requested'=>'full','selected'=>selected,'generic_runtime'=>false,'runtime_rite_records'=>0,'retention_policy'=>@full_retention,'body_sharing'=>@full_direct_body_sharing,'readonly_table_sharing'=>@full_direct_readonly_table_sharing,'continuation_boundary_compression'=>@full_direct_continuation_boundary_compression,'pure_pc_update_elision'=>@full_direct_pure_pc_update_elision,'i32_constant_fold'=>@full_direct_i32_constant_fold,'dispatch_table'=>@full_direct_dispatch_table,'event_outlining'=>@full_direct_event_outlining})
        @manifest['selector_body_release']=body_release if body_release
        @manifest['full_direct_certificate']=generator.manifest['full_direct_certificate']
        @manifest['structural_full_retention']=generator.manifest['structural_full_retention'] if generator.manifest['structural_full_retention']
        @manifest['demand_guarded_retention']=generator.manifest['demand_guarded_retention'] if generator.manifest['demand_guarded_retention']
        @manifest['class_scoped_retention']=generator.manifest['class_scoped_retention'] if generator.manifest['class_scoped_retention']
        if @full_runtime_dependency_audit
          selector_manifest=SelectorExecutionClosure.new(
            generator.instance_variable_get(:@snapshot),
            runtime_edge_audit: runtime_edge_audit,
            compiler_context: generator
          ).analyze
          @manifest['runtime_dependency_audit']={
            'status'=>'DIAGNOSTIC_ONLY_NOT_AUTHORIZED',
            'selection_authorized'=>false,
            'retention_authorized'=>false,
            'audit_execution_scope'=>{
              'mode'=>'full',
              'backend'=>'direct_ireps',
              'retention_mode'=>'all_saved',
              'full_retention'=>'all_saved',
              'entry_contract'=>runtime_edge_audit.entry_contract,
              'input_wat'=>runtime_edge_audit.entry_contract=='raw' ? 'exact GenericGenerator emission' : 'exact GenericGenerator emission transformed by the source-bound HostCodec entry contract',
              'input_wat_sha256'=>runtime_edge_audit.input_wat_sha256,
              'final_wat_sha256'=>runtime_edge_audit.wat_sha256,
              'sparse_data_segments'=>false,
              'selector_deletion_enabled'=>false,
              'executable_body_deletion_applied'=>!!(body_release && body_release['actual_deletion_applied']),
              'executable_body_selection_precision'=>body_release && body_release['selection_precision']
            },
            'native_runtime_edge_audit'=>runtime_edge_audit.to_h,
            'native_activation_projection'=>NativeReentryActivationContracts.project_selector_events(
              runtime_edge_audit, selector_manifest.fetch('dispatch_edges', []),
              compiler_context: generator, snapshot: generator.instance_variable_get(:@snapshot)),
            'selector_execution_closure'=>selector_manifest
          }
        end
        if @full_runtime_dependency_audit
          raise ArgumentError,'sparse data transformation became enabled during audited emission' if ENV['CHIBURU_SPARSE_DATA']=='1'
          if runtime_edge_audit.entry_contract=='host_call_json_env'
            @manifest['host_codec_entry_contract']=runtime_edge_audit.entry_manifest.merge('selection_authorized'=>false)
          end
          return runtime_edge_audit.emitted_wat
        end
        wat=apply_sparse_data_segments(wat)
        if @full_entry_contract=='host_call_json_env'
          require_relative 'host_codec_entry_contract'
          wat, entry_manifest=HostCodecEntryContract.apply(wat,opt_in:true)
          @manifest['host_codec_entry_contract']=entry_manifest.merge('selection_authorized'=>false)
        end
        return wat
      end
      raise Unsupported,'Mutex native kind is not yet lowered by full AOT' if @mode=='full' && @vm_snapshot.fetch('objects',[]).any?{|object|object['kind']=='Mutex'}
      if %w[auto full].include?(@mode)
        begin
          raise Unsupported,@lowering_refusal if @lowering_refusal
          # AOT lowering can mutate its working catalog. Never use that
          # catalog to interpret the original RITE after an AOT refusal.
          generator=WatGenerator.new(Marshal.load(Marshal.dump(@snapshot)))
          wat=generator.generate
          @manifest=generator.manifest.merge('execution_selection'=>{'requested'=>@mode,'selected'=>'aot','generic_runtime'=>false,'runtime_rite_records'=>0,'reason'=>'all reached execution accepted by the AOT backend'})
          wat=apply_sparse_data_segments(wat)
          return wat
        rescue Unsupported, KeyError=>error
          raise if @mode=='full' && error.is_a?(KeyError)
          refusal=error.message
          failure_kind=error.is_a?(Unsupported) ? 'unsupported' : 'backend-error'
        end
      end
      generator=GenericGenerator.new(@vm_snapshot,specialize:@mode!='off',trim:ENV['CHIBURU_VM_FEATURES']!='all',reachability:ENV['CHIBURU_VM_REACHABILITY']!='all',retention_mode:@retention_mode,core_semantic_upgraded:@core_semantic_upgrade_applied)
      # Retry only with a closed Ruby reachability proof. Original IDs and
      # instruction PCs are preserved; imported core IDs never enter AOT.
      if %w[auto full].include?(@mode) && failure_kind=='unsupported'
        proof=generator.manifest.fetch('reachability')
        facts=proof['receiver_facts']
        retained=proof['retained_ireps']
        removed=@snapshot.fetch('methods').reject{|_,id|retained.include?(id)}.keys
        if proof['fallback'].nil? && facts&.dig('fixed_point','converged') && !removed.empty?
          narrowed=Marshal.load(Marshal.dump(@snapshot))
          # Execution pruning must not make an override or a missing-method
          # hook disappear from the lookup proof used by native lowerings.
          narrowed['aot_lookup_methods']=@snapshot.fetch('aot_lookup_methods',@snapshot.fetch('methods'))
          narrowed['methods'].select!{|_,id|retained.include?(id)}
          begin
            aot=WatGenerator.new(narrowed)
            wat=aot.generate
            @manifest=aot.manifest.merge('ruby_analysis_bridge'=>{'kind'=>'sealed-reachability-v1','removed_methods'=>removed,'proof'=>proof},'execution_selection'=>{'requested'=>@mode,'selected'=>'aot','generic_runtime'=>false,'runtime_rite_records'=>0,'reason'=>'AOT accepted after closed Ruby reachability proof','original_aot_refusal'=>refusal})
            return wat
          rescue Unsupported, KeyError=>error
            bridge_refusal=error.message
          end
        end
      end
      if %w[auto full].include?(@mode) && failure_kind=='unsupported' && ENV['CHIBURU_DYNAMIC_SEND_AOT']=='1'
        proof=generator.manifest.fetch('reachability')
        rewritten,changes=DynamicSendAotBridge.apply(@snapshot,proof)
        if rewritten && !changes.empty?
          rewritten['aot_lookup_methods']=@snapshot.fetch('aot_lookup_methods',@snapshot.fetch('methods'))
          rewritten['methods'].select!{|_,id|proof.fetch('retained_ireps').include?(id)}
          begin
            aot=WatGenerator.new(rewritten); wat=aot.generate
            @manifest=aot.manifest.merge('ruby_analysis_bridge'=>{'kind'=>(changes.any?{|change|change['to'].is_a?(Array)} ? 'finite-symbol-send-v1' : 'singleton-symbol-send-v1'),'rewrites'=>changes,'proof'=>proof},'execution_selection'=>{'requested'=>@mode,'selected'=>'aot','generic_runtime'=>false,'runtime_rite_records'=>0,'original_aot_refusal'=>refusal})
            return wat
          rescue Unsupported, KeyError=>error
            bridge_refusal=error.message
          end
        end
      end
      raise Unsupported, refusal if @mode=='full'
      wat=generator.generate
      @manifest=generator.manifest.merge('execution_selection'=>{
        'requested'=>@mode,
        'selected'=>@mode=='off' ? 'interpreter' : 'mixed',
        'generic_runtime'=>true,
        'backend'=>@mode=='off' ? 'generic_irep_interpreter' : 'direct_irep_functions_with_vm_fallback',
        'direct_ireps'=>generator.manifest.fetch('specialized_ireps',[]),
        'vm_fallback_ireps'=>generator.manifest.fetch('rite_records',0)-generator.manifest.fetch('specialized_ireps',[]).length,
        'aot_refusal'=>refusal,
        'fallback_kind'=>failure_kind,
        'ruby_analysis_aot_refusal'=>bridge_refusal
      })
      wat=apply_sparse_data_segments(wat)
      wat
    end

    def apply_sparse_data_segments(wat)
      if ENV['CHIBURU_SPARSE_DATA']=='1'
        coalesce=ENV['CHIBURU_DATA_SEGMENT_COALESCE']=='1'
        transformed, proof=SparseDataSegments.apply(wat,coalesce:coalesce)
        @manifest['sparse_data_segments']=proof
        transformed
      else
        wat
      end
    end
  end
end
