require 'minitest/autorun'
require_relative '../lowering'
require_relative '../selector_transfer'
require_relative '../../chiburu/lib/selector_execution_closure'
class WITSelectorTransferTest < Minitest::Test
 T=ChiburuWIT::SelectorTransfer
 IR=ChiburuWIT::IR
 def candidate
  context=ChiburuPrototype::SelectorExecutionClosure.allocate.send(:first_argument_context_manifest,nil)
  {'complete'=>true,'execution_selector_closure_complete'=>true,'roots'=>[{'reason'=>'root application call entry','first_argument_context'=>context}]}
 end
 def inventory(edges=[]);{'native_edges'=>edges};end
 def assembly(callback=false)
  fields=[ChiburuWIT::WireIR.function('wit_codec_test',[],[],[],callback ? [ChiburuWIT::WireIR.call('vm_send')] : [])]
  fields << ChiburuWIT::WireIR.function('vm_send',[],[],[],[]) if callback
  IR::Assembly.new(fields)
 end
 def test_top_entry_and_no_new_callback
  result=T.new(candidate,inventory,inventory,assembly)
  assert result.report['complete']
  assert_equal false,result.report['codec_ruby_reentry']
 end
 def test_hash_input_assumption_is_not_transferable
  c=candidate;c['roots'][0]['first_argument_context']['present']='finite'
  assert_raises(T::Rejected){T.new(c,inventory,inventory,assembly)}
 end
 def test_extra_native_selector_is_rejected
  edge={'owner'=>'vm_native_string_split_regexp','callee'=>'vm_send','classification'=>'finite_selector_superset','selector_role'=>'ruby_dispatch','selector_superset_names'=>['split_state']}
  assert_raises(T::Rejected){T.new(candidate,inventory,inventory([edge]),assembly)}
 end
 def test_verified_raw_entry_rename_is_not_a_new_edge
  edge={'owner'=>'$hce_raw_app_call','callee'=>'$vm_send','classification'=>'finite_selector_superset','selector_role'=>'ruby_dispatch','selector_superset_names'=>['call']}
  result=T.new(candidate,inventory([edge]),inventory([edge.merge('owner'=>'$wit_raw_app')]),assembly)
  assert result.report['complete']
 end
 def test_codec_cannot_dispatch_ruby
  assert_raises(T::Rejected){T.new(candidate,inventory,inventory,assembly(true))}
 end
 def test_incomplete_or_fallback_candidate_rejected
  c=candidate;c['complete']=false
  assert_raises(T::Rejected){T.new(c,inventory,inventory,assembly)}
  c=candidate;c['fallback']='unknown'
  assert_raises(T::Rejected){T.new(c,inventory,inventory,assembly)}
 end
 def test_finite_selector_narrowing_preserves_dispatch_and_lookup_obligations
  %w[finite_selector_superset metadata_only_lookup].each do |kind|
   edge={'owner'=>'$vm_core_try_conversion','callee'=>kind=='metadata_only_lookup' ? '$vm_lookup' : '$vm_send',
    'classification'=>kind,'selector_role'=>kind=='metadata_only_lookup' ? 'metadata_observation' : 'ruby_dispatch',
    'selector_expression'=>'(local.get $name)','selector_superset_names'=>%w[to_ary to_hash to_str]}
   narrowed=edge.merge('selector_superset_names'=>%w[to_ary to_hash])
   assert T.new(candidate,inventory([edge]),inventory([narrowed]),assembly).report['complete']
   assert_raises(T::Rejected){T.new(candidate,inventory([narrowed]),inventory([edge]),assembly)}
   assert_raises(T::Rejected){T.new(candidate,inventory([edge]),inventory([narrowed,narrowed]),assembly)}
   assert_raises(T::Rejected){T.new(candidate,inventory([edge]),inventory([narrowed.merge('owner'=>'$other')]),assembly)}
   assert_raises(T::Rejected){T.new(candidate,inventory([edge]),inventory([narrowed.merge('selector_superset_names'=>[])]),assembly)}
  end
 end
 def test_narrowed_lookup_cannot_change_selector_expression
  edge={'owner'=>'$conversion','callee'=>'$vm_lookup','classification'=>'metadata_only_lookup',
   'selector_role'=>'metadata_observation','selector_expression'=>'(local.get $name)','selector_superset_names'=>%w[to_ary to_hash]}
  changed=edge.merge('selector_expression'=>'(local.get $other)','selector_superset_names'=>['to_ary'])
  assert_raises(T::Rejected){T.new(candidate,inventory([edge]),inventory([changed]),assembly)}
 end

end
