# frozen_string_literal: true
module ChiburuPrototype
  module StringRuntime
    PRIMITIVES=%w[__string_succ_info __string_unicode_case __string_bytesize __string_char_slice __string_codepoint __string_utf8_chr __string_binary_copy __string_binary? __string_ascii? __string_force_encoding __string_decode __string_length __string_byte __string_setbyte __string_slice __string_replace __string_mutable __string_add __string_chr __string_encode __string_empty].freeze
    # Compatibility hook retained at its original source location. Byte-buffer
    # access and quote behavior are applied to folded records before emission.
    def string_data_reads(wat)
      wat
    end
    def string_case_runtime; require_relative 'string_numeric_native_ir'
      tables=(!@trim || @dynamic_names || @required_builtins.include?('__string_unicode_case')) ? JSON.parse(File.read(File.join(__dir__,'string_case_tables.json'))).fetch('modes') : {}
      succ=(!@trim || @dynamic_names || @required_builtins.include?('__string_succ_info')) ? JSON.parse(File.read(File.join(__dir__,'string_succ_tables.json'))) : {'ranges'=>[],'special'=>[]}
      entries=tables.map do |mode,table|
        rows=table['ranges'].map{|a,b,c,d|[a,b,c,d,0]}
        table['multiple'].each{|cp,hex|bytes=[hex].pack('H*');rows<<[cp,cp,0,blob(bytes),bytes.bytesize]}
        {mode: mode.to_i, address: blob(rows.sort_by(&:first).flatten.pack('V*')), length: rows.length}
      end
      # Preserve legacy allocation order: mode-specific multi-codepoint
      # strings and rows are allocated before the successor tables.
      @string_succ_ranges=blob(succ['ranges'].flatten.pack('V*')); @string_succ_count=succ['ranges'].length
      @string_succ_special=blob(succ['special'].flatten.pack('V*')); @string_succ_special_count=succ['special'].length
      StringNumericNativeIR.string_case_runtime_fields(entries: entries, argument_error: argument_error_class)
    end

    def generic_value_runtime_wat
      super+"\n"+@string_case_runtime+"\n"+string_encode_runtime_wat+"\n"+StringNumericNativeIR.string_runtime_fields(constants: {succ_ranges: @string_succ_ranges, succ_count: @string_succ_count, succ_special: @string_succ_special, succ_special_count: @string_succ_special_count, index_error: cid('IndexError'), argument_error: cid('ArgumentError')}, quote_pairs: {7=>97,8=>98,9=>116,10=>110,11=>118,12=>102,13=>114,27=>101,34=>34,92=>92})
    end
    def string_encode_runtime_wat; require_relative 'string_numeric_native_ir'
      StringNumericNativeIR.string_encode_runtime_fields(blob: method(:blob),
        class_id: method(:cid), name_symbol: @symbol_ids.fetch('@name'))
    end




















































    def runtime_template
      @string_case_runtime ||= ModuleIR::AssemblyCatalog.capture_section { string_case_runtime }
      super
    end
    def builtins
      code=''
      PRIMITIVES.each do |name|
        next if @trim && !@dynamic_names && !@required_builtins.include?(name)
        @symbol_ids[name] ||= @symbol_ids.values.max+1
        arity={'__string_succ_info'=>1,'__string_unicode_case'=>1,'__string_bytesize'=>0,'__string_char_slice'=>2,'__string_codepoint'=>1,'__string_utf8_chr'=>1,'__string_binary_copy'=>0,'__string_binary?'=>0,'__string_ascii?'=>0,'__string_force_encoding'=>1,'__string_decode'=>1,'__string_length'=>0,'__string_byte'=>1,'__string_setbyte'=>2,'__string_slice'=>2,'__string_replace'=>1,'__string_mutable'=>0,'__string_add'=>1,'__string_chr'=>1,'__string_encode'=>2,'__string_empty'=>0}.fetch(name)
        operation=case name
        when '__string_succ_info' then '(call $vm_string_succ_info (local.get $self) (i64.load (local.get $argv)))'
        when '__string_length' then '(call $vm_string_char_length (local.get $self))'
        when '__string_bytesize' then '(i64.or (i64.shl (i64.extend_i32_u (i32.load offset=32 (local.get $p))) (i64.const 3)) (i64.const 1))'
        when '__string_empty' then '(select (i64.const 6) (i64.const 2) (i32.eqz (i32.load offset=32 (local.get $p))))'
        when '__string_byte' then '(call $vm_string_byte (local.get $self) (i64.load (local.get $argv)))'
        when '__string_unicode_case' then nil
        when '__string_ascii?' then '(select (i64.const 6) (i64.const 2) (i32.and (i32.load offset=4 (local.get $p)) (i32.const 8)))'
        when '__string_binary?' then '(select (i64.const 6) (i64.const 2) (i32.and (i32.load offset=4 (local.get $p)) (i32.const 4)))'
        when '__string_force_encoding' then '(call $vm_string_force_encoding (local.get $self) (i64.load (local.get $argv)))'
        when '__string_binary_copy' then '(call $vm_string_binary_copy (local.get $self))'
        when '__string_char_slice' then '(call $vm_string_char_slice (local.get $self) (i64.load (local.get $argv)) (i64.load offset=8 (local.get $argv)))'
        when '__string_utf8_chr' then '(call $vm_string_utf8_chr (i64.load (local.get $argv)))'
        when '__string_codepoint','__string_decode','__string_setbyte' then nil
        when '__string_slice' then '(call $vm_string_slice (local.get $self) (i64.load (local.get $argv)) (i64.load offset=8 (local.get $argv)))'
        when '__string_replace' then nil
        when '__string_mutable' then '(local.get $self)'
        when '__string_add' then '(call $vm_string_add (local.get $self) (i64.load (local.get $argv)))'
        when '__string_chr' then '(call $vm_string_chr (i64.load (local.get $argv)))'
        when '__string_encode' then nil
        end
        body="(if (i32.ne (local.get $argc) (i32.const #{arity})) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0))))"
        if %w[__string_mutable __string_replace __string_setbyte].include?(name)
          body+="(if (i32.and (i32.load offset=4 (local.get $p)) (i32.const 1)) (then (return (i32.const 1) (call $vm_error (i32.const #{frozen_error_class})) (i64.const 0))))"
        end
        body+=case name
        when '__string_unicode_case' then '(return (call $vm_string_unicode_case (local.get $self) (i32.wrap_i64 (i64.shr_s (i64.load (local.get $argv)) (i64.const 3)))))'
        when '__string_codepoint' then '(return (call $vm_string_codepoint (local.get $self) (i64.load (local.get $argv))))'
        when '__string_decode' then '(return (i32.const 0) (call $vm_string_decode_array (local.get $self) (i64.load (local.get $argv))) (i64.const 0))'
        when '__string_setbyte' then '(return (call $vm_string_setbyte (local.get $self) (i64.load (local.get $argv)) (i64.load offset=8 (local.get $argv))))'
        when '__string_encode' then '(return (call $vm_string_encode (local.get $self) (i64.load (local.get $argv)) (i64.load offset=8 (local.get $argv))))'
        when '__string_replace' then "(if (i32.ne (call $vm_kind (i64.load (local.get $argv))) (i32.const 1)) (then (return (i32.const 1) (call $vm_error (i32.const #{type_error_class})) (i64.const 0)))) (return (i32.const 0) (call $vm_string_replace (local.get $self) (i64.load (local.get $argv))) (i64.const 0))"
        else "(return (i32.const 0) #{operation} (i64.const 0))"
        end
        code+="(if (i32.and (i32.eq (local.get $kind) (i32.const 1)) (i32.eq (local.get $name) #{sid(name)})) (then #{body}))\n"
      end
      code+="(if (i32.eq (local.get $name) #{sid('__to_str')}) (then (if (i32.lt_s (call $vm_lookup (call $vm_class (local.get $self)) #{sid('to_str')}) (i32.const 0)) (then (return (i32.const 1) (call $vm_error (i32.const #{type_error_class})) (i64.const 0)))) (call $vm_send (local.get $self) #{sid('to_str')} (i32.const 0) (i32.const 0) (local.get $parent) (i64.const 0)) (local.set $t) (local.set $v) (local.set $s) (if (local.get $s) (then (return (local.get $s) (local.get $v) (local.get $t)))) (if (i32.ne (call $vm_kind (local.get $v)) (i32.const 1)) (then (return (i32.const 1) (call $vm_error (i32.const #{type_error_class})) (i64.const 0)))) (return (i32.const 0) (local.get $v) (i64.const 0))))\n"
      code+="(if (i32.and (i32.eq (local.get $kind) (i32.const 11)) (i32.and (i32.eq (local.get $name) #{sid('new')}) (call $vm_object_class_has_base (i32.load offset=32 (local.get $p)) (i32.const #{string_class})))) (then (if (i32.gt_u (local.get $argc) (i32.const 1)) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) (local.set $v (call $string_copy (i32.const 0) (i32.const 0))) (i32.store offset=8 (i32.wrap_i64 (local.get $v)) (i32.load offset=32 (local.get $p))) (if (local.get $argc) (then (call $vm_send (i64.load (local.get $argv)) #{sid('__to_str')} (i32.const 0) (i32.const 0) (local.get $parent) (i64.const 0)) (local.set $t) (local.set $init_value) (local.set $s) (if (local.get $s) (then (return (local.get $s) (local.get $init_value) (local.get $t)))) (drop (call $vm_string_replace (local.get $v) (local.get $init_value))))) (return (i32.const 0) (local.get $v) (i64.const 0))))\n"
      code+="(if (i32.eq (local.get $name) #{sid('__string_try_to_str')}) (then (if (local.get $argc) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) (if (i32.eq (local.get $kind) (i32.const 1)) (then (return (i32.const 0) (local.get $self) (i64.const 0)))) (return (call $vm_core_try_conversion (local.get $self) #{sid('to_str')} (i32.const 1) (local.get $parent)))))\n"
      code+super
    end
  end
  GenericGenerator.prepend(StringRuntime)
end

require_relative 'string_runtime_builtins_ir'
ChiburuPrototype::StringRuntime.prepend(ChiburuPrototype::StringRuntimeBuiltinsIR) unless ChiburuPrototype::StringRuntime.ancestors.include?(ChiburuPrototype::StringRuntimeBuiltinsIR)
