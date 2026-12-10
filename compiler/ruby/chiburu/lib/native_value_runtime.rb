# frozen_string_literal: true
require_relative 'native_values'; require_relative 'native_value_templates_ir'
require_relative 'native_equality'; require_relative 'native_collection_runtime_ir'
require_relative 'enumerator_continuation_runtime_ir'
module ChiburuPrototype
  module NativeValueRuntime
    def initialize(snapshot,**options)
      native=snapshot.fetch('objects').any?{|o|%w[NativeProc Enumerator].include?(o['kind'])} || snapshot.fetch('ireps').any?{|r|(r.fetch('symbols') & (NativeValues::ENUM_METHODS+%w[to_proc])).any?}
      mutex=snapshot.fetch('objects').any?{|o|o['kind']=='Mutex'}
      # Saved native Procs remain conservative; Enumerator callbacks have a
      # closed method-name catalog in GenericReachability.
      saved_native_proc=snapshot.fetch('objects').any?{|o|o['kind']=='NativeProc'}
      options=options.merge(trim:false,reachability:false) if saved_native_proc
      super(snapshot,**options)
      @native_stop_pointer=blob('iteration reached an end'.b)
      @mutex_deadlock_pointer=blob('deadlock; recursive locking'.b)
      @mutex_unlock_pointer=blob('Attempt to unlock a mutex which is not locked'.b)
      @mutex_yield_no_block_pointer=blob('no block given'.b)
      @mutex_arity1_pointer=blob('wrong number of arguments (given 1, expected 0)'.b)
      @manifest['native_values']={'contract'=>NativeValues.contract,'callback_retention'=>saved_native_proc ? 'all saved code retained for saved NativeProc' : 'closed Enumerator callback catalog'} if native
      @manifest['mutex_value']={'contract'=>NativeValues.mutex_contract,'host_pointer'=>false,'threading'=>'single guest thread'} if mutex
    end
    def generic_value_runtime_wat
      wat=super

      enum_runtime= @snapshot['classes'].key?('Enumerator::Generator') ||
        @snapshot['objects'].any?{|object|object['kind']=='Enumerator'} ||
        @snapshot['ireps'].any?{|record|(record['symbols'] & %w[to_enum enum_for next_values peek_values]).any?}



      replacements={'proc_class'=>cid('Proc'),'enumerator_class'=>cid('Enumerator'),'mutex_class'=>@snapshot.dig('classes','Mutex') ? cid('Mutex') : 0,'thread_error_class'=>@snapshot.dig('classes','ThreadError') ? cid('ThreadError') : runtime_error_class,
        'type_error_class'=>type_error_class,'zero_division_error_class'=>cid('ZeroDivisionError'),'argument_error_class'=>argument_error_class,'method_error_class'=>method_error_class,'local_jump_class'=>cid('LocalJumpError'),
        'stop_iteration_class'=>cid('StopIteration')}
      text='iteration reached an end';replacements['stop_text']=@native_stop_pointer;replacements['stop_length']=text.bytesize
      replacements['mutex_deadlock_text']=@mutex_deadlock_pointer
      replacements['mutex_deadlock_length']='deadlock; recursive locking'.bytesize
      replacements['mutex_unlock_text']=@mutex_unlock_pointer
      replacements['mutex_unlock_length']='Attempt to unlock a mutex which is not locked'.bytesize
      replacements['mutex_yield_no_block_text']=@mutex_yield_no_block_pointer
      replacements['mutex_yield_no_block_length']='no block given'.bytesize
      replacements['mutex_arity1_text']=@mutex_arity1_pointer
      replacements['mutex_arity1_length']='wrong number of arguments (given 1, expected 0)'.bytesize
      %w[call [] []= keys values size each each_pair each_key each_value to_proc arity parameters lambda? to_a entries next next_values peek peek_values rewind default dup clone lock unlock try_lock locked? owned?].each{|name|replacements[name]=@symbol_ids.fetch(name)}
      replacements['set_index_symbol']=@symbol_ids.fetch('[]=')
      replacements['__array_enum_step']=@symbol_ids.fetch('__array_enum_step')
      native=if @enum_continuation
        @enum_continuation_runtime_ir_applied=true
        EnumeratorContinuationRuntimeIR.write(constants:replacements,symbol_ids:@symbol_ids,
          targets:@array_enum_step_targets || {},enum_runtime:!!enum_runtime,
          custom_descriptors:!!@enum_custom_descriptors)
      else
        NativeValueTemplatesIR.write(constants:replacements,symbol_ids:@symbol_ids,
          targets:@array_enum_step_targets || {},enum_runtime:!!enum_runtime,
          custom_descriptors:!!@enum_custom_descriptors)
      end






      wat+native+ModuleIR::NativeCollectionRuntimeIR.write_hash_runtime_fields(self)





    end
    def builtins
      native=''
      native+="(if (i32.eq (local.get $name) #{sid('/')}) (then (if (i32.ne (local.get $argc) (i32.const 1)) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) (return (call $vm_integer_divide (local.get $self) (i64.load (local.get $argv))))))"
      native+="(if (i32.eq (local.get $name) #{sid('__array_try_to_ary')}) (then (if (local.get $argc) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) (return (call $vm_core_try_conversion (local.get $self) #{sid('to_ary')} (i32.const 2) (local.get $parent)))))"
      native+="(if (i32.and (i32.eq (local.get $name) #{sid('to_s')}) (i32.eq (local.get $kind) (i32.const 12))) (then (if (local.get $argc) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) (return (i32.const 0) (call $vm_float_bits_text (i64.load offset=32 (local.get $p))) (i64.const 0))))" if float_text_needed?
      native+="(if (i32.and (i32.eq (local.get $name) #{sid('to_s')}) (i32.or (i64.eqz (local.get $self)) (i32.or (i64.eq (local.get $self) (i64.const 2)) (i32.or (i64.eq (local.get $self) (i64.const 6)) (i64.eq (i64.and (local.get $self) (i64.const 7)) (i64.const 3)))))) (then (if (local.get $argc) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) (return (i32.const 0) (call $vm_scalar_text (local.get $self)) (i64.const 0))))"
      native+="(if (i32.eq (local.get $name) #{sid('hash')}) (then (if (local.get $argc) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) (call $vm_hash (local.get $self) (i32.const 0)) (local.set $t) (local.set $v) (local.set $s) (return (local.get $s) (local.get $v) (if (result i64) (local.get $s) (then (local.get $t)) (else (i64.const 0))))))"
      native+="(if (i32.and (i32.eq (local.get $name) #{sid('eql?')}) (i64.eq (i64.and (local.get $self) (i64.const 7)) (i64.const 1))) (then (if (i32.ne (local.get $argc) (i32.const 1)) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) (if (i64.ne (i64.and (i64.load (local.get $argv)) (i64.const 7)) (i64.const 1)) (then (return (i32.const 0) (i64.const 2) (i64.const 0)))) (call $vm_send (local.get $self) #{sid('==')} (local.get $argv) (i32.const 1) (local.get $parent) (i64.const 0)) (local.set $t) (local.set $v) (local.set $s) (if (local.get $s) (then (return (local.get $s) (local.get $v) (local.get $t)))) (return (i32.const 0) (select (i64.const 6) (i64.const 2) (i32.and (i64.ne (local.get $v) (i64.const 0)) (i64.ne (local.get $v) (i64.const 2)))) (i64.const 0))))"
      %w[== eql?].each do |name|
        condition='(i32.or (i32.eq (local.get $kind) (i32.const 3)) (i32.eq (local.get $kind) (i32.const 2)))'
        native+="(if (i32.and #{condition} (i32.eq (local.get $name) #{sid(name)})) (then (if (i32.ne (local.get $argc) (i32.const 1)) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) (return (call $vm_collection_equal (local.get $self) (i64.load (local.get $argv)) (i32.const #{name=='eql?' ? 1 : 0}) (local.get $parent)))))"
      end
      native+="(if (i32.and (i32.eq (local.get $kind) (i32.const 11)) (i32.eq (local.get $name) #{sid('[]')})) (then (if (call $vm_class_descendant (i32.load offset=32 (local.get $p)) (i32.const #{hash_class})) (then (return (call $vm_core_hash_create (i32.load offset=32 (local.get $p)) (local.get $argv) (local.get $argc) (local.get $parent)))))))"
      native+="(if (i32.and (i32.eq (local.get $kind) (i32.const 11)) (i32.or (i32.eq (local.get $name) #{sid('ruby2_keywords_hash')}) (i32.eq (local.get $name) #{sid('ruby2_keywords_hash?')}))) (then (if (call $vm_class_descendant (i32.load offset=32 (local.get $p)) (i32.const #{hash_class})) (then (if (i32.or (i32.ne (call $vm_positional_count (local.get $argc)) (i32.const 1)) (i32.ne (i32.and (i32.shr_u (local.get $argc) (i32.const 4)) (i32.const 15)) (i32.const 0))) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) (local.set $v (i64.load (local.get $argv))) (if (i32.ne (call $vm_kind (local.get $v)) (i32.const 3)) (then (return (i32.const 1) (call $vm_error (i32.const #{type_error_class})) (i64.const 0)))) (if (i32.eq (local.get $name) #{sid('ruby2_keywords_hash?')}) (then (return (i32.const 0) (select (i64.const 6) (i64.const 2) (i32.and (i32.load offset=68 (i32.wrap_i64 (local.get $v))) (i32.const 2))) (i64.const 0)))) (local.set $v (call $vm_core_hash_copy (local.get $v) (i32.const 0))) (i32.store offset=68 (i32.wrap_i64 (local.get $v)) (i32.or (i32.load offset=68 (i32.wrap_i64 (local.get $v))) (i32.const 2))) (return (i32.const 0) (local.get $v) (i64.const 0))))))"
      native+="(if (i32.eq (local.get $name) #{sid('__to_int')}) (then (if (i32.ne (local.get $argc) (i32.const 0)) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) (if (i64.eq (i64.and (local.get $self) (i64.const 7)) (i64.const 1)) (then (return (i32.const 0) (local.get $self) (i64.const 0)))) (if (i32.eq (local.get $kind) (i32.const 12)) (then (return (call $vm_float_integer (f64.load offset=32 (i32.wrap_i64 (local.get $self))))))) (if (i32.lt_s (call $vm_lookup (call $vm_class (local.get $self)) #{sid('to_int')}) (i32.const 0)) (then (return (i32.const 1) (call $vm_error (i32.const #{type_error_class})) (i64.const 0)))) (call $vm_send (local.get $self) #{sid('to_int')} (i32.const 0) (i32.const 0) (local.get $parent) (i64.const 0)) (local.set $t) (local.set $v) (local.set $s) (if (local.get $s) (then (return (local.get $s) (local.get $v) (local.get $t)))) (if (i64.ne (i64.and (local.get $v) (i64.const 7)) (i64.const 1)) (then (return (i32.const 1) (call $vm_error (i32.const #{type_error_class})) (i64.const 0)))) (return (i32.const 0) (local.get $v) (i64.const 0))))"
      cases=NativeValues::ENUM_METHODS.each_with_index.map{|name,index|"(if (i32.eq (call $vm_name (i64.load (local.get $argv))) #{sid(name)}) (then (return (i32.const 0) (call $vm_native_enum_args (local.get $self) (i32.const #{index}) (i32.add (local.get $argv) (i32.const 8)) (i32.sub (local.get $argc) (i32.const 1))) (i64.const 0))))"}.join
      if @enum_custom_descriptors
        native+="(if (i32.eq (local.get $name) #{sid('to_enum')}) (then (if (i32.eqz (local.get $argc)) (then (return (i32.const 0) (call $vm_native_enum (local.get $self) (i32.const 0)) (i64.const 0)))) (if (i64.ne (i64.and (i64.load (local.get $argv)) (i64.const 7)) (i64.const 3)) (then (return (i32.const 1) (call $vm_error (i32.const #{type_error_class})) (i64.const 0)))) #{cases} (return (i32.const 0) (call $vm_native_enum_args (local.get $self) (i32.sub (i32.const 0) (call $vm_name (i64.load (local.get $argv)))) (i32.add (local.get $argv) (i32.const 8)) (i32.sub (local.get $argc) (i32.const 1))) (i64.const 0))))"
      else
      native+="(if (i32.and (i32.or (i32.eq (local.get $kind) (i32.const 3)) (i32.or (i32.eq (local.get $kind) (i32.const 2)) (i32.eq (local.get $kind) (i32.const 1)))) (i32.eq (local.get $name) #{sid('to_enum')})) (then (if (i32.lt_u (local.get $argc) (i32.const 1)) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) #{cases}))"
      end
      {'has_key?'=>"(return (call $vm_hash_has_key (local.get $self) (i64.load (local.get $argv)) (local.get $parent)))",
       '__delete'=>"(return (call $vm_core_hash_delete (local.get $self) (i64.load (local.get $argv))))",
       'replace'=>"(return (call $vm_core_hash_replace (local.get $self) (i64.load (local.get $argv))))"}.each do |name,body|
        native+="(if (i32.and (i32.eq (local.get $kind) (i32.const 3)) (i32.eq (local.get $name) #{sid(name)})) (then (if (i32.ne (local.get $argc) (i32.const 1)) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) #{body}))"
      end
      native+="(if (i32.and (i32.eq (local.get $kind) (i32.const 11)) (i32.eq (local.get $name) #{sid('new')})) (then (if (call $vm_class_descendant (i32.load offset=32 (local.get $p)) (i32.const #{hash_class})) (then (local.set $v (call $new_hash (i32.const 0))) (i32.store offset=8 (i32.wrap_i64 (local.get $v)) (i32.load offset=32 (local.get $p))) (call $vm_send (local.get $v) #{sid('initialize')} (local.get $argv) (local.get $argc) (local.get $parent) (local.get $block)) (local.set $t) (local.set $init_value) (local.set $s) (if (local.get $s) (then (return (local.get $s) (local.get $init_value) (local.get $t)))) (return (i32.const 0) (local.get $v) (i64.const 0))))))"
      native+="(if (i32.and (i32.eq (local.get $kind) (i32.const 3)) (i32.eq (local.get $name) #{sid('initialize')})) (then (if (i32.gt_u (local.get $argc) (i32.const 1)) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) (if (i32.and (i32.load offset=4 (local.get $p)) (i32.const 1)) (then (return (i32.const 1) (call $vm_error (i32.const #{frozen_error_class})) (i64.const 0)))) (if (i64.ne (local.get $block) (i64.const 0)) (then (if (local.get $argc) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) (if (i32.eqz (call $vm_hash_proc_valid (local.get $block))) (then (return (i32.const 1) (call $vm_error (i32.const #{type_error_class})) (i64.const 0)))) (i64.store offset=48 (local.get $p) (i64.const 0)) (i64.store offset=56 (local.get $p) (local.get $block)) (i32.store offset=64 (local.get $p) (i32.const 1))) (else (if (local.get $argc) (then (if (i64.ne (i64.load (local.get $argv)) (i64.const 0)) (then (i64.store (i32.add (local.get $p) (select (i32.const 56) (i32.const 48) (i32.load offset=64 (local.get $p)))) (i64.load (local.get $argv))))))))) (return (i32.const 0) (local.get $self) (i64.const 0))))"
      class_names=@snapshot['classes'].map do |name,klass|
        at=blob(name.b)
        "(if (i32.eq (i32.load offset=32 (local.get $p)) (i32.const #{klass['id']})) (then (return (i32.const 0) (call $string_copy (i32.const #{at}) (i32.const #{name.bytesize})) (i64.const 0))))"
      end.join
      native+="(if (i32.and (i32.eq (local.get $kind) (i32.const 11)) (i32.eq (local.get $name) #{sid('to_s')})) (then #{class_names}))"
      numeric_self='(i32.or (i64.eq (i64.and (local.get $self) (i64.const 7)) (i64.const 1)) (i32.eq (local.get $kind) (i32.const 12)))'
      numeric_arg='(i32.or (i64.eq (i64.and (i64.load (local.get $argv)) (i64.const 7)) (i64.const 1)) (i32.eq (call $vm_kind (i64.load (local.get $argv))) (i32.const 12)))'
      number=lambda{|v|"(if (result f64) (i64.eq (i64.and #{v} (i64.const 7)) (i64.const 1)) (then (f64.convert_i64_s (i64.shr_s #{v} (i64.const 3)))) (else (f64.load offset=32 (i32.wrap_i64 #{v}))))"}
      equality="(if (result i32) (i32.and (i64.eq (i64.and (local.get $self) (i64.const 7)) (i64.const 1)) (i64.eq (i64.and (i64.load (local.get $argv)) (i64.const 7)) (i64.const 1))) (then (i64.eq (local.get $self) (i64.load (local.get $argv)))) (else (f64.eq #{number.call('(local.get $self)')} #{number.call('(i64.load (local.get $argv))')})))"
      native+="(if (i32.and (i32.eq (local.get $name) #{sid('==')}) #{numeric_self}) (then (if (i32.ne (call $vm_positional_count (local.get $argc)) (i32.const 1)) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) (if #{numeric_arg} (then (return (i32.const 0) (select (i64.const 6) (i64.const 2) #{equality}) (i64.const 0))))))"
      hash_arms={
        'rehash'=>[0,'(return (call $vm_hash_rehash (local.get $self) (local.get $parent)))'],
        'compare_by_identity?'=>[0,'(return (i32.const 0) (select (i64.const 6) (i64.const 2) (i32.and (i32.load offset=68 (local.get $p)) (i32.const 1))) (i64.const 0))'],
        'compare_by_identity'=>[0,"(if (i32.and (i32.load offset=4 (local.get $p)) (i32.const 1)) (then (return (i32.const 1) (call $vm_error (i32.const #{frozen_error_class})) (i64.const 0)))) (if (call $vm_hash_equal_inserting (local.get $self)) (then (return (i32.const 1) (call $vm_error (i32.const #{runtime_error_class})) (i64.const 0)))) (i32.store offset=68 (local.get $p) (i32.or (i32.load offset=68 (local.get $p)) (i32.const 1))) (return (i32.const 0) (local.get $self) (i64.const 0))"],
        'dup'=>[0,'(return (i32.const 0) (call $vm_core_hash_copy (local.get $self) (i32.const 0)) (i64.const 0))'],
        'clone'=>[0,'(return (i32.const 0) (call $vm_core_hash_copy (local.get $self) (i32.const 1)) (i64.const 0))'],
        '__compact'=>[0,'(return (call $vm_core_hash_compact (local.get $self)))'],
        '__merge'=>[nil,'(return (call $vm_core_hash_merge (local.get $self) (local.get $argv) (local.get $argc)))'],
        'to_hash'=>[0,'(return (i32.const 0) (local.get $self) (i64.const 0))'],
        'to_a'=>[0,"(return (call $vm_core_hash_array (local.get $self)))"],
        'values_at'=>[nil,'(return (call $vm_core_hash_values_at (local.get $self) (local.get $argv) (local.get $argc) (local.get $parent)))']
      }
      hash_arms.merge!({
        'default'=>[nil,'(return (call $vm_hash_default (local.get $self) (local.get $argv) (local.get $argc) (local.get $parent)))'],
        'default='=>[1,'(return (call $vm_hash_set_default (local.get $self) (i64.load (local.get $argv)) (i32.const 0)))'],
        'default_proc'=>[0,'(return (i32.const 0) (i64.load offset=56 (local.get $p)) (i64.const 0))'],
        'default_proc='=>[1,'(return (call $vm_hash_set_default (local.get $self) (i64.load (local.get $argv)) (i32.const 1)))'],
        'clear'=>[0,'(return (call $vm_hash_clear_shift (local.get $self) (i32.const 0)))'],
        'shift'=>[0,'(return (call $vm_hash_clear_shift (local.get $self) (i32.const 1)))'],
        'store'=>[2,'(return (call $vm_hash_set (local.get $self) (i64.load (local.get $argv)) (i64.load offset=8 (local.get $argv))))'],
        'empty?'=>[0,'(return (i32.const 0) (select (i64.const 6) (i64.const 2) (i32.eqz (i32.load offset=32 (local.get $p)))) (i64.const 0))'],
        'initialize_copy'=>[1,'(return (call $vm_core_hash_replace (local.get $self) (i64.load (local.get $argv))))'],
        '__pat_values'=>[1,'(return (call $vm_hash_pattern (local.get $self) (i64.load (local.get $argv))))']
      })
      {'slice'=>0,'except'=>2}.each{|name,mode|hash_arms[name]=[nil,"(return (call $vm_hash_subset (local.get $self) (local.get $argv) (local.get $argc) (i32.const #{mode})))"]}
      %w[value? key assoc rassoc].each_with_index{|name,query|hash_arms[name]=[1,"(return (call $vm_hash_query (local.get $self) (i64.load (local.get $argv)) (i32.const #{query}) (local.get $parent)))"]}
      hash_arms['has_value?']=hash_arms['value?']
      hash_arms['__except']=[1,'(return (call $vm_hash_except_array (local.get $self) (i64.load (local.get $argv)) (local.get $parent)))']
      %w[key? include? member?].each{|name|hash_arms[name]=[1,'(return (call $vm_hash_has_key (local.get $self) (i64.load (local.get $argv)) (local.get $parent)))']}
      hash_arms.each do |name,(arity,body)|
        check=arity ? "(if (i32.ne (local.get $argc) (i32.const #{arity})) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0))))" : ''
        native+="(if (i32.and (i32.eq (local.get $kind) (i32.const 3)) (i32.eq (local.get $name) #{sid(name)})) (then #{check} #{body}))"
      end
      native+="(if (i32.and (i32.eq (local.get $kind) (i32.const 11)) (i32.eq (local.get $name) #{sid('===')})) (then (if (i32.ne (local.get $argc) (i32.const 1)) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) (return (i32.const 0) (select (i64.const 6) (i64.const 2) (call $vm_is_a (i64.load (local.get $argv)) (local.get $self))) (i64.const 0))))"
      mutex_names=%w[lock unlock try_lock locked? owned?]
      {14=>%w[call [] to_proc arity parameters lambda?],15=>%w[dup clone each to_a entries next next_values peek peek_values rewind],17=>mutex_names}.each do |kind,names|
        condition=names.map{|name|"(i32.eq (local.get $name) #{sid(name)})"}.reduce{|a,b|"(i32.or #{a} #{b})"}
        native+="(if (i32.and (i32.eq (local.get $kind) (i32.const #{kind})) #{condition}) (then (return (call $vm_native_send (local.get $self) (local.get $name) (local.get $argv) (local.get $argc) (local.get $parent) (local.get $block)))))"
      end
      %w[each each_pair each_key each_value keys values to_proc [] []=].each do |name|
        native+="(if (i32.and (i32.eq (local.get $kind) (i32.const 3)) (i32.eq (local.get $name) #{sid(name)})) (then (return (call $vm_native_hash_send (local.get $self) (local.get $name) (local.get $argv) (local.get $argc) (local.get $parent) (local.get $block)))))"
      end
      native+super
    end
    def handler(op)
      code=super
      if op=='HASH'
        return "(local.set $hash_literal (call $new_hash (i32.const 0))) (local.set $scratch (i32.const 0)) (loop $hash_items (if (i32.lt_u (local.get $scratch) (local.get $b)) (then (call $vm_hash_set_at (local.get $hash_literal) #{reg('(i32.add (local.get $a) (i32.mul (local.get $scratch) (i32.const 2)))')} #{reg('(i32.add (local.get $a) (i32.add (i32.mul (local.get $scratch) (i32.const 2)) (i32.const 1)))')} (local.get $frame)) (local.set $target) (local.set $value) (local.set $status) (if (local.get $status) (then (br $event))) (local.set $scratch (i32.add (local.get $scratch) (i32.const 1))) (br $hash_items)))) #{put(a,'(local.get $hash_literal)')}"
      end
      if op=='STRCAT'
        value=reg('(i32.add (local.get $a) (i32.const 1))')
        return "(call $vm_send #{value} #{sid('to_s')} (i32.const 0) (i32.const 0) (local.get $frame) (i64.const 0)) (local.set $target) (local.set $value) (local.set $status) (if (local.get $status) (then (br $event))) #{put(a,'(call $string_concat '+reg(a)+' (local.get $value))')}"
      end
      if %w[SEND SSEND SENDB SSENDB BLKCALL].include?(op)
        argc=op=='BLKCALL' ? b : c
        receiver=op.start_with?('SSEND') ? '(local.get $self)' : reg(a)
        name=op=='BLKCALL' ? sid('call') : '(i32.load (i32.add (i32.load offset=24 (local.get $desc)) (i32.mul (local.get $b) (i32.const 4))))'
        array=reg('(i32.add (local.get $a) (i32.const 1))')
        block=%w[SENDB SSENDB].include?(op) ? reg('(i32.add (local.get $a) (i32.const 2))') : '(i64.const 0)'
        expanded="(if (i32.ne (i32.and #{argc} (i32.const 240)) (i32.const 0)) (then (local.set $status (i32.const 1)) (local.set $value (call $vm_error (i32.const #{argument_error_class}))) (br $event))) (if (i32.ne (call $vm_kind #{array}) (i32.const 2)) (then (local.set $status (i32.const 1)) (local.set $value (call $vm_error (i32.const #{type_error_class}))) (br $event))) (call $vm_send #{receiver} #{name} (call $vm_array_data #{array}) (i32.or (i32.const -2147483648) (i32.load offset=32 (i32.wrap_i64 #{array}))) (local.get $frame) #{block}) (local.set $target) (local.set $value) (local.set $status) (if (local.get $status) (then (br $event))) #{put(a,'(local.get $value)')}"
        keyword_words="(if (result i32) (i32.eq (i32.and #{argc} (i32.const 240)) (i32.const 240)) (then (i32.const 1)) (else (i32.mul (i32.shr_u (i32.and #{argc} (i32.const 240)) (i32.const 4)) (i32.const 2))))"
        keyword_block=%w[SENDB SSENDB].include?(op) ? reg("(i32.add (local.get $a) (i32.add (i32.const 2) #{keyword_words}))") : '(i64.const 0)'
        keyword_call="(call $vm_expanded_keyword_send #{receiver} #{name} #{array} #{argc} (i32.add (local.get $regs) (i32.mul (i32.add (local.get $a) (i32.const 2)) (i32.const 8))) (local.get $frame) #{keyword_block}) (local.set $target) (local.set $value) (local.set $status) (if (local.get $status) (then (br $event))) #{put(a,'(local.get $value)')}"
        expanded="(if (i32.and #{argc} (i32.const 240)) (then #{keyword_call}) (else #{expanded}))"
        return "(if (i32.eq (i32.and #{argc} (i32.const 15)) (i32.const 15)) (then #{expanded}) (else #{code}))"
      end
      if %w[GETIDX GETIDX0].include?(op)
        receiver=reg(op=='GETIDX0' ? b : a)
        key=op=='GETIDX0' ? '(i64.const 1)' : reg('(i32.add (local.get $a) (i32.const 1))')
        call=op=='SETIDX' ? "(call $vm_hash_set #{receiver} #{key} #{reg('(i32.add (local.get $a) (i32.const 2))')})" : "(call $vm_native_hash_get #{receiver} #{key} (local.get $frame))"
        return "(if (i32.eq (call $vm_kind #{receiver}) (i32.const 3)) (then #{call} (local.set $target) (local.set $value) (local.set $status) (if (local.get $status) (then (br $event))) #{put(a,'(local.get $value)')}) (else #{code}))"
      end
      return code unless op=='ENTER'
      slots=[[18,31],[13,31],[12,1],[7,31],[2,31],[1,1]].map{|shift,mask|"(i32.and (i32.shr_u (local.get $a) (i32.const #{shift})) (i32.const #{mask}))"}.reduce('(i32.const 1)'){|a,b|"(i32.add #{a} #{b})"}
      code+" (if (i32.and (local.get $a) (i32.const 1)) (then (i64.store (i32.add (local.get $regs) (i32.mul #{slots} (i32.const 8))) (local.get $block))))"
    end
    # vm_class/lookup are emitted structurally by ObjectShellNativeIR, and
    # vm_send normalization/equality guards are applied to its folded recipe.
    def runtime_template
      super
    end
  end
require_relative 'native_value_builtins_ir'
ChiburuPrototype::NativeValueRuntime.prepend(ChiburuPrototype::ModuleIR::NativeValueBuiltinsIR) unless ChiburuPrototype::NativeValueRuntime.ancestors.include?(ChiburuPrototype::ModuleIR::NativeValueBuiltinsIR)
ChiburuPrototype::GenericGenerator.prepend(ChiburuPrototype::NativeValueRuntime)
end
