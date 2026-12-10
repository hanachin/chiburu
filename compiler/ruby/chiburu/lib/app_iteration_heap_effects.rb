# frozen_string_literal: true
module ChiburuPrototype
  # Exact extraction of the pre-delegate ordinary Heap application. Native
  # iteration reuses this path; new owner/alias semantics require a separate
  # reviewed change rather than silently changing ordinary-call summaries.
  module AppIterationHeapEffects
    def apply_bound_heap_payload!(record, ins, operation, state, symbolic, payload,
      callee:, entry_facts: [], applied_calls: [], composed_formal_locations: {}, outcome_kind: 'NORMAL', bound_transformers: nil)
      version_prefix = outcome_kind == 'RAISE' ? 'raise-call' : 'call'
      transformers=bound_transformers || Array(payload&&payload['heap_transformers'])
      transformers.each do |transformer|
        transformer=instance_selected_transformer(record,ins,transformer) unless bound_transformers
        binding=concrete_heap_binding(operation,transformer)
        binding.fetch('object_ids').each do |oid|
          key=[transformer['location_kind'],oid,transformer['selector']];old=state.fetch(key)
          alternatives=transformer.fetch('alternatives').map do |alternative|
            if alternative['entry']
              old
            else
              WatGenerator::HeapFact.new(type:alternative.fetch('type'),literals:alternative.fetch('literals'),
                points_to:(@app_instance_profile ? alternative.fetch('points_to',[]) : (alternative.fetch('type')=='string' ? ['dynamic:string'] : [])),
                versions:["#{version_prefix}:#{ins['pc']}:#{alternative.fetch('source_pc')}"])
            end
          end
          post=alternatives.reduce{|left,right|left.join(right)}
          callsite_strength=@app_instance_profile ? app_call_update_strength(binding,transformer['certainty']) : (binding.fetch('object_ids').uniq.one? ? transformer['certainty'] : 'may')
          state[key]=callsite_strength=='must' ? post : old.join(post)
          if (actual_formal=binding['actual_formal_param']) || transformer['location_kind']=='Instance.ivar' || @app_collection_profile
            expanded=transformer.fetch('alternatives').flat_map do |alternative|
              if alternative['entry']
                bound_transformers ? symbolic.fetch(key).map{|prior|prior.merge('conditions'=>(Array(prior['conditions'])+Array(alternative['conditions'])).uniq)} : symbolic.fetch(key)
              else
                fact=WatGenerator::HeapFact.new(type:alternative.fetch('type'),literals:alternative.fetch('literals'),
                  points_to:(@app_instance_profile ? alternative.fetch('points_to',[]) : (outcome_kind=='RAISE' || alternative.fetch('type')=='string' ? ['dynamic:string']:[])),
                  versions:["#{version_prefix}:#{ins['pc']}:#{alternative.fetch('source_pc')}"])
                symbolic.fetch(key).map{|prior|{'source_pc'=>ins['pc'],'fact'=>fact,'conditions'=>(Array(prior['conditions'])+Array(alternative['conditions'])).uniq,
                  'via_chain'=>[{'call_pc'=>ins['pc'],'callee'=>callee,'source_pc'=>alternative.fetch('source_pc')},*Array(alternative['via_chain'])]}}
              end
            end
            symbolic[key]=callsite_strength=='must' ? expanded.uniq : (symbolic.fetch(key)|expanded)
            if actual_formal
              composed_formal_locations[[actual_formal,transformer['location_kind'],transformer['selector']]]||=[]
              composed_formal_locations[[actual_formal,transformer['location_kind'],transformer['selector']]]<<oid
            end
          end
          applied_calls<<{'pc'=>ins['pc'],'callee'=>callee,'formal_param'=>transformer['formal_param'],'entry_facts'=>entry_facts,
            'bound_object_ids'=>binding.fetch('object_ids'),'callee_certainty'=>transformer['certainty'],'applied_strength'=>callsite_strength,
            'normal_exit_transformer'=>transformer.slice('location_kind','selector','certainty','alternatives')}
        end
      end
      transformed=transformers.map{|transformer|[transformer['formal_param'],transformer['location_kind'],transformer['selector']]}.to_set
      Array(outcome_kind=='RAISE' ? [] : payload&&payload['heap_effects']).each do |effect|
        next if effect['formal_param'] && transformed.include?([effect['formal_param'],effect['location_kind'],effect['selector']])
        locations=effect.fetch('locations')
        # Non-formal effects are also serialized beside their precise
        # transformer. Replaying the coarse type/literal effect would
        # erase the transformer's current points-to proof.
        locations=locations.reject do |location|
          transformers.any? do |transformer|
            next false if transformer['formal_param']
            transformer['location_kind']==location['kind'] && transformer['selector']==location['selector'] &&
              concrete_heap_binding(operation,transformer).fetch('object_ids').include?(location['object_id'])
          end
        end
        next if locations.empty?
        if effect['formal_param']
          binding=operation.fetch('heap_argument_bindings').find{|candidate|candidate['formal_param']==effect['formal_param']}
          locations=binding.fetch('object_ids').map{|oid|{'kind'=>effect.fetch('location_kind'),'object_id'=>oid,'selector'=>effect.fetch('selector'),'assigned_type'=>effect['assigned_type'],'assigned_literals'=>effect['assigned_literals']}}
        end
        strength=locations.map{|loc|loc['object_id']}.uniq.one? ? 'strong' : effect['strength']
        applied_calls<<{'pc'=>ins['pc'],'callee'=>callee,'source_pc'=>effect['source_pc'],'formal_param'=>effect['formal_param'],'entry_facts'=>entry_facts,
          'bound_object_ids'=>locations.map{|loc|loc['object_id']}.uniq,'callee_strength'=>effect['strength'],'applied_strength'=>strength}
        locations.each do |loc|
          key=[loc['kind'],loc['object_id'],loc['selector']]; old=state.fetch(key); assigned_points=loc['assigned_type']=='string' ? ['dynamic:string'] : []; incoming=WatGenerator::HeapFact.new(type:loc['assigned_type'],literals:loc['assigned_literals'],points_to:assigned_points,versions:["call:#{ins['pc']}:#{effect['source_pc']}"])
          state[key]=strength=='strong' ? incoming : old.join(incoming)
        end
      end
      {heap: state, symbolic: symbolic, applied_calls: applied_calls, composed_formal_locations: composed_formal_locations}
    end

    # Native callsite effects bind flat Locations before comparison or update.
    # Keep the ordinary-call adapter above byte-compatible with its producers.
    def iteration_bound_points(operation, points)
      raise Unsupported, 'iteration Heap points_to proof is not an Array' unless points.is_a?(Array)
      points.flat_map do |point|
        if (point.is_a?(Integer) && point < 0) || @app_collection_views&.key?(point)
          binding = concrete_heap_binding(operation, {'object_id'=>point, 'kind'=>'Instance.ivar'})
          if binding.fetch('object_ids').empty? || binding['uncomputed'] || binding['unresolved_current_receiver']
            raise Unsupported, 'iteration Heap reference has no current binding proof'
          end
          binding.fetch('object_ids')
        else
          [point]
        end
      end.uniq
    end

    def iteration_bound_flat_effects(operation, payload)
      Array(payload['heap_effects']).flat_map do |effect|
        effect.fetch('locations').flat_map do |location|
          item = effect.slice('formal_param').merge(location)
          binding = concrete_heap_binding(operation, item)
          ids = binding.fetch('object_ids').uniq
          if ids.empty? || binding['uncomputed'] || binding['unresolved_current_receiver']
            raise Unsupported, 'iteration flat Heap Location has no current binding proof'
          end
          points = location.fetch('assigned_points_to') do
            effect.fetch('assigned_points_to') do
              atoms = location.fetch('assigned_type').split('|')
              unless (atoms - %w[integer bool nil string]).empty?
                raise Unsupported, 'iteration flat Heap reference has no explicit points_to proof'
              end
              atoms.include?('string') ? ['dynamic:string'] : []
            end
          end
          points = iteration_bound_points(operation, points)
          certainty = effect.fetch('certainty')
          strength = effect.fetch('strength') == 'strong' &&
            app_call_update_strength(binding, certainty) == 'must' && Array(effect['conditions']).empty? ? 'strong' : 'weak'
          ids.map do |oid|
            {location: [location.fetch('kind'), oid, location.fetch('selector')],
             owner: location['object_id'], binding: binding, strength: strength,
             source_pc: effect.fetch('source_pc'), conditions: Array(effect['conditions']),
             type: location.fetch('assigned_type'), literals: location.fetch('assigned_literals'),
             points_to: points}
          end
        end
      end
    end

    def iteration_flat_transformer_duplicate?(flat, transformer, binding)
      return false unless binding.fetch('object_ids').include?(flat[:location][1]) &&
        transformer.fetch('location_kind') == flat[:location][0] &&
        transformer.fetch('selector') == flat[:location][2] &&
        (app_call_update_strength(binding, transformer.fetch('certainty')) == 'must' ? 'strong' : 'weak') == flat[:strength]
      # Matching a selector alone loses guards, source provenance, or alias facts.
      alternatives = transformer.fetch('alternatives').reject { |a| a['entry'] }
      !alternatives.empty? && alternatives.all? do |alternative|
        alternative.fetch('source_pc') == flat[:source_pc] &&
          Array(alternative['conditions']).to_set == flat[:conditions].to_set &&
          alternative.fetch('type') == flat[:type] &&
          alternative.fetch('literals').to_set == flat[:literals].to_set &&
          alternative.fetch('points_to', []).to_set == flat[:points_to].to_set
      end
    end

    def apply_iteration_bound_heap_payload!(record, ins, operation, state, symbolic, payload, callee:)
      selected = Array(payload['heap_transformers']).map do |transformer|
        # Callback guards belong to the callback frame, not native host arguments.
        binding = concrete_heap_binding(operation, transformer)
        if binding.fetch('object_ids').empty? || binding['uncomputed'] || binding['unresolved_current_receiver']
          raise Unsupported, 'iteration Heap transformer has no current binding proof'
        end
        alternatives = transformer.fetch('alternatives').map do |alternative|
          next alternative if alternative['entry']
          points = alternative.fetch('points_to') do
            atoms = alternative.fetch('type').split('|')
            unless (atoms - %w[integer bool nil string]).empty?
              raise Unsupported, 'iteration Heap transformer reference has no explicit points_to proof'
            end
            atoms.include?('string') ? ['dynamic:string'] : []
          end
          alternative.merge('points_to'=>iteration_bound_points(operation, points))
        end
        [transformer.merge('alternatives'=>alternatives), binding]
      end
      flats = iteration_bound_flat_effects(operation, payload)
      result = apply_bound_heap_payload!(record, ins, operation, state, symbolic,
        payload.merge('heap_effects'=>[]), callee: callee, bound_transformers: selected.map(&:first))
      flats.each do |flat|
        next if selected.any? { |transformer, binding| iteration_flat_transformer_duplicate?(flat, transformer, binding) }
        key = flat[:location]
        old = state.fetch(key)
        fact = WatGenerator::HeapFact.new(type: flat[:type], literals: flat[:literals].dup,
          points_to: flat[:points_to].dup, versions: ["call:#{ins['pc']}:#{flat[:source_pc]}"])
        state[key] = flat[:strength] == 'strong' ? fact : old.join(fact)
        expanded = symbolic.fetch(key).map do |prior|
          {'source_pc'=>ins['pc'], 'fact'=>fact,
           'conditions'=>(Array(prior['conditions']) + flat[:conditions]).uniq,
           'via_chain'=>[{'call_pc'=>ins['pc'], 'callee'=>callee, 'source_pc'=>flat[:source_pc]}]}
        end
        symbolic[key] = flat[:strength] == 'strong' ? expanded : (symbolic.fetch(key) | expanded)
        result[:applied_calls] << {'pc'=>ins['pc'], 'callee'=>callee,
          'source_pc'=>flat[:source_pc], 'bound_location'=>key, 'owner_object_id'=>flat[:owner],
          'applied_strength'=>flat[:strength], 'binding'=>flat[:binding]}
      end
      result
    end

    def iteration_heap_metadata_copy(value)
      case value
      when Hash then value.transform_values{|item|iteration_heap_metadata_copy(item)}
      when Array then value.map{|item|iteration_heap_metadata_copy(item)}
      else value
      end
    end

    def iteration_one_call_heap_effect(record, ins, operation, state, symbolic, payload)
      raise Unsupported, 'iteration callback payload unavailable' unless payload.is_a?(Hash)
      heap = state.transform_values do |fact|
        WatGenerator::HeapFact.new(type: fact.type, literals: fact.literals.dup,
          points_to: fact.points_to.dup, versions: fact.versions.dup)
      end
      symbols = iteration_heap_metadata_copy(symbolic).transform_values do |alternatives|
        alternatives.map do |alternative|
          copied = alternative.dup
          if (fact=alternative['fact'])
            copied['fact']=WatGenerator::HeapFact.new(type:fact.type,literals:fact.literals.dup,points_to:fact.points_to.dup,versions:fact.versions.dup)
          end
          copied['conditions'] = alternative['conditions'].map(&:dup) if alternative['conditions']
          copied['via_chain'] = alternative['via_chain'].map(&:dup) if alternative['via_chain']
          copied
        end
      end
      payload=iteration_heap_metadata_copy(payload)
      operation=iteration_heap_metadata_copy(operation)
      callee = operation['callee'] || operation['resolved_target'] || "iteration_callback_#{record.fetch('id')}_#{ins.fetch('pc')}"
      # NORMAL/RAISE/BREAK use the same exact bound alternatives. RAISE's
      # legacy ordinary-call namespace is selected only by the common caller.
      result = apply_iteration_bound_heap_payload!(record, ins, operation, heap, symbols, payload, callee: callee)
      result.merge(heap_read_requirements: Array(payload['heap_read_requirements']).map(&:dup),
        binding_evidence: result[:applied_calls])
    end
  end
end
