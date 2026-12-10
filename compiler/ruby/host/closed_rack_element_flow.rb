# frozen_string_literal: true
require_relative 'closed_rack_value_flow'
module ChiburuWIT
  class ClosedRackElementFlow < ClosedRackValueFlow
    def initialize(snapshot,**options)
      super
      @element_sites={};@wrapper_sites={};@integer_pairs={};@metadata_checks={};@cfg_predecessors={}
    end
    def summary
      super.merge('element_reads'=>@element_sites.values,'wrapper_returns'=>@wrapper_sites.values)
    end
    def owners(id,pc)
      broad=super
      return broad unless broad && @runtime_source_profile_verified
      type=facts(id)[pc]&.instance_type
      return broad unless type&.names==%w[Integer NilClass]
      ins=@records.fetch(id)['instructions'].find{|i|i['pc']==pc}
      return broad unless %w[LT LE GT GE].include?(ins['op']) && native_integer_comparison?(ins)
      permitted=Set.new
      @classes.each_key do |start|
        chain=constant_ancestors(start);return broad unless chain
        index=chain.index('Integer');permitted.merge(chain[0..index]) if index
      end
      nil_owners=@context_resolver.possible_lookup_owners(@context_resolver.for_mapping('NilClass#_'))
      return broad unless nil_owners
      @barrier_sites[[id,pc]]={'irep'=>id,'pc'=>pc,'barrier'=>'Integer with NilClass error path','excluded_owners'=>(broad-permitted-nil_owners).to_a.sort}
      broad & (permitted | nil_owners)
    end
    private
    def array_get_native?
      return @metadata_checks[:array_read] if @metadata_checks.key?(:array_read)
      @metadata_checks[:array_read]=compute_array_get_native
    end
    def compute_array_get_native
      owners=@context_resolver.possible_lookup_owners(@context_resolver.for_mapping('Array#_'))
      return false unless owners
      %w[methods core_methods method_native_aliases aot_lookup_methods].all?{|table|@snapshot_values.fetch(table,{}).keys.none?{|key|owner,name=key.split('#',2);name=='[]' && owners.include?(owner)}} &&
        owners.all?{|owner|%w[undefined_methods removed_native_methods].all?{|key|!Array(@classes[owner][key]).include?('[]')}}
    end
    def fresh_decode_read?(record,ins)
      return super unless ins['op']=='GETIDX'
      rows=record['instructions'];index=rows.index(ins);register=ins['args'][0]
      key=rows[index-1] if index.positive?
      return false unless key && %w[LOADI_0 LOADI_1].include?(key['op']) && key['args']==[register+1]
      cfg=@callable_body_closure.analyze_record(record)
      return false unless cfg.complete?
      pcs=rows.each_with_index.to_h{|row,n|[row['pc'],n]};pcs[record['ilen']]=rows.length
      preds=Hash.new{|h,k|h[k]=[]}
      cfg.reachable_indices.each do |n|
        result=@callable_body_closure.send(:successors,record,n,pcs)
        return false if result[:error]
        result[:indices].each{|target|preds[target]<<n}
      end
      n=index
      8.times do
        return false unless n.positive? && preds[n]==[n-1]
        previous=rows[n-1];args=previous['args']
        if previous['op']=='MOVE'
          register=args[1] if args[0]==register
        elsif previous['core_operation']=='__core_string_decode' && args[0]==register &&
            %w[SEND SSEND].include?(previous['op']) && args[2]==1 && record['symbols'][args[1]]=='__string_decode'
          if array_get_native?
            @element_sites[[record['id'],ins['pc']]]={'irep'=>record['id'],'pc'=>ins['pc'],'index'=>key['op']=='LOADI_0' ? 0 : 1}
            return true
          end
          return false
        elsif previous['op']=='GETIDX0' && args[1]==register && args[0]!=register && array_get_native?
          # Retrospectively the traced producer proves this is the same
          # fresh tuple. Index zero is a read with no conversion or callback.
          nil
        elsif %w[LT LE GT GE EQ].include?(previous['op']) && @integer_pairs[[record['id'],previous['pc']]]==true && args[0]!=register
          nil
        else
          effect=C::OpcodeRegisterEffects.describe(record,previous)
          return false unless effect.local_normal? && !effect.writes.include?(register)
        end
        n-=1
      end
      false
    end
    def no_conversion_shadow?(selector)
      key=[:conversion,selector]
      return @metadata_checks[key] if @metadata_checks.key?(key)
      @metadata_checks[key]=compute_no_conversion_shadow(selector)
    end
    def compute_no_conversion_shadow(selector)
      %w[methods core_methods].all? do |table|
        @snapshot_values.fetch(table,{}).all? do |key,id|
          next true unless key.split('#',2).last==selector
          row=@records[id]
          key=='String#__to_str' && row && row['children']==[] && row['catch_handlers']==[] &&
            row['instructions'].map{|i|i.values_at('op','args')}==[['ENTER',[0]],['RETSELF',[]]]
        end
      end && %w[method_native_aliases aot_lookup_methods].all?{|table|@snapshot_values.fetch(table,{}).keys.none?{|key|key.split('#',2).last==selector}} &&
        @classes.values.all?{|row|%w[undefined_methods removed_native_methods native_methods].all?{|key|!Array(row[key]).include?(selector)}}
    end
    def tiny_integer_wrapper?(id)
      key=[:wrapper,id]
      return @metadata_checks[key] if @metadata_checks.key?(key)
      @metadata_checks[key]=compute_tiny_integer_wrapper(id)
    end
    def compute_tiny_integer_wrapper(id)
      row=@records[id]
      return false unless row && row['children']==[] && row['catch_handlers']==[]
      entry,call,ret=row['instructions']
      return false unless row['instructions'].length==3 && entry.values_at('op','args')==['ENTER',[0]] &&
        call['op']=='SSEND0' && !call.key?('core_fixed') && INTEGER_RESULTS.key?(call['core_operation']) &&
        ret.values_at('op','args')==['RETURN',[call['args'][0]]]
      expected=INTEGER_RESULTS.fetch(call['core_operation'])
      row['symbols'][call['args'][1]]==expected[1] && C::CoreOperations::CATALOG.fetch(call['core_operation'])[0,3]==expected
    end
    def string_integer_wrapper?(receiver,selector)
      return false unless receiver&.instance_type&.names==['String']
      key=[:string_wrapper,selector]
      return @metadata_checks[key] if @metadata_checks.key?(key)
      @metadata_checks[key]=compute_string_integer_wrapper(selector)
    end
    def compute_string_integer_wrapper(selector)
      owners=@context_resolver.possible_lookup_owners(@context_resolver.for_mapping('String#_'))
      return false unless owners
      root="String##{selector}";maps=@snapshot_values.fetch('methods',{}).merge(@snapshot_values.fetch('core_methods',{}))
      return false unless maps.key?(root) && tiny_integer_wrapper?(maps[root])
      return false unless %w[methods core_methods].all?{|table|@snapshot_values.fetch(table,{}).all?{|key,id|owner,name=key.split('#',2);name!=selector || !owners.include?(owner) || tiny_integer_wrapper?(id)}}
      return false unless %w[method_native_aliases aot_lookup_methods].all?{|table|@snapshot_values.fetch(table,{}).keys.none?{|key|owner,name=key.split('#',2);name==selector && owners.include?(owner)}}
      owners.all?{|owner|%w[undefined_methods removed_native_methods native_methods].all?{|key|!Array(@classes[owner][key]).include?(selector)}}
    end
    def native_integer_comparison?(ins)
      selector=C::GenericReachability::IMPLICIT[ins['op']]
      key=[:integer_comparison,selector]
      return @metadata_checks[key] if @metadata_checks.key?(key)
      @metadata_checks[key]=compute_native_integer_comparison(ins)
    end
    def compute_native_integer_comparison(ins)
      selector=C::GenericReachability::IMPLICIT[ins['op']]
      return false unless C::NativeEquality::OWNERS.fetch(selector,[]).include?('Integer')
      @classes.each_key do |start|
        chain=constant_ancestors(start);return false unless chain
        index=chain.index('Integer');next unless index
        prefix=chain[0..index]
        return false unless %w[methods core_methods method_native_aliases aot_lookup_methods].all?{|table|@snapshot_values.fetch(table,{}).keys.none?{|key|owner,name=key.split('#',2);name==selector && prefix.include?(owner)}}
        return false unless prefix.all?{|owner|%w[undefined_methods removed_native_methods native_methods].all?{|key|!Array(@classes[owner][key]).include?(selector)}}
      end
      true
    end
    def ordinary_type_guard?
      return @metadata_checks[:type_guard] if @metadata_checks.key?(:type_guard)
      @metadata_checks[:type_guard]=compute_ordinary_type_guard
    end
    def compute_ordinary_type_guard
      names=%w[is_a? method_missing]
      %w[methods core_methods method_native_aliases aot_lookup_methods].all?{|table|@snapshot_values.fetch(table,{}).keys.none?{|key|names.include?(key.split('#',2).last)}} &&
        @classes.values.all?{|row|%w[undefined_methods removed_native_methods native_methods].all?{|key|(Array(row[key])&names).empty?}}
    end
    def refine_symbol_edge(record,index,target,state,successors)
      output=super
      rows=record['instructions'];branch=rows[index]
      return output unless @runtime_source_profile_verified && index>=3 && %w[JMPIF JMPNOT].include?(branch['op']) && successors[index]&.length==2
      move,constant,send=rows[(index-3)...index]
      return output unless move['op']=='MOVE' && constant['op']=='GETCONST' && send['op']=='SEND' && send['args'][2]==1 &&
        !send.key?('core_fixed') && !send.key?('core_operation') && record['symbols'][send['args'][1]]=='is_a?' && ordinary_type_guard?
      a=send['args'][0];source=move['args'][1]
      return output unless move['args'][0]==a && constant['args'][0]==a+1 && branch['args'][0]==a && source!=a && source!=a+1
      predecessors=@predecessors[record['id']] ||= successors.each_with_object(Hash.new{|h,k|h[k]=[]}){|(from,tos),h|tos.each{|to|h[to]<<from}}
      return output unless ((index-2)..index).all?{|n|predecessors[n]==[n-1]}
      klass=class_constant(record,record['symbols'][constant['args'][1]])
      return output unless klass&.exact_classrefs? && klass.classrefs.length==1 && PRIMITIVES.include?(klass.classrefs[0])
      taken=target!=index+1;positive=branch['op']=='JMPIF' ? taken : !taken
      return output unless positive
      refined=Fact.top(reason:'positive unshadowed native type guard').with_instance_type(C::InstanceType.nominal(klass.classrefs[0]))
      output.dup.tap{|values|values[source]=refined}
    end
    def transfer(record,ins,state,constants_stable:)
      if %w[LT LE GT GE EQ].include?(ins['op'])
        a=ins['args'][0];key=[record['id'],ins['pc']]
        value=[state[a],state[a+1]].all?{|f|f&.instance_type&.names==['Integer']} && native_integer_comparison?(ins)
        @integer_pairs[key]=@integer_pairs.key?(key) ? @integer_pairs[key] && value : value
      end
      output=super
      if @runtime_source_profile_verified && ins['core_operation']=='__core_string_byte' && !ins.key?('core_fixed') &&
          %w[SEND SSEND].include?(ins['op']) && ins['args'][2]==1 && record['symbols'][ins['args'][1]]=='__string_byte' &&
          C::CoreOperations::CATALOG.fetch('__core_string_byte')[0,3]==['String','__string_byte',1]
        type=C::InstanceType.new(alternatives:%w[Integer NilClass].map{|n|{'name'=>n,'args'=>[]}})
        output[ins['args'][0]]=Fact.definitely_not_classref.with_instance_type(type)
        @normal_returns[[record['id'],ins['pc']]]={'irep'=>record['id'],'pc'=>ins['pc'],'operation'=>'__core_string_byte','return_type'=>['Integer','NilClass']}
      end
      return output unless @runtime_source_profile_verified && %w[SEND0 SSEND0].include?(ins['op']) && !ins.key?('core_fixed') && !ins.key?('core_operation')
      selector=record['symbols'][ins['args'][1]]
      receiver=state[ins['op'].start_with?('SSEND') ? 0 : ins['args'][0]]
      name=if selector=='__to_str' && no_conversion_shadow?(selector)
        'String'
      elsif string_integer_wrapper?(receiver,selector)
        'Integer'
      end
      if name
        output[ins['args'][0]]=Fact.definitely_not_classref.with_instance_type(C::InstanceType.nominal(name))
        @normal_returns[[record['id'],ins['pc']]]={'irep'=>record['id'],'pc'=>ins['pc'],'operation'=>selector,'return_type'=>name}
        @wrapper_sites[[record['id'],ins['pc']]]={'irep'=>record['id'],'pc'=>ins['pc'],'selector'=>selector,'return_type'=>name}
      end
      output
    end
  end
end
