# frozen_string_literal: true
module ChiburuPrototype
  class WatGenerator
    def join_register_facts(left,right,pc)
      (left.keys|right.keys).to_h do |register|
        values=[left[register],right[register]].compact
        types=values.map(&:first).reduce{|a,b|a.union(b)};ids=values.map(&:last).uniq
        [register,[types,ids.one? ? ids.first : "phi:#{pc}:r#{register}"]]
      end
    end
    def type_outcome_algebra
      @type_outcome_algebra ||= OutcomeAlgebra.new(
        copy_state: ->(state){{pc: state[:pc],facts: state[:facts].transform_values(&:dup),**capture_type_snapshot(state),**control_type_snapshot(state)}},
        join_state: ->(left,right){{pc: left[:pc],facts: join_register_facts(left[:facts],right[:facts],left[:pc]),**capture_type_join(left,right),**control_type_join(left,right)}},
        join_values: ->(left,right){left.nil? || right.nil? ? nil : left.union(right)},
        join_effects: ->(left,right){left.nil? || right.nil? ? nil : Components.merge_effects([left,right])})
    end

    def projected_type_inputs(outcomes)
      outcomes.group_by{|(pc,_key),_|pc}.to_h do |pc,entries|
        [pc,entries.map{|_key,outcome|outcome.state[:facts]}.reduce{|left,right|join_register_facts(left,right,pc)}]
      end
    end

    def control_transfer_value_types(record,last,input,state,edge,phase:,domain:nil)
      return general_transfer_types(record,last,input,state,edge,phase,domain || input.state) if general_control?(record)
      policy=edge.fetch(:carry)
      return input.value_types if policy.fetch('value')=='preserve' && (edge[:resume] || !input.normal?)
      transfer_value_types(record,last,input,state,edge.fetch(:source_outcome),target: edge[:source_target],phase: phase)
    end

    def transfer_value_types(record,last,input,state,selector,target: nil,phase: :finalized)
      return TypeSet.new([:local_jump_error]) if selector=='RAISE' && %w[RETURN_BLK BREAK].include?(last['op']) && proc_function?(record['id'])
      return TypeSet.new([:argument_error]) if selector=='RAISE' && last['op']=='ENTER' && proc_function?(record['id'])
      return state[last['args'][0]]&.first if %w[RETURN RETURN_BLK BREAK].include?(last['op'])
      return TypeSet.new([:bool]) if %w[RETTRUE RETFALSE].include?(last['op'])
      return TypeSet.new([:nil]) if last['op']=='RETNIL'
      return TypeSet.new([:self]) if last['op']=='RETSELF'
      return input.value_types if last['op']=='RAISEIF' || (selector=='NORMAL' && !input.normal?)
      available=selected_control_payloads(record,last,selector,target: target,phase: phase)
      return nil if available.equal?(UNCOMPUTED_SUMMARY)
      payloads=available
      field=%w[BREAK_TO RETURN_TO].include?(selector) ? 'value_type' : 'return_type'
      types=payloads.filter_map{|payload|payload[field] && TypeSet.new(payload[field].split('|'))}
      return types.reduce{|a,b|a.union(b)} unless types.empty?
      return TypeSet.new([:runtime_error]) if selector=='RAISE' && raise_site?(record,last)
      input.value_types
    end
    def heap_outcome_algebra
      @heap_outcome_algebra ||= OutcomeAlgebra.new(
        copy_state: ->(state){
          {heap: state.fetch(:heap).transform_values{|fact|HeapFact.new(type: fact.type,literals: fact.literals.dup,points_to: fact.points_to.dup,versions: fact.versions.dup)},
           symbolic: state.fetch(:symbolic).transform_values(&:dup),**capture_type_snapshot(state)}
        },
        join_state: ->(left,right){
          {heap: (left[:heap].keys|right[:heap].keys).to_h{|key|[key,left[:heap].fetch(key,right[:heap][key]).join(right[:heap].fetch(key,left[:heap][key]))]},
           symbolic: (left[:symbolic].keys|right[:symbolic].keys).to_h{|key|[key,Array(left[:symbolic][key])|Array(right[:symbolic][key])]},**capture_type_join(left,right) }
        },
        join_values: ->(left,right){left.nil? || right.nil? ? nil : left.union(right)},
        join_effects: ->(left,right){left.nil? || right.nil? ? nil : Components.merge_effects([left,right])})
    end

    def control_lane(kind)
      {'NORMAL'=>:normal,'RAISE'=>:raised,'BREAK_TO'=>:break,'JUMP_TO'=>:jump,'RETURN_TO'=>:returned,'METHOD_RETURN'=>:returned}.fetch(kind)
    end

    def project_heap_outcomes(outcomes,pc,lane)
      states=outcomes.select{|(start,key),_|start==pc && control_lane(key.kind)==lane}.values.map(&:state)
      states.reduce do |left,right|
        heap_outcome_algebra.join_payload(
          AbstractOutcome.new(kind: 'NORMAL',target: nil,context: nil,value_types: nil,state: left,effects: nil),
          AbstractOutcome.new(kind: 'NORMAL',target: nil,context: nil,value_types: nil,state: right,effects: nil)).state
      end
    end
  end
end
