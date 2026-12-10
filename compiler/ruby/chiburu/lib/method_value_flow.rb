# frozen_string_literal: true
require_relative 'fresh_array_hashcat_name_flow'
require_relative 'opcode_register_effects'
require_relative 'argument_prefix_relations'
require_relative 'analysis_demand_sites'
module ChiburuPrototype
  # Invocation-local descriptor values. Unknown/escaping paths retain the
  # original producer's TOP obligations. Lookup candidates are captured once;
  # bind/unbind change the receiver, never the captured implementation rows.
  class MethodValueFlow
    PRODUCERS=%w[method public_method singleton_method instance_method].freeze
    CALLS=%w[SEND SEND0 SENDB SSEND SSEND0 SSENDB].freeze
    METADATA=%w[owner receiver name original_name arity parameters source_location].freeze
    Value=Struct.new(:kind,:names,:entries,:receiver,:lookup_classrefs,keyword_init:true)
    Receiver=Struct.new(:bound,keyword_init:true)
    Vector=Struct.new(:first,keyword_init:true)
    Result=Struct.new(:producers,:invocations,keyword_init:true)
    def initialize(snapshot)
      @snapshot=snapshot
    end
    def analyze(record:,name_states:,runtime_bound:,successors:,producer:,native_consumer:,self_bound:)
      empty=Result.new(producers:{},invocations:{})
      # Only these acquisition sites can add a descriptor to this invocation-
      # local analysis. Without one, the original producer loop is empty.
      # This says nothing about method-world effects or other analyses.
      producer_sites=AnalysisDemandSites.query(record,ops:CALLS,selectors:PRODUCERS)
      return empty if producer_sites.empty?
      return empty unless runtime_bound==true && record['catch_handlers']==[] &&
        CallableBodyClosure.new(@snapshot).analyze_record(record).complete?
      operands=BlockArgumentFlow.new(@snapshot)
      return empty unless operands.send(:validate_frame,record)[:valid] &&
        operands.send(:validate_operand_tables,record,reject_unmodeled_control_flow:true).nil?
      out=Result.new(producers:{},invocations:{})
      reverse=nil;descendants=nil
      producer_sites.each do |index|
        ins=record['instructions'][index]
        value=producer.call(index,ins,name_states[index])
        unless value.is_a?(Value)
          AnalysisDemandSites.note('unresolved_producer_sites',1)
          next # The caller's existing TOP obligations remain in force.
        end
        unless reverse
          records=@snapshot.fetch('ireps').to_h { |r|[r['id'],r] }
          descendants,reason=FreshArrayHashcatNameFlow.send(:descendant_records,record,records)
          return empty if reason
          # A dynamically compiled child can read an enclosing descriptor even
          # when its static GETUPVAR census has no corresponding access.
          return empty if descendants.any? do |r,_|
            r['instructions'].any? { |i|CALLS.include?(i['op']) && FactEffects::FRAME_PUBLICATION_SELECTORS.include?(r['symbols'][i['args'][1]]) }
          end
          reverse=Array.new(record['instructions'].length) { [] }
          record['instructions'].each_index { |at|successors.call(at).each { |dest|reverse.fetch(dest) << at } }
          AnalysisDemandSites.note('reverse_cfg_instructions',record['instructions'].length)
        end
        ancestors=Set.new;pending=reverse[index].dup
        until pending.empty?
          at=pending.pop;next unless ancestors.add?(at)
          pending.concat(reverse[at])
        end
        AnalysisDemandSites.note('backward_control_nodes',ancestors.length)
        next if ancestors.any? do |at|
          row=record['instructions'][at]
          CALLS.include?(row['op']) && FactEffects::FRAME_PUBLICATION_SELECTORS.include?(record['symbols'][row['args'][1]])
        end
        uses=follow(record,index,value,name_states,successors,native_consumer,self_bound,descendants)
        next unless uses
        out.producers[ins['pc']]={'producer_pc'=>ins['pc'],'consumer'=>'tracked Method/UnboundMethod values',
          'consumer_pcs'=>uses.map { |u|u[:instruction]['pc'] }.uniq,'descriptor_escapes'=>false,
          'acquisition_callbacks_retained'=>true,'target_mappings_and_bodies_retained'=>true}
        uses.each { |u|(out.invocations[u[:instruction]['pc']] ||= []) << u }
      end
      out
    rescue StandardError, SystemStackError
      empty || Result.new(producers:{},invocations:{})
    end
    # Shared positional arguments for ordinary Method#call and bind_call.
    # The latter drops only its explicit binding receiver, not a selector.
    def self.arguments(record,instruction,state,offset:0)
      a=instruction['args'];return unless CALLS.include?(instruction['op']) && a.is_a?(Array)
      n=%w[SEND0 SSEND0].include?(instruction['op']) ? 0 : a[2]
      return unless n.is_a?(Integer) && n.between?(0,255)
      positional=n&15;keywords=(n>>4)==0 ? 'none' : 'possible'
      if positional==15
        p=state && state[a[0]+1]
        return unless p.respond_to?(:has_first) && p.respond_to?(:second_present)
        return ArgumentPrefixRelations.from_array(p,keywords:keywords) if offset==0
        return ArgumentPrefixRelations.drop_selector(p,keywords:keywords) if offset==1
      elsif positional>=offset
        first=ArgumentPrefixRelations.slot(state && state[a[0]+1+offset],positional>offset)
        first['following']=ArgumentPrefixRelations.slot(state && state[a[0]+2+offset],positional>offset+1)
        first['keywords']=keywords;return first
      end
      nil
    end
    private
    def follow(record,index,value,name_states,successors,native_consumer,self_bound,descendants)
      rows=record['instructions'];uses=[];seen=Set.new
      queue=successors.call(index).map { |at|[at,{rows[index]['args'][0]=>value,0=>Receiver.new(bound:self_bound).freeze}] }
      until queue.empty?
        at,input=queue.shift;return nil if at==index || seen.length>=4096
        key=[at,input];next unless seen.add?(key)
        row=rows[at];op=row['op'];a=row['args'];state=input.dup
        aliases=input.select { |_,v|v.is_a?(Value) }.keys
        next if aliases.empty?
        captured=input.select { |_,v|v.is_a?(Value) || v.is_a?(Vector) }.keys
        return nil if FreshArrayHashcatNameFlow.send(:capture_census_conflict,record,descendants,captured.select { |slot|slot<record['nlocals'] })
        return nil if row.key?('core_operation') || row.key?('core_fixed')
        if op=='MOVE'
          state.delete(a[0]);state[a[0]]=input[a[1]] if input.key?(a[1])
        elsif op=='LOADSELF'
          state[a[0]]=Receiver.new(bound:self_bound).freeze
        elsif CALLS.include?(op)
          selector=record['symbols'][a[1]];n=%w[SEND0 SSEND0].include?(op) ? 0 : a[2]
          return nil if FactEffects::FRAME_PUBLICATION_SELECTORS.include?(selector)
          v=%w[SSEND SSEND0 SSENDB].include?(op) ? input[0] : input[a[0]]
          # Packed calls have argument, optional kwargs, then block registers.
          exposed= n&15==15 ? ((a[0]+1)...record['nregs']).to_a :
            ((a[0]+1)..(a[0]+(n&15)+(n>>4==15 ? 1 : 2*(n>>4))+(%w[SENDB SSENDB].include?(op) ? 1 : 0))).to_a
          return nil if exposed.any? { |slot|input[slot].is_a?(Value) }
          state.delete(a[0])
          if v.is_a?(Value)
            return nil unless a[0]>=record['nlocals']
            klass=v.kind==:method ? 'Method' : 'UnboundMethod'
            return nil unless native_consumer.call(klass,selector)
            if (v.kind==:method && %w[call []].include?(selector)) || (v.kind==:unbound && selector=='bind_call')
              offset=v.kind==:unbound ? 1 : 0
              receiver=v.receiver
              if offset==1
                candidate=(n&15)==15 ? input[a[0]+1]&.then { |p|p.is_a?(Vector) ? p.first : nil } : input[a[0]+1]
                receiver=candidate.is_a?(Receiver) ? candidate.bound : nil
              end
              uses << {value:v,receiver:receiver,instruction:row,
                arguments:self.class.arguments(record,row,name_states[at],offset:offset)}
            elsif v.kind==:unbound && selector=='bind' && n==1
              receiver=input[a[0]+1];state[a[0]]=Value.new(**v.to_h.merge(kind: :method,
                receiver:receiver.is_a?(Receiver) ? receiver.bound : nil)).freeze
            elsif v.kind==:method && selector=='unbind' && n==0
              state[a[0]]=Value.new(**v.to_h.merge(kind: :unbound,receiver:nil)).freeze
            elsif METADATA.include?(selector) && n==0
              # Metadata is read, with no invocation of the captured body.
            else
              return nil
            end
          end
          # Callback-writable argument vectors and copied receiver locals
          # are auxiliary facts, unlike immutable descriptor fields.
          state.delete_if { |slot,fact|fact.is_a?(Vector) || slot!=0 && fact.is_a?(Receiver) }
        elsif %w[ARRAY ARRAY2].include?(op)
          base=op=='ARRAY' ? a[0] : a[1];n=op=='ARRAY' ? a[1] : a[2]
          return nil if (base...(base+n)).any? { |slot|input[slot].is_a?(Value) }
          state.delete(a[0]);state[a[0]]=Vector.new(first:input[base]).freeze if n>0 && input[base].is_a?(Receiver)
        elsif op=='ARYCAT'
          return nil if input[a[0]].is_a?(Value) || input[a[0]+1].is_a?(Value)
          right=name_states[at] && name_states[at][a[0]+1]
          state.delete(a[0]) unless right && right.respond_to?(:token)
        elsif %w[RETURN RETURN_BLK BREAK RETSELF].include?(op)
          return nil if input[op=='RETSELF' ? 0 : a[0]].is_a?(Value)
          next
        elsif %w[RETNIL RETTRUE RETFALSE STOP].include?(op)
          next
        else
          effect=OpcodeRegisterEffects.describe(record,row)
          return nil unless effect.local_normal?
          effect.writes.each { |slot|state.delete(slot) }
        end
        successors.call(at).each { |dest|queue << [dest,state.dup] }
      end
      uses
    end
  end
end
