# frozen_string_literal: true
require_relative 'native_static_runtime_ir'; require_relative 'string_numeric_native_ir' # Runtime scalar operations shared by the fallback interpreter.
# selected after Ruby method lookup; user overrides retain precedence.
module ChiburuPrototype
  module VmScalarParity
    NAMES=%w[__all_symbols __update_hash __range_initialize __symbol_text __to_int __vm_base64_encode_lines __vm_base64_encode __vm_base64_decode_text __vm_base64_decode_end __vm_float_decimal chr __vm_pack_integer __vm_unpack_integer __vm_pack_float __vm_unpack_float + - * / % modulo < <= > >= <=> == != eql? === abs magnitude -@ +@ to_i to_int to_f floor ceil truncate round finite? infinite? nan? & | ^ ~ << >> to_s inspect sqrt ** __string_float __string_intern __string_force_encoding to_sym intern to_proc call [] arity lambda? kind_of? @name __to_str].freeze
    def initialize(snapshot, **options)
      snapshot=Marshal.load(Marshal.dump(snapshot))
      snapshot['ireps'][0]['symbols'] |= NAMES
      classes=snapshot.fetch('classes')
      %w[Numeric Float RangeError FloatDomainError].each do |name|
        next if classes.key?(name)
        parent=case name; when 'Float' then 'Numeric'; when 'FloatDomainError' then 'RangeError'; when 'RangeError' then 'StandardError'; else 'Object'; end
        classes[name]={'id'=>classes.values.map{|c|c['id']}.max+1,'super'=>classes.fetch(parent,classes.fetch('Object'))['id'],'builtin'=>true}
      end
      super(snapshot,**options)
    end
    def handler(op)
      return put(a,"(call $vm_string_intern #{reg(a)})") if op=='INTERN'
      return put(a,'(call $vm_string_intern (call $vm_string (local.get $desc) (local.get $b)))') if op=='SYMBOL'
      super
    end
    def runtime_template
      wat=super
      # Dynamic symbols are inserted into the typed vm_symbol_text_mode body
      # before final folded-record emission by StringNumericNativeIR.

      # Scalar text formatting is also used recursively by Array/Hash inspect.
      own=ModuleIR::AssemblyCatalog.capture_section do
        NativeStaticRuntimeIR.write('base64_kernel')+NativeStaticRuntimeIR.write('vm_base64_codec',constants:{argument_error:argument_error_class,type_error:type_error_class})+NativeStaticRuntimeIR.write('binary_integer_kernel')+NativeStaticRuntimeIR.write('binary_float_kernel')+NativeStaticRuntimeIR.write('vm_integer_codec',constants:{argument_error:argument_error_class,type_error:type_error_class})+NativeStaticRuntimeIR.write('vm_format_decimal')+NativeStaticRuntimeIR.write('vm_scalar_parity',constants:
        {'float_class'=>cid('Float'),'type_error'=>type_error_class,'argument_error'=>argument_error_class,'zero_division_error'=>cid('ZeroDivisionError'),'range_error'=>cid('RangeError'),'float_domain_error'=>cid('FloatDomainError'),'name_table'=>@name_table,'name_count'=>@runtime_name_count,'next_symbol'=>@symbol_ids.values.max+1}
      )+integer_chr_encoding_wat
      end
      @runtime_main_plan.append_section(own)
      return '' if @runtime_plan_only
      wat+own
    end
    def integer_chr_encoding_wat
      StringNumericNativeIR.integer_chr_encoding_fields(encoding_class:cid('Encoding'),name_symbol:@symbol_ids.fetch('@name'))
    end
































    def scalar_arm(name,body,condition:nil,arity:0)
      return '' if @trim && !@dynamic_names && !@required_builtins.include?(name)
      arity_check=arity.nil? ? '' : "(if (i32.ne (local.get $argc) (i32.const #{arity})) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0))))"
      test="(i32.eq (local.get $name) #{sid(name)})"
      test="(i32.and #{condition} #{test})" if condition
      "(if #{test} (then #{arity_check} #{body}))\n"
    end
    def builtins
      # super populates @emitted_builtins and can allocate name strings.
      base=super; code=''
      result=->(v){"(return (i32.const 0) #{v} (i64.const 0))"}
      numeric='(call $vm_is_numeric (local.get $self))'
      integer='(i64.eq (i64.and (local.get $self) (i64.const 7)) (i64.const 1))'
      code+=scalar_arm('__update_hash',"(if (i32.ne (local.get $argc) (i32.const 3)) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) (if (i32.or (i64.ne (i64.and (i64.load (local.get $argv)) (i64.const 7)) (i64.const 1)) (i32.or (i64.ne (i64.and (i64.load offset=8 (local.get $argv)) (i64.const 7)) (i64.const 1)) (i64.ne (i64.and (i64.load offset=16 (local.get $argv)) (i64.const 7)) (i64.const 1)))) (then (return (i32.const 1) (call $vm_error (i32.const #{type_error_class})) (i64.const 0)))) (local.set $t (i64.shr_s (i64.load (local.get $argv)) (i64.const 3))) (local.set $v (i64.shr_s (i64.load offset=8 (local.get $argv)) (i64.const 3))) #{result.call('(call $vm_tag_int (i64.xor (local.get $t) (i64.extend_i32_s (i32.shl (i32.wrap_i64 (i64.shr_s (i64.load offset=16 (local.get $argv)) (i64.const 3))) (i32.and (i32.wrap_i64 (local.get $v)) (i32.const 15))))))')}",arity:nil)
      symbol='(i64.eq (i64.and (local.get $self) (i64.const 7)) (i64.const 3))'
      string='(i32.eq (local.get $kind) (i32.const 1))'
      numeric_equal="(if (call $vm_is_numeric (i64.load (local.get $argv))) (then (return (call $vm_numeric_binary (i32.const 10) (local.get $self) (i64.load (local.get $argv)))))) (local.set $p (call $alloc (i32.const 8))) (i64.store (local.get $p) (local.get $self)) (return (call $vm_send (i64.load (local.get $argv)) #{sid('==')} (local.get $p) (i32.const 1) (local.get $parent) (i64.const 0)))"
      code+=scalar_arm('==',numeric_equal,condition:numeric,arity:1)
      %w[+ - * / % modulo < <= > >= <=> === eql? **].each do |name|
        op={'+'=>0,'-'=>1,'*'=>2,'/'=>3,'%'=>4,'modulo'=>4,'<'=>5,'<='=>6,'>'=>7,'>='=>8,'<=>'=>9,'==='=>10,'eql?'=>11,'**'=>12}.fetch(name)
        code+=scalar_arm(name,"(return (call $vm_numeric_binary (i32.const #{op}) (local.get $self) (i64.load (local.get $argv))))",condition:numeric,arity:1)
      end
      {'abs'=>0,'magnitude'=>0,'-@'=>1,'+@'=>2,'to_i'=>3,'to_int'=>3,'to_f'=>4,'finite?'=>5,'infinite?'=>6,'nan?'=>7}.each do |name,op|
        code+=scalar_arm(name,"(return (call $vm_numeric_unary (i32.const #{op}) (local.get $self)))",condition:numeric)
      end
      %w[floor ceil truncate round].each_with_index do |name,op|
        code+=scalar_arm(name,"(if (i32.gt_u (local.get $argc) (i32.const 1)) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) (return (call $vm_numeric_round (i32.const #{op}) (local.get $self) (if (result i64) (local.get $argc) (then (i64.load (local.get $argv))) (else (i64.const 1)))))",condition:numeric,arity:nil)
      end
      code+=scalar_arm('[]',"(if (i64.ne (i64.and (i64.load (local.get $argv)) (i64.const 7)) (i64.const 1)) (then (call $vm_send (i64.load (local.get $argv)) #{sid('__to_int')} (i32.const 0) (i32.const 0) (local.get $parent) (i64.const 0)) (local.set $t) (local.set $v) (local.set $s) (if (local.get $s) (then (return (local.get $s) (local.get $v) (local.get $t)))) (if (i64.ne (i64.and (local.get $v) (i64.const 7)) (i64.const 1)) (then (return (i32.const 1) (call $vm_error (i32.const #{type_error_class})) (i64.const 0)))) (local.set $t (i64.shr_s (local.get $v) (i64.const 3)))) (else (local.set $t (i64.shr_s (i64.load (local.get $argv)) (i64.const 3))))) (if (i64.lt_s (local.get $t) (i64.const 0)) (then #{result.call('(i64.const 1)')})) (if (i64.ge_s (local.get $t) (i64.const 61)) (then #{result.call('(call $vm_tag_int (i64.extend_i32_u (i64.lt_s (i64.shr_s (local.get $self) (i64.const 3)) (i64.const 0))))')})) #{result.call('(call $vm_tag_int (i64.and (i64.shr_s (i64.shr_s (local.get $self) (i64.const 3)) (local.get $t)) (i64.const 1)))')}",condition:integer,arity:1)
      %w[& | ^ << >>].each_with_index do |name,op|
        code+=scalar_arm(name,"(return (call $vm_integer_bits (i32.const #{op}) (local.get $self) (i64.load (local.get $argv))))",condition:integer,arity:1)
      end
      code+=scalar_arm('chr',"(if (i32.gt_u (local.get $argc) (i32.const 1)) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) (if (i32.eqz (local.get $argc)) (then (if (i32.or (i64.lt_s (local.get $self) (i64.const 1)) (i64.gt_s (local.get $self) (i64.const 2041))) (then (return (i32.const 1) (call $vm_error (i32.const #{cid('RangeError')})) (i64.const 0)))) (local.set $v (call $vm_string_chr (local.get $self))) (if (i64.ge_s (local.get $self) (i64.const 1025)) (then (local.set $v (call $vm_string_force_encoding (local.get $v) (i64.const 6)))) (else (local.set $v (call $vm_string_force_encoding (local.get $v) (i64.const 17))))) #{result.call('(local.get $v)')})) (local.set $s (call $vm_integer_chr_encoding (i64.load (local.get $argv)))) (if (i32.eq (local.get $s) (i32.const 0)) (then (return (i32.const 1) (call $vm_error (i32.const #{type_error_class})) (i64.const 0)))) (if (i32.lt_s (local.get $s) (i32.const 0)) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) (if (i32.eq (local.get $s) (i32.const 3)) (then (if (i32.or (i64.lt_s (local.get $self) (i64.const 1)) (i64.gt_s (local.get $self) (i64.const 1017))) (then (return (i32.const 1) (call $vm_error (i32.const #{cid('RangeError')})) (i64.const 0)))) #{result.call('(call $vm_string_force_encoding (call $vm_string_chr (local.get $self)) (i64.const 17))')})) (if (i32.eq (local.get $s) (i32.const 2)) (then (if (i32.or (i64.lt_s (local.get $self) (i64.const 1)) (i64.gt_s (local.get $self) (i64.const 2041))) (then (return (i32.const 1) (call $vm_error (i32.const #{cid('RangeError')})) (i64.const 0)))) #{result.call('(call $vm_string_force_encoding (call $vm_string_chr (local.get $self)) (i64.const 6))')})) (if (i32.or (i64.lt_s (local.get $self) (i64.const 1)) (i32.or (i64.gt_s (local.get $self) (i64.const 8912889)) (i32.and (i64.ge_s (local.get $self) (i64.const 442369)) (i64.le_s (local.get $self) (i64.const 458745))))) (then (return (i32.const 1) (call $vm_error (i32.const #{cid('RangeError')})) (i64.const 0)))) #{result.call('(call $vm_string_utf8_chr (local.get $self))')}",condition:integer,arity:nil)
      code+=scalar_arm('~',result.call('(i64.or (i64.shl (i64.xor (i64.shr_s (local.get $self) (i64.const 3)) (i64.const -1)) (i64.const 3)) (i64.const 1))'),condition:integer)
      code+=scalar_arm('to_s',"(if (i32.gt_u (local.get $argc) (i32.const 1)) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) (return (call $vm_integer_base_text (local.get $self) (if (result i64) (local.get $argc) (then (i64.load (local.get $argv))) (else (i64.const 81)))))",condition:integer,arity:nil)
      code+=scalar_arm('sqrt',"(if (i64.ne (i64.and (i64.load (local.get $argv)) (i64.const 7)) (i64.const 1)) (then (return (i32.const 1) (call $vm_error (i32.const #{type_error_class})) (i64.const 0)))) (if (i64.lt_s (i64.load (local.get $argv)) (i64.const 1)) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) #{result.call('(call $vm_integer_sqrt (i64.load (local.get $argv)))')}",condition:"(i32.and (i32.eq (local.get $kind) (i32.const 11)) (i32.eq (i32.load offset=32 (local.get $p)) (i32.const #{cid('Integer')})))",arity:1)
      # Object#!= invokes ==, including user overrides.
      code+=scalar_arm('!=',"(call $vm_send (local.get $self) #{sid('==')} (local.get $argv) (i32.const 1) (local.get $parent) (i64.const 0)) (local.set $t) (local.set $v) (local.set $s) (if (local.get $s) (then (return (local.get $s) (local.get $v) (local.get $t)))) #{result.call('(select (i64.const 6) (i64.const 2) (call $false_value (local.get $v)))')}",arity:1)
      code+=scalar_arm('kind_of?',result.call('(select (i64.const 6) (i64.const 2) (call $vm_is_a (local.get $self) (i64.load (local.get $argv))))'),arity:1)
      %w[eql? ===].each{|name|code+=scalar_arm(name,result.call('(call $value_eq (local.get $self) (i64.load (local.get $argv)))'),condition:string,arity:1)}
      code+=scalar_arm('__vm_float_decimal',result.call('(call $vm_float_decimal (i64.reinterpret_f64 (call $vm_number (local.get $self))) (i32.wrap_i64 (i64.shr_s (i64.load (local.get $argv)) (i64.const 3))) (i32.wrap_i64 (i64.shr_s (i64.load offset=8 (local.get $argv)) (i64.const 3))))'),condition:numeric,arity:2)
      code+=scalar_arm('__vm_base64_encode_lines',"(return (call $vm_base64_encode_lines (local.get $self) (i64.load (local.get $argv))))",condition:string,arity:1)
      code+=scalar_arm('__vm_base64_encode',result.call('(call $vm_base64_encode (local.get $self))'),condition:string)
      %w[__vm_base64_decode_text __vm_base64_decode_end].each_with_index{|name,mode|code+=scalar_arm(name,"(return (call $vm_base64_decode (local.get $self) (i64.load (local.get $argv)) (i32.const #{mode})))",condition:string,arity:1)}
      code+=scalar_arm('__vm_pack_integer',"(return (call $vm_pack_integer (local.get $self) (i64.load (local.get $argv)) (i64.load offset=8 (local.get $argv))))",condition:integer,arity:2)
      code+=scalar_arm('__vm_unpack_integer',"(return (call $vm_unpack_integer (local.get $self) (i64.load (local.get $argv)) (i64.load offset=8 (local.get $argv)) (i64.load offset=16 (local.get $argv)) (i64.load offset=24 (local.get $argv))))",condition:string,arity:4)
      code+=scalar_arm('__vm_pack_float',"(return (call $vm_pack_float (local.get $self) (i64.load (local.get $argv)) (i64.load offset=8 (local.get $argv))))",condition:numeric,arity:2)
      code+=scalar_arm('__vm_unpack_float',"(return (call $vm_unpack_float (local.get $self) (i64.load (local.get $argv)) (i64.load offset=8 (local.get $argv))))",condition:string,arity:2)
      code+=scalar_arm('__string_float',result.call('(call $vm_string_float (local.get $self))'),condition:string)
      %w[__string_intern to_sym intern].each{|name|code+=scalar_arm(name,result.call('(call $vm_string_intern (local.get $self))'),condition:string)}
      %w[to_sym intern].each{|name|code+=scalar_arm(name,result.call('(local.get $self)'),condition:symbol)}
      code+=scalar_arm('__symbol_text',result.call('(call $vm_symbol_text (local.get $self))'),condition:symbol)
      code+=scalar_arm('__range_initialize',"(if (i32.and (i32.load offset=4 (local.get $p)) (i32.const 1)) (then (return (i32.const 1) (call $vm_error (i32.const #{frozen_error_class})) (i64.const 0)))) (if (i32.load offset=52 (local.get $p)) (then (return (i32.const 1) (call $vm_error (i32.const #{cid('NameError')})) (i64.const 0)))) (i64.store offset=32 (local.get $p) (i64.load (local.get $argv))) (i64.store offset=40 (local.get $p) (i64.load offset=8 (local.get $argv))) (i32.store offset=48 (local.get $p) (i32.eqz (call $false_value (i64.load offset=16 (local.get $argv))))) (i32.store offset=52 (local.get $p) (i32.const 1)) (if (i32.eq (i32.load offset=8 (local.get $p)) (i32.const #{cid('Range')})) (then (i32.store offset=4 (local.get $p) (i32.const 1)))) #{result.call('(local.get $self)')}",condition:'(i32.eq (local.get $kind) (i32.const 13))',arity:3)
      range_class=cid('Range')
      code+=scalar_arm('new',"(if (i32.or (i32.lt_u (local.get $argc) (i32.const 2)) (i32.gt_u (local.get $argc) (i32.const 3))) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) (local.set $v (i64.extend_i32_u (call $alloc (i32.const 56)))) (call $init_header (i32.wrap_i64 (local.get $v)) (i32.const 13) (i32.const 24)) (i32.store offset=8 (i32.wrap_i64 (local.get $v)) (i32.load offset=32 (local.get $p))) (i64.store offset=32 (i32.wrap_i64 (local.get $v)) (i64.load (local.get $argv))) (i64.store offset=40 (i32.wrap_i64 (local.get $v)) (i64.load offset=8 (local.get $argv))) (i32.store offset=48 (i32.wrap_i64 (local.get $v)) (if (result i32) (local.get $argc) (then (i32.eqz (call $false_value (i64.load offset=16 (local.get $argv))))) (else (i32.const 0)))) (i32.store offset=52 (i32.wrap_i64 (local.get $v)) (i32.const 1)) #{result.call('(local.get $v)')}",condition:"(i32.and (i32.eq (local.get $kind) (i32.const 11)) (call $vm_object_class_has_base (i32.load offset=32 (local.get $p)) (i32.const #{range_class})))",arity:nil)
      code+=scalar_arm('__all_symbols',result.call('(call $vm_all_symbols)'))
      colon=blob(':'.b)
      code+=scalar_arm('inspect',"(if (call $vm_dynamic_symbol_entry (i32.wrap_i64 (i64.shr_u (local.get $self) (i64.const 3)))) (then #{result.call("(call $vm_text_concat (call $string_copy (i32.const #{colon}) (i32.const 1)) (call $vm_symbol_text_mode (local.get $self) (i32.const 1)))")}))",condition:symbol)
      %w[== eql? ===].each{|name|code+=scalar_arm(name,result.call('(select (i64.const 6) (i64.const 2) (i64.eq (local.get $self) (i64.load (local.get $argv))))'),condition:symbol,arity:1)}
      code+=scalar_arm('<=>',"(if (i64.ne (i64.and (i64.load (local.get $argv)) (i64.const 7)) (i64.const 3)) (then #{result.call('(i64.const 0)')})) #{result.call('(call $vm_scalar_compare (call $vm_symbol_text (local.get $self)) (call $vm_symbol_text (i64.load (local.get $argv))))')}",condition:symbol,arity:1)
      code+=scalar_arm('to_proc',"(local.set $v (call $vm_native_proc (local.get $self))) (i32.store offset=40 (i32.wrap_i64 (local.get $v)) (i32.const 2)) #{result.call('(local.get $v)')}",condition:symbol)
      symbol_proc='(i32.and (i32.eq (local.get $kind) (i32.const 14)) (i32.eq (i32.load offset=40 (local.get $p)) (i32.const 2)))'
      code+=scalar_arm('arity',result.call('(i64.const -15)'),condition:symbol_proc)
      code+=scalar_arm('lambda?',result.call('(i64.const 6)'),condition:symbol_proc)
      pair=->(kind){"(local.set $v (call $new_array (i32.const 1))) (i64.store (call $vm_array_data (local.get $v)) (i64.const #{(@symbol_ids.fetch(kind)<<3)|3})) (i64.store (i32.add (call $vm_array_data (local.get $t)) (i32.const #{kind=='req' ? 0 : 8})) (local.get $v))"}
      code+=scalar_arm('parameters',"(local.set $t (call $new_array (i32.const 2))) #{pair.call('req')} #{pair.call('rest')} #{result.call('(local.get $t)')}",condition:symbol_proc)
      %w[call []].each do |name|
        code+=scalar_arm(name,"(if (i32.lt_u (local.get $argc) (i32.const 1)) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) (return (call $vm_send (i64.load (local.get $argv)) (call $vm_name (i64.load offset=32 (local.get $p))) (i32.add (local.get $argv) (i32.const 8)) (i32.sub (local.get $argc) (i32.const 1)) (local.get $parent) (local.get $block)))",condition:'(i32.and (i32.eq (local.get $kind) (i32.const 14)) (i32.and (i32.eq (i32.load offset=40 (local.get $p)) (i32.const 2)) (i64.eq (i64.and (i64.load offset=32 (local.get $p)) (i64.const 7)) (i64.const 3))))',arity:nil)
      end
      code+base
    end
  end
  GenericGenerator.prepend(VmScalarParity)
end
require_relative 'vm_scalar_parity_native_ir'
ChiburuPrototype::GenericGenerator.prepend(ChiburuPrototype::VmScalarParityNativeIR)
