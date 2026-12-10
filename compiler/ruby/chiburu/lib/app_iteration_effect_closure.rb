# frozen_string_literal: true

module ChiburuPrototype
  # A call-boundary envelope, deliberately separate from a one-invocation
  # producer summary. The adapter owns Location binding and OutcomeKey creation.
  module AppIterationEffectClosure
    ITERATION_EFFECT_CLOSURE_VERSION = 'native-callsite-effect-closure-v2'

    def iteration_cell_entry_join(left,right,site:,binding:)
      return right unless left
      return left if left == right
      literals=if left.literals.empty? || right.literals.empty?
        []
      else
        values=left.literals | right.literals
        values.length<=WatGenerator::LIMIT ? values : []
      end
      WatGenerator::CellFact.new(types:left.types.union(right.types),literals:literals,
        points_to:left.points_to | right.points_to,
        versions:left.versions | right.versions,
        expressions:[{'iteration_current'=>{'site'=>site,'binding'=>binding}}])
    end

    def iteration_heap_entry_join(left,right)
      return right if left.type.empty?
      return left if right.type.empty?
      joined=left.join(right)
      literals=left.literals.empty? || right.literals.empty? ? [] : joined.literals
      literals=[] if literals.length>WatGenerator::LIMIT
      WatGenerator::HeapFact.new(type:joined.type,literals:literals,
        points_to:joined.points_to,versions:joined.versions)
    end

    # NORMAL edges alone feed the next invocation. Terminal outcomes retain
    # their exact target/handler key and a prefix edge to the invocation that
    # produced them. The graph represents zero/one/many without pretending a
    # single ordered write sequence describes an unbounded number of calls.
    # step returns {normal_entries:, terminals:}; each terminal carries :key.
    def iteration_effect_closure(entry,site:,join_entry:,step:,cardinality:,limit:128)
      unless %i[empty nonempty unknown].include?(cardinality)
        raise Unsupported,'native iteration cardinality proof missing'
      end
      raise Unsupported,'native iteration closure limit must be positive' unless limit.is_a?(Integer) && limit>0
      # The invariant at callback entry includes the first invocation. It is
      # not a normal exit: an all-abrupt nonempty iterator has no such exit.
      entry=Marshal.load(Marshal.dump(entry))
      current=entry
      normal=nil
      graph=[]
      terminals={}
      rounds=0
      unless cardinality==:empty
        loop do
          rounds+=1
          raise Unsupported,"native iteration #{site.inspect}: effect closure did not converge" if rounds>limit
          before=Marshal.dump(current)
          result=step.call(current)
          raise Unsupported,'native iteration step mutated its entry' unless Marshal.dump(current)==before
          unless result.is_a?(Hash) && result[:normal_entries].is_a?(Array) && result[:terminals].is_a?(Array)
            raise Unsupported,'native iteration step has uncomputed outcomes'
          end
          result=Marshal.load(Marshal.dump(result))
          result.fetch(:terminals).each do |terminal|
            key=terminal.fetch(:key)
            unless key.is_a?(Array) && %w[BREAK_TO RETURN_TO RAISE].include?(key.first)
              raise Unsupported,'native iteration terminal needs an abrupt Outcome key'
            end
            terminals[key] ||= []
            item=terminal.merge(prefix_entry:current,prefix_node:graph.length)
            terminals[key] << item unless terminals[key].include?(item)
          end
          normals=result.fetch(:normal_entries)
          graph << {entry:current,normal_successors:normals}
          normals.each{|state|normal=normal ? join_entry.call(normal,state) : state}
          next_entry=normals.reduce(current){|joined,state|join_entry.call(joined,state)}
          break if next_entry==current
          current=next_entry
        end
      end
      zero=cardinality==:nonempty ? nil : entry
      normal=normal ? join_entry.call(zero,normal) : zero if zero
      {version:ITERATION_EFFECT_CLOSURE_VERSION,site:site,cardinality:cardinality,
        zero_entry:zero,invocation_entry:cardinality==:empty ? nil : current,
        normal_entry:normal,normal_graph:graph,
        terminal_prefixes:terminals,rounds:rounds,converged:true}
    end

    # Each component supplies its existing Location/alias-aware join. This
    # prevents a Cell-only fixed point being mistaken for a complete proof.
    def iteration_component_envelope(entry,site:,components:,step:,cardinality:,limit:128)
      required=%i[cells arguments ivars heap]
      unless components.keys.sort==required.sort && entry.keys.sort==required.sort
        raise Unsupported,'native iteration envelope needs Cell/argument/ivar/Heap components'
      end
      join=->(left,right) do
        required.to_h do |component|
          [component,components.fetch(component).call(left.fetch(component),right.fetch(component))]
        end
      end
      checked_step=->(current) do
        result=step.call(current)
        unless result.is_a?(Hash) && result[:normal_entries].is_a?(Array) && result[:terminals].is_a?(Array)
          raise Unsupported,'native iteration step has uncomputed outcomes'
        end
        states=result[:normal_entries]+result[:terminals].map{|terminal|terminal.fetch(:entry)}
        unless states.all?{|state|state.is_a?(Hash) && state.keys.sort==required.sort}
          raise Unsupported,'native iteration successor needs all four components'
        end
        result
      end
      result=iteration_effect_closure(entry,site:site,join_entry:join,step:checked_step,
        cardinality:cardinality,limit:limit)
      result.merge(components:required.freeze)
    end

    def iteration_join_cell_map(left,right,site:,component:)
      (left.keys | right.keys).to_h do |binding|
        a=left[binding];b=right[binding]
        [binding,b ? iteration_cell_entry_join(a,b,site:site,binding:[component,binding]) : a]
      end
    end

    def iteration_join_heap_map(left,right)
      unless left.keys.to_set==right.keys.to_set
        raise Unsupported,'native iteration Heap Location set changed without allocation binding'
      end
      left.to_h{|location,fact|[location,iteration_heap_entry_join(fact,right.fetch(location))]}
    end

    # Only Cells belonging to the caller's lexical entry survive into another
    # invocation. The callback's own local Cells are fresh on every dispatch.
    def iteration_one_call_cell_post(record,ins,entry,payload)
      current=entry.fetch(:cells)
      arguments=capture_payload_arguments(record,ins,entry.fetch(:arguments),payload)
      owner=payload.fetch('capture_argument_owner')
      rebound=payload.fetch('capture_cells').select{|binding,_|current.key?(binding)}.to_h do |binding,value|
        [binding,capture_instantiate_fact(value,current,arguments,argument_owner:owner)]
      end
      result=capture_instantiate_fact(payload.fetch('capture_value'),current,arguments,argument_owner:owner)
      next_arguments=entry.fetch(:arguments).dup
      next_arguments[1]=result if ins.fetch('app_iteration').fetch('mode')==0
      {cells:current.merge(rebound),arguments:next_arguments,value:result}
    end

    def iteration_cached_component_envelope(entry,site:,dependencies:,components:,step:,cardinality:)
      required=%i[producer_contexts producer_outcomes binding entry_versions phase transfer_version]
      unless (required-dependencies.keys).empty?
        raise Unsupported,'native iteration envelope dependency proof incomplete'
      end
      unless %i[provisional finalized].include?(dependencies[:phase]) &&
          required.all?{|key|!dependencies[key].nil?}
        raise Unsupported,'native iteration envelope dependencies are uncomputed'
      end
      fingerprint=Digest::SHA256.hexdigest(Marshal.dump([ITERATION_EFFECT_CLOSURE_VERSION,site,entry,dependencies,cardinality]))
      @native_iteration_effect_envelopes ||= {}
      cache_key=[site,fingerprint]
      return Marshal.load(Marshal.dump(@native_iteration_effect_envelopes.fetch(cache_key))) if @native_iteration_effect_envelopes.key?(cache_key)
      result=iteration_component_envelope(entry,site:site,components:components,step:step,cardinality:cardinality)
      cached=result.merge(
        fingerprint:fingerprint,dependency_scope:required,
        invalidation:'all four entry components, binding/version, producer Outcome/context, phase, transfer version and cardinality')
      @native_iteration_effect_envelopes[cache_key]=Marshal.load(Marshal.dump(cached))
      cached
    end
  end
end
