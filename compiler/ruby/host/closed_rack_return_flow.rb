# frozen_string_literal: true
require_relative 'closed_rack_receiver_flow'
require_relative '../chiburu/lib/core_operations'
require_relative '../chiburu/lib/native_equality'
module ChiburuWIT
  # Normal-return facts for compiler-owned primitives. Exceptions are not
  # removed, and argument/receiver facts are not inferred from mere names.
  class ClosedRackReturnFlow < ClosedRackReceiverFlow
    INTEGER_RESULTS={
      '__core_array_length'=>['Array','length',0],
      '__core_hash_size'=>['Hash','size',0],
      '__core_string_length'=>['String','__string_length',0],
      '__core_string_bytesize'=>['String','__string_bytesize',0]
    }.transform_values(&:freeze).freeze
    def initialize(snapshot,**options)
      super
      @normal_returns={}
      @native_integer_conversion=unshadowed_integer_conversion?(snapshot)
      @barrier_sites={}
    end
    def summary
      super.merge('normal_return_contracts'=>@normal_returns.values,
        'native_lookup_barriers'=>@barrier_sites.values,
        'normal_return_scope'=>'internal length/size and unshadowed native __to_int normal returns')
    end
    def owners(id,pc)
      broad=super
      fact=facts(id)[pc]
      return broad unless broad && fact&.instance_type&.names==['Integer'] && @runtime_source_profile_verified
      record=@records.fetch(id);ins=record.fetch('instructions').find{|i|i['pc']==pc}
      selector=C::GenericReachability::SENDS.include?(ins['op']) ? record['symbols'][ins['args'][1]] : C::GenericReachability::IMPLICIT[ins['op']]
      return broad unless %w[< <= > >=].include?(selector) && C::NativeEquality::OWNERS.fetch(selector,[]).include?('Integer')
      # Match all potential lookup starts of the existing ancestry bound.
      # Keep Ruby redefinitions and descendant owners before the native barrier.
      permitted=Set.new
      @classes.each_key do |start|
        chain=constant_ancestors(start)
        return broad unless chain
        index=chain.index('Integer');next unless index
        return broad if chain[0..index].any?{|owner|Array(@classes[owner]['removed_native_methods']).include?(selector) || Array(@classes[owner]['undefined_methods']).include?(selector)}
        permitted.merge(chain[0..index])
      end
      @barrier_sites[[id,pc]]={'irep'=>id,'pc'=>pc,'selector'=>selector,'barrier'=>'Integer','excluded_owners'=>(broad-permitted).to_a.sort}
      broad & permitted
    end
    private
    def unshadowed_integer_conversion?(snapshot)
      name='__to_int'
      %w[methods core_methods method_native_aliases aot_lookup_methods].all? do |table|
        snapshot.fetch(table,{}).keys.none?{|key|key.split('#',2).last==name}
      end && snapshot.fetch('classes').values.all? do |row|
        %w[undefined_methods removed_native_methods].all?{|key|!Array(row[key]).include?(name)}
      end
    end
    def transfer(record,ins,state,constants_stable:)
      output=super
      name=ins['core_operation'];expected=INTEGER_RESULTS[name]
      if expected && @runtime_source_profile_verified && !ins.key?('core_fixed') &&
          %w[SEND SEND0 SSEND SSEND0].include?(ins['op']) &&
          C::CoreOperations::CATALOG.fetch(name)[0,3]==expected &&
          record.fetch('symbols')[ins['args'][1]]==expected[1] &&
          (ins['op'].end_with?('0') ? 0 : ins['args'][2])==expected[2]
        output[ins['args'][0]]=Fact.definitely_not_classref(reason:'compiler-owned primitive normal return').with_instance_type(C::InstanceType.nominal('Integer'))
        @normal_returns[[record['id'],ins['pc']]]={'irep'=>record['id'],'pc'=>ins['pc'],'operation'=>name,'return_type'=>'Integer'}
      end
      if @runtime_source_profile_verified && @native_integer_conversion &&
          %w[SEND0 SSEND0].include?(ins['op']) && !ins.key?('core_fixed') && !ins.key?('core_operation') &&
          record.fetch('symbols')[ins['args'][1]]=='__to_int'
        output[ins['args'][0]]=Fact.definitely_not_classref(reason:'unshadowed native conversion validates normal Integer result').with_instance_type(C::InstanceType.nominal('Integer'))
        @normal_returns[[record['id'],ins['pc']]]={'irep'=>record['id'],'pc'=>ins['pc'],'operation'=>'native __to_int','return_type'=>'Integer'}
      end
      output
    end
  end
end
