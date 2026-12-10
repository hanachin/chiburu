# frozen_string_literal: true
require_relative '../chiburu/lib/execution_compiler'
require_relative 'regexp-runtime'
require_relative 'contract'
require_relative 'conservative_release'
require_relative 'wire_ir'
require_relative 'fiber-runtime'
require_relative 'reference_backtrace'
require_relative 'regexp-index-runtime'
require_relative 'native_codec_ir'
require_relative 'backref_index'
require_relative 'native_closure'
require_relative 'native_field_demand'
require_relative '../emission/ir_completion_compiler'
require_relative '../capture/saved_entry_receiver'
require_relative 'pack_guard'
require_relative '../chiburu/lib/native_instruction_tree_adapter'
require_relative '../chiburu/lib/sparse_data_ir'

module ChiburuWIT
  IR=ChiburuPrototype::ModuleIR
  CONTRACT=Contract.new(File.read(File.join(__dir__,'host.wit')))
  OPS=CONTRACT.operations.freeze
  APPLICATION_CONTRACT=Contract.new(File.read(File.join(__dir__,'application.wit')))
  SCALARS={'f64'=>:f64,'s32'=>:i32}.freeze
  module ReferenceQuerySites
    def all_saved_query_handlers
      # Reuse the guarded site definitions already used by full direct emission.
      prepare_full_direct_site_handlers
      @full_direct_site_handlers.values.join("\n")
    end
  end

  module Builtins
    def wit_guest_operations
      wit_operations + (cid('Host::Rack::ApplicationCodec')>0 ? %w[decode encode].map{|name|{'class'=>'Host::Rack::ApplicationCodec','ruby_name'=>name,'id'=>'wit_app_'+name,'params'=>{'value'=>nil}}} : [])
    end
    def wit_operations
      OPS.select { |o| o['result']['kind']=='result' && cid(o['class'])>0 && @symbol_ids.key?('__wit_'+o['ruby_name']) }
    end
    def native_imports_ir
      internal=wit_operations.any?{|o|o['id']=='wit_regexp_split'} ? [IR::Function.new(id:'wit_regexp_split_tuple_guest',params:[:i32],results:%i[i32 i64 i64],import:['__wit_codegen','regexp_split_tuple'])] : []
      internal + super.map do |f|
        next f unless f.import[0]=='tiny_host' && f.id.start_with?('vm_time_')
        op=OPS.find{|o|o['interface']=='time' && o['name']==f.id.delete_prefix('vm_time_').tr('_','-')}
        raise 'missing Time WIT contract' unless op
        params=op['params'].values.map{|t|SCALARS.fetch(t['kind'])}; results=[SCALARS.fetch(op['result']['kind'])]
        raise 'native Time ABI differs from WIT' unless params==f.params && results==f.results
        IR::Function.new(id:f.id,params:params,results:results,import:[op['module'],op['name']])
      end + wit_guest_operations.map { |o| IR::Function.new(id:o['id']+'_guest',params:[:i32],results:%i[i32 i64 i64],import:['__wit_codegen',o['id']]) } + wit_operations.map { |o| IR::Function.new(id:o['id'],params:%i[i32 i32],results:%i[i32 i32 i32],import:[o['module'],o['name']]) }
    end
    def builtins_ir
      base=super
      ins=->(op,*args){IR::Instruction.new(op,arguments:args)}
      get=->(n){ins.call(:local_get,n)}
      c32=->(n){ins.call(:i32_const,n)}
      call=->(name){ins.call(:call,IR::Ref.new(:function,name))}
      nodes=wit_guest_operations.flat_map do |o|
        cond=[get.call(8),c32.call(11),ins.call(:i32_eq),get.call(7),
          ins.call(:i32_load,IR::Ref.new(:memory,'linear_memory'),32,4),c32.call(cid(o['class'])),ins.call(:i32_eq),ins.call(:i32_and),
          get.call(1),c32.call(@symbol_ids.fetch('__wit_'+o['ruby_name'])),ins.call(:i32_eq),ins.call(:i32_and)]
        failure=[c32.call(1),c32.call(argument_error_class),call.call('vm_error'),ins.call(:i64_const,0),ins.call(:return)]
        body=[get.call(3),c32.call(o['params'].length),ins.call(:i32_ne),IR::Instruction.new(:if,bodies:[failure],results:[]),get.call(2)]
        body.concat([call.call(o['id']+'_guest'),ins.call(:return)])
        receiver=cond[0...-4]
        selector=[get.call(1),c32.call(@symbol_ids.fetch('__wit_'+o['ruby_name'])),ins.call(:i32_eq)]
        selector+[IR::Instruction.new(:if,bodies:[receiver+[IR::Instruction.new(:if,bodies:[body],results:[])]],results:[])]
      end
      IR::NativeInstructionTreeAdapter.sequence(nodes,locals:IR::GenericGeneratorBuiltinsIR::LOCAL_NAMES)+base
    end
  end

  require_relative 'regexp-runtime'

  # Separate experimental build entry: no pinned production sources are edited.
  def self.compile(program, app_rite:, **options)
    raise ArgumentError, 'unknown WIT compiler option' if options.key?(:prepare)
    compile_program(program,app_rite:app_rite,prepare:true,**options)
  end
  # Rake owns the dependencies of this already prepared Program. Final native,
  # root, boundary and output checks still run inside compile_program.
  def self.compile_prepared(program, **options)
    raise ArgumentError, 'unknown WIT compiler option' if options.key?(:prepare) || options.key?(:app_rite)
    raise ArgumentError, 'prepared RubyIR::Program required' unless program.instance_of?(ChiburuPrototype::RubyIR::Program)
    compile_program(program,app_rite:nil,prepare:false,**options)
  end
  def self.compile_program(program, app_rite:, prepare:, image_base: 0, release: false, on_unselected: nil, selection_backend: :ir, execution: :direct, reference_backtrace: false, **flags)
    raise ArgumentError, 'unknown WIT compiler option' unless (flags.keys-ChiburuPrototype::IRCompletionCompiler::FLAGS).empty?
    raise ArgumentError, 'WIT does not support full_direct_dispatch_table (indirect calls)' if flags[:full_direct_dispatch_table]
    raise ArgumentError, 'unknown full VM execution mode' unless %i[direct interpreter].include?(execution)
    raise ArgumentError, 'backtraces require the reference interpreter' if reference_backtrace && execution != :interpreter
    if execution == :interpreter && (release || !flags.empty?)
      raise ArgumentError, 'interpreter mode requires unselected generation'
    end
    raise ArgumentError, 'unknown selection backend' unless %i[ir fresh].include?(selection_backend)
    timings={};allocations={};clock=-> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
    stage=->(name,&action) do
      warn JSON.generate(phase:name,state:'start') if ENV['CHIBURU_BUILD_PROGRESS']=='1'
      started=clock.call;allocated=GC.stat(:total_allocated_objects);value=action.call;timings[name]=clock.call-started;allocations[name]=GC.stat(:total_allocated_objects)-allocated
      warn JSON.generate(phase:name,seconds:timings[name],allocated_objects:allocations[name]) if ENV['CHIBURU_BUILD_PROGRESS']=='1'
      value
    end
    prepared=prepare ? stage.call('preparation'){ChiburuPrototype::RubyIR::Preparation.apply(program,app_rite:app_rite)} : program
    entry_receiver=ChiburuPrototype::RubyIR::SavedEntryReceiver.analyze(prepared) if release && ENV['CHIBURU_WIT_ENTRY_RECEIVER_DIAGNOSTIC']=='1'
    cache=ChiburuPrototype::AuditAnalysisCache.new
    cache.within do
      ChiburuPrototype::RubyIR::AnalysisSession.new(prepared).within do
        lower=stage.call('lowering'){ChiburuPrototype::WasmLowering.lower(prepared,image_base:image_base,specialize:execution==:direct,trim:false,reachability:false,
          retention_mode:'all_saved',full_direct:execution==:direct,full_retention:'all_saved',core_semantic_upgraded:ENV['CHIBURU_CORE_SEMANTIC_UPGRADE']=='1',**flags)}
        gen=lower.generator
        gen.instance_variable_set(:@wit_extend_linked_core,true) unless release
        if execution==:interpreter
          gen.extend(ReferenceQuerySites)
          gen.instance_variable_set(:@wit_reference_exceptions,true)
          if reference_backtrace
            gen.extend(ReferenceBacktrace)
            gen.prepare_reference_backtrace
          end
        end
        operations=OPS.select{|o|o['result']['kind']=='result' && gen.send(:cid,o['class'])>0 && gen.instance_variable_get(:@symbol_ids).key?('__wit_'+o['ruby_name'])}
        gen.instance_variable_set(:@wit_native_codec,NativeCodecIR.new(gen,operations,APPLICATION_CONTRACT))
        require_relative 'release' if release
        if release && selection_backend==:ir
          require_relative 'conservative_release'
          proof=stage.call('pre_emission_selection'){ConservativeRelease.new(gen)}
        else
          proof=release ? stage.call('native_and_root_proof'){Release.new(gen,selection_backend:selection_backend)} : nil
        end
        gen.extend(Builtins);gen.extend(RegexpRuntime)
        gen.extend(FiberRuntime) unless release
        output_scope=ChiburuPrototype::DeferredAssemblyOutputIR::Session.new(
          typed_frames:proof.is_a?(ConservativeRelease))
        native_demand=NativeFieldDemand::Session.new
        native_demand.within do
        output_scope.within do
        assembly=stage.call(proof.is_a?(ConservativeRelease) ? 'selected_emission' : 'unselected_emission') do
          if proof.is_a?(ConservativeRelease)
            intermediate=output_scope.construction { gen.generate }
            output_scope.bind(intermediate,gen.module_assembly_ir)
          else
            gen.generate
          end
          proof.capture_native!(gen.module_assembly_ir) if proof.is_a?(ConservativeRelease)
          assemble(gen)
        end
        # The Assembly is immutable; observers can serialize the actual pre-selection output.
        on_unselected&.call(assembly)
        if proof && !proof.is_a?(ConservativeRelease)
          stage.call('selection'){proof.apply!(assembly,gen.wit_operations)}
          if selection_backend==:ir
            assembly=stage.call('ir_body_partition'){proof.select_assembly(assembly)}
            assembly=stage.call('selected_native_closure'){prune_selected(assembly,gen)}
          elsif ENV['CHIBURU_WIT_FRESH_EMITTER']!='0'
            gen=stage.call('fresh_emitter') do
              fresh=ChiburuPrototype::WasmLowering.lower(prepared,image_base:image_base,specialize:true,trim:false,reachability:false,
                retention_mode:'all_saved',full_direct:true,full_retention:'all_saved',core_semantic_upgraded:ENV['CHIBURU_CORE_SEMANTIC_UPGRADE']=='1',**flags).generator
              fresh_operations=OPS.select{|o|o['result']['kind']=='result' && fresh.send(:cid,o['class'])>0 && fresh.instance_variable_get(:@symbol_ids).key?('__wit_'+o['ruby_name'])}
              fresh.instance_variable_set(:@wit_native_codec,NativeCodecIR.new(fresh,fresh_operations,APPLICATION_CONTRACT))
              proof.rebind_fresh!(fresh)
            end
          end
          assembly=stage.call('selected_emission'){gen.generate;assemble(gen)} if selection_backend==:fresh
        end
        stage.call('final_verification'){proof.finish!(assembly,gen.wit_operations)} if proof
        emission=stage.call('serialization'){proof ? proof.final_emission(assembly) : IR::AssemblyEmission.new(IR::AssemblyWatWriter.new.write(assembly),assembly:assembly)}
        [emission, {'abi'=>CONTRACT.ir,'operations'=>gen.wit_operations,
          'native_codec_types'=>gen.instance_variable_get(:@wit_native_codec).types,'selector_pruning'=>gen.instance_variable_get(:@wit_selector_pruning),'sparse_data'=>gen.instance_variable_get(:@wit_sparse_data),'native_closure'=>gen.instance_variable_get(:@wit_native_closure),'backref_index'=>ENV['CHIBURU_WIT_BACKREF_INDEX']!='0','function_names'=>assembly.definitions.grep(IR::Function).map(&:id),'assembly'=>assembly.summary,'legacy_url_dispatch'=>false,'entry_contract'=>'typed-buffer-core-v2','entry_receiver_candidate'=>entry_receiver,
          'native_field_demand'=>native_demand.stats,
          'output_rendering'=>output_scope.stats,'deletion_authority'=>!!proof,'body_release'=>proof&.report,'timings'=>timings,'allocated_objects'=>allocations,'audit_cache'=>cache.summary,'analysis_ir'=>ChiburuPrototype::RubyIR::AnalysisSession.current.summary}]
        end
        end
      end
    end
  end
  private_class_method :compile_program
  def self.prune_selected(assembly,gen)
    if (domain=gen.instance_variable_get(:@wit_native_domain))
      pruner=IR::AssemblyPruner.new(functions:ChiburuPrototype::ArrayOperations::FUNCTIONS)
      assembly=pruner.prune(assembly,native_domain:domain)
      gen.instance_variable_set(:@wit_selector_pruning,pruner.manifest)
    end
    assembly,closure=NativeClosure.apply(assembly)
    gen.instance_variable_set(:@wit_native_closure,closure)
    assembly
  end
  def self.assemble(gen)
      fields=gen.module_assembly_ir.fields.map do |field|
        f=field.definition
        next field unless f.is_a?(IR::Function) && f.import==['tiny_host','call']
        # The new build never routes a URL. Generic legacy Host.read calls
        # fail in Ruby; standard Regexp uses the typed adapter.
        IR::AssemblyField.new(:native,{'kind'=>'function','id'=>f.id,
          'params'=>[['id','i32'],['arg','i64']],'results'=>%w[i32 i64 i64],'locals'=>[],'body'=>[
            {'op'=>'i32_const','arguments'=>[1]},
            {'op'=>'call','arguments'=>['vm_error'],'children'=>[{'op'=>'i32_const','arguments'=>[gen.send(:cid,'NotImplementedError')]}]},
            {'op'=>'i64_const','arguments'=>[0]}
          ]})
      end
      fields=RegexpIndexRuntime.apply(fields,gen) if gen.instance_variable_get(:@wit_extend_linked_core)
      fields=gen.reference_trace_method_names(fields) if gen.respond_to?(:reference_trace_method_names)
      fields=WireIR.apply(fields,gen.wit_operations,gen)
      fields.concat(gen.instance_variable_get(:@wit_native_codec).fields)
      fields=BackrefIndex.apply(fields) unless ENV['CHIBURU_WIT_BACKREF_INDEX']=='0'
      fields=fields.select{|f|f.style==:import}+fields.reject{|f|f.style==:import}
      assembly=IR::Assembly.new(fields)
      if (domain=gen.instance_variable_get(:@wit_native_domain))
        # WIT uses trim:false while proving the body partition, so the regular
        # generator's shared Array operation specialization has not run.
        # Infer these domains from all remaining typed call sites here.
        pruner=IR::AssemblyPruner.new(functions:ChiburuPrototype::ArrayOperations::FUNCTIONS)
        assembly=pruner.prune(assembly,native_domain:domain)
        gen.instance_variable_set(:@wit_selector_pruning,pruner.manifest)
      end
      assembly,closure=NativeClosure.apply(assembly)
      gen.instance_variable_set(:@wit_native_closure,closure)
      assembly,sparse=IR::SparseDataIR.apply(assembly,coalesce:true)
      gen.instance_variable_set(:@wit_sparse_data,sparse)
      assembly
  end

end
