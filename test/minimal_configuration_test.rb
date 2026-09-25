# frozen_string_literal: true
require 'minitest/autorun'
require 'tmpdir'
require 'open3'
require_relative '../lib/chiburu/tasks'

class MinimalConfigurationTest < Minitest::Test
  def test_error_details_without_modules_compiles_and_runs
    check_program("42") { |flags| assert_includes flags, "op_object"; refute_includes flags, "op_mixin" }
  end

  def test_array_without_internal_methods_or_send_runs
    check_program("value = [1,2]; 42") { |flags| assert_empty flags.grep(/\Achiburu_core_/); refute_includes flags, "op_send" }
  end

  def test_hash_without_internal_methods_or_send_runs
    check_program("value = {a: 1}; 42") do |flags|
      assert_empty flags.grep(/\Achiburu_core_/)
      refute_includes flags, "op_send"
      refute_includes flags, "op_enumerable"
    end
  end

  def test_utf8_string_size_avoids_extension_bundles
    check_program('"あいう".size', expected: 3) do |flags|
      refute_includes flags, 'op_symbol_length'
      refute_includes flags, 'op_symbol_empty'
      %w[op_symbol_ext op_string_ext op_enumerable op_range op_float].each { |flag| refute_includes flags, flag }
    end
  end

  def test_symbol_length_without_symbol_constant
    check_program(':あいう.length', expected: 3) do |flags|
      assert_includes flags, 'op_symbol_length'
      refute_includes flags, 'op_symbol_empty'
      refute_includes flags, 'op_symbol_ext'
    end
  end

  def test_empty_symbol_without_symbol_constant
    check_program(':"".empty?', expected: 1) do |flags|
      assert_includes flags, 'op_symbol_empty'
      refute_includes flags, 'op_symbol_length'
      refute_includes flags, 'op_symbol_ext'
    end
  end

  def test_size_with_unknown_receiver
    check_program('def measure(value); value.size; end; measure(:あいう)', expected: 3) do |flags|
      assert_includes flags, 'op_symbol_length'
      refute_includes flags, 'op_symbol_empty'
      refute_includes flags, 'op_symbol_ext'
    end
  end

  def test_symbol_length_through_send
    check_program(':あいう.__send__(:length)', expected: 3) { |flags| assert_includes flags, 'op_public_send' }
  end

  def test_custom_size_method
    check_program('class Sized; def size; 42; end; end; Sized.new.size') { |flags| assert_includes flags, 'op_def' }
  end

  def test_symbol_size_reflection
    check_program(':abc.respond_to?(:size)', expected: 1) do |flags|
      assert_includes flags, 'op_symbol_length'
      refute_includes flags, 'op_symbol_empty'
      refute_includes flags, 'op_symbol_ext'
    end
  end

  def test_string_empty_query
    check_program('"".empty?', expected: 1) { |flags| refute_includes flags, 'op_symbol_ext' }
    check_program('"x".empty?', expected: 0) { |flags| refute_includes flags, 'op_symbol_ext' }
  end

  def test_symbol_size_arity_error
    check_program('begin; :abc.size(1); rescue ArgumentError; 42; end') do |flags|
      assert_includes flags, 'op_symbol_length'
      refute_includes flags, 'op_symbol_empty'
    end
  end

  def test_class_query_without_kernel_conversions
    check_program('42.is_a?(Integer)', expected: 1) { |flags| Chiburu::Features::KERNEL_CONVERSION_CORE_FEATURES.values.each { |flag| refute_includes flags, flag } }
  end

  def test_type_query_entries_are_independent
    check_program('42.is_a?(Integer)', expected: 1) do |flags|
      assert_includes flags, 'op_type_is_a'
      refute_includes flags, 'op_type_instance_of'
      refute_includes flags, 'op_type_ancestors'
    end
    check_program('42.kind_of?(Integer)', expected: 1) do |flags|
      assert_includes flags, 'op_type_is_a'
      refute_includes flags, 'op_type_instance_of'
      refute_includes flags, 'op_type_ancestors'
    end
    check_program('42.instance_of?(Integer)', expected: 1) do |flags|
      assert_includes flags, 'op_type_instance_of'
      refute_includes flags, 'op_type_is_a'
      refute_includes flags, 'op_type_ancestors'
    end
    check_program('Integer.ancestors[0] == Integer ? 42 : 0') do |flags|
      assert_includes flags, 'op_type_ancestors'
      refute_includes flags, 'op_type_is_a'
      refute_includes flags, 'op_type_instance_of'
    end
  end

  def test_type_is_a_preserves_numeric_ancestry
    check_program('1.kind_of?(Numeric) ? 42 : 0') do |flags|
      assert_includes flags, 'op_type_is_a'
      refute_includes flags, 'op_type_instance_of'
      refute_includes flags, 'op_type_ancestors'
    end
  end

  def test_type_is_a_preserves_kernel_membership
    check_program('Object.new.kind_of?(Kernel) ? 42 : 0') do |flags|
      assert_includes flags, 'op_type_is_a'
      refute_includes flags, 'op_type_instance_of'
      refute_includes flags, 'op_type_ancestors'
    end
  end

  def test_type_is_a_preserves_user_class_ancestry
    check_program('class A; end; class B < A; end; B.new.is_a?(A) ? 42 : 0') do |flags|
      assert_includes flags, 'op_type_is_a'
      refute_includes flags, 'op_type_instance_of'
      refute_includes flags, 'op_type_ancestors'
    end
  end

  def test_type_instance_of_preserves_exact_user_class
    check_program('class A; end; class B < A; end; b=B.new; b.instance_of?(B) && !b.instance_of?(A) ? 42 : 0') do |flags|
      assert_includes flags, 'op_type_instance_of'
      refute_includes flags, 'op_type_is_a'
      refute_includes flags, 'op_type_ancestors'
    end
  end

  def test_type_ancestors_preserves_user_class_chain
    check_program('class A; end; class B < A; end; a=B.ancestors; a[0] == B && a[1] == A ? 42 : 0') do |flags|
      assert_includes flags, 'op_type_ancestors'
      refute_includes flags, 'op_type_is_a'
      refute_includes flags, 'op_type_instance_of'
    end
  end

  def test_type_is_a_preserves_included_module_membership
    check_program('module M; end; class C; include M; end; C.new.is_a?(M) ? 42 : 0') do |flags|
      assert_includes flags, 'op_type_is_a'
      assert_includes flags, 'op_mixin'
      refute_includes flags, 'op_type_instance_of'
      refute_includes flags, 'op_type_ancestors'
    end
  end

  def test_internal_type_query_dependency_is_body_local
    check_program('[1].concat([2]).size', expected: 2) do |flags|
      assert_includes flags, 'op_type_is_a'
      assert_includes flags, 'chiburu_core_23'
      refute_includes flags, 'op_string_append'
      refute_includes flags, 'op_type_instance_of'
      refute_includes flags, 'op_type_ancestors'
    end
    check_program('1.upto(2) { |_| }; 42') do |flags|
      refute_includes flags, 'op_type_is_a'
      refute_includes flags, 'op_type_instance_of'
      refute_includes flags, 'op_type_ancestors'
    end
  end

  def test_kernel_conversion_is_still_callable
    check_program('Integer("42")') do |flags|
      assert_includes flags, 'chiburu_core_226'
      assert_includes flags, 'op_kernel_parse_integer'
      refute_includes flags, 'chiburu_core_227'
    end
  end

  def test_computed_conversion_name_with_class_reference
    check_program('Integer; name="Int"+"eger"; __send__(name,"42")') { |flags| assert_includes flags, 'chiburu_core_226' }
  end


  def test_kernel_native_entries_are_independent
    check_program('def f; __method__ == :f ? 42 : 0; end; f') do |flags|
      assert_includes flags, 'op_kernel_method_name'
      refute_includes flags, 'op_kernel_callee_name'
    end
    check_program('def f; __callee__ == :f ? 42 : 0; end; f') do |flags|
      assert_includes flags, 'op_kernel_callee_name'
      refute_includes flags, 'op_kernel_method_name'
    end
    check_program('begin; fail "x"; rescue RuntimeError; 42; end') do |flags|
      assert_includes flags, 'op_kernel_fail'
    end
  end

  def test_hash_singleton_method_compiles_and_runs_when_needed
    check_program('h={}; def h.answer; 42; end; h.answer') do |flags|
      assert_includes flags, 'op_hash_singleton'
    end
  end

  def test_string_frozen_query_compiles_and_runs_when_needed
    check_program('s="x"; s.frozen? ? 0 : 42') do |flags|
      assert_includes flags, 'op_string_frozen'
    end
  end

  def test_scalar_and_symbol_inspect_compile_and_run_after_split
    source = '1.inspect == "1" && nil.inspect == "nil" && true.inspect == "true" && false.inspect == "false" && :a.inspect == ":a" ? 42 : 0'
    check_program(source) do |flags|
      assert_includes flags, 'op_integer_inspect'
      assert_includes flags, 'op_nil_inspect'
      assert_includes flags, 'op_bool_inspect'
      assert_includes flags, 'op_symbol_inspect'
    end
  end

  def test_integer_bitwise_entries_compile_independently
    {
      'def f(x,y); x & y; end; f(5,3)' => [1, 'op_integer_and'],
      'def f(x,y); x | y; end; f(5,2)' => [7, 'op_integer_or'],
      'def f(x,y); x ^ y; end; f(5,3)' => [6, 'op_integer_xor'],
      'def f(x); ~x; end; f(5)' => [-6, 'op_integer_not'],
      'def f(x,y); x << y; end; f(5,1)' => [10, 'op_integer_lshift'],
      'def f(x,y); x >> y; end; f(5,1)' => [2, 'op_integer_rshift']
    }.each do |source, (expected, feature)|
      check_program(source, expected: expected) { |flags| assert_includes flags, feature }
    end
  end

  def test_module_const_defined_compiles_without_other_constant_query_features
    check_program('Module.new.const_defined?(:X) ? 0 : 42') do |flags|
      assert_includes flags, 'op_module_const_defined'
      refute_includes flags, 'op_module_const_get'
      refute_includes flags, 'op_module_const_set'
      refute_includes flags, 'op_module_remove_const'
    end
  end

  def test_string_succ_compiles_without_internal_nextchar_feature
    check_program('"a".succ == "b" ? 42 : 0') do |flags|
      assert_includes flags, 'op_string_succ'
      refute_includes flags, 'op_string_nextchar'
    end
  end

  def test_range_base_entries_compile_and_run_after_split
    source = 'r=1...3; r.begin==1 && r.end==3 && r.exclude_end? && r.include?(2) && r.member?(2) && !(r===3) ? 42 : 0'
    check_program(source) do |flags|
      expected = %w[op_range_begin op_range_end op_range_exclude_end op_range_include op_range_member op_range_case_equal]
      assert_equal expected.sort, (flags & expected).sort
    end
  end

  def test_hash_each_pair_without_enumerable_api
    check_program('total=0; {a:20,b:22}.each_pair { |_,v| total+=v }; total') do |flags|
      assert_includes flags, 'op_iteration'
      refute_includes flags, 'op_enumerable'
    end
  end

  def check_program(text, expected: 42)
    root=File.expand_path('..',__dir__)
    Dir.mktmpdir do |dir|
      source=File.join(dir,'literal.rb');mrb=File.join(dir,'literal.mrb');wasm=File.join(dir,'literal.wasm')
      File.write(source,text)
      _,error,status=Open3.capture3(ENV.fetch('MRBC','mrbc'),'-o',mrb,source)
      assert status.success?,error
      flags=Chiburu::Features.new(File.binread(mrb)).configuration(File.join(root,'runtime'),error_details:true)
      yield flags
      libraries = flags.any? { |flag| %w[op_integer_pow op_numeric_ceil op_numeric_floor op_numeric_round op_numeric_truncate op_numeric_divmod op_numeric_mod op_numeric_div op_numeric_ceildiv op_numeric_pow].include?(flag) } ? ['--extern', "libm=#{root}/.build/libm.rlib"] : []
      _,error,status=Open3.capture3(ENV.fetch('RUSTC','rustc'),*Chiburu::Tasks.rust_flags,*libraries,*flags.flat_map{|f| ['--cfg',f]},File.join(root,'runtime/src/lib.rs'),'-o',wasm)
      assert status.success?,error
      script=<<~JS
        const fs=require('node:fs');
        (async()=>{
          const {instance}=await WebAssembly.instantiate(fs.readFileSync(process.argv[1]),{});
          const e=instance.exports,b=fs.readFileSync(process.argv[2]);
          new Uint8Array(e.memory.buffer).set(b,e.program_ptr());
          require('node:assert/strict').equal(e.run(b.length),#{expected}n);
        })().catch(error=>{console.error(error);process.exit(1)});
      JS
      _,error,status=Open3.capture3(ENV.fetch('NODE','node'),'-e',script,wasm,mrb)
      assert status.success?,error
    end
  end
end
