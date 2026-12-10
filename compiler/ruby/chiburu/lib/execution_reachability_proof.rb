# frozen_string_literal: true
require 'digest'
require 'json'
require 'set'
require_relative 'generic_reachability'
require_relative 'opcodes'

module ChiburuPrototype
  # Versioned diagnostic proof for execution-body retention. It does not
  # replace the sealed GenericReachability contract or feed compiler pruning.
  # The result is deliberately conservative and carries explicit blockers.
  class ExecutionReachabilityProof
    VERSION = 'execution-reachability-v1'
    TERMINATORS = %w[RETURN RETSELF RETNIL RETTRUE RETFALSE RETURN_BLK BREAK STOP].freeze
    BRANCHES = %w[JMP JMPIF JMPNOT JMPNIL JMPUW].freeze
    UNKNOWN = Object.new.freeze

    def initialize(snapshot, supported_opcodes: nil)
      @snapshot = JSON.parse(JSON.generate(snapshot))
      @records = @snapshot.fetch('ireps').to_h { |record| [record.fetch('id'), record] }
      @core_methods = @snapshot.fetch('core_methods', {})
      @app_methods = @snapshot.fetch('methods', {})
      # Application definitions shadow core definitions for lookup, while
      # retention must root both bodies: native aliases and fixed bindings can
      # still refer to the original core IREP after an override is installed.
      @all_method_maps = [@core_methods, @app_methods]
      @methods = @core_methods.merge(@app_methods)
      @by_name = @methods.group_by { |selector, _| selector.split('#', 2).last }
      @supported = (supported_opcodes || Chiburu::OPCODES.map(&:first)).to_set
    end

    def analyze(max_steps: 250_000, deadline_seconds: 30)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      entry = resolve_entry
      return fallback('entry method cannot be resolved', started) unless entry
      roots = [entry]
      @snapshot.fetch('objects').each do |object|
        roots << object['irep'] if object['kind']=='Closure' && object['irep'].is_a?(Integer)
        descriptor = object['method_value']
        roots << descriptor['irep'] if descriptor.is_a?(Hash) && descriptor['irep'].is_a?(Integer) && descriptor['irep'] >= 0
      end
      roots.uniq!
      source = @snapshot['source_loader'] || {}
      source_roots = (source['source_roots'] || {}).transform_values(&:to_i)
      autoloads = Array(source['autoloads']).group_by { |row| row['name'] }
      queue = roots.dup
      reached = Set.new
      visited_sites = 0
      mutable_sites = []
      unknown_sites = []
      dynamic_names = []
      child_edges = Hash.new { |hash, key| hash[key] = [] }
      while (id = queue.shift)
        return fallback('analysis step budget exceeded', started, roots, reached, visited_sites) if visited_sites >= max_steps
        return fallback('analysis wall-clock budget exceeded', started, roots, reached, visited_sites) if Process.clock_gettime(Process::CLOCK_MONOTONIC) - started > deadline_seconds
        next if reached.include?(id)
        record = @records[id]
        return fallback("missing IREP #{id}", started, roots, reached, visited_sites) unless record
        reached << id
        flow = cfg_sites(record)
        flow[:pc_indices].each do |index|
          visited_sites += 1
          ins = record.fetch('instructions').fetch(index)
          op = ins.fetch('op')
          unless @supported.include?(op)
            unknown_sites << site(record, ins, 'unknown opcode')
            next
          end
          if GenericReachability::MUTABLE_WORLD.include?(op)
            mutable_sites << site(record, ins, 'reachable mutable definition')
          end
          args = ins.fetch('args')
          if %w[GETCONST GETMCNST].include?(op)
            constant = record.fetch('symbols')[args[1]]
            Array(autoloads[constant]).each do |descriptor|
              target = source_roots[descriptor['path']]
              queue << target if target
            end
          end
          child_index = case op
                        when 'BLOCK', 'LAMBDA', 'METHOD', 'EXEC' then args[1]
                        when 'TDEF', 'SDEF' then args[2]
                        end
          if child_index
            child = record.fetch('children').fetch(child_index)
            child_edges[id] << { 'pc'=>ins['pc'], 'op'=>op, 'child'=>child }
            # Creation sites for callable bodies are potential execution roots;
            # class/module/exec bodies execute as part of their definition.
            queue << child
          end
          selector = if GenericReachability::SENDS.include?(op)
                       record.fetch('symbols')[args[1]]
                     else
                       GenericReachability::IMPLICIT[op]
                     end
          next unless selector
          if GenericReachability::DYNAMIC_SENDS.include?(selector) || GenericReachability::REFLECTION.include?(selector)
            dynamic_names << site(record, ins, "dynamic/reflection dispatch #{selector}")
            queue.concat(@methods.values.select { |target| target.is_a?(Integer) && target >= 0 })
          else
            (@by_name[selector] || []).each { |_name, target| queue << target if target.is_a?(Integer) && target >= 0 }
          end
          if %w[SEND SEND0 SSEND SSEND0 SENDB SSENDB].include?(op) && selector.to_s.start_with?('__chiburu_defined_')
            query = Array(source['query_sites']).find { |row| row['irep']==id && row['pc']==ins['pc'] }
            if query && query['kind']=='defined_constant'
              Array(autoloads[query['constant']]).each do |descriptor|
                target = source_roots[descriptor['path']]
                queue << target if target
              end
            end
          end
        end
      end
      all_ids = @records.keys
      retained_methods = @methods.select { |_name, id| reached.include?(id) }.keys
      blockers = []
      blockers << 'reachable mutable definition sites require method-world simulation' unless mutable_sites.empty?
      blockers << 'dynamic/reflection sends retain complete method catalog' unless dynamic_names.empty?
      blockers << 'unsupported reached instructions require conservative retention' unless unknown_sites.empty?
      result = {
        'version'=>VERSION, 'sealed_contract_modified'=>false, 'compiler_connected'=>false,
        'roots'=>roots, 'retained_ireps'=>reached.to_a.sort,
        'candidate_removed_ireps'=>all_ids - reached.to_a,
        'retained_methods'=>retained_methods,
        'candidate_removed_methods'=>@methods.keys - retained_methods,
        'mutable_sites'=>mutable_sites, 'dynamic_or_reflection_sites'=>dynamic_names,
        'unknown_sites'=>unknown_sites, 'child_edges'=>child_edges.values.flatten,
        'feasible_site_policy'=>'CFG worklist with constant nil/boolean/integer/symbol propagation; joins widen; exception edges conservatively included',
        'blockers'=>blockers, 'complete'=>blockers.empty?,
        'statistics'=>{'record_count'=>all_ids.length,'retained_count'=>reached.length,
          'candidate_removed_count'=>all_ids.length-reached.length,'site_count'=>visited_sites,
          'elapsed_seconds'=>Process.clock_gettime(Process::CLOCK_MONOTONIC)-started,
          'step_budget'=>max_steps,'wall_clock_budget_seconds'=>deadline_seconds}
      }
      @manifest = result
      result
    rescue StandardError => error
      fallback("analysis refused: #{error.class}: #{error.message} at #{error.backtrace&.first}", started, roots, reached, visited_sites)
    end

    attr_reader :manifest

    # Safe first-stage candidate: retain every dispatchable saved method and
    # every saved callable object, then close over all RITE children. This does
    # not infer receiver types or prune method definitions; it only identifies
    # records outside that conservative executable structure. It is diagnostic
    # until external consumers of IREP ids have been certified.
    def structural_candidate(autoload_policy: 'all_pending', additional_roots: [],
                             runtime_loader_boundary: nil)
      unless %w[all_pending semantic runtime_loader_absent].include?(autoload_policy.to_s)
        raise ArgumentError, "unknown structural autoload policy #{autoload_policy}"
      end
      unless additional_roots.is_a?(Array) && additional_roots.all? { |id| id.is_a?(Integer) && id >= 0 }
        raise ArgumentError, 'additional structural roots must be nonnegative IREP IDs'
      end
      if autoload_policy.to_s == 'runtime_loader_absent' &&
          !valid_runtime_loader_boundary_report?(runtime_loader_boundary)
        return @manifest = {'version'=>VERSION,'complete'=>false,'compiler_connected'=>false,
          'fallback'=>'runtime_loader_absent requires a fresh certified source-loader boundary bound to this snapshot',
          'autoload_policy'=>'runtime_loader_absent','retained_ireps'=>@records.keys.sort,
          'candidate_removed_ireps'=>[],'roots'=>[]}
      end
      validate_structural_catalog!
      source = @snapshot['source_loader'] || {}
      roots = @all_method_maps.flat_map(&:values).select { |id| id.is_a?(Integer) && id >= 0 }
      roots << resolve_entry
      @snapshot.fetch('objects').each do |object|
        roots << object['irep'] if object['kind']=='Closure' && object['irep'].is_a?(Integer) && object['irep'] >= 0
        descriptor = object['method_value']
        roots << descriptor['irep'] if descriptor.is_a?(Hash) && descriptor['irep'].is_a?(Integer) && descriptor['irep'] >= 0
      end
      Array(@snapshot['core_fixed_definitions']&.values).each do |row|
        roots << row['id'] if row.is_a?(Hash) && row['id'].is_a?(Integer) && row['id'] >= 0
      end
      roots.concat(additional_roots)
      source_roots = source['source_roots'] || {}
      source_roots = source_roots.transform_values(&:to_i) if autoload_policy.to_s=='all_pending'
      descriptors = Array(source['autoloads'])
      # The default policy preserves all pending source roots. The opt-in
      # semantic policy first closes the non-autoload execution roots, then
      # adds only statically referenced targets unless dynamic lookup/loading
      # makes every descriptor conservatively possible.
      roots_without_autoloads = roots.compact.uniq
      if autoload_policy.to_s == 'all_pending'
        descriptors.each do |descriptor|
          roots << source_roots[descriptor['path']] if descriptor['path'] && source_roots[descriptor['path']]
        end
      end
      # Query/ENV rows are validated execution metadata, not roots. Their
      # owning executable methods/closures are rooted above; the metadata and
      # IREP 0 catalog remain in the original snapshot regardless of pruning.
      roots = roots.compact.uniq
      retained, child_edges, missing = structural_closure(roots)
      if missing
        @manifest = {'version'=>VERSION,'complete'=>false,'compiler_connected'=>false,
          'fallback'=>"missing referenced record #{missing}",'retained_ireps'=>@records.keys.sort,
          'candidate_removed_ireps'=>[],'roots'=>roots}
        return @manifest
      end
      autoload_ledger = nil
      if autoload_policy.to_s == 'semantic'
        base_retained, base_edges, base_missing = structural_closure(roots_without_autoloads)
        if base_missing
          @manifest = {'version'=>VERSION,'complete'=>false,'compiler_connected'=>false,
            'fallback'=>"missing non-autoload base record #{base_missing}",'retained_ireps'=>@records.keys.sort,
            'candidate_removed_ireps'=>[],'roots'=>roots_without_autoloads}
          return @manifest
        end
        semantic = semantic_autoload_roots(base_retained, descriptors, source_roots, source)
        return @manifest = semantic if semantic['complete'] == false
        semantic_roots = semantic.fetch('retained_target_ireps')
        final_roots = roots_without_autoloads + semantic_roots
        retained, child_edges, missing = structural_closure(final_roots)
        if missing
          @manifest = {'version'=>VERSION,'complete'=>false,'compiler_connected'=>false,
            'fallback'=>"missing semantic autoload target record #{missing}",'retained_ireps'=>@records.keys.sort,
            'candidate_removed_ireps'=>[],'roots'=>final_roots}
          return @manifest
        end
        # A target can itself contain further static references or a dynamic
        # loading barrier. Iterate until no additional target is required.
        cumulative_reasons=Hash.new{|hash,key|hash[key]=[]}
        cumulative_references=Hash.new{|hash,key|hash[key]=[]}
        cumulative_barriers=Array(semantic['dynamic_barriers']).dup
        cumulative_literal_names=Array(semantic['literal_reference_names']).dup
        semantic.fetch('ledger').each do |row|
          if row['retained']
            cumulative_reasons[row['descriptor_key']].concat(Array(row['reasons']))
            cumulative_references[row['descriptor_key']].concat(Array(row['references']))
          end
        end
        loop do
          expansion = semantic_autoload_roots(retained, descriptors, source_roots, source,
            already_retained: semantic_roots.to_set)
          return @manifest = expansion if expansion['complete'] == false
          next_roots = expansion.fetch('retained_target_ireps')
          added = next_roots - semantic_roots
          cumulative_barriers.concat(Array(expansion['dynamic_barriers']))
          cumulative_literal_names.concat(Array(expansion['literal_reference_names']))
          expansion.fetch('ledger').each do |row|
            if row['retained']
              cumulative_reasons[row['descriptor_key']].concat(Array(row['reasons']))
              cumulative_references[row['descriptor_key']].concat(Array(row['references']))
            end
          end
          break if added.empty?
          semantic_roots.concat(added).uniq!
          retained, child_edges, missing = structural_closure(roots_without_autoloads + semantic_roots)
          if missing
            @manifest = {'version'=>VERSION,'complete'=>false,'compiler_connected'=>false,
              'fallback'=>"missing transitive autoload target record #{missing}",'retained_ireps'=>@records.keys.sort,
              'candidate_removed_ireps'=>[],'roots'=>roots_without_autoloads + semantic_roots}
            return @manifest
          end
        end
        semantic['ledger'].each do |row|
          next unless row['target_irep']
          row['retained']=retained.include?(row['target_irep'])
          row['reasons']=cumulative_reasons[row['descriptor_key']].uniq
          row['references']=(Array(row['references'])+cumulative_references[row['descriptor_key']]).uniq
          if !row['retained'] && row['reasons'].empty?
            row['reasons']=['no matching literal or defined? reference in executable closure']
          end
        end
        semantic['ledger'].each do |row|
          next unless row['retained'] && row['reasons'].empty?
          sibling=semantic['ledger'].find{|other|other['target_irep']==row['target_irep'] && other['retained'] && !other['reasons'].empty?}
          row['reasons']=[sibling ? 'shared target IREP retained by another referenced descriptor' :
            'target IREP is already reachable from another structural root']
        end
        semantic['retained_target_ireps']=semantic['ledger'].filter_map{|row|row['target_irep'] if row['retained']}.uniq.sort
        semantic['semantic_roots_added']=semantic_roots.sort
        semantic['dynamic_barriers']=cumulative_barriers.uniq
        semantic['literal_reference_names']=cumulative_literal_names.uniq.sort
        autoload_ledger = semantic.merge('retained_target_ireps'=>semantic['retained_target_ireps'],
          'semantic_roots_added'=>semantic_roots.sort,
          'base_retained_ireps'=>base_retained.to_a.sort,
          'base_child_edges'=>base_edges,
          'fixed_point_retained_ireps'=>retained.to_a.sort)
        roots = roots_without_autoloads + semantic_roots
      elsif autoload_policy.to_s == 'runtime_loader_absent'
        autoload_ledger = runtime_loader_absent_autoload_ledger(
          descriptors, source_roots, retained, runtime_loader_boundary)
        unless autoload_ledger['complete'] == true
          @manifest = {'version'=>VERSION,'complete'=>false,'compiler_connected'=>false,
            'fallback'=>'runtime-loader-absent descriptor ledger was incomplete',
            'autoload_policy'=>'runtime_loader_absent','autoload_root_ledger'=>autoload_ledger,
            'retained_ireps'=>@records.keys.sort,'candidate_removed_ireps'=>[],'roots'=>roots.sort}
          return @manifest
        end
      else
        autoload_ledger = all_pending_autoload_ledger(descriptors, source_roots)
      end
      all = @records.keys.to_set
      removed = all - retained
      @manifest = {
        'version'=>VERSION, 'sealed_contract_modified'=>false, 'compiler_connected'=>false,
        'retention_basis'=>autoload_policy.to_s=='semantic' ?
          'all saved app/core dispatch methods, live closures and method-value bodies, fixed-operation bodies and all IREP children; pending autoload bodies are retained by literal/query references or global dynamic barriers' :
          (autoload_policy.to_s=='runtime_loader_absent' ?
            'all saved app/core dispatch methods, live closures and method-value bodies, explicit additional native/method closure roots, fixed-operation bodies, and all IREP children; pending autoload roots omitted only under the exact certified source-loader boundary' :
            'all saved app/core dispatch methods, live closures and method-value bodies, all registered pending autoload targets, fixed-operation bodies, and all IREP children'),
        'roots'=>roots.sort, 'retained_ireps'=>retained.to_a.sort,
        'candidate_removed_ireps'=>removed.to_a.sort,
        'retained_methods'=>@all_method_maps.flat_map { |map| map.filter_map { |name,id| name if retained.include?(id) } }.uniq.sort,
        'candidate_removed_methods'=>@all_method_maps.flat_map { |map| map.filter_map { |name,id| name unless retained.include?(id) } }.uniq.sort,
        'removed_home_scope_roots'=>@snapshot.fetch('objects').select { |object| object['kind']=='Closure' }.sum do |object|
          %w[return_home break_home].count { |key| object.dig(key, 'scope_irep').is_a?(Integer) }
        end,
        'child_edges'=>child_edges, 'complete'=>true,
        'autoload_policy'=>autoload_policy.to_s,
        'additional_direct_roots'=>additional_roots.uniq.sort,
        'autoload_root_ledger'=>autoload_ledger,
        'runtime_loader_boundary_prerequisite'=>autoload_policy.to_s=='runtime_loader_absent' ? {
          'satisfied'=>true,
          'proof_version'=>runtime_loader_boundary['version'],
          'snapshot_sha256'=>runtime_loader_boundary['snapshot_sha256'],
          'emitted_wat_sha256'=>runtime_loader_boundary['emitted_wat_sha256'],
          'all_direct_root_closure'=>'independently recomputed by this structural candidate; not certified by loader proof'} : nil,
        'limitations'=>['candidate only: not connected to compiler selection',
          'retains every saved method; no semantic method pruning',
          'all child edges retained conservatively; opcode-specific child references are a later refinement',
          'full runtime consumer audit is required before deleting candidate records',
          'autoload target bodies are pruned only when no literal/query reference or dynamic loading barrier is reachable in the retained base']
      }
    end

    private

    def valid_runtime_loader_boundary_report?(report)
      return false unless report.is_a?(Hash) && report.frozen?
      return false unless report['certified_source_loader_boundary'] == true &&
        report['status'] == 'CERTIFIED_NO_RUNTIME_SOURCE_ROOT_LOADER_EDGE' &&
        report['all_direct_root_closure'] == 'EXTERNAL_PREREQUISITE_NOT_PROVED_HERE' &&
        report['selection_authorized'] == false && report['retention_authorized'] == false &&
        report['deletion_authorized'] == false && Array(report['failures']).empty?
      return false unless defined?(NativeRuntimeEdgeAudit) &&
        NativeRuntimeEdgeAudit.stable_digest(@snapshot) == report['snapshot_sha256']
      true
    rescue StandardError
      false
    end

    def runtime_loader_absent_autoload_ledger(descriptors, source_roots, retained, boundary)
      failures = []
      rows = descriptors.map do |descriptor|
        unless descriptor.is_a?(Hash) && %w[owner name feature resolution].all? { |key|
            descriptor[key].is_a?(String) && !descriptor[key].empty?
          }
          failures << 'autoload descriptor has malformed identity fields'
          next
        end
        path = descriptor['path']
        if path.nil?
          failures << 'unresolved autoload descriptor lacks unresolved status' unless descriptor['resolution'] == 'unresolved'
          target = nil
        elsif !path.is_a?(String) || path.empty? || !source_roots.key?(path)
          failures << 'autoload path is absent from canonical source-root metadata'
          target = nil
        else
          target = source_roots[path]
          unless target.is_a?(Integer) && target >= 0 && @records[target] && @records[target]['id'] == target
            failures << 'autoload source-root target is not a canonical IREP'
            target = nil
          end
        end
        is_retained = target && retained.include?(target)
        {'descriptor_key'=>autoload_descriptor_key(descriptor),'owner'=>descriptor['owner'],
          'name'=>descriptor['name'],'feature'=>descriptor['feature'],'path'=>path,
          'resolution'=>descriptor['resolution'],'target_irep'=>target,
          'retained'=>!!is_retained,'root_added'=>false,
          'reasons'=>if is_retained
            ['target IREP remains reachable from an independent structural root; pending autoload root was not added']
          elsif target
            ['pending autoload root omitted under the fresh certified source-loader boundary']
          else
            ['unresolved descriptor has no imported Ruby body']
          end}
      end
      pending_targets = rows.compact.filter_map { |row| row['target_irep'] }.uniq.sort
      unless pending_targets == boundary['pending_autoload_target_ireps']
        failures << 'pending autoload target inventory differs from the certified boundary report'
      end
      {'policy'=>'runtime_loader_absent','complete'=>failures.empty?,
        'ledger'=>rows.compact,'retained_target_ireps'=>rows.compact.filter_map do |row|
          row['target_irep'] if row['retained']
        end.uniq.sort,
        'root_added_target_ireps'=>[],
        'omitted_target_ireps'=>pending_targets - rows.compact.filter_map { |row|
          row['target_irep'] if row['retained']
        }.uniq,
        'boundary_proof_version'=>boundary['version'],
        'boundary_snapshot_sha256'=>boundary['snapshot_sha256'],
        'boundary_wat_sha256'=>boundary['emitted_wat_sha256'],
        'direct_root_closure'=>'computed independently from mappings, callables, fixed roots, additional roots, and nested children',
        'failures'=>failures.uniq}
    rescue StandardError => error
      {'policy'=>'runtime_loader_absent','complete'=>false,'ledger'=>[],
        'retained_target_ireps'=>[],'root_added_target_ireps'=>[],
        'omitted_target_ireps'=>[],'failures'=>["ledger refused: #{error.class}: #{error.message}"]}
    end

    def structural_closure(roots)
      queue=roots.compact.uniq;retained=Set.new;child_edges=[]
      until queue.empty?
        id=queue.shift
        next if retained.include?(id)
        record=@records[id]
        return [retained,child_edges,id] unless record
        retained << id
        record.fetch('instructions',[]).each do |instruction|
          fixed_id=instruction.dig('core_fixed','id')
          next unless fixed_id.is_a?(Integer) && fixed_id>=0
          child_edges << [id,fixed_id,'core_fixed'];queue << fixed_id
        end
        record.fetch('children',[]).each do |child|
          child_edges << [id,child];queue << child
        end
      end
      [retained,child_edges,nil]
    end

    def all_pending_autoload_ledger(descriptors, source_roots)
      rows=descriptors.map do |descriptor|
        path=descriptor['path'];target=path && source_roots[path]
        {'descriptor_key'=>autoload_descriptor_key(descriptor),'owner'=>descriptor['owner'],
          'name'=>descriptor['name'],'feature'=>descriptor['feature'],'path'=>path,
          'resolution'=>descriptor['resolution'],'target_irep'=>target,
          'retained'=>!!target,'reasons'=>target ? ['default all_pending policy'] : ['no imported Ruby source root']}
      end
      {'policy'=>'all_pending','ledger'=>rows,'retained_target_ireps'=>rows.filter_map{|row|row['target_irep']}.uniq.sort,
        'dynamic_barriers'=>[],'complete'=>true}
    end

    def semantic_autoload_roots(base_retained, descriptors, source_roots, source, already_retained: Set.new)
      targets={}
      descriptors.each do |descriptor|
        unless descriptor.is_a?(Hash) && %w[owner name feature resolution].all?{|key|descriptor[key].is_a?(String)&&!descriptor[key].empty?}
          return {'version'=>VERSION,'complete'=>false,'compiler_connected'=>false,
            'fallback'=>'autoload descriptor has missing/non-string owner, name, feature, or resolution',
            'autoload_policy'=>'semantic','retained_ireps'=>@records.keys.sort,'candidate_removed_ireps'=>[]}
        end
        if descriptor['resolution']=='ruby' && (!descriptor['path'].is_a?(String)||descriptor['path'].empty?)
          return {'version'=>VERSION,'complete'=>false,'compiler_connected'=>false,
            'fallback'=>'resolved Ruby autoload descriptor has missing/non-string source path',
            'autoload_policy'=>'semantic','retained_ireps'=>@records.keys.sort,'candidate_removed_ireps'=>[]}
        end
        next unless descriptor['resolution']=='ruby' && descriptor['path']
        path=descriptor['path'];id=source_roots[path]
        unless path.is_a?(String) && id.is_a?(Integer) && id>=0 && @records[id] && @records[id]['id']==id
          return {'version'=>VERSION,'complete'=>false,'compiler_connected'=>false,
            'fallback'=>"resolved autoload target has a missing/noncanonical source root: #{path}",
            'autoload_policy'=>'semantic','retained_ireps'=>@records.keys.sort,'candidate_removed_ireps'=>[]}
        end
        targets[autoload_descriptor_key(descriptor)]=id
      end
      queries=Array(source['query_sites']).group_by{|row|[row['irep'],row['pc']]}
      refs=Hash.new{|hash,key|hash[key]=[]};barriers=[];target_names=descriptors.map{|row|row['name']}.compact.to_set
      base_retained.each do |id|
        record=@records.fetch(id)
        record.fetch('instructions',[]).each do |instruction|
          op=instruction['op'];args=instruction.fetch('args',[])
          unless @supported.include?(op) || %w[FIXEDCALL FIXEDSELF FIXEDCALLB FIXEDSELFB CORECALL CORESELF].include?(op)
            barriers << {'irep'=>id,'pc'=>instruction['pc'],'selector'=>op,
              'source_path'=>record['source_location']&.first,'reason'=>'unknown instruction may expose constant context'}
            next
          end
          if %w[GETCONST GETMCNST].include?(op)
            name=record.fetch('symbols').fetch(args.fetch(1))
            refs[name] << {'irep'=>id,'pc'=>instruction['pc'],'op'=>op,'source_path'=>record['source_location']&.first,'reason'=>'literal constant lookup'} if target_names.include?(name)
          end
          if GenericReachability::SENDS.include?(op)
            selector=record.fetch('symbols').fetch(args.fetch(1))
            if selector.to_s.start_with?('__chiburu_defined_')
              matching_rows=Array(queries[[id,instruction['pc']]]).select{|candidate|candidate['synthetic_name']==selector}
              unless matching_rows.length==1
                return {'version'=>VERSION,'complete'=>false,'compiler_connected'=>false,
                  'fallback'=>"synthetic defined? site has missing/ambiguous exact metadata rows at IREP #{id} PC #{instruction['pc']}",
                  'autoload_policy'=>'semantic','retained_ireps'=>@records.keys.sort,'candidate_removed_ireps'=>[]}
              end
              row=matching_rows.first
              prefixes={'defined_constant'=>'__chiburu_defined_const_',
                'defined_constant_path'=>'__chiburu_defined_cpath_',
                'defined_method_call'=>'__chiburu_defined_method_',
                'defined_class_variable'=>'__chiburu_defined_cvar_',
                'defined_instance_variable'=>'__chiburu_defined_ivar_',
                'defined_forwarding_super'=>'__chiburu_defined_super_'}
              prefix=prefixes[row['kind']]
              unless prefix && row['token'].is_a?(String) && row['token'].match?(/\A[0-9a-f]{12}\z/) && selector=="#{prefix}#{row['token']}__"
                return {'version'=>VERSION,'complete'=>false,'compiler_connected'=>false,
                  'fallback'=>"synthetic defined? metadata kind/token/selector mismatch at IREP #{id} PC #{instruction['pc']}",
                  'autoload_policy'=>'semantic','retained_ireps'=>@records.keys.sort,'candidate_removed_ireps'=>[]}
              end
              names=case row['kind']
                    when 'defined_constant' then [row['constant']]
                    when 'defined_constant_path' then Array(row['segments'])
                    when 'defined_method_call' then Array(row['constant_segments'])
                    when 'defined_forwarding_super','defined_instance_variable','defined_class_variable' then []
                    else
                      return {'version'=>VERSION,'complete'=>false,'compiler_connected'=>false,
                        'fallback'=>"unsupported synthetic query metadata kind #{row['kind'].inspect} at IREP #{id} PC #{instruction['pc']}",
                        'autoload_policy'=>'semantic','retained_ireps'=>@records.keys.sort,'candidate_removed_ireps'=>[]}
                    end
              valid_names=names.all?{|name|name.is_a?(String)}
              required_field=case row['kind']
                             when 'defined_constant' then row['constant'].is_a?(String)
                             when 'defined_constant_path' then row['segments'].is_a?(Array) && row['segments'].all?{|name|name.is_a?(String)} && !row['segments'].empty?
                             when 'defined_method_call'
                               if %w[local self implicit].include?(row['receiver_kind'])
                                 row['constant_segments'].nil?
                               elsif %w[constant constant_path].include?(row['receiver_kind'])
                                 row['constant_segments'].is_a?(Array) && !row['constant_segments'].empty? && row['constant_segments'].all?{|name|name.is_a?(String)&&!name.empty?}
                               else
                                 false
                               end
                             else true
                             end
              unless valid_names && required_field
                return {'version'=>VERSION,'complete'=>false,'compiler_connected'=>false,
                  'fallback'=>"invalid synthetic query constant metadata at IREP #{id} PC #{instruction['pc']}",
                  'autoload_policy'=>'semantic','retained_ireps'=>@records.keys.sort,'candidate_removed_ireps'=>[]}
              end
              names.compact.each do |name|
                refs[name] << {'irep'=>id,'pc'=>instruction['pc'],'op'=>op,'source_path'=>row['source_path'],'kind'=>row['kind'],'reason'=>'exact defined? constant reference'} if target_names.include?(name)
              end
            end
            if autoload_dynamic_barrier?(selector)
              barriers << {'irep'=>id,'pc'=>instruction['pc'],'selector'=>selector,
                'source_path'=>record['source_location']&.first,
                'reason'=>"dynamic constant lookup/loading/reflection via #{selector}"}
            end
          elsif %w[SUPER BLKCALL].include?(op)
            barriers << {'irep'=>id,'pc'=>instruction['pc'],'selector'=>op,
              'source_path'=>record['source_location']&.first,
              'reason'=>"indirect method/block dispatch via #{op}"}
          elsif %w[CLASS MODULE EXEC METHOD DEF TDEF SDEF SCLASS TCLASS ALIAS UNDEF SETCONST SETMCNST].include?(op)
            barriers << {'irep'=>id,'pc'=>instruction['pc'],'selector'=>op,
              'source_path'=>record['source_location']&.first,
              'reason'=>"reachable constant/method world mutation via #{op}"}
          end
        end
      end
      already_retained_keys=descriptors.filter_map do |descriptor|
        key=autoload_descriptor_key(descriptor)
        key if already_retained.include?(targets[key])
      end.to_set
      retained_keys=already_retained_keys;reasons=Hash.new{|hash,key|hash[key]=[]}
      descriptors.each do |descriptor|
        key=autoload_descriptor_key(descriptor);name=descriptor['name'];id=targets[key]
        next unless id
        if !barriers.empty?
          retained_keys << key
          reasons[key].concat(barriers.map{|row|"global dynamic barrier #{row['selector']} at IREP #{row['irep']} PC #{row['pc']}"})
        elsif refs.key?(name)
          retained_keys << key
          reasons[key].concat(refs[name].map{|row|"#{row['reason']} #{name} at IREP #{row['irep']} PC #{row['pc']}"})
        end
      end
      ledger=descriptors.map do |descriptor|
        key=autoload_descriptor_key(descriptor);id=targets[key];name=descriptor['name']
        row={'descriptor_key'=>key,'owner'=>descriptor['owner'],'name'=>name,
          'feature'=>descriptor['feature'],'path'=>descriptor['path'],'resolution'=>descriptor['resolution'],
          'target_irep'=>id,'retained'=>!!(id && retained_keys.include?(key)),
          'reasons'=>reasons[key].uniq}
        if descriptor['resolution']!='ruby' || !descriptor['path']
          row['retained']=false;row['reasons']=['unresolved/non-Ruby descriptor has no imported body to prune']
        end
        row['references']=Array(refs[name])
        row
      end
      target_ids=descriptors.filter_map do |descriptor|
        key=autoload_descriptor_key(descriptor)
        targets[key] if retained_keys.include?(key)
      end.uniq
      {'policy'=>'semantic','complete'=>true,'ledger'=>ledger,
        'retained_target_ireps'=>target_ids.sort,'dynamic_barriers'=>barriers,
        'literal_reference_names'=>refs.keys.sort}
    end

    def autoload_dynamic_barrier?(selector)
      return true if GenericReachability::DYNAMIC_SENDS.include?(selector)
      return true if %w[const_get const_set constants remove_const autoload require require_relative load eval instance_eval class_eval module_eval instance_exec class_exec module_exec].include?(selector)
      # Other reflection can reveal or mutate the method/constant world. The
      # observation-only predicates do not execute an autoload initializer.
      GenericReachability::REFLECTION.include?(selector) && !%w[const_defined? autoload?].include?(selector)
    end

    def autoload_descriptor_key(descriptor)
      [descriptor['owner'],descriptor['name'],descriptor['feature'],descriptor['path']].map{|part|part.to_s}.join("\0")
    end

    def validate_structural_catalog!
      rows = @snapshot.fetch('ireps')
      ids = rows.map { |row| row['id'] }
      unless ids.each_with_index.all? { |id, index| id == index }
        raise Unsupported, 'structural proof requires canonical contiguous IREP IDs matching array positions'
      end
      id_set = ids.to_set
      rows.each do |row|
        unless row['children'].is_a?(Array) && row['children'].all? { |child| child.is_a?(Integer) && id_set.include?(child) }
          raise Unsupported, "structural proof found invalid child IDs in IREP #{row['id']}"
        end
        row.fetch('instructions', []).each do |instruction|
          id = instruction.dig('core_fixed', 'id')
          next unless id
          raise Unsupported, "structural proof found invalid fixed target in IREP #{row['id']}" unless id.is_a?(Integer) && id_set.include?(id)
        end
      end
      @all_method_maps.each do |map|
        map.each do |name, id|
          raise Unsupported, "structural proof found invalid method IREP #{name}" unless id.is_a?(Integer) && id_set.include?(id)
        end
      end
      @snapshot.fetch('objects').each do |object|
        id = object['irep'] if object['kind']=='Closure'
        descriptor = object['method_value']
        id ||= descriptor['irep'] if descriptor.is_a?(Hash) && descriptor['irep'].is_a?(Integer) && descriptor['irep'] >= 0
        next unless id
        raise Unsupported, "structural proof found invalid callable IREP in object #{object['id']}" unless id.is_a?(Integer) && id_set.include?(id)
      end
      @snapshot.fetch('core_fixed_definitions', {}).each do |name, row|
        id = row.is_a?(Hash) ? row['id'] : nil
        raise Unsupported, "structural proof found invalid fixed definition #{name}" unless id.is_a?(Integer) && id_set.include?(id)
      end
      true
    end

    def resolve_entry
      root = @snapshot.fetch('objects').find { |object| object['id']==@snapshot['root_app_id'] }
      return unless root && root['kind']=='Instance'
      name = root['class']; seen = []
      while name && !seen.include?(name)
        key = "#{name}#call"
        return @methods[key] if @methods.key?(key)
        seen << name
        parent = @snapshot.fetch('classes').dig(name, 'super')
        name = parent && @snapshot.fetch('classes').find { |_klass, row| row['id']==parent }&.first
      end
      nil
    end

    def cfg_sites(record)
      instructions = record.fetch('instructions')
      by_pc = instructions.each_with_index.to_h { |ins, index| [ins.fetch('pc'), index] }
      return { pc_indices: [] } if instructions.empty?
      states = { 0 => Array.new(record.fetch('nregs'), UNKNOWN) }
      queue = [0]; updates = 0
      until queue.empty?
        index = queue.shift
        ins = instructions.fetch(index); op = ins.fetch('op'); args = ins.fetch('args')
        state = states.fetch(index).dup
        update_constant_state!(state, op, args, record)
        destinations = cfg_successors(record, index, state, by_pc)
        destinations.concat(record.fetch('catch_handlers', []).filter_map do |handler|
          by_pc[handler['target']] if ins['pc'] >= handler['begin'] && ins['pc'] < handler['end']
        end)
        destinations.uniq.each do |dest|
          previous = states[dest]
          merged = previous ? previous.zip(state).map { |left, right| left == right ? left : UNKNOWN } : state
          next if previous && previous == merged
          states[dest] = merged
          queue << dest unless queue.include?(dest)
          updates += 1
          raise Unsupported, "IREP #{record['id']} CFG update budget exceeded" if updates > [instructions.length * 8, 4096].max
        end
      end
      { pc_indices: states.keys.sort }
    end

    def cfg_successors(record, index, state, by_pc)
      ins = record.fetch('instructions').fetch(index); op = ins.fetch('op'); args = ins.fetch('args')
      return [] if TERMINATORS.include?(op)
      next_pc = record.fetch('instructions')[index + 1]&.fetch('pc') || record.fetch('ilen')
      fallthrough = index + 1 < record.fetch('instructions').length ? [index + 1] : []
      if %w[JMP JMPUW JMPIF JMPNOT JMPNIL].include?(op)
        raw = %w[JMP JMPUW].include?(op) ? args[0] : args[1]
        target_pc = next_pc + (raw >= 32_768 ? raw - 65_536 : raw)
        target = by_pc[target_pc]
        return [] unless target
        return [target] if %w[JMP JMPUW].include?(op)
        value = state.fetch(args[0], UNKNOWN)
        condition = case op
                    when 'JMPIF' then value == UNKNOWN ? nil : !!ruby_truthy?(value)
                    when 'JMPNOT' then value == UNKNOWN ? nil : !ruby_truthy?(value)
                    when 'JMPNIL' then value == UNKNOWN ? nil : value.nil?
                    end
        return condition ? [target] : fallthrough if condition != nil
        return [target, *fallthrough]
      end
      fallthrough
    end

    def update_constant_state!(state, op, args, record)
      if op=='MOVE'
        state[args[0]] = state.fetch(args[1], UNKNOWN)
      elsif op=='LOADNIL'
        state[args[0]] = nil
      elsif op=='LOADTRUE'
        state[args[0]] = true
      elsif op=='LOADFALSE'
        state[args[0]] = false
      elsif op=='LOADI_0'
        state[args[0]] = 0
      elsif op=='LOADI_1'
        state[args[0]] = 1
      elsif op=='LOADSYM'
        state[args[0]] = [:symbol, record.fetch('symbols')[args[1]]]
      elsif op=='LOADI8'
        value = args[1] >= 128 ? args[1] - 256 : args[1]
        state[args[0]] = value
      elsif op=='LOADINEG'
        state[args[0]] = -args[1]
      elsif op=='LOADI__1'
        state[args[0]] = -1
      elsif op.match?(/\ALOADI_[0-7]\z/)
        state[args[0]] = op.delete_prefix('LOADI_').to_i
      elsif op=='LOADI16'
        state[args[0]] = args[1] >= 32_768 ? args[1] - 65_536 : args[1]
      elsif %w[JMP JMPUW JMPIF JMPNOT JMPNIL].include?(op)
        nil
      else
        # Unknown writes widen every register. This sacrifices pruning power,
        # never soundness, until opcode-specific transfer functions are added.
        state.fill(UNKNOWN)
      end
    end

    def ruby_truthy?(value) = !value.nil? && value != false
    def site(record, ins, reason) = {'irep'=>record['id'],'pc'=>ins['pc'],'op'=>ins['op'],'reason'=>reason}

    def fallback(reason, started, roots = [], reached = Set.new, sites = 0)
      @manifest = {'version'=>VERSION,'sealed_contract_modified'=>false,'compiler_connected'=>false,
        'complete'=>false,'fallback'=>reason,'roots'=>Array(roots).compact,
        'retained_ireps'=>@records.keys.sort,'candidate_removed_ireps'=>[],
        'statistics'=>{'record_count'=>@records.length,'retained_count'=>@records.length,
          'partial_reached_count'=>reached.respond_to?(:length) ? reached.length : 0,'site_count'=>sites || 0,
          'elapsed_seconds'=>Process.clock_gettime(Process::CLOCK_MONOTONIC)-started}}
      @manifest
    end
  end
end
