require_relative '../lib/chiburu/tasks'
require 'minitest/autorun'
class HashSelectionTest < Minitest::Test
 ROOT=File.expand_path('..',__dir__)
 def flags(source)
  bytes,err,status=Open3.capture3(ENV.fetch('MRBC'),'-o-','-',stdin_data:source)
  raise err unless status.success?
  Chiburu::Features.new(bytes).configuration(File.join(ROOT,'runtime'))
 end
 def test_literal_and_basic_access_do_not_require_extensions
  f=flags('h={"a"=>1};h["b"]=2;h["a"]')
  refute_includes f,'op_hash_ext'
  refute_includes f,'op_array_ext'
  refute_includes f,'op_range_api'
  refute_includes f,'op_numeric_math'
  refute_includes f,'op_hash_core'
  assert_includes f,'chiburu_core_50'
  assert_includes f,'chiburu_core_51'
  assert_empty f.grep(/\Achiburu_core_(?:11[3-9]|12[0-9]|13[0-2])\z/)
 end
 def test_internal_bodies_keep_the_evaluator_without_enumerable
  f=flags('h={"a"=>1};h["a"]')
  assert_includes f,'chiburu_core_35'
  assert_includes f,'op_iteration'
  refute_includes f,'op_enumerable'
  assert_includes f,'op_string_eql'
 end
 def test_hash_comparison_callback_respects_closed_key_types
  %w["key" 1 :key].each do |key|
   bytes,err,status=Open3.capture3(ENV.fetch('MRBC'),'-o-','-',stdin_data:"h={#{key}=>7};h[#{key}]")
   raise err unless status.success?
   context={closed_world:true,hash_heap_empty:true,collection_subclasses:false}
   selected=Chiburu::Features.new(bytes,type_context:context).configuration(File.join(ROOT,'runtime'))
   if key==':key'
    refute_includes selected,'op_string_eql'
   else
    assert_includes selected,'op_string_eql'
   end
   refute_includes selected,'op_enumerable'
  end
 end
 def test_hash_default_entries_are_selected_independently
  plain=flags('h={a:1};h.size')
  refute_includes plain,'op_hash_default_state'

  default=flags('{a:1}.default')
  assert_includes default,'op_hash_default_value'
  assert_includes default,'op_hash_default_proc_value'
  assert_includes default,'op_hash_default_state'
  refute_includes default,'op_hash_default_proc'
  refute_includes default,'op_hash_default_set'

  default_set=flags('h={};h.default=1')
  assert_includes default_set,'op_hash_default_set'
  assert_includes default_set,'op_hash_default_state'
  refute_includes default_set,'op_hash_default_proc'

  default_proc=flags('{a:1}.default_proc')
  assert_includes default_proc,'op_hash_default_proc'
  assert_includes default_proc,'op_hash_default_state'
  refute_includes default_proc,'op_hash_default_set'

  assert_includes flags('Hash.new(7).default'),'op_hash_default_state'
  assert_includes flags('Hash.new{|h,k|k}.default_proc'),'op_hash_default_proc'
  assert_includes flags('class H < Hash; end; H.new(7).default'),'op_hash_default_state'
 end

 def test_hash_replace_is_selected_independently
  plain=flags('h={a:1};h.size')
  refute_includes plain,'op_hash_replace'
  assert_includes flags('h={a:1};h.replace({b:2})'),'op_hash_replace'
  assert_includes flags('def copy_into(a,b);a.replace(b);end'),'op_hash_default_state'
  string_replace=flags(%q{'a'.replace('b')})
  refute_includes string_replace,'op_hash_replace'
  refute_includes string_replace,'op_hash_core'
 end

 def test_hash_delete_is_selected_from_hash_core_body
  plain=flags('h={a:1};h.size')
  deleted=flags('{a:1}.delete(:a)')
  refute_includes plain,'op_hash_delete'
  assert_includes deleted,'op_hash_delete'
 end

 def test_hash_shift_is_selected_independently
  refute_includes flags('h={a:1};h.size'),'op_hash_shift'
  assert_includes flags('{a:1}.shift'),'op_hash_shift'
 end

 def test_hash_to_a_is_selected_independently
  refute_includes flags('h={a:1};h.size'),'op_hash_to_a'
  assert_includes flags('{a:1}.to_a'),'op_hash_to_a'
 end

 def test_hash_key_query_is_selected_independently
  refute_includes flags('h={a:1};h.size'),'op_hash_key_query'
  %w[key? has_key? include? member?].each do |name|
   assert_includes flags("{a:1}.#{name}(:a)"),'op_hash_key_query'
  end
 end

 def test_hash_store_reuses_index_set
  direct=flags('h={};h[:a]=1')
  store=flags('h={};h.store(:a,1)')
  refute_includes direct,'op_hash_store'
  refute_includes store,'op_hash_store'
  assert_includes direct,'op_hash_frozen'
  assert_includes store,'op_hash_frozen'
  refute_includes direct,'op_hash_freeze'
  refute_includes store,'op_hash_freeze'
  assert_includes store,'op_hash'
  assert_includes store,'chiburu_core_51'
  assert_includes store,'op_hash_append'
  assert_includes store,'op_hash_update'
  refute_includes store,'op_hash_core'
 end

 def test_hash_assoc_and_rassoc_are_selected_independently
  plain=flags('h={a:1};h[:a]')
  refute_includes plain,'op_hash_assoc'
  refute_includes plain,'op_hash_rassoc'
  assoc=flags('{a:1}.assoc(:a)')
  assert_includes assoc,'op_hash_assoc'
  refute_includes assoc,'op_hash_rassoc'
  rassoc=flags('{a:1}.rassoc(1)')
  assert_includes rassoc,'op_hash_rassoc'
  refute_includes rassoc,'op_hash_assoc'
 end

 def test_hash_freeze_and_frozen_are_selected_independently
  plain=flags('h={a:1};h.size')
  refute_includes plain,'op_hash_freeze'
  refute_includes plain,'op_hash_frozen'
  freeze=flags('h={a:1};h.freeze')
  assert_includes freeze,'op_hash_freeze'
  refute_includes freeze,'op_hash_frozen'
  frozen=flags('h={a:1};h.frozen?')
  assert_includes frozen,'op_hash_frozen'
  refute_includes frozen,'op_hash_freeze'
 end

 def test_hash_coarse_groups_are_split
  {
   'def f(h);h.clear;end' => 'op_hash_clear',
   'def f(h);h.dup;end' => 'op_hash_copy',
   'def f(h);h.key(1);end' => 'op_hash_key',
   'def f(h);h.values;end' => 'op_hash_values'
  }.each do |source,feature|
   selected=flags(source)
   assert_includes selected,feature
   refute_includes selected,'op_hash_api'
   refute_includes selected,'op_hash_read'
  end
 end

 def test_hash_to_h_is_its_own_feature
  selected=flags('def f(h);h.to_h;end')
  assert_includes selected,'op_hash_to_h'
  refute_includes selected,'op_hash_api'
  refute_includes selected,'op_hash_read'
 end

 def test_hash_merge_and_flatten_use_core_when_named
  merge=flags('def f(h,o);h.merge(o);end')
  merge_bang=flags('def f(h,o);h.merge!(o);end')
  flatten=flags('def f(h);h.flatten;end')
  assert_includes merge,'chiburu_core_55'
  refute_includes merge,'op_hash_merge_fallback'
  assert_includes merge_bang,'chiburu_core_113'
  refute_includes merge_bang,'op_hash_merge_fallback'
  assert_includes flatten,'chiburu_core_118'
  refute_includes flatten,'op_hash_flatten_fallback'
 end

 def test_hash_object_id_uses_common_reflect
  selected=flags('def f(h);h.object_id;end')
  assert_includes selected,'op_reflect'
  refute selected.any?{|f|f.start_with?('op_hash_')}, selected.grep(/^op_hash_/).inspect
 end

 def test_explicit_extensions_keep_their_individual_ireps
  {'compact'=>115,'invert'=>119,'transform_keys'=>126,'transform_values'=>128}.each do |name,index|
   selected=flags("{1=>2}.#{name}")
   assert_includes selected,"chiburu_core_#{index}"
   refute_includes selected,'op_hash_ext'
  end
 end
 def test_opcode_comparisons_are_not_lost
  {'<='=>121,'<'=>122,'>='=>123,'>'=>124}.each do |operator,index|
   selected=flags("{1=>2} #{operator} {1=>2}")
   assert_includes selected,"chiburu_core_#{index}"
   refute_includes selected,'op_hash_ext'
  end
 end
 def test_unresolved_send_retains_extensions
  selected=flags('def run(h,n);h.public_send(n);end;run({},ARGV[0])')
  assert_includes selected,'chiburu_core_115'
  refute_includes selected,'op_hash_ext'
 end
 def test_symbol_proc_retains_extensions_even_without_literal_name
  selected=flags('s=("com"+"pact").to_sym;s.to_proc.call({1=>nil})')
  assert_includes selected,'chiburu_core_115'
  refute_includes selected,'op_hash_ext'
 end
 def test_unknown_block_argument_retains_extensions
  selected=flags('def apply(h,&b);b.call(h);end;s=("com"+"pact").to_sym;apply({},&s)')
  assert_includes selected,'chiburu_core_115'
  refute_includes selected,'op_hash_ext'
 end

  def test_hash_entry_iteration_keeps_iteration_without_enumerable_api
    refute_includes flags('{a:1}'), 'op_enumerable'
    selected=flags('{a:1}.each_pair { |k,v| k }')
    refute_includes selected, 'op_enumerable'
    assert_includes selected, 'op_iteration'
    refute_includes selected, 'op_object'
  end

end
