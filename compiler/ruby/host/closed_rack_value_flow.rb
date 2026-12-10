# frozen_string_literal: true
require_relative 'closed_rack_return_flow'
module ChiburuWIT
  class ClosedRackValueFlow < ClosedRackReturnFlow
    PRIMITIVES=%w[Integer Float String Array Hash Range Proc Symbol NilClass TrueClass FalseClass].freeze
    def initialize(snapshot,**options)
      super
      @physical_preservations=Set.new;@value_sites={};@predecessors={};@constant_sites={}
    end
    def summary
      super.merge('physical_local_preservations'=>@physical_preservations.to_a.sort,
        'value_transfers'=>@value_sites.values,'constant_sites'=>@constant_sites.values)
    end
    private
    def primitive_type(fact)
      fact&.instance_type if fact&.instance_type && (fact.instance_type.names-PRIMITIVES).empty?
    end
    def clear_after_callback(output,record,**options)
      cleared=super
      ins=options[:instruction]
      return cleared unless ins && @self_fact_survives_callbacks && C::NativeSelfClassResult.reviewed? &&
        C::NativeSelfClassResult.declaration['normal_callback_preservation']['opcodes'].include?(ins['op']) &&
        !ins.key?('core_fixed')
      destination=ins['args'][0]
      output.each_with_index do |fact,slot|
        next unless slot<destination && slot<record['nlocals'] && primitive_type(fact)
        next if @setupvar_targets.any?{|target,_writer,_pc|target==[record['id'],slot]}
        # Preserve only the physical nominal type. Constant identities,
        # symbol contents and mutable collection elements do not cross here.
        cleared[slot]=Fact.top(reason:'unchanged physical local; complete capture census').with_instance_type(fact.instance_type)
        @physical_preservations.add([record['id'],ins['pc'],slot])
      end
      if @normal_returns.key?([record['id'],ins['pc']]) && output[destination]&.instance_type
        cleared[destination]=output[destination]
      end
      cleared
    end
    def integer_binary?(record,ins,state)
      return false unless %w[ADD SUB MUL DIV].include?(ins['op'])
      a=ins['args'][0]
      return false unless [state[a],state[a+1]].all?{|f|f&.instance_type&.names==['Integer']}
      selector=C::GenericReachability::IMPLICIT.fetch(ins['op'])
      owners=@context_resolver.possible_lookup_owners(@context_resolver.for_mapping('Integer#_'))
      return false unless owners
      %w[methods core_methods method_native_aliases aot_lookup_methods].all? do |table|
        @snapshot_values.fetch(table,{}).keys.none?{|key|owner,name=key.split('#',2);name==selector && owners.include?(owner)}
      end && owners.all?{|owner|%w[undefined_methods removed_native_methods].all?{|key|!Array(@classes[owner][key]).include?(selector)}}
    end
    def prepare_contexts(snapshot)
      @snapshot_values=snapshot
      super
    end
    public :prepare_contexts
    private
    def lexical_scopes(id,seen=[])
      return nil if seen.include?(id)
      @snapshot_values.fetch('irep_nesting',{})[id.to_s] || (@lexical_parent[id] && lexical_scopes(@lexical_parent[id],seen+[id]))
    end
    def class_constant(record,name)
      nesting=lexical_scopes(record['id'])
      return unless nesting.is_a?(Array) && !nesting.empty? && nesting.all?{|scope|constant_ancestors(scope)&.include?('Object')}
      value=@classes.fetch('Object').fetch('constants',{})[name]
      objects=@snapshot_values.fetch('objects').to_h{|o|[o['id'],o]}
      target=value.is_a?(Hash) && objects[value['ref']]
      return unless target && target['kind']=='ClassRef' && @classes.key?(target['name'])
      return unless @classes.values.all? do |row|
        constants=row.fetch('constants',{})
        !constants.key?(name) || constants[name]==value
      end
      Fact.exact_classrefs([target['name']])
    end
    def refine_symbol_edge(record,index,target,state,successors)
      output=super
      rows=record['instructions'];branch=rows[index]
      return output unless @runtime_source_profile_verified && index>=3 && %w[JMPIF JMPNOT].include?(branch['op']) && successors[index]&.length==2
      move,constant,send=rows[(index-3)...index]
      return output unless move['op']=='MOVE' && constant['op']=='GETCONST' && send['core_operation']=='__core_type' && send['op']=='SEND' && send['args'][2]==1
      a=send['args'][0];source=move['args'][1]
      return output unless move['args'][0]==a && constant['args'][0]==a+1 && branch['args'][0]==a && source!=a && source!=a+1
      predecessors=@predecessors[record['id']] ||= successors.each_with_object(Hash.new{|h,k|h[k]=[]}){|(from,tos),h|tos.each{|to|h[to]<<from}}
      return output unless ((index-2)..index).all?{|n|predecessors[n]==[n-1]}
      klass=class_constant(record,record['symbols'][constant['args'][1]])
      return output unless klass&.exact_classrefs? && klass.classrefs.length==1 && PRIMITIVES.include?(klass.classrefs[0])
      taken=target!=index+1;positive=branch['op']=='JMPIF' ? taken : !taken
      return output unless positive
      refined=Fact.top(reason:'positive compiler-owned type guard').with_instance_type(C::InstanceType.nominal(klass.classrefs[0]))
      output.dup.tap{|values|values[source]=refined}
    end
    def fresh_decode_read?(record,ins)
      return false unless ins['op']=='GETIDX0'
      rows=record['instructions'];index=rows.index(ins);register=ins['args'][1]
      cfg=@callable_body_closure.analyze_record(record)
      return false unless cfg.complete?
      pcs=rows.each_with_index.to_h{|i,n|[i['pc'],n]};pcs[record['ilen']]=rows.length
      preds=Hash.new{|h,k|h[k]=[]}
      cfg.reachable_indices.each do |n|
        result=@callable_body_closure.send(:successors,record,n,pcs)
        return false if result[:error]
        result[:indices].each{|target|preds[target]<<n}
      end
      # Only a fresh two-Integer result on an uninterrupted local path. No
      # mutable Array content is cached across an alias, branch or callback.
      n=index
      8.times do
        return false unless n.positive? && preds[n]==[n-1]
        previous=rows[n-1];args=previous['args']
        if previous['op']=='MOVE'
          register=args[1] if args[0]==register
        elsif previous['core_operation']=='__core_string_decode' && args[0]==register &&
            %w[SEND SSEND].include?(previous['op']) && args[2]==1 && record['symbols'][args[1]]=='__string_decode'
          owners=@context_resolver.possible_lookup_owners(@context_resolver.for_mapping('Array#_'))
          return false unless owners
          return %w[methods core_methods method_native_aliases aot_lookup_methods].all?{|table|@snapshot_values.fetch(table,{}).keys.none?{|key|owner,name=key.split('#',2);name=='[]' && owners.include?(owner)}} &&
            owners.all?{|owner|%w[undefined_methods removed_native_methods].all?{|key|!Array(@classes[owner][key]).include?('[]')}}
        else
          effect=C::OpcodeRegisterEffects.describe(record,previous)
          return false unless effect.local_normal? && !effect.writes.include?(register)
        end
        n-=1
      end
      false
    end
    def transfer(record,ins,state,constants_stable:)
      output=super
      if @runtime_source_profile_verified && fresh_decode_read?(record,ins)
        output[ins['args'][0]]=Fact.definitely_not_classref.with_instance_type(C::InstanceType.nominal('Integer'))
        @value_sites[[record['id'],ins['pc']]]={'irep'=>record['id'],'pc'=>ins['pc'],'basis'=>'fresh native decode tuple element zero'}
      end
      if @runtime_source_profile_verified && ins['op']=='GETCONST'
        fact=class_constant(record,record['symbols'][ins['args'][1]])
        if fact
          output[ins['args'][0]]=fact
          @constant_sites[[record['id'],ins['pc']]]={'irep'=>record['id'],'pc'=>ins['pc'],'classrefs'=>fact.classrefs}
        end
      end
      if @runtime_source_profile_verified && integer_binary?(record,ins,state)
        output[ins['args'][0]]=Fact.definitely_not_classref.with_instance_type(C::InstanceType.nominal('Integer'))
        @value_sites[[record['id'],ins['pc']]]={'irep'=>record['id'],'pc'=>ins['pc'],'basis'=>'Integer pair normal arithmetic'}
      end
      if @runtime_source_profile_verified && ins['core_operation']=='__core_nil' && !ins.key?('core_fixed') && %w[SEND0 SSEND0].include?(ins['op']) && record['symbols'][ins['args'][1]]=='nil?'
        receiver=state[ins['op'].start_with?('SSEND') ? 0 : ins['args'][0]]
        type=primitive_type(receiver)
        if type
          choices=type.names.map{|n|n=='NilClass'}.uniq
          if choices.length==1
            output[ins['args'][0]]=Fact.definitely_not_classref.with_instance_type(C::InstanceType.nominal(choices[0] ? 'TrueClass' : 'FalseClass'))
            @normal_returns[[record['id'],ins['pc']]]={'irep'=>record['id'],'pc'=>ins['pc'],'operation'=>'__core_nil','return_type'=>choices[0] ? 'TrueClass' : 'FalseClass'}
          end
        end
      end
      output
    end
  end
end
