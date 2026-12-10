# frozen_string_literal: true
require_relative 'cell_capture_runtime_ir'
module ChiburuPrototype
  # Internal arena objects. These are never Ruby-visible snapshot families.
  module CaptureLayout
    VERSION='lexical-cell-env-v1'
    CELL_KIND=8
    ENV_KIND=9
    HEADER_BYTES=32
    CELL_BYTES=40
    CELL_VALUE=32
    ENV_BASE_BYTES=48
    ENV_PARENT=32
    ENV_OWNER=40
    ENV_COUNT=44
    ENTRY_BYTES=16
    ENTRY_CELL=8
    BINDING_BYTES=16
    CLOSED_FLAG=1
    def self.manifest
      {'version'=>VERSION,'cell'=>{'kind'=>CELL_KIND,'bytes'=>CELL_BYTES,'value_offset'=>CELL_VALUE},
        'env'=>{'kind'=>ENV_KIND,'base_bytes'=>ENV_BASE_BYTES,'parent_offset'=>ENV_PARENT,
          'owner_irep_offset'=>ENV_OWNER,'slot_count_offset'=>ENV_COUNT,'entry_bytes'=>ENTRY_BYTES,
          'entry_cell_offset'=>ENTRY_CELL,'closed_flag'=>CLOSED_FLAG},
        'closure_binding_bytes'=>BINDING_BYTES,'data_lifetime'=>'request-arena',
        'scope_lifetime'=>'closed-at-common-exit','ruby_visible'=>false}
    end
  end

  class WatGenerator
    # Value alternatives retain their dependencies and heap aliases. Joining
    # Cell values must not inherit HeapFact's scalar replacement restriction.
    CellFact=Struct.new(:types,:literals,:points_to,:versions,:expressions,keyword_init: true) do
      LIMIT=8
      def initialize(types:,literals: [],points_to: [],versions: [],expressions: [])
        super(types: types,literals: literals.uniq.freeze,points_to: points_to.uniq.freeze,
          versions: versions.uniq.freeze,expressions: expressions.uniq.freeze)
        freeze
      end
      def join(other)
        return other if types.atoms.empty?
        return self if other.types.atoms.empty?
        values=(literals|other.literals)
        self.class.new(types: types.union(other.types),literals: (types.atoms==[:method_lookup] || values.length<=LIMIT) ? values : [],
          points_to: points_to|other.points_to,versions: versions|other.versions,
          expressions: expressions|other.expressions)
      end
      def with_types(value)
        self.class.new(types: value,literals: literals,points_to: points_to,versions: versions,expressions: expressions)
      end
      def manifest
        {'types'=>types.to_s,'literals'=>literals,'points_to'=>points_to,'versions'=>versions,
          'value_sources'=>expressions}
      end
    end
    CAPTURE_TRANSFORMER_VERSION='entry-current-cell-transformers-v1'

    alias_method :prepare_without_capture!, :prepare_block_activation!
    alias_method :method_without_capture!, :method_wat
    alias_method :get_without_capture, :get
    alias_method :set_without_capture, :set
    alias_method :exit_without_capture, :emit_control_exit
    alias_method :direct_exit_without_capture, :emit_direct_result_exit
    alias_method :generate_without_capture!, :generate
    alias_method :variants_without_capture, :control_payload_variants
    alias_method :static_order_without_capture, :static_block_order
    alias_method :type_solver_without_capture, :solve_interprocedural_types
    alias_method :transfer_site_without_capture?, :raise_transfer_site?
    alias_method :payloads_without_capture, :static_call_payloads
    alias_method :union_without_capture, :analyze_union
    alias_method :literals_without_capture, :emit_literal_functions
    alias_method :normal_proof_without_capture!, :normal_outcome!
    alias_method :presence_proof_without_capture!, :normal_outcome_if_present!
    alias_method :raise_proof_without_capture!, :raise_outcome!
    alias_method :block_proof_without_capture!, :block_control_outcomes!
    alias_method :return_proof_without_capture!, :validate_return_summary!

    def capture_enabled? = !!@capture_enabled
    def capture_runtime_enabled? = capture_enabled? && !!(@block_activation || saved_closure_profile?)
    def capture_collection? = !!@capture_collection_context
    def capture_analysis_context = @capture_finalizing_context || @capture_collection_context
    def raise_transfer_site?(record,ins)
      return true if capture_enabled? && ins && (ins['op']=='BLKCALL' ||
        (%w[SSEND SSEND0 SSENDB].include?(ins['op']) && @methods.key?("App##{symbol(record,ins['args'][1])}")))
      transfer_site_without_capture?(record,ins)
    end

    def static_block_order
      return static_order_without_capture unless capture_enabled?
      return @capture_irep_order if @capture_irep_order
      validate_capture_direct_call_graph!
      context={irep: @methods.fetch('App#call'),literal: nil,site: [:root],scope: [:root]}
      capture_routing_catalog(context)
      ordered=@capture_routing_catalogs.keys.map(&:first).uniq
      remainder=(@methods.reject{|name,_|name=='App#initialize'}.values | @block_function_ids.to_a)-ordered
      @capture_irep_order=ordered+remainder
    end
    def validate_capture_direct_call_graph!
      colors={};visit=nil
      visit=lambda do |id|
        raise Unsupported,"IREP #{id}: direct recursive App call graph unsupported" if colors[id]==:visiting
        return if colors[id]==:done
        colors[id]=:visiting;record=@ireps.fetch(id)
        instructions(record).each do |ins|
          next unless %w[SSEND SSEND0 SSENDB].include?(ins['op'])
          child=@methods["App##{symbol(record,ins['args'][1])}"];visit.call(child) if child
        end
        colors[id]=:done
      end
      (@methods.values|@block_function_ids.to_a).each{|id|visit.call(id)}
    end

    # ENTER raises before binding formals on an arity error. Such inputs
    # describe the entry exit, never a reachable body argument or Cell.
    def capture_body_inputs(id)
      entries=@capture_context_inputs.values.select{|entry|entry[:context][:irep]==id}
      normal=entries.reject{|entry|entry[:context][:arity_error]}
      normal.empty? ? entries : normal
    end

    def solve_interprocedural_types
      return type_solver_without_capture unless capture_enabled?
      # The same type worklist has already run for every finite actual context.
      # This projection is for emitter signatures, not an absence proof.
      inputs=@capture_context_inputs.values.group_by{|entry|entry[:context][:irep]}.transform_values{|entries|capture_body_inputs(entries.first[:context][:irep])}
      inputs.each do |id,entries|
        name=@methods.key(id)&.sub('App#','App_') || "App_block_#{id}"
        slots=entries.flat_map{|entry|entry[:arguments].keys.grep(Integer).select{|slot|slot>0}}.max.to_i
        types=(1..slots).map do |slot|
          entries.map{|entry|entry[:arguments][slot]&.types || TypeSet.new([:unknown])}.reduce{|left,right|left.union(right)}
        end
        if name!='App_call'
          @method_param_types[name]=types.first if types.first
          @method_argument_types[name]=ArgumentFacts.new(types) if exact_positional_arity?(@ireps.fetch(id),slots)
        end
      end
      @type_return_types=@capture_context_analyses.group_by{|key,_|key.first}.to_h do |id,contexts|
        name=@methods.key(id)&.sub('App#','App_') || "App_block_#{id}"
        values=contexts.flat_map{|_,analysis|analysis[:outcomes].select(&:normal?).filter_map(&:value_types)}
        [name,values.reduce{|l,r|l.union(r)}]
      end.compact
      @type_fixpoint={'kind'=>'existing-type-worklist-finite-capture-contexts-v1',
        'contexts'=>@capture_context_analyses.length,'phase'=>'provisional-input-collection',
        'absence_proof'=>false,'runtime_identity_in_key'=>false,
        'globals'=>{'scope'=>'snapshot plus records reached by the context/control/call-summary worklist',
          'initial'=>@snapshot.fetch('global_variables',{}).transform_values{|value|saved_kind(value).to_s},
          'fixed_point'=>@global_type_facts.transform_values(&:to_s),'slots'=>global_slot_map,'worklist'=>@capture_global_fixpoint,
          'writes'=>(@global_type_writes || []).uniq.sort_by{|w|[w['name'],w['irep'],w['pc']]},
          'limitations'=>['dynamic dispatch or definitions invalidate finite global proofs','unsupported initial snapshot values are rejected']}}
    end

    def analyze_union(record,blocks,**options)
      analysis=union_without_capture(record,blocks,**options)
      if analysis && @capture_finalizing_context && @capture_finalizing_context[:irep]==record['id']
        analysis[:exit_values].each{|exit|exit[:producer_irep]=record['id']}
        @capture_final_analyses ||= {}
        @capture_final_analyses[capture_context_key(@capture_finalizing_context)]=analysis
      end
      if analysis && capture_enabled? && options.fetch(:phase,:finalized)==:finalized
        @capture_phase_types ||= {}
        @capture_phase_types[[record['id'],capture_analysis_context && capture_context_key(capture_analysis_context)]]=analysis
      end
      analysis
    end

    # Context producer summaries are finalized in the finite dependency DAG.
    # The later pass emits a single body per IREP from joined emission facts.
    def emit_literal_functions
      return literals_without_capture unless capture_enabled?
      @capture_producer_summaries={};@capture_producer_ir={};@capture_producer_transforms={}
      @capture_context_analyses.each_key do |key|
        entry=@capture_context_inputs.fetch(key);context=entry.fetch(:context)
        with_capture_final_context(context,entry) do
          id=context.fetch(:irep);name=@methods.key(id)&.sub('App#','App_') || "App_block_#{id}"
          method_wat(name,id)
          summary=@method_summaries.fetch(name)
          summary['capture_context_key']=key
          analysis=@capture_final_analyses.fetch(key)
          @capture_producer_transforms[key]=capture_analysis_variants(analysis,entry[:cells],entry[:arguments],@ireps.fetch(id),{'pc'=>0})
          attach_capture_summary!(summary,key,@capture_producer_transforms[key])
          @capture_producer_summaries[key]=Marshal.load(Marshal.dump(summary))
          @capture_producer_ir[key]=Marshal.load(Marshal.dump(@method_ir.fetch(name)))
        end
      end
      @capture_finalizing_context=nil
      literals_without_capture
    end
    def with_capture_final_context(context,entry)
      previous=[@capture_finalizing_context,@capture_input_cells,@capture_input_arguments,@capture_input_ivars]
      @capture_finalizing_context=context;@capture_input_cells=entry.fetch(:cells);@capture_input_arguments=entry.fetch(:arguments);@capture_input_ivars=entry[:ivars]
      yield
    ensure
      @capture_finalizing_context,@capture_input_cells,@capture_input_arguments,@capture_input_ivars=previous
    end
    def capture_summary_candidates(record,ins)
      context=capture_analysis_context
      if context && context[:irep]==record['id']
        child=capture_callee_context(record,ins,context)
        return [] unless child
        key=capture_context_key(child)
        summary=@capture_producer_summaries&.fetch(key,nil)
        raise Unsupported,"IREP #{record['id']} PC #{ins['pc']}: finalized capture producer context unavailable #{key.inspect}" unless summary
        [[key,summary]]
      else
        return [] unless @capture_producer_summaries
        @capture_producer_summaries.select do |key,summary|
          child_id,literal,site,_scope=key
          case ins['op']
          when 'SSENDB'
            profile=site_profile(record['id'],ins['pc'])
            child_id==profile['callee_irep'] && literal==profile['block_irep'] && site==[record['id'],ins['pc']]
          when 'BLKCALL'
            @block_profiles.any?{|profile|profile['callee_irep']==record['id'] && profile['block_irep']==child_id} &&
              site.is_a?(Array) && site.last(2)==[record['id'],ins['pc']]
          when 'SSEND','SSEND0'
            child_id==@methods["App##{symbol(record,ins['args'][1])}"] && site==[record['id'],ins['pc']]
          else false end
        end.to_a
      end
    end
    def static_call_payloads(record,ins,phase: :finalized)
      return payloads_without_capture(record,ins,phase: phase) unless capture_enabled? && !capture_collection? && @capture_producer_summaries
      candidates=capture_summary_candidates(record,ins)
      return payloads_without_capture(record,ins,phase: phase) if candidates.empty?
      candidates.map{|_key,summary|summary.fetch('exits')}
    end
    def static_summary_for(record,ins,name)
      return @method_summaries[name] unless capture_enabled? && !capture_collection? && @capture_producer_summaries
      candidates=capture_summary_candidates(record,ins)
      return @method_summaries[name] if candidates.empty?
      return candidates.first.last if candidates.one?
      # A shared emitted body may use an envelope only when every finalized
      # producer proves exactly the same semantics. Context-sensitive transfer
      # still uses the original catalog through static_call_payloads.
      projected=candidates.map do |key,summary|
        validate_capture_producer!(key,summary)
        copy=Marshal.load(Marshal.dump(summary))
        copy.delete('capture_context_key')
        copy.fetch('exits').each_value do |payload|
          effects=payload['capture_effects']
          effects.delete('context_key') if effects
          Array(payload['targets']).each do |target|
            target['capture_effects']&.delete('context_key')
          end
        end
        copy
      end
      if Array(ins.dig('proc_call_channels','targets')).length>1
        grouped=projected.flat_map{|item|item.fetch('exits').to_a}.group_by(&:first)
        merged={}
        grouped.each do |kind,entries|
          payloads=entries.map(&:last)
          fields=%w[effects return_type heap_effects heap_transformers heap_read_requirements heap_cfg_profile capture_value]
          invariant=payloads.map{|payload|payload.reject{|key,_|fields.include?(key)}}
          raise Unsupported,'finite Proc outcomes require compatible state and control bindings' unless invariant.uniq.one?
          payload=Marshal.load(Marshal.dump(payloads.first))
          payload['return_type']=payloads.map{|item|TypeSet.new(item.fetch('return_type').split('|'))}.reduce{|left,right|left.union(right)}.to_s if kind=='NORMAL'
          payload['capture_value']=payloads.map{|item|item['capture_value']}.compact.reduce{|left,right|left.join(right)} if payloads.any?{|item|item['capture_value']}
          payload['effects']=Components.merge_effects(payloads.map{|item|normalize_control_effects(item['effects'] || {})}).transform_keys(&:to_s)
          payload['heap_read_requirements']=payloads.flat_map{|item|Array(item['heap_read_requirements'])}.uniq
          # Only one candidate runs. Every candidate-specific Heap write is
          # optional in the shared envelope; exact transfer uses the catalog.
          payload['heap_effects']=payloads.flat_map{|item|Array(item['heap_effects'])}.uniq.map{|effect|effect.merge('certainty'=>'may','strength'=>'weak')}
          payload['heap_transformers']=payloads.flat_map{|item|Array(item['heap_transformers'])}.uniq.map{|transformer|transformer.merge('certainty'=>'may')}
          if payload['heap_cfg_profile']
            payload['heap_cfg_profile']['reachable_blocks']=payloads.flat_map{|item|item.dig('heap_cfg_profile','reachable_blocks') || []}.uniq.sort
          end
          merged[kind]=payload
        end
        envelope=Marshal.load(Marshal.dump(projected.first));envelope['exits']=merged
        envelope['return_type']=merged['NORMAL']['return_type'] if merged['NORMAL']
        envelope.delete('normal_absent_reason') if merged['NORMAL'];envelope.delete('normal_absence_proof') if merged['NORMAL']
        return envelope.merge('capture_emission_projection'=>{'kind'=>'finite-code-outcome-union-v1','producer_context_keys'=>candidates.map(&:first),'context_sensitive_transfer'=>'original-producer-catalog'})
      end
      if saved_closure_profile? && saved_block_call_binding(record,ins)
        grouped=projected.flat_map{|item|item.fetch('exits').to_a}.group_by(&:first)
        merged={}
        grouped.each do |kind,entries|
          payloads=entries.map(&:last)
          stripped=Marshal.load(Marshal.dump(payloads))
          stripped.each{|payload|payload.delete('effects');payload.delete('return_type') if kind=='NORMAL';payload['heap_cfg_profile']&.delete('reachable_blocks')}
          break unless stripped.uniq.one?
          payload=Marshal.load(Marshal.dump(payloads.first))
          payload['return_type']=payloads.map{|item|TypeSet.new(item.fetch('return_type').split('|'))}.reduce{|left,right|left.union(right)}.to_s if kind=='NORMAL'
          payload['heap_cfg_profile']['reachable_blocks']=payloads.flat_map{|item|item.dig('heap_cfg_profile','reachable_blocks') || []}.uniq.sort if payload['heap_cfg_profile']&.key?('reachable_blocks')
          payload['effects']=Components.merge_effects(payloads.map{|item|normalize_control_effects(item['effects'] || {})}).transform_keys(&:to_s)
          merged[kind]=payload
        end
        if merged.keys.sort==grouped.keys.sort
          template=projected.find{|item|item.dig('exits','NORMAL')} || projected.first
          envelope=Marshal.load(Marshal.dump(template))
          envelope['exits']=merged
          envelope['return_type']=merged['NORMAL']['return_type'] if merged['NORMAL']
          if merged['NORMAL']
            envelope.delete('normal_absent_reason');envelope.delete('normal_absence_proof')
          end
          return envelope.merge('capture_emission_projection'=>{'kind'=>'equivalent-outcome-payload-union-v2','producer_context_keys'=>candidates.map(&:first),'context_sensitive_transfer'=>'original-producer-catalog'})
        end
      end
      unless projected.uniq.one?
        raise Unsupported,"IREP #{record['id']} PC #{ins['pc']}: differing finalized capture summaries require context-sensitive projection"
      end
      projected.first.merge('capture_emission_projection'=>{
        'kind'=>'exact-semantic-equivalence-v1','producer_context_keys'=>candidates.map(&:first),
        'context_sensitive_transfer'=>'original-producer-catalog'})
    end
    def yield_profiles_for(record)
      profiles=@block_profiles ? @block_profiles.select{|p|p['callee_irep']==record['id']} : [@block_activation]
      context=capture_analysis_context
      return profiles unless capture_enabled? && context && context[:irep]==record['id'] && context[:literal]
      selected=profiles.select{|p|p['block_irep']==context[:literal]}
      raise Unsupported,"IREP #{record['id']}: missing exact finalized yield binding" unless selected.one?
      selected
    end
    def yield_summary_for(profile,record,pc)
      if capture_enabled? && !capture_collection? && @capture_producer_summaries
        candidates=capture_summary_candidates(record,{'op'=>'BLKCALL','pc'=>pc,'args'=>[0,1]})
          .select{|key,_|key.first==profile['block_irep']}
        return candidates.first.last if candidates.one?
        raise Unsupported,"IREP #{record['id']} PC #{pc}: ambiguous capture block producer" if capture_analysis_context
      end
      @method_summaries.fetch("App_block_#{profile['block_irep']}")
    end
    def with_capture_producer(summary)
      key=summary && summary['capture_context_key']
      return yield unless capture_enabled? && key
      entry=@capture_context_inputs.fetch(key){raise Unsupported,'unknown finalized capture context'}
      name=@methods.key(key.first)&.sub('App#','App_') || "App_block_#{key.first}"
      ir=@capture_producer_ir&.fetch(key,nil)
      raise Unsupported,'missing finalized capture producer IR' unless ir
      previous_ir=@method_ir[name];previous_summary=@method_summaries[name]
      with_capture_final_context(entry[:context],entry) do
        @method_ir[name]=ir;@method_summaries[name]=summary
        yield
      end
    ensure
      if key && ir
        @method_ir[name]=previous_ir;@method_summaries[name]=previous_summary
      end
    end
    def normal_outcome!(summary,**options)
      with_capture_producer(summary){normal_proof_without_capture!(summary,**options)}
    end
    def normal_outcome_if_present!(summary,**options)
      with_capture_producer(summary){presence_proof_without_capture!(summary,**options)}
    end
    def raise_outcome!(summary,**options)
      with_capture_producer(summary){raise_proof_without_capture!(summary,**options)}
    end
    def block_control_outcomes!(summary,**options)
      with_capture_producer(summary){block_proof_without_capture!(summary,**options)}
    end
    def validate_return_summary!(summary,**options)
      key=summary && summary['capture_context_key']
      return return_proof_without_capture!(summary,**options) unless capture_enabled? && key
      # Gate35 proves the control/value/ivar/heap/effect payload. The Cell
      # component has its own producer proof, checked before adapting schema.
      validate_capture_producer!(key,summary)
      adapted=Marshal.load(Marshal.dump(summary))
      adapted.fetch('exits').fetch('RETURN_TO').fetch('targets').each{|entry|entry.delete('capture_effects')}
      return_proof_without_capture!(adapted,**options)
    end
    def generate
      wat=generate_without_capture!
      if capture_runtime_enabled?
        @manifest['block_activation'] ||= {}
        @manifest.fetch('block_activation')['profile']='static-sync-captured-control-v3'
        @manifest.fetch('block_activation')['closure']='literal-code-lexical-self-and-env'
        @manifest['capture']=CaptureLayout.manifest.merge('bindings'=>@capture_bindings.map do |(id,pc),binding|
          binding.merge('source_irep'=>id,'pc'=>pc)
        end,'owned_slots'=>@capture_slots.transform_values{|slots|slots.to_a.sort},
          'producer_contexts'=>@capture_producer_summaries.map{|key,summary|{'key'=>key,'outcomes'=>summary.fetch('exits').transform_values{|payload|payload.key?('targets') ? payload.fetch('targets').map{|entry|entry.fetch('capture_effects')} : payload.fetch('capture_effects')}}})
      end
      wat
    end

    def capture_callee_context(record,ins,context)
      case ins['op']
      when 'SSENDB'
        profile=site_profile(record['id'],ins['pc'])
        return nil unless profile
        {irep: profile.fetch('callee_irep'),literal: profile.fetch('block_irep'),
          site: [record['id'],ins['pc']],scope: context.fetch(:scope)}
      when 'BLKCALL'
        literal=context[:literal]
        raise Unsupported,"IREP #{record['id']} PC #{ins['pc']}: capture collection lacks literal binding" unless literal
        profile=@block_profiles.find{|p|p['block_irep']==literal && p['callee_irep']==record['id']}
        raise Unsupported,"IREP #{record['id']} PC #{ins['pc']}: wrong capture acceptance binding" unless profile
        {irep: literal,literal: nil,site: [context.fetch(:site),record['id'],ins['pc']],scope: [profile.fetch('caller_irep'),literal]}
      when 'SSEND','SSEND0'
        id=@methods["App##{symbol(record,ins['args'][1])}"]
        id && {irep: id,literal: nil,site: [record['id'],ins['pc']],scope: [id]}
      end
    end
    def capture_context_key(context)
      [context.fetch(:irep),context[:literal],context.fetch(:site),context.fetch(:scope)].freeze
    end

    # Only routing metadata is computed here, by the shared graph itself.
    # Missing value/state/effect components stay explicitly uncomputed. This
    # catalog is never an absence proof or a finalized producer summary.
    def capture_routing_catalog(context)
      previous=@capture_collection_context;previous_routing=@capture_routing_only
      key=capture_context_key(context)
      @capture_routing_catalogs ||= {};@capture_routing_visiting ||= Set.new
      return @capture_routing_catalogs[key] if @capture_routing_catalogs.key?(key)
      added=@capture_routing_visiting.add?(key)
      raise Unsupported,"IREP #{context[:irep]}: recursive capture context" unless added
      @capture_collection_context=context;@capture_routing_only=true
      record=@ireps.fetch(context.fetch(:irep))
      flow=shared_control_graph(record,blocks_for(record,split_returns:true,phase: :provisional),instructions(record),phase: :provisional)
      variants=flow.fetch('outcome_exits').values.flatten.group_by{|exit|exit.fetch(:outcome).key}.map do |_outcome_key,exits|
        outcome=exits.first.fetch(:outcome)
        producers=exits.flat_map{|exit|exit.fetch(:outcome).state.fetch(:return_sites,Set.new).to_a}.uniq.map{|id,pc|{'irep_id'=>id,'pc'=>pc}}
        provenances=exits.flat_map{|exit|exit.fetch(:outcome).state[:origins].to_a}.grep(String).uniq
        {kind: outcome.kind,target: outcome.target,payload: {'capture_phase'=>'uncomputed-domain-components',
          'source_producers'=>producers,'provenances'=>provenances}}
      end
      @capture_routing_catalogs[key]=variants
    ensure
      @capture_routing_visiting&.delete(key) if added
      @capture_collection_context=previous;@capture_routing_only=previous_routing
    end

    def control_payload_variants(record,ins,phase: :finalized)
      unless capture_collection?
        variants=variants_without_capture(record,ins,phase: phase)
        return variants unless capture_enabled? && @capture_producer_summaries && !variants.equal?(UNCOMPUTED_SUMMARY)
        candidates=capture_summary_candidates(record,ins)
        return variants if candidates.empty?
        return candidates.flat_map do |key,summary|
          validate_capture_producer!(key,summary)
          transforms=@capture_producer_transforms.fetch(key){raise Unsupported,'missing finalized Cell transformer'}
          variants.filter_map do |variant|
            next if saved_closure_profile? && variant[:payload].dig('capture_effects','context_key')!=key
            transformed=transforms.select{|entry|entry[:kind]==variant[:kind] && entry[:target]==variant[:target]}
            next if transformed.empty?
            transformed.map{|entry|variant.merge(payload: variant[:payload].merge(entry[:payload].slice('capture_cells','capture_value','capture_argument_owner','capture_writes','capture_context_key','content_facts',*(saved_closure_profile? ? ['ivar_facts'] : []))))}
          end.flatten
        end
      end
      children=capture_callee_contexts(record,ins,@capture_collection_context)
      return variants_without_capture(record,ins,phase: phase) if children.empty?
      if @capture_routing_only
        children.flat_map{|child|capture_routing_catalog(child)}
      else
        results=@capture_current_call_results&.fetch([@capture_solver_source,ins['pc']],nil)
        results || children.flat_map{|child|capture_routing_catalog(child)}
      end
    end

    def validate_capture_producer!(key,summary)
      raise Unsupported,'mismatched finalized capture context identity' unless summary['capture_context_key']==key
      summary.fetch('exits').each do |kind,payload|
        entries=kind=='RETURN_TO' ? payload.fetch('targets') : [payload]
        entries.each do |entry|
          effect=entry['capture_effects']
          unless effect.is_a?(Hash) && effect['version']==CAPTURE_TRANSFORMER_VERSION && effect['context_key']==key &&
              effect['alternatives'].is_a?(Array) && !effect['alternatives'].empty?
            raise Unsupported,"#{key.inspect}: #{kind} capture transformer uncomputed/mismatched"
          end
          transforms=@capture_producer_transforms.fetch(key){raise Unsupported,'finalized Cell producer transformer missing'}
          target=capture_entry_target(kind,entry)
          selected=transforms.select{|variant|variant[:kind]==kind && variant[:target]==target}
          unless !selected.empty? && effect==capture_effect_manifest(key,selected)
            raise Unsupported,"#{key.inspect}: #{kind} Cell transformer disagrees with producer/key/state"
          end
        end
      end
    end

    def prepare_block_activation!
      @capture_enabled=@snapshot['native_missing_error_profile'] || @app_returned_reference_requested || (@general_dispatch_sites && !@general_dispatch_sites.empty? && @ireps.any?{|record|record['ruby_self_receiver_proof']}) || @ireps.any?{|record|instructions(record).any?{|ins|%w[GETUPVAR SETUPVAR].include?(ins['op'])}}
      prepare_capture_plan! if capture_enabled?
      prepare_without_capture!
      if capture_enabled?
        raise Unsupported,'capture requires a static synchronous literal profile' unless @block_profiles || @capture_bindings.empty?
        @capture_bindings.each_key do |id,pc|
          raise Unsupported,"IREP #{id} PC #{pc}: capture outside an admitted literal" unless @block_function_ids.include?(id)
        end
        @component_roots << 'capture.env' if capture_runtime_enabled?
        collect_capture_contexts!
      end
    end

    def prepare_capture_plan!
      parents=Hash.new{|h,k|h[k]=[]}
      @ireps.each{|r|r.fetch('children').each{|child|parents[child]<<r.fetch('id')}}
      @capture_slots=Hash.new{|h,k|h[k]=Set.new};@capture_bindings={}
      @ireps.each do |record|
        instructions(record).each do |ins|
          next unless %w[GETUPVAR SETUPVAR].include?(ins['op'])
          _value,slot,depth=ins.fetch('args');path=[];owner=record.fetch('id');seen=Set.new([owner])
          (depth+1).times do
            candidates=parents[owner]
            raise Unsupported,"IREP #{record['id']} PC #{ins['pc']}: ambiguous/missing capture ancestor" unless candidates.one?
            owner=candidates.first
            raise Unsupported,"IREP #{record['id']} PC #{ins['pc']}: cyclic capture ancestry" unless seen.add?(owner)
            path<<owner
          end
          unless slot.positive? && slot<@ireps.fetch(owner).fetch('nlocals')
            raise Unsupported,"IREP #{record['id']} PC #{ins['pc']}: capture must reference a declared local slot"
          end
          @capture_slots[owner]<<slot
          @capture_bindings[[record['id'],ins['pc']]]={'owner_irep'=>owner,'local_slot'=>slot,'depth'=>depth+1,'lexical_path'=>path}
        end
      end
    end

    def capture_binding(record,ins)
      @capture_bindings.fetch([record['id'],ins['pc']]){raise Unsupported,"IREP #{record['id']} PC #{ins['pc']}: missing capture binding"}
    end
    def capture_cell_wat(binding)
      "(call $capture_find_cell (local.get $capture_env) (i32.const #{binding.fetch('depth')}) (i32.const #{binding.fetch('owner_irep')}) (i32.const #{binding.fetch('local_slot')}))"
    end
    def owned_capture_binding(index)
      id=@capture_emission_record&.fetch('id')
      return unless capture_enabled? && id && @capture_slots[id].include?(index)
      {'owner_irep'=>id,'local_slot'=>index,'depth'=>0}
    end
    def get(index)
      binding=owned_capture_binding(index)
      binding ? "(call $capture_cell_get #{capture_cell_wat(binding)})" : get_without_capture(index)
    end
    def set(index,expr)
      binding=owned_capture_binding(index)
      binding ? "(call $capture_cell_set #{capture_cell_wat(binding)} #{expr})" : set_without_capture(index,expr)
    end
    def method_wat(name,id)
      previous=@capture_emission_record;previous_inputs=@capture_input_cells;previous_arguments=@capture_input_arguments;@capture_emission_record=@ireps.fetch(id)
      @component_roots << 'capture.env' if capture_runtime_enabled?
      if capture_enabled? && !capture_analysis_context
        inputs=capture_body_inputs(id)
        @capture_input_cells=inputs.map{|entry|entry[:cells]}.reduce{|l,r|capture_type_join({cells:l},{cells:r})[:cells]} || {}
        @capture_input_arguments=inputs.map{|entry|entry[:arguments]}.reduce{|left,right|left.merge(right){|_slot,a,b|a.join(b)}} if saved_closure_profile? || @app_instance_profile
      end
      method_without_capture!(name,id)
    ensure
      @capture_emission_record=previous
      @capture_input_cells=previous_inputs
      @capture_input_arguments=previous_arguments
    end
    def capture_operation_type(record,ins,analysis)
      binding=capture_binding(record,ins)
      fact=analysis && analysis[:capture_reads]&.dig(ins['pc'])
      fact ? normalize_typeset_kind(fact.types) : :unknown
    end

    def capture_type_snapshot(state)
      return {} unless capture_enabled?
      {cells: state.fetch(:cells).dup,capture_values: state.fetch(:capture_values).dup,
        capture_heap_values: state.fetch(:capture_heap_values,{}).dup,capture_control_values:state.fetch(:capture_control_values,{}).dup,
        capture_pending: state[:capture_pending],capture_result: state[:capture_result],capture_exception: state[:capture_exception],
        capture_writes: (state[:capture_writes] || [[]]).map(&:dup)}
    end
    def capture_heap_entry(record)
      return {} unless capture_enabled?
      facts={0=>[TypeSet.new([:self]),'self'],1=>[(@capture_input_arguments&.dig(1)&.types || TypeSet.new([:string])),'param']}
      capture_type_entry(record,facts,:finalized)
    end
    def capture_heap_instruction(record,ins,source,previous)
      return {} unless capture_enabled?
      key=[record['id'],capture_analysis_context && capture_context_key(capture_analysis_context)]
      analysis=@capture_phase_types&.fetch(key,nil)
      raise Unsupported,"IREP #{record['id']}: Cell input component uncomputed before heap phase" unless analysis
      cell_state=analysis.fetch(:capture_lane_states).fetch([ins['pc'],source[1]],nil)
      # A type-refined unreachable alternative has no Cell state and cannot
      # manufacture an empty/nil component for the heap interpreter.
      raise Unsupported,"IREP #{record['id']} PC #{ins['pc']}: reached Cell component uncomputed" unless cell_state
      domain=capture_type_snapshot(cell_state)
      overrides=previous.fetch(:capture_heap_values,{})
      domain[:capture_heap_values]=overrides.dup
      %i[cells capture_values].each{|field|domain[field].transform_values!{|fact|capture_heap_fact(fact,overrides)}}
      domain
    end
    def capture_heap_fact(fact,overrides)
      alternatives=fact.expressions.map do |expression|
        if expression['producer'] && overrides[expression['producer']]
          overrides.fetch(expression['producer'])
        else
          rewrite=nil
          rewrite=lambda do |node|
            case node
            when Array then node.flat_map{|child|value=rewrite.call(child);value.is_a?(Array) ? value : [value]}
            when Hash
              if node['producer'] && overrides[node['producer']] then overrides.fetch(node['producer']).expressions
              else node.to_h{|name,value|[name,%w[left right].include?(name) ? rewrite.call(value) : value]} end
            else node end
          end
          CellFact.new(types: fact.types,literals: fact.literals,points_to: fact.points_to,versions: fact.versions,expressions: [rewrite.call(expression)])
        end
      end
      alternatives.empty? ? fact : alternatives.reduce{|left,right|left.join(right)}
    end
    def capture_heap_read(record,ins,heap_fact,domain)
      return unless capture_enabled?
      # An uncomputed collection entry is not a finalized empty value. Keep
      # its provisional routing type until the current heap proof is available.
      return if ins['op']=='APPGETIDX' && heap_fact.type.empty?
      producer=[record['id'],ins['pc']]
      fact=CellFact.new(types: TypeSet.new(heap_fact.type.split('|')),literals: heap_fact.literals,
        points_to: heap_fact.points_to,versions: heap_fact.versions,
        expressions: [{'heap_read'=>producer,'versions'=>heap_fact.versions,'types'=>heap_fact.type}])
      domain.fetch(:capture_heap_values)[producer]=fact
      %i[cells capture_values].each{|field|domain[field].transform_values!{|value|capture_heap_fact(value,domain.fetch(:capture_heap_values))}}
    end
    def capture_record_heap_exit(record,source,exit,domain)
      return unless capture_enabled?
      key=[record['id'],capture_analysis_context && capture_context_key(capture_analysis_context)]
      @capture_phase_heaps ||= {}
      @capture_phase_heaps[key] ||= {}
      @capture_phase_heaps[key][[source,exit.fetch(:outcome).key]]=capture_type_snapshot(domain)
    end
    def capture_heap_source_reachable?(record,source)
      return true unless capture_enabled?
      key=[record['id'],capture_analysis_context && capture_context_key(capture_analysis_context)]
      analysis=@capture_phase_types&.fetch(key,nil)
      raise Unsupported,"IREP #{record['id']}: type/Cell phase uncomputed before heap" unless analysis
      analysis.fetch(:capture_sources).include?(source)
    end
    def capture_heap_route(record,last,state,edge)
      return state unless capture_enabled?
      domain=capture_type_snapshot(state)
      payloads=selected_control_payloads(record,last,edge.fetch(:source_outcome),target: edge[:source_target])
      raise Unsupported,"IREP #{record['id']} PC #{last['pc']}: Cell transfer component uncomputed" if payloads.equal?(UNCOMPUTED_SUMMARY)
      captured=payloads.select{|payload|payload.key?('capture_cells')}
      unless captured.empty?
        bound=capture_bind_payloads(record,last,domain,captured)
        capture_apply_variants(domain,bound.map{|payload|{payload:payload}})
      end
      state.merge(domain)
    end
    def capture_type_join(left,right)
      return {} unless capture_enabled?
      result=%i[cells capture_values capture_heap_values capture_control_values].to_h do |field|
        l=left.fetch(field,{});r=right.fetch(field,{})
        [field,(l.keys|r.keys).to_h do |key|
          [key,l[key] && r[key] ? l[key].join(r[key]) : (l[key] || r[key])]
        end]
      end
      %i[capture_pending capture_result capture_exception].each do |field|
        result[field]=left[field] && right[field] ? left[field].join(right[field]) : (left[field] || right[field])
      end
      result[:capture_writes]=(left.fetch(:capture_writes,[[]])|right.fetch(:capture_writes,[[]])).map(&:dup)
      result
    end
    def capture_source_enter(source)
      @capture_solver_source=source if capture_enabled?
    end
    def capture_type_entry(record,facts,phase)
      return {} unless capture_enabled?
      cells=(@capture_input_cells || {}).to_h do |binding,fact|
        [binding,CellFact.new(types: fact.types,literals: fact.literals,points_to: fact.points_to,
          versions: fact.versions,expressions: [{'entry_cell'=>binding}])]
      end
      (@capture_input_arguments || {}).each do |slot,value|
        facts[slot] ||= [value.types,"capture-argument:#{record['id']}:#{slot}"] if slot>0
      end
      values=facts.to_h do |reg,(types,_id)|
        incoming=@capture_input_arguments && @capture_input_arguments[reg]
        value=incoming || CellFact.new(types: types)
        if reg==0 && record['id']!=@methods['App#call'] && (ids=closed_ruby_self_ids(record))
          raise Unsupported,"IREP #{record['id']}: actual self outside closed Ruby input" unless (value.points_to-ids).empty?
          value=CellFact.new(types:TypeSet.new([:instance]),literals:value.literals,points_to:value.points_to.empty? ? ids : value.points_to,versions:value.versions,expressions:value.expressions)
        end
        [reg,CellFact.new(types: value.types,literals: value.literals,points_to: value.points_to,versions: value.versions,
          expressions: [{'argument'=>[record['id'],reg]}])]
      end
      @capture_slots[record['id']].each do |slot|
        fact=slot<=positional_entry_count(record) ? values.fetch(slot) : CellFact.new(types: TypeSet.new([:nil]),literals: [nil],expressions: [{'literal'=>nil,'type'=>'nil'}])
        cells[capture_local_key(record,slot)]=fact
        facts[slot]=[fact.types,"capture-local-entry:#{record['id']}:#{slot}"]
        values[slot]=fact
      end
      {cells: cells,capture_values: values,capture_writes: [[]]}
    end

    def capture_unknown_fact(source)
      CellFact.new(types: TypeSet.new([:unknown]),expressions: [{'uncomputed'=>source}])
    end
    def capture_type_before(record,ins,facts,domain,phase,last:)
      return false unless capture_enabled?
      a,b,c=ins['args'];values=domain.fetch(:capture_values);cells=domain.fetch(:cells)
      if ins['proc_call_channels'] && ins.dig('keyword_call','pairs')
        Array(ins['proc_call_channels']['targets'] || ins['proc_call_channels']['target']).each do |target|
        ins['keyword_call']['pairs'].each do |pair|
          incoming=facts[pair['value_register']]&.first
          next unless incoming && !incoming.atoms.empty? && !incoming.atoms.include?(:unknown)
          prior=@app_keyword_types[target][pair['name']]
          @app_keyword_types[target][pair['name']]=TypeSet.new((prior&.atoms || [])+incoming.atoms)
        end
        end
      end
      if saved_closure_profile? && %w[BLOCK LAMBDA].include?(ins['op']) && (descriptor=request_proc_descriptor(record,ins))
        value=CellFact.new(types: TypeSet.new(["saved_proc_#{descriptor.fetch('id')}".to_sym]),expressions: [{'request_closure'=>descriptor.fetch('id')}])
        values[a]=value;facts[a]=[value.types,"request-closure:#{ins['pc']}"]
        return true
      elsif request_proc_constructor?(record,ins)
        value=values.fetch(a+c+1);values[a]=value;facts[a]=[value.types,"proc-constructor:#{ins['pc']}"]
        return true
      elsif saved_block_helper?(record['id']) && ins['op']=='BLKPUSH'
        context=capture_analysis_context
        ids=context && context.key?(:saved_block) ? [context[:saved_block]] : @capture_context_inputs.values.select{|entry|entry[:context][:irep]==record['id']}.map{|entry|entry[:context][:saved_block]}.uniq
        raise Unsupported,'saved block value context uncomputed' if ids.empty?
        value=CellFact.new(types: TypeSet.new(ids.map{|id|id ? "saved_proc_#{id}".to_sym : :nil}),expressions: [{'saved_block'=>ids}])
        values[a]=value;facts[a]=[value.types,"saved-block:#{ins['pc']}"]
        return true
      elsif (saved_closure_profile? || @snapshot['native_missing_error_profile']) && ins['op']=='EXCEPT'
        ensure_entry=record.fetch('catch_handlers',[]).any?{|handler|catch_field(handler,'type')==1 && catch_field(handler,'target')==ins['pc']}
        value=ensure_entry ? domain[:capture_pending] : domain[:capture_exception]
        value ||= CellFact.new(types: TypeSet.new([:nil]),literals: [nil]) if ensure_entry
        raise Unsupported,'rescue exception value is uncomputed' unless value
        values[a]=value;facts[a]=[value.types,"exception:#{ins['pc']}"]
        return true
      elsif saved_closure_profile? && ins['op']=='RESCUE'
        values[b]=CellFact.new(types: TypeSet.new([:bool]),literals: [true]);facts[b]=[values[b].types,"rescue:#{ins['pc']}"]
        return true
      elsif missing_exception_name_site?(record,ins,facts[a]&.first)
        ins['native_missing_field_read']=true
        field=symbol(record,ins['args'][1])
        if field=='name'
          values[a]=CellFact.new(types: TypeSet.new([:symbol]),expressions: [{'missing_exception_name'=>values[a]&.expressions}])
        else
          key=field=='args' ? 'missing_arguments' : 'missing_receiver'
          variants=values[a].expressions.filter_map{|expression|expression[key]}.map do |data|
            CellFact.new(**data.transform_keys(&:to_sym).merge(types:TypeSet.new(data[:types].to_s.split('|'))))
          end
          raise Unsupported,"native missing #{field} needs complete exception field facts" if variants.empty? || variants.length!=values[a].expressions.length
          values[a]=variants.reduce{|left,right|left.join(right)}
        end
        prior=TypeSet.new(Array(ins['native_missing_field_types']))
        ins['native_missing_field_types']=prior.union(values[a].types).atoms.map(&:to_s)
        facts[a]=[values[a].types,"missing-exception-#{field}:#{ins['pc']}"]
        return true
      elsif sealed_exception_message_site?(record,ins,facts[a]&.first)
        values[a]=CellFact.new(types: TypeSet.new([:string]),expressions: [{'exception_message'=>values[a]&.expressions}]);facts[a]=[values[a].types,"exception-message:#{ins['pc']}"]
        return true
      end
      if %w[GETUPVAR SETUPVAR].include?(ins['op'])
        binding=capture_binding(record,ins);key=capture_lexical_key(record,binding)
        unless cells.key?(key)
          raise Unsupported,"IREP #{record['id']} PC #{ins['pc']}: missing lexical Cell input" if capture_collection?
          cells[key]=capture_emission_input(key)
        end
        if ins['op']=='GETUPVAR'
          value=cells.fetch(key);facts[a]=[value.types,"capture-read:#{record['id']}:#{ins['pc']}"];values[a]=value
          @capture_reads ||= Hash.new{|h,id|h[id]={}}
          @capture_reads[record['id']] ||= {}
          existing=@capture_reads[record['id']][ins['pc']]
          @capture_reads[record['id']][ins['pc']]=existing ? existing.join(value) : value
          if @capture_slots[record['id']].include?(a)
            cells[capture_local_key(record,a)]=value
            capture_record_write(domain,capture_local_key(record,a),record,ins,value)
          end
        else
          cells[key]=values.fetch(a){capture_fact_from_types(facts.fetch(a).first,record,ins)}
          capture_record_write(domain,key,record,ins,cells.fetch(key))
        end
        return true
      end
      # Resolve the Value at this program point: aliases retain their own
      # facts even after the source ivar/Cell has been rebound.
      if saved_closure_profile? && capture_analysis_context
        helper=ins['op']=='SSENDB' && @methods.key?("App##{symbol(record,b)}")
        if helper || (%w[SEND SEND0 SENDB].include?(ins['op']) && symbol(record,b)=='call')
          receiver=helper ? call_block_register(ins) : a
          types=facts[receiver]&.first
          if types && types.atoms.all?{|kind|saved_proc_kind?(kind) || (helper && kind==:nil)}
            ids=types.atoms.flat_map{|kind|kind==:nil ? [nil] : saved_object_ids(kind)}.uniq
            @proc_receiver_candidates ||= {}
            key=[capture_context_key(capture_analysis_context),record['id'],ins['pc']]
            @proc_receiver_candidates[key]=((@proc_receiver_candidates[key] || [])+ids).uniq
          end
        end
      end
      context=capture_analysis_context && capture_callee_context(record,ins,capture_analysis_context)
      candidates=(!capture_collection? && @capture_producer_summaries) ? capture_summary_candidates(record,ins) : []
      return false unless context || !candidates.empty?
      arguments=if ins['app_iteration']
        app_iteration_arguments(record,ins,facts,values)
      elsif ins['op']=='BLKCALL'
        (1..ins['args'][1]).to_h{|index|[index,values.fetch(a+index){capture_fact_from_types(facts.fetch(a+index).first,record,ins)}]}
      else
        argc=%w[SEND0 SSEND0].include?(ins['op']) ? 0 : (ins['args'][2] || 0)
        raise Unsupported,"IREP #{record['id']} PC #{ins['pc']}: packed call lacks proved finite shape" if argc==15
        (1..(ins['proc_call_channels'] ? proc_argc(ins) : argc)).to_h{|index|[index,values.fetch(a+index){capture_fact_from_types(facts.fetch(a+index).first,record,ins)}]}
      end
      arguments[0]=app_capture_receiver_value(record,ins,values) if ins['app_receiver_binding']
      arguments[0]=values.fetch(ins['scalar_method_lookup']['receiver_register'] || 0) if ins['scalar_method_lookup']
      arguments=capture_curry_forward_arguments(record,ins,arguments,values)
      raw_arguments=arguments
      if capture_collection?
        variants=capture_call_transfers(record,ins,cells,raw_arguments,capture_analysis_context,facts.select{|register,_|register<0})
        unless variants
          arguments=bind_capture_arguments(record,ins,raw_arguments)
          analysis=capture_analyze_context(context,cells,arguments,saved_closure_profile? ? facts.select{|register,_|register<0} : nil)
          variants=capture_analysis_variants(analysis,cells,arguments,record,ins)
        end
        @capture_current_call_results[[@capture_solver_source,ins['pc']]]=variants
      else
        variants=control_payload_variants(record,ins,phase: phase).map do |variant|
          payload=variant.fetch(:payload)
          arguments=capture_payload_arguments(record,ins,raw_arguments,payload)
          rebound=payload.fetch('capture_cells').select{|binding,_|cells.key?(binding) || (saved_closure_profile? && binding.first==:scope)}.to_h{|binding,value|[binding,capture_instantiate_fact(value,cells,arguments,argument_owner: payload['capture_argument_owner'])]}
          variant.merge(payload: payload.merge('capture_cells'=>cells.merge(rebound),
            'capture_value'=>capture_instantiate_fact(payload.fetch('capture_value'),cells,arguments,argument_owner: payload['capture_argument_owner'])))
        end
      end
      normal=variants.select{|variant|variant[:kind]=='NORMAL'}
      unless normal.empty?
        value=normal.map{|variant|variant[:payload].fetch('capture_value')}.reduce{|l,r|l.join(r)}
        facts[a]=[value.types,"capture-call-result:#{record['id']}:#{ins['pc']}"];values[a]=value
        capture_apply_variants(domain,normal) unless last
      end
      true
    end

    # Arithmetic provenance is a finite dependency set, not an unfolded
    # execution tree. Keep reference/entry leaves and static operation sites.
    def capture_operation_expression(record,ins,left,right,types)
      compact=lambda do |expressions|
        leaves=[];queue=Array(expressions).dup
        until queue.empty?
          node=queue.pop
          if node.is_a?(Array)
            queue.concat(node)
          elsif node.is_a?(Hash) && node['operation']
            leaves << {'operation_dependency'=>node['producer']} if node['producer']
            queue.concat(Array(node['left']));queue.concat(Array(node['right']))
          elsif node
            leaves << node
          end
        end
        leaves.uniq.sort_by{|value|Marshal.dump(value)}
      end
      {'operation'=>ins['op'],'producer'=>[record['id'],ins['pc']],
        'left'=>compact.call(left&.expressions),'right'=>compact.call(right&.expressions),
        'immediate'=>ins['args'][1],'types'=>types.to_s}
    end

    def capture_fact_from_types(types,record,ins,expression: nil)
      points=types.atoms.flat_map{|kind|saved_array_kind?(kind) || saved_hash_kind?(kind) ? saved_object_ids(kind) : []}.uniq
      CellFact.new(types: types,points_to: points,versions: ["#{record['id']}:#{ins['pc']}"],
        expressions: [expression || {'producer'=>[record['id'],ins['pc']],'types'=>types.to_s}])
    end
    def capture_type_after(record,ins,facts,domain,literals)
      return unless capture_enabled?
      a,b,c=ins['args'];op=ins['op'];values=domain.fetch(:capture_values)
      return if %w[GETUPVAR SETUPVAR PROCCURRYLIMIT].include?(op)
      return if @snapshot['native_missing_error_profile'] && op=='RESCUE'
      if (op=='EXCEPT' && (saved_closure_profile? || @snapshot['native_missing_error_profile'])) || ins['native_missing_field_read']
        return
      elsif op=='MOVE'
        values[a]=values.fetch(b){capture_fact_from_types(facts.fetch(b).first,record,ins)}.with_types(facts.fetch(a).first)
      elsif %w[ENTER NOP DEBUG BLOCK BLKPUSH JMP JMPUW JMPIF JMPNOT JMPNIL RETURN RETURN_BLK BREAK RETSELF RETNIL RETTRUE RETFALSE RAISEIF SETIDX].include?(op)
        return
      elsif op=='SETIV'
        slot=-@slots.index(symbol(record,b))-1
        values[slot]=values.fetch(a){capture_fact_from_types(facts.fetch(a).first,record,ins)}
        return
      elsif op=='INSTANCESETIV'
        # Attribute assignment preserves the source register's Ruby value and
        # identity. Its field effect is represented by the shared heap lane.
        return
      elsif (capture_analysis_context && capture_callee_context(record,ins,capture_analysis_context)) ||
          (!capture_collection? && @capture_producer_summaries && !capture_summary_candidates(record,ins).empty?)
        # The call transfer has already instantiated this exact context.
      elsif ins['proc_bound_array_read_types'] && %w[GETIDX GETIDX0].include?(op)
        # The read was bound to the current argument Array in the before lane.
      elsif op=='GETIV' && values[-@slots.index(symbol(record,b))-1]
        source=values.fetch(-@slots.index(symbol(record,b))-1)
        values[a]=source.types==facts.fetch(a).first ? source : capture_fact_from_types(facts.fetch(a).first,record,ins)
      elsif facts[a]
        expression=if op=='STRING'
          {'literal'=>pool(record,b),'type'=>'string'}
        elsif literals.key?(a)
          {'literal'=>literals[a].last,'type'=>literals[a].first.to_s}
        elsif op=='LOADNIL'
          {'literal'=>nil,'type'=>'nil'}
        elsif %w[LOADTRUE LOADFALSE].include?(op)
          {'literal'=>op=='LOADTRUE','type'=>'bool'}
        elsif %w[ARRAY ARRAY2].include?(op)
          registers=op=='ARRAY' ? (a...(a+b)) : (b...(b+c))
          {'array_elements'=>registers.map{|register|values.fetch(register){capture_unknown_fact([record['id'],ins['pc'],register])}.manifest}}
        elsif %w[ADD STRCAT ADDI ADDILV SUB SUBI SUBILV MUL DIV EQ LT LE GT GE].include?(op)
          capture_operation_expression(record,ins,values[a],values[a+1],facts[a].first)
        else
          {'producer'=>[record['id'],ins['pc']],'types'=>facts[a].first.to_s}
        end
        fact=capture_fact_from_types(facts[a].first,record,ins,expression: expression)
        literal=expression.key?('literal') ? [expression['literal']] : []
        values[a]=CellFact.new(types: fact.types,literals: literal,points_to: fact.points_to,versions: fact.versions,expressions: fact.expressions)
      end
      if @capture_slots[record['id']].include?(a) && values[a]
        domain[:cells][capture_local_key(record,a)]=values[a]
        capture_record_write(domain,capture_local_key(record,a),record,ins,values.fetch(a))
      end
    end

    def capture_type_edge(record,last,transfer,facts,domain,payloads,phase)
      return true unless capture_enabled?
      if last['op']=='ENTER' && proc_function?(record['id']) && proc_entry_spec(record)[:optional]>0 && !capture_analysis_context && transfer[:source_outcome]=='NORMAL'
        destinations=proc_entry_destinations(record)
        entries=capture_body_inputs(record['id']).select do |entry|
          context=entry[:context]
          !context[:arity_error] && destinations.fetch(context.fetch(:optional_supplied))==transfer[:destination][0]
        end
        return false if entries.empty?
        arguments=entries.map{|entry|entry[:arguments]}.reduce{|left,right|left.merge(right){|_slot,a,b|a.join(b)}}
        arguments.each do |slot,value|
          next unless slot.is_a?(Integer) && slot>0 && slot<=positional_entry_count(record)
          prior=domain[:capture_values].fetch(slot)
          bound=CellFact.new(types:value.types,literals:value.literals,points_to:value.points_to,versions:value.versions,expressions:prior.expressions)
          facts[slot]=[bound.types,"proc-optional-entry:#{slot}"]
          domain[:capture_values][slot]=bound
          domain[:cells][capture_local_key(record,slot)]=bound if @capture_slots[record['id']].include?(slot)
        end
      end
      changed_by_call=false
      if (capture_analysis_context && capture_callee_context(record,last,capture_analysis_context)) ||
          (!capture_collection? && @capture_producer_summaries && !capture_summary_candidates(record,last).empty?)
        return false if payloads.nil? || payloads.empty?
        payloads=capture_bind_payloads(record,last,domain,payloads) unless capture_collection?
        capture_apply_variants(domain,payloads.map{|payload|{payload: payload}})
        changed_by_call=true
      end
      value=capture_event_value(record,last,domain,transfer.fetch(:source_outcome),payloads)
      domain[:capture_pending]=value if transfer.fetch(:carry).fetch('value')=='replace'
      domain[:capture_exception]=value if (saved_closure_profile? || @snapshot['native_missing_error_profile']) && transfer.fetch(:source_outcome)=='RAISE'
      domain[:capture_pending]=nil if transfer[:consume] || (transfer[:resume] && transfer.fetch(:outcome).normal?)
      general_capture_route(record,last,transfer,domain,value) if general_control?(record)
      @capture_slots[record['id']].each do |slot|
        value=domain[:cells][capture_local_key(record,slot)]
        if value && changed_by_call
          facts[slot]=[value.types,"capture-edge:#{record['id']}:#{last['pc']}:#{slot}"]
          domain[:capture_values][slot]=value
        end
      end
      true
    end
    def capture_truth_refine(last,truth,facts,domain)
      return unless !truth.nil? && %w[JMPIF JMPNOT].include?(last['op'])
      register=last['args'].first;types=facts.fetch(register).first
      narrowed=types.refine(:truthy,truth)
      return false if narrowed.atoms.empty?
      value=capture_enabled? && domain.fetch(:capture_values)[register]
      if value && !value.literals.empty? && value.expressions.all?{|expression|expression.key?('literal')}
        return false unless value.literals.any?{|literal|(literal!=nil && literal!=false)==truth}
      end
      identity=facts.fetch(register).last
      facts.each{|r,(value_type,id)|facts[r]=[value_type.refine(:truthy,truth),id] if id==identity}
      true
    end
    def capture_type_refine(record,before,facts,domain)
      return unless capture_enabled?
      facts.each do |register,(types,_identity)|
        next unless before[register] && before[register].first!=types
        value=domain.fetch(:capture_values)[register]
        next unless value
        domain[:capture_values][register]=value.with_types(types)
        domain.fetch(:cells).each do |binding,cell|
          next unless cell.expressions==value.expressions && !cell.expressions.empty?
          narrowed=TypeSet.new(cell.types.atoms & types.atoms)
          domain[:cells][binding]=cell.with_types(narrowed) unless narrowed.atoms.empty?
        end
      end
    end
    def capture_exit_state(record,last,source,state,exit,phase)
      return state unless capture_enabled?
      domain=capture_type_snapshot(state)
      if (capture_analysis_context && capture_callee_context(record,last,capture_analysis_context)) ||
          (!capture_collection? && @capture_producer_summaries && !capture_summary_candidates(record,last).empty?)
        @capture_solver_source=source
        payloads=selected_control_payloads(record,last,exit.fetch(:source_outcome),target: exit[:source_target],phase: phase)
        return nil if payloads.equal?(UNCOMPUTED_SUMMARY) || payloads.empty?
        payloads=capture_bind_payloads(record,last,domain,payloads) unless capture_collection?
        capture_apply_variants(domain,payloads.map{|payload|{payload: payload}})
      end
      payloads ||= []
      domain[:capture_result]=capture_event_value(record,last,domain,exit.fetch(:source_outcome),payloads)
      state.merge(domain)
    end
    def capture_event_value(record,last,domain,selector,payloads)
      if selector=='RAISE' && last['op']=='SSEND' && symbol(record,last['args'][1])=='raise' && last['args'][2]==1 && !@methods.key?('App#raise')
        verify_kernel_raise!(record['id'],last['pc'])
        return CellFact.new(types:TypeSet.new([:runtime_error]),expressions:[{'exception'=>'RuntimeError','producer'=>[record['id'],last['pc']]}])
      end
      return CellFact.new(types: TypeSet.new([:local_jump_error]),expressions: [{'exception'=>'LocalJumpError'}]) if selector=='RAISE' && %w[RETURN_BLK BREAK].include?(last['op']) && (proc_function?(record['id']) || literal_proc_return?(record))
      return CellFact.new(types: TypeSet.new([:argument_error]),expressions: [{'exception'=>'ArgumentError'}]) if selector=='RAISE' && last['op']=='ENTER' && proc_function?(record['id'])
      if last['op']=='RAISEIF'
        return domain[:capture_pending] || CellFact.new(types: TypeSet.new([:nil]),expressions: [{'literal'=>nil,'type'=>'nil'}])
      end
      values=Array(payloads).filter_map{|payload|payload['capture_value']}
      return values.reduce{|l,r|l.join(r)} unless values.empty?
      if %w[RETURN RETURN_BLK BREAK].include?(last['op'])
        return domain[:capture_values].fetch(last['args'][0]){capture_unknown_fact([record['id'],last['pc']])}
      end
      return CellFact.new(types: TypeSet.new([:bool]),literals:[last['op']=='RETTRUE'],expressions:[{'literal'=>last['op']=='RETTRUE','type'=>'bool'}]) if %w[RETTRUE RETFALSE].include?(last['op'])
      return CellFact.new(types: TypeSet.new([:nil]),expressions: [{'literal'=>nil,'type'=>'nil'}]) if last['op']=='RETNIL'
      return CellFact.new(types: TypeSet.new([:self]),expressions: [{'argument'=>[record['id'],0]}]) if last['op']=='RETSELF'
      domain[:capture_pending]
    end
    def capture_collected_reads(record)
      capture_enabled? ? (@capture_reads&.fetch(record['id'],{}) || {}) : nil
    end

    def capture_apply_variants(domain,variants)
      cells=variants.map{|variant|variant.fetch(:payload).fetch('capture_cells')}
      domain[:cells]=cells.reduce{|l,r|capture_type_join({cells:l},{cells:r}).fetch(:cells)}.dup
      previous=domain.fetch(:capture_writes,[[]])
      suffixes=variants.flat_map{|variant|variant.fetch(:payload).fetch('capture_writes',[[]])}
      domain[:capture_writes]=previous.product(suffixes).map{|before,after|capture_finite_write_path(before+after)}.uniq
    end
    def capture_analysis_variants(analysis,incoming,arguments,record,ins)
      analysis.fetch(:exit_values).map do |exit|
        outcome=exit.fetch(:outcome)
        producer=@ireps.fetch(exit.fetch(:producer_irep))
        heap_component=nil
        if @capture_finalizing_context && analysis[:phase]==:finalized
          phase_key=[producer['id'],capture_context_key(@capture_finalizing_context)]
          heap_component=@capture_phase_heaps&.dig(phase_key,[exit.fetch(:source),outcome.key])
          raise Unsupported,"IREP #{producer['id']} PC #{exit[:pc]}: finalized outcome Cell/heap component unavailable" unless heap_component
        end
        cells=(heap_component ? heap_component.fetch(:cells) : outcome.state.fetch(:cells)).select{|binding,_|incoming.key?(binding) || (saved_closure_profile? && binding.first==:scope)}.to_h do |binding,value|
          [binding,capture_instantiate_fact(value,incoming,arguments,argument_owner: producer['id'])]
        end
        values=outcome.state.fetch(:capture_values)
        terminal=instructions(producer).find{|i|i['pc']==exit.fetch(:pc)}
        value=if outcome.state[:capture_result]
          outcome.state[:capture_result]
        elsif %w[RETURN RETURN_BLK BREAK].include?(terminal['op'])
          values.fetch(terminal['args'][0]){capture_unknown_fact([producer['id'],terminal['pc']])}
        elsif terminal['op']=='RETSELF'
          CellFact.new(types: TypeSet.new([:self]),expressions: [{'argument'=>[producer['id'],0]}])
        elsif %w[RETTRUE RETFALSE].include?(terminal['op'])
          CellFact.new(types:TypeSet.new([:bool]),literals:[terminal['op']=='RETTRUE'],expressions:[{'literal'=>terminal['op']=='RETTRUE','type'=>'bool'}])
        elsif terminal['op']=='RETNIL'
          CellFact.new(types: TypeSet.new([:nil]),expressions: [{'literal'=>nil,'type'=>'nil'}])
        else
          capture_unknown_fact(['pending-value',producer['id'],terminal['pc']])
        end
        value=capture_heap_fact(value,heap_component.fetch(:capture_heap_values)) if heap_component
        value=capture_instantiate_fact(value,incoming,arguments,argument_owner: producer['id']) unless terminal['op']=='RETSELF'
        field=%w[BREAK_TO RETURN_TO].include?(outcome.kind) ? 'value_type' : 'return_type'
        payload={'capture_context_key'=>analysis[:capture_context_key],'capture_cells'=>cells,'capture_value'=>value,field=>value.types.to_s,
          'capture_argument_owner'=>producer['id'],'capture_writes'=>outcome.state.fetch(:capture_writes,[[]]),
          'ivar_facts'=>outcome.state[:facts].select{|index,_|index<0 && index>=-@slots.length}.to_h{|index,fact|[@slots[-index-1],fact.first.to_s]},
          'source_producers'=>[{'irep_id'=>producer['id'],'pc'=>terminal['pc']}],
          'provenances'=>outcome.kind=='RAISE' ? exit.fetch(:control_outcome).state.fetch(:origins).to_a.sort : []}
        target=outcome.kind=='BREAK_TO' && !outcome.target&.[](:native_site) ? nil : outcome.target
        {kind: outcome.kind,target: target,payload: payload}
      end
    end
    # Substitute one level of this producer's formal references with the
    # caller's current values. Never recursively re-substitute caller-owned
    # expressions: their ENTRY is relative to a different invocation boundary.
    def capture_instantiate_fact(fact,cells,arguments,argument_owner: nil)
      substitute=nil
      substitute=lambda do |expression|
        if expression.is_a?(Array)
          expression.flat_map{|child|result=substitute.call(child); result.is_a?(Array) ? result : [result]}
        elsif expression.is_a?(Hash)
          if expression.key?('entry_cell')
            cells.fetch(expression.fetch('entry_cell')){raise Unsupported,"capture transformer missing ENTRY binding #{expression['entry_cell'].inspect}; available #{cells.keys.inspect}"}
          elsif expression['argument'] && expression['argument'].first==argument_owner
            arguments.fetch(expression['argument'].last){expression['argument'].last==0 ? CellFact.new(types: TypeSet.new([:self]),expressions: [expression]) : (raise Unsupported,'capture transformer missing formal argument')}
          else
            expression.to_h{|name,value|[name,%w[left right].include?(name) ? substitute.call(value) : value]}
          end
        else expression end
      end
      alternatives=fact.expressions.map do |expression|
        value=substitute.call(expression)
        if value.is_a?(CellFact)
          # An unallocated ENTRY contributes no value alternative.
          next value if value.types.atoms.empty?
          next value if expression['argument'] && expression['argument'].last==0 && fact.types.atoms==[:self]
          expand=lambda do |types|
            types.atoms.flat_map do |kind|
              if saved_array_kind?(kind) || saved_hash_kind?(kind)
                family=saved_array_kind?(kind) ? 'array' : 'hash'
                saved_object_ids(kind).map{|id|"saved_#{family}_#{id}".to_sym}
              else
                [kind]
              end
            end
          end
          narrowed=TypeSet.new(expand.call(value.types) & expand.call(fact.types))
          next value.with_types(narrowed) unless narrowed.atoms.empty?
          raise Unsupported,"capture transformer substitution violates refined input type: #{expression.inspect}; input=#{value.manifest.inspect}; expected=#{fact.manifest.inspect}"
        end
        rewrite=nil
        rewrite=lambda do |node|
          case node
          when CellFact then node.expressions
          when Array then node.flat_map{|part|result=rewrite.call(part);result.is_a?(Array) ? result : [result]}
          when Hash then node.to_h{|name,part|[name,%w[left right].include?(name) ? rewrite.call(part) : part]}
          else node end
        end
        # Preserve the computed domain type and provenance of the operation,
        # while retaining substituted dependencies rather than flattening them.
        CellFact.new(types: fact.types,literals: expression==value ? fact.literals : [],
          points_to: fact.points_to,versions: fact.versions,expressions: [rewrite.call(value)])
      end
      alternatives.empty? ? fact : alternatives.reduce{|l,r|l.join(r)}
    end
    def capture_call_arguments(record,ins,domain,bind: true)
      a=ins.fetch('args').first;values=domain.fetch(:capture_values)
      argc=ins['op']=='BLKCALL' ? ins['args'][1] : (%w[SEND0 SSEND0].include?(ins['op']) ? 0 : ins['args'][2])
      arguments=(1..(ins['proc_call_channels'] ? proc_argc(ins) : argc)).to_h{|index|[index,values.fetch(a+index){raise Unsupported,"IREP #{record['id']} PC #{ins['pc']}: capture call argument uncomputed"}]}
      arguments[0]=app_capture_receiver_value(record,ins,values) if ins['app_receiver_binding']
      arguments[0]=values.fetch(ins['scalar_method_lookup']['receiver_register'] || 0) if ins['scalar_method_lookup']
      arguments=capture_curry_forward_arguments(record,ins,arguments,values)
      bind ? bind_capture_arguments(record,ins,arguments) : arguments
    end
    def capture_bind_payloads(record,ins,domain,payloads)
      current=domain.fetch(:cells);raw_arguments=capture_call_arguments(record,ins,domain,bind:false)
      payloads.map do |payload|
        raise Unsupported,'finalized Cell transformer component missing' unless payload.key?('capture_cells')
        owner=payload.fetch('capture_argument_owner')
        arguments=capture_payload_arguments(record,ins,raw_arguments,payload)
        rebound=payload.fetch('capture_cells').select{|binding,_|current.key?(binding)}.to_h do |binding,value|
          [binding,capture_instantiate_fact(value,current,arguments,argument_owner: owner)]
        end
        payload.merge('capture_cells'=>current.merge(rebound),
          'capture_value'=>capture_instantiate_fact(payload.fetch('capture_value'),current,arguments,argument_owner: owner))
      end
    end
    # The final cell map carries values. Effect paths carry write-site presence
    # and last-occurrence order, so repeated loop visits need no history copies.
    def capture_finite_write_path(path)
      seen={}
      path.reverse_each.filter_map do |write|
        key=write.values_at('binding','irep_id','pc')
        next if seen[key]
        seen[key]=true
        write
      end.reverse
    end
    def capture_record_write(domain,binding,record,ins,fact)
      stored=CellFact.new(types: fact.types,literals: fact.literals,points_to: fact.points_to,
        versions: fact.versions|["cell-write:#{record['id']}:#{ins['pc']}"],expressions: fact.expressions)
      domain.fetch(:cells)[binding]=stored
      write={'binding'=>binding,'irep_id'=>record['id'],'pc'=>ins['pc'],'value_sources'=>fact.expressions,
        'types'=>fact.types.to_s,'cardinality'=>'current-scope-formal-one'}
      domain[:capture_writes]=domain.fetch(:capture_writes,[[]]).map{|path|capture_finite_write_path(path+[write])}
    end
    def capture_effect_manifest(key,selected)
      {'version'=>CAPTURE_TRANSFORMER_VERSION,'context_key'=>key,
        'alternatives'=>selected.map do |variant|
          state=variant.fetch(:payload)
          {'ordered_writes'=>state.fetch('capture_writes'),'cells'=>state.fetch('capture_cells').map do |binding,value|
            paths=state.fetch('capture_writes')
            written=paths.map{|path|path.select{|write|write.fetch('binding')==binding}}
            certainty=written.all?{|writes|!writes.empty?} ? 'must' : 'may'
            value.manifest.merge('binding'=>binding,'entry_alternative'=>value.expressions.any?{|expr|expr['entry_cell']==binding},
              'write_certainty'=>written.all?(&:empty?) ? 'none' : certainty,
              'update_strength'=>binding.first==:instance_content ? (written.flatten.any?{|write|write['update_strength']=='weak-site-join'} ? 'weak-site-join' : 'path-sensitive-single-site') : (certainty=='must' ? 'strong-current-scope-formal' : 'path-sensitive-with-entry'),
              'storage_cardinality'=>binding.first==:instance_content ? (app_allocation_many?(binding[1]) ? 'abstract-site-many' : 'abstract-site-one') : 'one-per-formal-instantiation')
          end}
        end}
    end
    def capture_entry_target(kind,entry)
      if kind=='RETURN_TO' || (kind=='BREAK_TO' && entry['version']=='native-acceptance-break-v1')
        entry.fetch('target_binding').transform_keys(&:to_sym)
      end
    end
    def attach_capture_summary!(summary,key,variants)
      summary['exits'].each do |kind,payload|
        entries=kind=='RETURN_TO' ? payload.fetch('targets') : [payload]
        entries.each do |entry|
          target=capture_entry_target(kind,entry)
          selected=variants.select{|variant|variant[:kind]==kind && variant[:target]==target}
          raise Unsupported,"#{key.inspect}: missing finalized #{kind} Cell outcome" if selected.empty?
          entry['capture_effects']=capture_effect_manifest(key,selected)
        end
      end
    end
    def capture_emission_input(binding)
      facts=@capture_context_inputs&.values&.filter_map{|entry|entry[:cells][binding]} || []
      facts.reduce{|l,r|l.join(r)} || capture_unknown_fact(['missing-final-input',binding])
    end

    def capture_global_fixedpoint(context,cells,arguments)
      previous_iteration=@global_type_iteration
      previous_tracking=@global_tracking_active
      rounds=0;limit=[@ireps.length*4,16].max
      @global_type_dynamic_effect_seen=false
      @global_type_iteration=true
      @global_tracking_active=true
      loop do
        @capture_context_inputs={};@capture_context_analyses={};@capture_reads={};@global_type_writes=[]
        @capture_routing_catalogs={};@capture_routing_visiting=Set.new;@capture_proc_receiver_candidates={}
        @capture_phase_types={};@capture_phase_heaps={};@capture_final_analyses={}
        @capture_producer_summaries=nil;@capture_producer_ir=nil;@capture_producer_transforms=nil
        @method_summaries={};@method_ir={};@method_calls={};@type_return_types={}
        @capture_global_types_changed=false
        @global_type_invalidations=[]
        @global_type_reached_names=Set.new
        capture_analyze_context(context,cells,arguments)
        break unless @capture_global_types_changed
        rounds+=1
        raise Unsupported,"IREP #{context.fetch(:irep)} PC 0: global type worklist limit #{limit} exceeded" if rounds>limit
      end
      @capture_global_fixpoint={'updates'=>rounds,'limit'=>limit,'contexts'=>@capture_context_analyses.length,
        'types'=>@global_type_facts.transform_values(&:to_s),
        'writes'=>(@global_type_writes || []).uniq.sort_by{|w|[w['name'],w['irep'],w['pc']]},'invalidations'=>(@global_type_invalidations || []).uniq,'dynamic_effect_seen'=>!!@global_type_dynamic_effect_seen}
    ensure
      @global_type_iteration=previous_iteration
      @global_tracking_active=previous_tracking
    end
    def collect_capture_contexts!
      context={irep: @methods.fetch('App#call'),literal: nil,site: [:root],scope: [:root]}
      arguments={1=>CellFact.new(types: TypeSet.new([:env_hash]),expressions: [{'argument'=>[:root,1]}])}
      arguments[0]=CellFact.new(types:TypeSet.new([:instance]),points_to:[@app['id']],expressions:[{'root_self'=>@app['id']}]) if @app_instance_profile
      capture_global_fixedpoint(context,{},arguments)
    end
    def untracked_global_effect?(record,ins,analysis)
      op=ins['op']
      return false unless %w[SEND SEND0 SENDB SSEND SSEND0 SSENDB].include?(op)
      return false if request_proc_constructor?(record,ins)
      child=capture_callee_context(record,ins,capture_analysis_context)
      return false if child && @capture_context_analyses.key?(capture_context_key(child))
      if ins['core_operation']
        metadata=CoreOperations::CATALOG[ins['core_operation']]
        return false if metadata && metadata[4].empty?
      end
      argc=%w[SEND0 SSEND0].include?(op) ? 0 : ins['args'][2]
      receiver=op.start_with?('SSEND') ? analysis[:facts].dig(ins['pc'],0)&.first : analysis[:facts].dig(ins['pc'],ins['args'][0])&.first
      contract=receiver && Components.resolve_core(receiver,symbol(record,ins['args'][1]),argc || 0)
      contract && Array(contract.dig(:effects,:callbacks)).empty? ? false : true
    end
    def untracked_global_block_effect?(record,ins)
      child_id=record.fetch('children').fetch(ins['args'][1])
      child=@ireps.fetch(child_id)
      writes=child.fetch('instructions').any?{|candidate|%w[GETGV SETGV].include?(candidate['op'])}
      analyzed=(@capture_context_analyses || {}).keys.any?{|key|key.first==child_id}
      writes && !analyzed
    end
    def capture_record_global_facts!(record,analysis)
      reached=instructions(record).select{|ins|analysis[:facts].key?(ins['pc'])}
      reached.each{|ins|@global_type_reached_names << symbol(record,ins['args'][1]) if %w[GETGV SETGV].include?(ins['op'])}
      invalidators=reached.filter_map do |ins|
        reason=if untracked_global_effect?(record,ins,analysis) then 'untracked-call'
          elsif %w[MODULE DEF TDEF SDEF ALIAS UNDEF EVAL].include?(ins['op']) then 'definition'
          elsif ins['op']=='BLOCK' && untracked_global_block_effect?(record,ins) then 'untracked-block'
          end
        {'irep'=>record['id'],'pc'=>ins['pc'],'op'=>ins['op'],'selector'=>(symbol(record,ins['args'][1]) if %w[SEND SEND0 SENDB SSEND SSEND0 SSENDB].include?(ins['op'])),'reason'=>reason} if reason
      end
      @global_type_invalidations.concat(invalidators)
      unless invalidators.empty?
        @global_type_dynamic_effect_seen=true
        @global_type_reached_names.each do |name|
          unless @global_type_facts[name]&.atoms==[:unknown]
            @global_type_facts[name]=TypeSet.new([:unknown]);@capture_global_types_changed=true
          end
        end
      end
      reached.each do |ins|
        next unless ins['op']=='GETGV'
        name=symbol(record,ins['args'][1])
        inferred=@global_type_dynamic_effect_seen ? TypeSet.new([:unknown]) : TypeSet.new([:nil])
        old=@global_type_facts[name]
        if !old || (@global_type_dynamic_effect_seen && old.atoms!=[:unknown])
          @global_type_facts[name]=inferred;@capture_global_types_changed=true
        end
      end
      reached.each do |ins|
        next unless ins['op']=='SETGV'
        name=symbol(record,ins['args'][1]);fact=analysis[:facts][ins['pc']][ins['args'][0]]
        value=fact ? global_value_types(fact[0]) : TypeSet.new([:unknown])
        old=@global_type_facts[name] || TypeSet.new([@global_type_dynamic_effect_seen ? :unknown : :nil])
        joined=@global_type_dynamic_effect_seen ? TypeSet.new([:unknown]) : old.union(value)
        if old!=joined
          @global_type_facts[name]=joined;@capture_global_types_changed=true
        end
        @global_type_writes ||= []
        @global_type_writes << {'name'=>name,'type'=>value.to_s,'irep'=>record['id'],'pc'=>ins['pc'],
          'context'=>capture_context_key(@capture_collection_context)}
      end
    end
    def capture_analyze_context(context,cells,arguments,ivars=nil)
      previous=[@capture_collection_context,@capture_routing_only,@capture_input_cells,@capture_input_arguments,@capture_current_call_results,@capture_solver_source,@capture_input_ivars]
      key=capture_context_key(context);record=@ireps.fetch(context.fetch(:irep))
      previous_entry=@capture_context_inputs[key]
      joined=previous_entry ? capture_type_join({cells:previous_entry[:cells],capture_values:previous_entry[:arguments]}, {cells:cells,capture_values:arguments}) : {cells:cells,capture_values:arguments}
      ivar_inputs=previous_entry && previous_entry[:ivars] ? join_register_facts(previous_entry[:ivars],ivars || {},0) : ivars
      @capture_context_inputs[key]={cells: joined.fetch(:cells).dup,arguments: joined.fetch(:capture_values).dup,context: context,ivars: ivar_inputs}
      @capture_collection_context=context;@capture_routing_only=false;@capture_input_cells=cells
      @capture_input_arguments=arguments;@capture_current_call_results={};@capture_input_ivars=ivars
      graph_blocks=blocks_for(record,split_returns:true,phase: :provisional)
      argument_count=arguments.keys.grep(Integer).select{|slot|slot>0}.max.to_i
      argument_types=(1..argument_count).map{|slot|arguments[slot]&.types || TypeSet.new([:unknown])}
      analysis=analyze_union(record,graph_blocks,param_types: argument_types,
        force:true,allow_cyclic:true,include_ensure:true,phase: :provisional)
      analysis.fetch(:exit_values).each{|exit|exit[:producer_irep]=record['id']}
      analysis[:capture_context_key]=key
      capture_record_global_facts!(record,analysis)
      @capture_context_analyses[key]=analysis
      analysis
    ensure
      @capture_collection_context,@capture_routing_only,@capture_input_cells,@capture_input_arguments,@capture_current_call_results,@capture_solver_source,@capture_input_ivars=previous
    end
    def capture_scope_entry_wat(record)
      slots=@capture_slots[record['id']].to_a.sort
      parent=if @block_function_ids.include?(record['id'])
        profile=@block_profiles.find{|p|p['block_irep']==record['id']}
        "(call $capture_closure_env (local.get $block) (i32.const #{profile.fetch('caller_irep')}))"
      else
        '(i64.const 0)'
      end
      ["(local.set $capture_env (call $capture_new_env #{parent} (i32.const #{record['id']}) (i32.const #{slots.length})))",
        *slots.each_with_index.map{|slot,index|"(call $capture_init_slot (local.get $capture_env) (i32.const #{index}) (i32.const #{slot}))"}].join("\n        ")
    end
    def closure_capture_binding_wat(record,profile)
      "(call $capture_bind_closure (local.get $tmp) (local.get $capture_env) (i32.const #{record['id']}))"
    end
    def emit_control_exit(record,status,value,target)
      exit=exit_without_capture(record,status,value,target)
      return exit unless capture_runtime_enabled?
      # Evaluate the outgoing value while this scope is open, then close it.
      # Retirement of control tokens remains owned by the existing exit path.
      "(local.set $value #{value}) (call $capture_close_env (local.get $capture_env)) #{exit_without_capture(record,status,'(local.get $value)',target)}"
    end
    def emit_direct_result_exit(record,status,value,target)
      return direct_exit_without_capture(record,status,value,target) unless capture_runtime_enabled?
      emit_control_exit(record,status,value,target)
    end

    def capture_runtime_wat
      ModuleIR::CellCaptureRuntime.runtime_fields














































































































    end
  end
end
