# frozen_string_literal: true
require_relative 'closed_rack_element_flow'
module ChiburuWIT
  # Normal successors only. Exception handlers still use the existing
  # incomplete-CFG fallback; no exceptional edge or runtime instruction is erased.
  class ClosedRackNormalCFG < ChiburuPrototype::CallableBodyClosure
    def initialize(snapshot,enabled:)
      super(snapshot);@enabled=enabled
    end
    private
    def successors(record,index,by_pc)
      ins=record['instructions'][index]
      if @enabled && %w[SSEND SSEND0].include?(ins['op']) && !ins.key?('core_fixed') && !ins.key?('core_operation') &&
          %w[raise].include?(record['symbols'][ins['args'][1]])
        return {indices:[]}
      end
      super
    end
  end
  class ClosedRackNormalFlow < ClosedRackElementFlow
    def initialize(snapshot,**options)
      super
      @body_returns={};@analyzing=Set.new;@normal_calls={}
      @native_raise=unshadowed_raise?(snapshot) && @runtime_source_profile_verified
      @strict_method_returns=@runtime_source_profile_verified && C::FixedCoreCallFrames.current?
      @callable_body_closure=ClosedRackNormalCFG.new(snapshot,enabled:@native_raise)
    end
    def facts(id)
      return {} if @analyzing.include?(id)
      return super if @site_facts.key?(id)
      @analyzing.add(id)
      begin
        super
      ensure
        @analyzing.delete(id)
      end
    end
    def summary
      super.merge('native_raise_stops_normal_flow'=>@native_raise,'body_return_uses'=>@normal_calls.values,'strict_method_return_binding'=>@strict_method_returns)
    end
    private
    def unshadowed_raise?(s)
      names=%w[raise method_missing]
      %w[methods core_methods method_native_aliases aot_lookup_methods].all?{|table|s.fetch(table,{}).keys.none?{|key|names.include?(key.split('#',2).last)}} &&
        s.fetch('classes').values.all?{|r|%w[undefined_methods removed_native_methods native_methods].all?{|key|(Array(r[key])&names).empty?}}
    end
    def body_return(id)
      return nil if @analyzing.include?(id)
      record=@records[id]
      return unless @strict_method_returns && record && record['children']==[] && record['catch_handlers']==[] && record['instructions'].none?{|i|%w[BREAK].include?(i['op'])}
      facts(id)
      complete=@summaries.find{|row|row['irep']==id}&.fetch('complete')
      return unless complete
      cfg=@callable_body_closure.analyze_record(record);return unless cfg.complete?
      returns=cfg.reachable_indices.filter_map do |n|
        i=record['instructions'][n]
        @body_returns[[id,i['pc']]] if %w[RETURN RETURN_BLK RETSELF RETNIL RETTRUE RETFALSE].include?(i['op'])
      end
      expected=cfg.reachable_indices.count{|n|%w[RETURN RETURN_BLK RETSELF RETNIL RETTRUE RETFALSE].include?(record['instructions'][n]['op'])}
      return if expected.zero? || returns.size!=expected || returns.any?{|f|!f.instance_type}
      returns.reduce{|a,b|a.join(b)}.instance_type
    end
    def index_body(receiver)
      return unless receiver&.instance_type&.names==['String']
      owners=@context_resolver.possible_lookup_owners(@context_resolver.for_mapping('String#_'));return unless owners
      maps=@snapshot_values.fetch('core_methods',{}).merge(@snapshot_values.fetch('methods',{}))
      id=maps['String#index'];return unless id
      candidates=%w[methods core_methods].flat_map{|table|@snapshot_values.fetch(table,{}).select{|key,_|owner,name=key.split('#',2);name=='index' && owners.include?(owner)}.values}.uniq
      return unless candidates==[id]
      return unless %w[method_native_aliases aot_lookup_methods].all?{|table|@snapshot_values.fetch(table,{}).keys.none?{|key|owner,name=key.split('#',2);name=='index' && owners.include?(owner)}}
      return unless owners.all?{|owner|%w[undefined_methods removed_native_methods native_methods].all?{|key|!Array(@classes[owner][key]).include?('index')}}
      id
    end
    def refine_symbol_edge(record,index,target,state,successors)
      output=super;rows=record['instructions'];branch=rows[index]
      return output unless @runtime_source_profile_verified && index>=2 && %w[JMPIF JMPNOT].include?(branch['op']) && successors[index]&.length==2
      move,call=rows[(index-2)...index]
      return output unless move['op']=='MOVE' && call['core_operation']=='__core_nil' && call['op']=='SEND0' && record['symbols'][call['args'][1]]=='nil?'
      a=call['args'][0];source=move['args'][1]
      return output unless move['args'][0]==a && branch['args'][0]==a && a!=source
      predecessors=successors.each_with_object(Hash.new{|h,k|h[k]=[]}){|(from,tos),h|tos.each{|to|h[to]<<from}}
      return output unless predecessors[index]==[index-1] && predecessors[index-1]==[index-2]
      type=primitive_type(state[source]);return output unless type
      taken=target!=index+1;is_nil=branch['op']=='JMPIF' ? taken : !taken
      rows_type=type.alternatives.select{|r|(r['name']=='NilClass')==is_nil}
      return output if rows_type.empty?
      refined=Fact.top(reason:'compiler-owned nil guard edge').with_instance_type(C::InstanceType.new(alternatives:rows_type))
      output.dup.tap{|values|values[source]=refined}
    end
    def transfer(record,ins,state,constants_stable:)
      if %w[RETURN RETURN_BLK RETSELF RETNIL RETTRUE RETFALSE].include?(ins['op'])
        fact=case ins['op']
        when 'RETURN','RETURN_BLK' then state[ins['args'][0]]
        when 'RETSELF' then state[0]
        else Fact.definitely_not_classref.with_instance_type(C::InstanceType.nominal({'RETNIL'=>'NilClass','RETTRUE'=>'TrueClass','RETFALSE'=>'FalseClass'}.fetch(ins['op'])))
        end
        key=[record['id'],ins['pc']]
        @body_returns[key]=@body_returns.key?(key) ? @body_returns[key].join(fact) : fact
      end
      output=super
      if @runtime_source_profile_verified && %w[SEND SSEND].include?(ins['op']) && ins['args'][2].is_a?(Integer) && ins['args'][2].between?(1,2) &&
          !ins.key?('core_fixed') && !ins.key?('core_operation') && record['symbols'][ins['args'][1]]=='index'
        receiver=state[ins['op']=='SSEND' ? 0 : ins['args'][0]]
        id=index_body(receiver)
        type=body_return(id) if id
        if type
          output[ins['args'][0]]=Fact.top(reason:'all-entry body normal returns').with_instance_type(type)
          @normal_returns[[record['id'],ins['pc']]]={'irep'=>record['id'],'pc'=>ins['pc'],'operation'=>'String#index body summary','return_type'=>type.names}
          @normal_calls[[record['id'],ins['pc']]]={'irep'=>record['id'],'pc'=>ins['pc'],'target'=>id,'return_type'=>type.names,'argument_context'=>'unknown all entries'}
        end
      end
      output
    end
  end
end
