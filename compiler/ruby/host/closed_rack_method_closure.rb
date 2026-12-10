# frozen_string_literal: true
require_relative '../chiburu/lib/native_block_conversion'
require_relative '../chiburu/lib/native_values'
require_relative 'native_callback_interfaces'
require_relative 'native_iteration_effects'
require_relative 'native_enumeration_demand'
require_relative 'fixed_helper_demand'
require_relative 'native_enumerator_steps'
require_relative 'closed_rack_call_receivers'
require_relative 'native_block_demand'
require_relative 'closed_rack_normal_flow'
module ChiburuWIT
 # A bounded selector closure inside the already checked Rack data domain.
 # Native names are a candidate seed, never a certificate: the actual final
 # compiler emission must independently cover every native execution edge.
 module ClosedRackMethodClosure
  C=ChiburuPrototype
  NATIVE_NAMES=%w[keys values size call arity encode! __array_enum_step == eql? hash
   __to_int to_ary to_hash to_str frozen? length [] is_a? << nil? join replace
   equal? block_given? []= has_key? __delete __string_bytesize __string_length
   __string_codepoint __string_binary_copy __string_encode __string_binary?
   __string_ascii? __string_force_encoding __string_empty __string_byte
   __string_setbyte __string_decode __string_char_slice __string_slice
   __string_mutable __string_replace __string_add __string_chr __string_utf8_chr
   __string_unicode_case __string_succ_info __string_float __symbol_text
   __string_intern to_proc initialize __to_str to_int __array_initialize_convert
   __array_initialize_convert_fill to_a inspect to_s singleton_method_added
   method_added extended included prepended inherited method_missing === exception].freeze
  OPS=%w[ENTER LOADSELF MOVE SEND0 LOADI8 STRING HASH ARRAY RETURN SSEND SETIV
   LOADI_0 GETCONST SEND GETIDX BLOCK SENDB SETIDX LOADI_1 LOADI_3 JMPIF LOADFALSE
   LOADTRUE GETIV JMPNOT EQ AREF GE LOADI16 LE EXCEPT LOADSYM RAISEIF JMP LOADNIL
   SSEND0 GETIDX0 ADDI GT SSENDB RETSELF SUBI NOP SUBILV JMPUW LOADI_2 RETURN_BLK
   LT ADD STRCAT RETFALSE ADDILV RETTRUE ARRAY2 LOADI_4 LOADI_5 LOADI_6 LOADI_7
   SUB RETNIL ARYCAT BLKPUSH BLKCALL MUL KEY_P KARG KEYEND LOADI__1 DIV GETUPVAR
   SETUPVAR LOADI32 LOADINEG LOADL JMPNIL LAMBDA BREAK RESCUE MATCHERR].freeze
  FORBIDDEN=(C::GenericReachability::REFLECTION-%w[enum_for]+%w[to_proc]).uniq.freeze
  module_function
  def reject!(reason) = raise(Unsupported,reason)
  class Unsupported < StandardError; end

  def analyze(snapshot, universe:, roots:, canonical_core:, core_scopes:, iteration_receivers: {}, reason_dump: nil)
   validate_binding!
   NativeCallbackInterfaces.validate!
   NativeEnumerationDemand.validate!(snapshot)
   NativeEnumeratorSteps.validate!
   NativeBlockDemand.validate!(snapshot)
   reject!('unreviewed caller-frame effects') unless C::NativeCallFrameEffects.reviewed? &&
    C::NativeBlockConversion.reviewed? && C::NativeCallFrameEffects.unpublished_frame?(snapshot) &&
    C::NativeConstantMutationEffects.runtime_source_identity['supported']
   records=snapshot.fetch('ireps').to_h{|r|[r.fetch('id'),r]}
   allowed=universe.to_set
   maps=snapshot.fetch('core_methods').to_a+snapshot.fetch('methods').to_a
   by_name=maps.group_by{|key,id|key.split('#',2).last}
   selectors=Set.new;global_selectors=Set.new
   enum_names=NativeEnumerationDemand.implicit_selectors.to_set
   reject!('native enum catalog can activate an unclosed API') unless (enum_names & (FORBIDDEN+%w[to_enum enum_for]).to_set).empty?
   queue=roots.uniq;keep=Set.new;enum_sites=[];block_sites=[];iteration_sites=[]
   record_reason=->(id,reason) do
    if reason_dump && allowed.include?(id)
     list=(reason_dump[id] ||= []);list<<reason unless list.include?(reason)
    end
   end
   roots.each{|id|record_reason.call(id,{'kind'=>'explicit_root'})} if reason_dump
   add_name=->(name,reason=nil,owners=nil) do
    reject!('malformed selector') unless name.is_a?(String) && !name.empty?
    if NativeEnumeratorSteps::SELECTORS.include?(name)
     add_name.call(NativeEnumeratorSteps::HELPER,reason_dump && reason.merge('kind'=>'enum_step_consumer','via_selector'=>name))
    end
    targets=Array(by_name[name])
    targets=targets.select{|key,id|owners.include?(key.split('#',2).first)} if owners
    targets.each{|key,id|record_reason.call(id,reason.merge('selector'=>name,'mapping'=>key))} if reason_dump
    selectors.add(name)
    if owners || global_selectors.add?(name)
     targets.each{|key,id|queue<<id if allowed.include?(id)}
    end
   end
   (NATIVE_NAMES-[NativeEnumeratorSteps::HELPER,'to_proc']).each{|name|add_name.call(name,reason_dump && {'kind'=>'native_seed'})}
   enum_names.each{|name|add_name.call(name,reason_dump && {'kind'=>'enum_implicit_producer'})}
   seed_roots=queue.uniq.sort
   block_flow=C::BlockArgumentFlow.new(snapshot)
   fixed_scope=FixedHelperDemand.scope(snapshot,universe)
   receiver_flow=ClosedRackNormalFlow.scoped(snapshot).prepare_contexts(snapshot)
   until queue.empty?
    id=queue.pop;next unless keep.add?(id)
    reject!('method closure escapes the checked data domain') unless allowed.include?(id)
    record=records.fetch(id)
    queue.concat(record.fetch('children'))
    record.fetch('children').each{|child|record_reason.call(child,{'kind'=>'child','from_irep'=>id})} if reason_dump
    record.fetch('instructions').each_with_index do |ins,index|
     op=ins.fetch('op')
     reject!('unsupported method-closure opcode: '+op) unless OPS.include?(op)
     if (target=FixedHelperDemand.target(fixed_scope,record,ins))
      queue<<target
      record_reason.call(target,{'kind'=>'fixed_call','from_irep'=>id,'pc'=>ins['pc'],'target'=>ins['core_fixed']})
      next
     end
     name=C::GenericReachability::SENDS.include?(op) ? record.fetch('symbols').fetch(ins.fetch('args')[1]) : C::GenericReachability::IMPLICIT[op]
     produced=nil;block_kind=%w[SEND SEND0 SSEND SSEND0].include?(op) ? 'nil' : 'unknown'
     reject!('reachable dynamic or reflective API: '+name) if name && FORBIDDEN.include?(name)
     if %w[to_enum enum_for].include?(name)
      produced=enumerator_name(record,index)
      reject!('unresolved enumerator name') unless produced
      reject!('enumerator activates an unclosed API: '+produced) if FORBIDDEN.include?(produced) || %w[to_enum enum_for].include?(produced)
      enum_names<<produced;add_name.call(produced,reason_dump && {'kind'=>'enum_producer','from_irep'=>id,'pc'=>ins['pc']})
      enum_sites<<{'irep'=>id,'pc'=>ins['pc'],'selector'=>produced}
     end
     if %w[SENDB SSENDB].include?(op)
      literal=C::NativeBlockConversion.adjacent_literal(snapshot:snapshot,record:record,instruction:ins)
      if literal && literal['kind']=='nil_or_proc'
       block_kind=record.fetch('instructions')[index-1]['op']=='LOADNIL' ? 'nil' : 'Proc'
       block_sites<<{'irep'=>id,'pc'=>ins['pc'],'basis'=>'adjacent_literal'}
      else
       operand=block_flow.send(:explicit_block_operand_register,ins)
       fact=block_flow.prove(record:record,instruction:ins,operand_register:operand,
        source_bound_entry:true,preserve_callback_locals:true)
       reject!('unresolved physical block operand at '+id.to_s+':'+ins['pc'].to_s+': '+fact.reason.to_s) unless fact.supported?
       block_sites<<{'irep'=>id,'pc'=>ins['pc'],'basis'=>'caller_frame_block_flow','possible_kinds'=>fact.possible_kinds}
      end
     end
     next unless name
     receiver=iteration_receivers[[id,ins['pc']]]
     owners=ClosedRackCallReceivers.owners(snapshot,receiver)
     if receiver=='Integer' && C::NativeEquality::OWNERS.fetch(name,[]).include?('Integer')
      owners=['Integer']
     end
     # A globally selected name has already retained every owner. Refining
     # another site of that name cannot remove any body from this closure.
     owners ||= receiver_flow.owners(id,ins['pc']) unless global_selectors.include?(name)
     add_name.call(name,reason_dump && {'kind'=>C::GenericReachability::SENDS.include?(op) ? 'send' : 'implicit','from_irep'=>id,'pc'=>ins['pc'],'receiver'=>receiver,'receiver_owners'=>owners&.to_a&.sort},owners)
     effect=NativeIterationEffects.assess(selector:name,receiver:iteration_receivers[[id,ins['pc']]],block:block_kind,mode:produced)
     iteration_sites<<effect.merge('irep'=>id,'pc'=>ins['pc']) if effect
     callbacks=effect ? effect.fetch('callbacks') : NativeCallbackInterfaces.callbacks(name)
     callbacks=NativeEnumerationDemand.callbacks(name,callbacks)
     callbacks=NativeEnumeratorSteps.callbacks(name,callbacks)
     if effect
      iteration_sites[-1]['callbacks']=callbacks
      iteration_sites[-1]['deferred_callbacks']=NativeEnumeratorSteps.callbacks(name,NativeEnumerationDemand.callbacks(name,effect.fetch('deferred_callbacks')))
     end
     callbacks.each do |callback|
      owners=effect && NativeIterationEffects.callback_owners(snapshot,effect,callback)
      add_name.call(callback,reason_dump && {'kind'=>'native_callback','from_irep'=>id,'pc'=>ins['pc'],'via_selector'=>name},owners)
     end
     NativeEnumeratorSteps.callbacks(name,NativeEnumerationDemand.callbacks(name,Array(effect && effect['deferred_callbacks']))).each{|callback|add_name.call(callback,reason_dump && {'kind'=>'deferred_native_callback','from_irep'=>id,'pc'=>ins['pc'],'via_selector'=>name})}
    end
   end
   validate_core_constants!(snapshot,canonical_core,keep.to_a,core_scopes)
   validate_binding!
   {'supported'=>true,'complete'=>true,'retained_ireps'=>keep.to_a.sort,
    'roots'=>seed_roots,'explicit_roots'=>roots.uniq.sort,
    'candidate_removed_ireps'=>records.keys.sort-keep.to_a,
    'selector_names'=>selectors.to_a.sort,'enumerator_names'=>enum_names.to_a.sort,
    'enumerator_producers'=>enum_sites,'physical_block_sites'=>block_sites,
    'base_retained_count'=>universe.size,'removed_from_base_count'=>universe.size-keep.size,
    'native_verification_required'=>true,'deletion_authority'=>false,
    'native_callback_interfaces'=>NativeCallbackInterfaces.summary,
    'native_iteration_sites'=>iteration_sites,
    'native_enumeration_demand'=>NativeEnumerationDemand.summary,
    'native_enumerator_steps'=>NativeEnumeratorSteps.summary(selectors),
    'native_block_demand'=>NativeBlockDemand.summary,
    'receiver_flow'=>receiver_flow.summary,
    'scope'=>'checked Rack data domain; all selector owners within prior executable bound; full children and reached fixed helpers'}
  rescue Unsupported,KeyError,TypeError,ArgumentError => error
   {'supported'=>false,'reason'=>error.message,'deletion_authority'=>false}
  end

  # Method-body identity does not establish constant lookup identity. Bind the
  # queried names across canonical core scopes separately, including a new
  # inner constant that would shadow an inherited exception/class reference.
  # The only supported ordinary instance is Enumerable's bare Object sentinel;
  # foreign classes, ivars, singleton dispatch and descriptors are excluded.
  def validate_core_constants!(snapshot,canonical,universe,scopes)
   records=snapshot.fetch('ireps').to_h{|r|[r.fetch('id'),r]}
   names=universe.flat_map do |id|
    r=records.fetch(id)
    r.fetch('instructions').filter_map{|i|r.fetch('symbols').fetch(i.fetch('args')[1]) if %w[GETCONST GETMCNST].include?(i['op'])}
   end.uniq
   actual_objects=snapshot.fetch('objects').to_h{|o|[o.fetch('id'),o]}
   expected_objects=canonical.fetch('objects').to_h{|o|[o.fetch('id'),o]}
   normalize=->(value,objects,scope,name) do
    if value.is_a?(Hash) && value.keys==['ref']
     object=objects.fetch(value.fetch('ref'))
     if object['kind']=='ClassRef'
      ['ClassRef',object.fetch('name')]
     elsif scope=='Enumerable' && name=='NONE' && object['kind']=='Instance' &&
       object['class']=='Object' && object['ivars']=={} &&
       (object.keys-%w[id kind frozen class ivars shape_id]).empty?
      ['bare_core_sentinel','Object',object.fetch('frozen')]
     else
      reject!('unmodeled core heap constant: '+scope+'::'+name)
     end
    elsif value.nil? || value==true || value==false || value.is_a?(Integer)
     value
    else
     reject!('unmodeled core constant value')
    end
   end
   scopes.each do |scope|
    row=canonical.fetch('classes').fetch(scope,{})
    expected=row.fetch('constants',{})
    actual=snapshot.fetch('classes').fetch(scope,{}).fetch('constants',{})
    names.each do |name|
     reject!('core constant lookup changed: '+scope+'::'+name) unless expected.key?(name)==actual.key?(name)
     next unless expected.key?(name)
     reject!('core constant value changed: '+scope+'::'+name) unless normalize.call(expected.fetch(name),expected_objects,scope,name)==normalize.call(actual.fetch(name),actual_objects,scope,name)
    end
   end
   true
  end

  # Only a literal definition with an uninterrupted MOVE-only path to arg[0].
  # A branch/handler entry into that path cannot borrow its symbol witness.
  def enumerator_name(record,index)
   rows=record.fetch('instructions');ins=rows.fetch(index);a,b,c=ins.fetch('args')
   count=%w[SEND0 SSEND0].include?(ins['op']) ? 0 : c
   return 'each' if count==0
   return unless count.is_a?(Integer) && count.between?(1,14)
   target=a+1;producer=nil
   (index-1).downto(0) do |i|
    row=rows.fetch(i)
    if row['op']=='LOADSYM' && row['args'][0]==target
     producer=i;break
    end
    return unless row['op']=='MOVE' && row['args'][0]!=target
   end
   return unless producer
   protected_pcs=rows[(producer+1)..index].map{|row|row.fetch('pc')}.to_set
   return if record.fetch('catch_handlers').any?{|h|protected_pcs.include?(h.fetch('target'))}
   rows.each_with_index do |row,i|
    next unless C::CallableBodyClosure::BRANCHES.include?(row['op'])
    offset=%w[JMP JMPUW].include?(row['op']) ? 0 : 1
    raw=row.fetch('args').fetch(offset)
    next_pc=rows[i+1]&.fetch('pc') || record.fetch('ilen')
    target=next_pc+(raw>=32_768 ? raw-65_536 : raw)
    return if protected_pcs.include?(target)
   end
   record.fetch('symbols').fetch(rows.fetch(producer).fetch('args')[1])
  rescue KeyError,IndexError,TypeError,NoMethodError
   nil
  end

  # Called only with the inventory independently produced by finish!'s actual
  # compiler-bound AssemblyEmission. Deserialized reports never select bodies.
  def verify_native!(snapshot, proof, report)
   validate_binding!
   NativeCallbackInterfaces.validate!
   NativeEnumerationDemand.validate!(snapshot)
   NativeEnumeratorSteps.validate!
   NativeBlockDemand.validate!(snapshot)
   reject!('native Enumerator consumer proof changed') unless proof['native_enumerator_steps']==NativeEnumeratorSteps.summary(proof.fetch('selector_names'))
   reject!('native Enumerator producer proof changed') unless proof['native_enumeration_demand']==NativeEnumerationDemand.summary
   produced=proof.fetch('enumerator_producers').map{|site|site.fetch('selector')}
   reject!('uncovered Enumerator producer target') unless
    proof.fetch('enumerator_names')==(NativeEnumerationDemand.implicit_selectors+produced).uniq.sort &&
    (proof.fetch('enumerator_names')-proof.fetch('selector_names')).empty?
   reject!('native callback interface proof changed') unless proof['native_callback_interfaces']==NativeCallbackInterfaces.summary
   reject!('method closure lacks final native inventory') unless proof['supported'] &&
    report.dig('coverage','native_runtime_edge_coverage_complete') &&
    report.dig('coverage','unresolved_finite_symbol_id_count')==0 &&
    report.fetch('unsupported_call_syntax_sites').empty? && report.fetch('native_indirect_edges').empty?
   rows=report.fetch('native_edges')
   finite=rows.select{|row|row['selector_role']=='ruby_dispatch' && row['selector_superset_names'].is_a?(Array)}
   forbidden=finite.flat_map{|row|row.fetch('selector_superset_names')}.uniq & (FORBIDDEN-%w[to_proc])
   reject!('unclosed native API: '+forbidden.join(',')) unless forbidden.empty?
   inactive=NativeEnumeratorSteps.inactive_native_selectors!(proof.fetch('selector_names'),finite)
   inactive+=NativeBlockDemand.inactive_native_selectors!(proof,finite)
   missing=finite.flat_map{|row|row.fetch('selector_superset_names')}.uniq-proof.fetch('selector_names')-inactive
   reject!('uncovered native selector: '+missing.join(',')) unless missing.empty?
   forwarding=C::NativeReentryActivationContracts.forwarding_inventory(rows)
   reject!('unbound incoming selector forwarding') unless forwarding['complete']
   ledger=report.fetch('native_reentry_activation_contracts')
   reject!('unknown native selector producer') unless ledger.fetch('unmatched_rows').empty? && ledger.fetch('duplicate_site_ids').empty?
   contracts=ledger.fetch('contracts')
   reject!('native producer family changed') unless contracts.map{|r|r.fetch('id')}.sort==C::NativeReentryActivationContracts::RETENTION_FAMILY_IDS.sort
   contracts.each do |row|
    actual=row.fetch('actual_owner_counts');maximum=row.fetch('expected_owner_counts')
    reject!('native producer multiplicity changed') unless actual.all?{|owner,count|count<=maximum.fetch(owner,0)} &&
     row.fetch('actual_row_count')==actual.values.sum && row.fetch('site_bindings').size==actual.values.sum
    if actual.values.sum>0
     reject!('unbound native producer helper') unless row['helper_source_binding_complete']
    end
   end
   producer_ids=rows.select{|row|row['classification']=='producer_dependent_dynamic_edge'}.map{|row|row.fetch('site_id')}.sort
   reject!('native producer census incomplete') unless producer_ids==contracts.flat_map{|row|row.fetch('site_bindings').map{|r|r.fetch('site_id')}}.sort
   conversions=finite.select{|row|row.fetch('selector_superset_names').include?('to_proc')}
   reject!('unreviewed native block conversion') unless conversions.all?{|row|row.values_at('owner','callee','selector_superset_names')==['$vm_send','$vm_send',['to_proc']]} && conversions.size<=1
   reject!('saved executable descriptor entered method closure') if snapshot.fetch('objects').any?{|o|%w[NativeProc Closure Enumerator Frame CallFrame Continuation Binding].include?(o['kind']) || o.key?('method_value')}
   validate_binding!
   {'complete'=>true,'finite_selector_count'=>finite.flat_map{|row|row['selector_superset_names']}.uniq.size,
    'inactive_guarded_native_selectors'=>inactive,
    'producer_callsite_count'=>producer_ids.size,'incoming_forwarding_complete'=>true,
    'producer_domains'=>{'object_send_api_dispatch'=>'no reached send API',
     'method_descriptor_call_dispatch'=>'no saved descriptor or reached producer API',
     'active_method_super_dispatch'=>'no reached SUPER',
     'symbol_to_proc_callback'=>'no explicit to_proc; all guest block operands nil/Proc',
     'enumerator_method_dispatch'=>'reviewed implicit native producers plus all reached literal producer targets'},
    'deletion_authority'=>false}
  end

  MODULES=[self,C::BlockArgumentFlow,C::NativeBlockConversion,C::NativeCallFrameEffects,
   C::NativeConstantMutationEffects,C::CallableBodyClosure,C::HandlerFreePrefix,
   C::ClosureValues,C::ClosureValues::PositionalEntry,C::GenericReachability,C::NativeValues,
   C::NativeReentryActivationContracts,NativeCallbackInterfaces,NativeIterationEffects,NativeEnumerationDemand,C::NativeTypedEnumeratorFlow,C::RbsTypeContracts,FixedHelperDemand,C::FixedCoreCallFrames,NativeEnumeratorSteps,ClosedRackCallReceivers,NativeBlockDemand,ClosedRackReceiverFlow,ClosedRackReturnFlow,ClosedRackValueFlow,ClosedRackElementFlow,ClosedRackNormalFlow,ClosedRackNormalCFG,C::OpcodeRegisterEffects,C::NativeSelfClassResult,C::CoreOperations,C::NativeEquality,C::ConstructorReceiverFlow,C::ReceiverDispatchContext,C::InstanceType,C::FactEffects].freeze
  def binding
   mods=(MODULES+MODULES.flat_map{|mod|mod.constants(false).filter_map{|name|value=mod.const_get(name,false);value if value.is_a?(Module) && value.name&.start_with?(mod.name+'::')}}).uniq
   mods.map do |mod|
    [mod,(mod.instance_methods(false)+mod.private_instance_methods(false)).uniq.sort.map{|n|mod.instance_method(n)},
     mod.singleton_methods(false).sort.map{|n|mod.method(n)},
     mod.constants(false).reject{|name|name==:BINDING}.sort.map{|name|value=mod.const_get(name,false);[name,value,value.is_a?(Module) ? nil : Marshal.dump(value)]}]
   end+[Marshal.dump(C::NativeReentryActivationContracts.dsl),Chiburu::OPCODES,Marshal.dump(Chiburu::OPCODES)]
  end
  def source_binding
   methods=MODULES.flat_map{|mod|(mod.instance_methods(false)+mod.private_instance_methods(false)).uniq.map{|n|mod.instance_method(n)}+mod.singleton_methods(false).map{|n|mod.method(n)}}
   paths=methods.filter_map{|m|m.source_location&.first}+[__FILE__,NativeCallbackInterfaces::PATH,C::NativeReentryActivationContracts::DSL_PATH,File.expand_path('../chiburu/lib/opcodes.rb',__dir__)]
   paths.uniq.sort.to_h{|path|[path,Digest::SHA256.file(path).hexdigest]}
  end
  def validate_binding!
   reject!('method-closure analysis implementation changed') unless binding==BINDING
  end
  BINDING=binding.freeze
 end
end
