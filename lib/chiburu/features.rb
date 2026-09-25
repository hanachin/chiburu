# frozen_string_literal: true
require "json"
require "set"
require_relative "rite"
require_relative "feature_rules"
require_relative "operand_features"
require_relative "method_aliases"
require_relative "core_selection"

module Chiburu
  class Features
    ARRAY_EXTRA_GROUPS = {
      'op_array_at' => %w[at],
      'op_array_clear' => %w[clear],
      'op_array_delete_at' => %w[delete_at],
      'op_array_first' => %w[first],
      'op_array_last' => %w[last],
      'op_array_pop' => %w[pop],
      'op_array_shift' => %w[shift],
      'op_array_unshift' => %w[unshift],
      'op_array_copy' => %w[dup],
      'op_array_query' => %w[include?],
      'op_array_flatten_bang' => %w[flatten!],
      'op_array_equal' => %w[==],
      'op_array_concat' => %w[+]
    }.freeze
    ARRAY_EXTRA_FEATURES = ARRAY_EXTRA_GROUPS.keys.freeze
    HASH_EXTRA_GROUPS = {
      'op_hash_to_h' => %w[to_h],
      'op_hash_clear' => %w[clear],
      'op_hash_copy' => %w[dup],
      'op_hash_key' => %w[key],
      'op_hash_values' => %w[values]
    }.freeze
    HASH_EXTRA_FEATURES = (HASH_EXTRA_GROUPS.keys + %w[op_hash_class op_hash_merge_fallback op_hash_flatten_fallback]).freeze
    ENUMERABLE = %w[op_reflect op_exception op_enumerable op_iteration op_count op_find op_reduce op_loop op_closure op_blkpush op_array op_object op_mixin op_upvar op_rest op_setidx op_public_send op_string op_splat_call].freeze
    TYPE_QUERY_ENTRY_GROUPS = {
      'op_type_is_a' => %w[is_a? kind_of?],
      'op_type_instance_of' => %w[instance_of?],
      'op_type_ancestors' => %w[ancestors]
    }.freeze
    TYPE_QUERY_ENTRY_FEATURES = TYPE_QUERY_ENTRY_GROUPS.keys.freeze
    ARRAY_SET_OPERATION_GROUPS = {
      'op_array_and' => %w[&],
      'op_array_or' => %w[|],
      'op_array_uniq_bang' => %w[uniq!]
    }.freeze
    ARRAY_SET_OPERATION_FEATURES = ARRAY_SET_OPERATION_GROUPS.keys.freeze
    COLLECTION_TEXT_ENTRY_FEATURES = %w[op_array_join op_array_text op_hash_text].freeze
    ARRAY_NATIVE_FEATURES = (%w[op_array_get op_array_set op_array_index_range op_array_index_float op_array_initialize op_array_initialize_copy op_array_eql op_array_cmp op_array_hash op_array_freeze op_array_frozen op_array_push op_array_class_index op_array_class_include op_array_min op_array_max op_array_minmax] + ARRAY_SET_OPERATION_FEATURES).freeze
    HASH_DEFAULT_METHOD_FEATURES = %w[op_hash_default_value op_hash_default_proc_value op_hash_default_proc op_hash_default_set].freeze
    HASH_NATIVE_FEATURES = (%w[op_hash_default_state op_hash_delete op_hash_freeze op_hash_frozen op_hash_key_query op_hash_to_a op_hash_shift op_hash_assoc op_hash_rassoc op_hash_replace] + HASH_DEFAULT_METHOD_FEATURES + HASH_EXTRA_FEATURES).freeze
    HASH_CORE_NATIVE_GROUPS = {
      'op_hash_code' => %w[__vm_hash_code],
      'op_hash_code_set' => %w[__vm_hash_code_set],
      'op_hash_append' => %w[__vm_hash_append],
      'op_hash_update' => %w[__vm_hash_update],
      'op_hash_replace_entries' => %w[__vm_hash_replace_entries],
      'op_hash_value' => %w[__vm_hash_value]
    }.freeze
    HASH_CORE_NATIVE_FEATURES = HASH_CORE_NATIVE_GROUPS.keys.freeze
    STRING_CORE_GROUPS = {
      'op_string_capitalize' => %w[capitalize],
      'op_string_capitalize_bang' => %w[capitalize!],
      'op_string_chop' => %w[chop],
      'op_string_chop_bang' => %w[chop!],
      'op_string_chomp' => %w[chomp],
      'op_string_chomp_bang' => %w[chomp!],
      'op_string_reverse' => %w[reverse],
      'op_string_reverse_bang' => %w[reverse!]
    }.freeze
    STRING_ACCESS_GROUPS = {
      'op_string_set' => %w[[]=],
      'op_string_byteslice' => %w[byteslice],
      'op_string_bytesplice' => %w[bytesplice],
      'op_string_freeze' => %w[freeze],
      'op_string_frozen' => %w[frozen?],
      'op_string_inspect' => %w[inspect]
    }.freeze
    STRING_COMPARE_GROUPS = {
      'op_string_eql' => %w[eql?],
      'op_string_ne' => %w[!=]
    }.freeze
    STRING_INIT_GROUPS = {
      'op_string_initialize' => %w[initialize],
      'op_string_initialize_copy' => %w[initialize_copy]
    }.freeze
    STRING_NATIVE_FEATURES = (STRING_COMPARE_GROUPS.keys + STRING_INIT_GROUPS.keys + %w[op_string_replace]).freeze
    RANGE_ENTRY_GROUPS = {
      'op_range_begin' => %w[begin],
      'op_range_end' => %w[end],
      'op_range_exclude_end' => %w[exclude_end?],
      'op_range_include' => %w[include?],
      'op_range_member' => %w[member?],
      'op_range_case_equal' => %w[===]
    }.freeze
    RANGE_NATIVE_GROUPS = {
      'op_range_eq' => %w[==],
      'op_range_eql' => %w[eql?],
      'op_range_hash' => %w[hash],
      'op_range_dup' => %w[dup],
      'op_range_clone' => %w[clone],
      'op_range_to_s' => %w[to_s],
      'op_range_inspect' => %w[inspect],
      'op_range_to_a' => %w[to_a],
      'op_range_first' => %w[first],
      'op_range_last' => %w[last],
      'op_range_new' => %w[new],
      'op_range_initialize' => %w[initialize],
      'op_range_initialize_copy' => %w[initialize_copy]
    }.merge(RANGE_ENTRY_GROUPS).freeze
    RANGE_NATIVE_FEATURES = RANGE_NATIVE_GROUPS.keys.freeze
    RANGE_CORE_ROOTS = {
      'first' => [268],
      'last' => [270],
      'min' => [159, 271],
      'max' => [160, 273],
      'cover?' => [275],
      'overlap?' => [276, 277],
      'size' => [278]
    }.freeze
    INTEGER_NATIVE_FEATURES = %w[
      op_integer_mod op_integer_and op_integer_or op_integer_xor op_integer_not
      op_integer_lshift op_integer_rshift op_integer_negate op_integer_positive op_integer_bit
    ].freeze
    BASIC_EMPTY_GROUPS = {
      'op_array_empty' => :array,
      'op_string_empty' => :string,
      'op_hash_empty' => :hash
    }.freeze
    BASIC_EMPTY_FEATURES = BASIC_EMPTY_GROUPS.keys.freeze
    BASIC_ABS_GROUPS = {
      'op_integer_abs' => :integer,
      'op_float_abs' => :float
    }.freeze
    BASIC_ABS_FEATURES = BASIC_ABS_GROUPS.keys.freeze
    NUMERIC_CONVERSION_GROUPS = {
      'to_i' => { integer: 'op_basic_to_i', float: 'op_float_to_i' }.freeze,
      'to_f' => { integer: 'op_integer_to_f', float: 'op_float_to_f' }.freeze
    }.freeze
    NUMERIC_CONVERSION_FEATURES = NUMERIC_CONVERSION_GROUPS.values.flat_map(&:values).uniq.freeze
    NUMERIC_ZERO_GROUPS = {
      'zero?' => { integer: 'op_integer_zero', float: 'op_float_zero' }.freeze,
      'nonzero?' => { integer: 'op_integer_nonzero', float: 'op_float_nonzero' }.freeze
    }.freeze
    NUMERIC_ZERO_FEATURES = NUMERIC_ZERO_GROUPS.values.flat_map(&:values).uniq.freeze
    NUMERIC_UNARY_GROUPS = {
      '-@' => { integer: 'op_integer_negate', float: 'op_float_negate' }.freeze,
      '+@' => { integer: 'op_integer_positive', float: 'op_float_positive' }.freeze
    }.freeze
    NUMERIC_UNARY_FEATURES = NUMERIC_UNARY_GROUPS.values.flat_map(&:values).uniq.freeze
    BASIC_NATIVE_FEATURES = (%w[op_basic_dup op_basic_clone] + NUMERIC_CONVERSION_FEATURES + BASIC_ABS_FEATURES + BASIC_EMPTY_FEATURES).freeze
    KERNEL_CONVERSION_CORE_FEATURES = {
      'Array' => 'chiburu_core_223',
      'Hash' => 'chiburu_core_224',
      'String' => 'chiburu_core_225',
      'Integer' => 'chiburu_core_226',
      'Float' => 'chiburu_core_227'
    }.freeze
    KERNEL_NATIVE_ENTRY_GROUPS = {
      'op_kernel_fail' => %w[fail],
      'op_kernel_method_name' => %w[__method__],
      'op_kernel_callee_name' => %w[__callee__]
    }.freeze
    KERNEL_NATIVE_ENTRY_FEATURES = KERNEL_NATIVE_ENTRY_GROUPS.keys.freeze
    EXCEPTION_NATIVE_FEATURES = %w[op_exception_details op_exception_backtrace].freeze
    MODULE_QUERY_FEATURES = %w[op_module_const_defined op_module_const_get op_module_const_set op_module_remove_const op_module_method_defined].freeze
    MODULE_MIXIN_ENTRY_FEATURES = %w[op_module_include op_module_prepend op_module_include_query].freeze
    METHOD_VISIBILITY_ENTRY_GROUPS = {
      'op_method_private' => %w[private],
      'op_method_protected' => %w[protected],
      'op_method_public' => %w[public],
      'op_method_module_function' => %w[module_function]
    }.freeze
    METHOD_VISIBILITY_ENTRY_FEATURES = METHOD_VISIBILITY_ENTRY_GROUPS.keys.freeze
    METHOD_REMOVAL_ENTRY_FEATURES = %w[op_method_remove op_method_undef].freeze
    MODULE_LIST_ENTRY_FEATURES = %w[op_module_constants op_module_included_modules].freeze
    IVAR_REFLECTION_ENTRY_GROUPS = {
      'op_instance_variable_get' => %w[instance_variable_get],
      'op_instance_variable_set' => %w[instance_variable_set],
      'op_instance_variable_defined' => %w[instance_variable_defined?],
      'op_instance_variables' => %w[instance_variables]
    }.freeze
    IVAR_REFLECTION_ENTRY_FEATURES = IVAR_REFLECTION_ENTRY_GROUPS.keys.freeze
    LEXICAL_REFLECTION_ENTRY_GROUPS = {
      'op_local_variables' => %w[local_variables],
      'op_module_nesting' => %w[nesting]
    }.freeze
    LEXICAL_REFLECTION_ENTRY_FEATURES = LEXICAL_REFLECTION_ENTRY_GROUPS.keys.freeze
    METHOD_LIST_ENTRY_GROUPS = {
      'op_method_list_methods' => %w[methods],
      'op_method_list_private_methods' => %w[private_methods],
      'op_method_list_protected_methods' => %w[protected_methods],
      'op_method_list_public_methods' => %w[public_methods],
      'op_method_list_singleton_methods' => %w[singleton_methods],
      'op_method_list_instance_methods' => %w[instance_methods],
      'op_method_list_private_instance_methods' => %w[private_instance_methods],
      'op_method_list_protected_instance_methods' => %w[protected_instance_methods],
      'op_method_list_public_instance_methods' => %w[public_instance_methods]
    }.freeze
    METHOD_LIST_ENTRY_FEATURES = METHOD_LIST_ENTRY_GROUPS.keys.freeze
    PROC_ENTRY_GROUPS = {
      'op_proc_lambda_query' => %w[lambda?],
      'op_proc_to_proc' => %w[to_proc],
      'op_proc_call_alias' => %w[=== yield],
      'op_proc_inspect' => %w[inspect to_s],
      'op_kernel_proc' => %w[proc]
    }.freeze
    PROC_ENTRY_FEATURES = PROC_ENTRY_GROUPS.keys.freeze
    CLASS_EXT_ENTRY_GROUPS = {
      'op_class_subclasses' => %w[subclasses],
      'op_class_attached_object' => %w[attached_object],
      'op_class_singleton_query' => %w[singleton_class?],
      'op_class_exec' => %w[class_exec],
      'op_module_exec' => %w[module_exec],
      'op_class_lt' => %w[<],
      'op_class_le' => %w[<=],
      'op_class_gt' => %w[>],
      'op_class_ge' => %w[>=],
      'op_class_cmp' => %w[<=>]
    }.freeze
    CLASS_EXT_ENTRY_FEATURES = CLASS_EXT_ENTRY_GROUPS.keys.freeze
    CLASS_COMPARE_OPCODE_FEATURES = {
      'LT' => 'op_class_lt',
      'LE' => 'op_class_le',
      'GT' => 'op_class_gt',
      'GE' => 'op_class_ge'
    }.freeze
    MODULE_NATIVE_FEATURES = (MODULE_MIXIN_ENTRY_FEATURES + METHOD_VISIBILITY_ENTRY_FEATURES + METHOD_REMOVAL_ENTRY_FEATURES).freeze
    CV_NATIVE_FEATURES = %w[op_cv_defined op_cv_get op_cv_set op_cv_list op_cv_remove].freeze
    FLOAT_NATIVE_FEATURES = %w[op_float_class op_float_constants op_float_finite op_float_infinite op_float_nan].freeze
    ENCODING_NATIVE_FEATURES = %w[op_encoding_literal op_encoding_class op_encoding_query op_encoding_force op_encoding_valid].freeze
    TIME_NATIVE_FEATURES = %w[op_time op_float op_object].freeze
    SYMBOL_CASE_METHODS = %w[capitalize downcase upcase casecmp casecmp?].freeze
    SYMBOL_NATIVE_FEATURES = %w[op_symbol_class op_symbol_all_symbols].freeze
    NUMERIC_NATIVE_GROUPS = {
      'op_numeric_ceil' => %w[ceil],
      'op_numeric_floor' => %w[floor],
      'op_numeric_round' => %w[round],
      'op_numeric_truncate' => %w[truncate],
      'op_numeric_next' => %w[next],
      'op_numeric_succ' => %w[succ],
      'op_numeric_radix' => %w[to_s],
      'op_numeric_quo' => %w[quo],
      'op_numeric_divmod' => %w[divmod],
      'op_numeric_mod' => %w[%]
    }.freeze
    NUMERIC_ORDER_GROUPS = {
      'op_numeric_lt' => %w[<],
      'op_numeric_le' => %w[<=],
      'op_numeric_gt' => %w[>],
      'op_numeric_ge' => %w[>=]
    }.freeze
    NUMERIC_NATIVE_FEATURES = (NUMERIC_NATIVE_GROUPS.keys + NUMERIC_ORDER_GROUPS.keys).freeze
    NUMERIC_EXT_GROUPS = {
      'op_numeric_div' => %w[div],
      'op_numeric_pow' => %w[pow],
      'op_numeric_gcd' => %w[gcd],
      'op_numeric_lcm' => %w[lcm],
      'op_numeric_ceildiv' => %w[ceildiv],
      'op_numeric_even' => %w[even?],
      'op_numeric_odd' => %w[odd?],
      'op_numeric_digits' => %w[digits],
      'op_numeric_sqrt' => %w[sqrt],
      'op_numeric_bit_length' => %w[bit_length]
    }.freeze
    NUMERIC_EXT_FEATURES = (NUMERIC_EXT_GROUPS.keys + NUMERIC_ZERO_FEATURES).freeze
    ARRAY_NATIVE_CORE_RANGES = [8..30, 57..58, 66..67, 74..111].freeze
    HASH_NATIVE_CORE_RANGES = [35..55, 111..131].freeze
    STRING_NATIVE_CORE_RANGES = [133..161].freeze
    RANGE_NATIVE_CORE_RANGES = [268..278].freeze
    ENUMERATOR_RETURNS = %w[each each_pair times map collect each_index map! collect! each_with_index select find_all filter select! filter! reject reject! each_key each_value loop].freeze
    ENUMERABLE_METHODS = %w[find detect drop drop_while take take_while each_cons each_slice group_by first count flat_map max_by min_by minmax minmax_by none? one? all? any? each_with_object reverse_each cycle find_index zip to_h filter_map tally grep_v each_entry].freeze
    STRING_NATIVE_GROUPS = {
      'op_string_swapcase' => %w[swapcase],
      'op_string_swapcase_bang' => %w[swapcase!],
      'op_string_casecmp' => %w[casecmp],
      'op_string_count_pattern' => %w[count],
      'op_string_delete' => %w[delete],
      'op_string_delete_bang' => %w[delete!],
      'op_string_squeeze' => %w[squeeze],
      'op_string_squeeze_bang' => %w[squeeze!],
      'op_string_tr' => %w[tr],
      'op_string_tr_bang' => %w[tr!],
      'op_string_tr_s' => %w[tr_s],
      'op_string_tr_s_bang' => %w[tr_s!],
      'op_string_succ' => %w[succ],
      'op_string_succ_bang' => %w[succ!],
      'op_string_dump' => %w[dump],
      'op_string_nextchar' => %w[__vm_string_nextchar],
      'op_string_decimal' => %w[__vm_string_decimal]
    }.freeze
    STRING_NATIVE_MUTATING_FEATURES = %w[
      op_string_swapcase_bang op_string_delete_bang op_string_squeeze_bang
      op_string_tr_bang op_string_tr_s_bang op_string_succ_bang
    ].freeze
    STRING_SCAN_NATIVE_GROUPS = {
      'op_string_scan_index' => %w[index],
      'op_string_scan_rindex' => %w[rindex],
      'op_string_scan_width' => %w[__vm_string_width],
      'op_string_scan_piece' => %w[__vm_string_piece],
      'op_string_scan_find' => %w[__vm_string_find],
      'op_string_scan_line' => %w[__vm_string_line_end],
      'op_string_scan_mode' => %w[__vm_string_sub_mode],
      'op_string_scan_expand' => %w[__vm_string_expand]
    }.freeze
    STRING_SCAN_NATIVE_FEATURES = STRING_SCAN_NATIVE_GROUPS.keys.freeze
    STRING_EXTENSION_DEPENDENCIES = {
      'op_string_repeat' => %w[*],
      'op_string_to_i' => %w[to_i],
      'op_string_hash' => %w[hash],
      'op_string_getbyte' => %w[getbyte],
      'op_string_ord' => %w[ord],
      'op_string_lstrip' => %w[lstrip],
      'op_string_rstrip' => %w[rstrip],
      'op_string_strip' => %w[strip],
      'op_integer_chr' => %w[chr]
    }.freeze
    STRING_EXTRA_GROUPS = {
      'op_string_start_with' => %w[start_with?],
      'op_string_end_with' => %w[end_with?],
      'op_string_include' => %w[include?],
      'op_string_b' => %w[b],
      'op_string_dup' => %w[dup],
      'op_string_bytes' => %w[bytes],
      'op_string_chars' => %w[chars],
      'op_string_parse' => %w[to_f],
      'op_string_upcase' => %w[upcase],
      'op_string_downcase' => %w[downcase],
      'op_string_upcase_bang' => %w[upcase!],
      'op_string_downcase_bang' => %w[downcase!],
      'op_string_append' => %w[<< concat],
      'op_string_clear' => %w[clear],
      'op_string_setbyte' => %w[setbyte],
      'op_string_slice_bang' => %w[slice!],
      'op_string_lstrip_bang' => %w[lstrip!],
      'op_string_rstrip_bang' => %w[rstrip!],
      'op_string_strip_bang' => %w[strip!]
    }.freeze
    attr_reader :rite, :extra

    def initialize(bytes, real_host: false, range_ext: ENV.fetch("CHIBURU_RANGE_EXT", "1") == "1", type_context: nil, rbs: nil)
      raise ArgumentError, "CHIBURU_RANGE_EXT must be 0 or 1" unless %w[0 1].include?(ENV.fetch("CHIBURU_RANGE_EXT", "1"))
      @rite = Rite.new(bytes, type_context: type_context, rbs: rbs)
      @closed_world_types = type_context&.fetch(:closed_world, false) ? @rite.observed_types.dup : nil
      @snapshot_collection_subclasses = type_context&.fetch(:collection_subclasses, true)
      @closed_world_hash_key_types = if @closed_world_types && type_context&.fetch(:hash_heap_empty, false)
        @rite.hash_key_types.dup
      end
      @extra = Set.new
      FEATURE_RULES.each do |kind, tokens, flags|
        matched = tokens.any? { |token| kind == "symbol" ? symbol?(token) : @rite.bytes.include?(token.b) }
        # String/Array/Hash have their own dup dispatch. A proven call to those
        # methods does not require copying arbitrary objects or class tables.
        if matched && tokens == ['dup'] && flags.include?('op_basic_dup') && @closed_world_types && !unbounded_method_lookup?
          calls = @rite.typed_calls.select { |call| call[:method] == 'dup' }
          if !calls.empty? && calls.all? { |call| !call[:receiver].empty? && (call[:receiver] - %i[string array hash]).empty? }
            flags = flags - ['op_basic_dup']
          end
        end
        @extra.merge(flags) if matched
      end
      # A method definition contributes its name to the RITE symbol table.
      # Keep native Kernel#puts only for an actual call site (including literal
      # send/public_send(:puts)), not merely for a user-defined method named puts.
      if @rite.calls.any? { |call| call[:method] == "puts" || call[:dynamic_name] == "puts" }
        @extra.merge(%w[op_puts op_string])
      end
      @extra << "op_time_format" if symbol?("strftime")
      if symbol?("Time")
        @extra.merge(TIME_NATIVE_FEATURES)
      end
      @extra << "op_encoding_literal" if symbol?("__ENCODING__")
      if symbol?("Encoding")
        @extra.merge(%w[op_encoding_class op_object op_const_store op_string_mut])
      end
      if symbol?("encoding")
        @extra.merge(%w[op_encoding_query op_string_mut])
      end
      if symbol?("force_encoding")
        @extra.merge(%w[op_encoding_force op_string_mut])
      end
      @extra << "op_encoding_valid" if symbol?("valid_encoding?")
      read_operands
      names = @rite.names
      range = names.intersect?(%w[RANGE_INC RANGE_EXC]) || symbol?("Range")
      if range
        @extra << "op_range"
        RANGE_ENTRY_GROUPS.each do |feature, methods|
          @extra << feature if unbounded_method_lookup? || owner_method?(:range, methods)
        end
        @extra << "op_range_eq" if owner_method?(:range, %w[==])
        @extra << "op_range_eql" if owner_method?(:range, %w[eql?])
        @extra << "op_range_hash" if owner_method?(:range, %w[hash])
        @extra << "op_range_dup" if owner_method?(:range, %w[dup])
        @extra << "op_range_clone" if owner_method?(:range, %w[clone])
        @extra << "op_range_to_s" if names.include?("STRCAT") || owner_method?(:range, %w[to_s])
        @extra << "op_range_inspect" if owner_method?(:range, %w[inspect])
        @extra << "op_range_to_a" if owner_method?(:range, %w[to_a])
        @extra << "op_range_new" if @rite.receiver_calls?(:range_class, %w[new])
        @extra << "op_range_initialize" if owner_method?(:range, %w[initialize])
        @extra << "op_range_initialize_copy" if owner_method?(:range, %w[initialize_copy])
        @extra << "op_range_first" if !range_ext && owner_method?(:range, %w[first])
        @extra << "op_range_last" if !range_ext && owner_method?(:range, %w[last])
        if owner_method?(:range, %w[each])
          @extra.merge(ENUMERABLE)
          @extra << "op_range_each"
        end
      end
      @extra << "op_symbol_class" if symbol?("Symbol")
      if symbol?("all_symbols")
        @extra.merge(%w[op_symbol_all_symbols op_symbol_class op_intern op_array op_string])
      end
      if owner_method?(:symbol, SYMBOL_CASE_METHODS)
        @extra.merge(ENUMERABLE)
        @extra.merge(%w[op_symbol_class op_intern op_compare op_case_equal op_message op_exception])
      end
      symbol_inspect = owner_method?(:symbol, %w[inspect])
      scalar_inspect = {
        "op_integer_inspect" => :integer,
        "op_nil_inspect" => :nil,
        "op_bool_inspect" => :bool
      }.select { |_feature, owner| owner_method?(owner, %w[inspect]) }
      if symbol_inspect || !scalar_inspect.empty?
        @extra.merge(%w[op_string op_message op_exception])
        @extra << "op_symbol_inspect" if symbol_inspect
        @extra.merge(scalar_inspect.keys)
      end
      # Symbol length and emptiness queries share name/UTF-8 decoding, but keep
      # their native entry gates independent.
      symbol_length = owner_method?(:symbol, %w[size length])
      symbol_empty = owner_method?(:symbol, %w[empty?])
      if symbol_length || symbol_empty
        @extra.merge(%w[op_string op_object op_message op_exception op_blkpush op_closure])
        @extra << "op_symbol_length" if symbol_length
        @extra << "op_symbol_empty" if symbol_empty
      end
      add_numeric_conversion_selection(@extra)
      add_numeric_zero_selection(@extra, typed_calls: @rite.typed_calls)
      add_numeric_unary_selection(@extra, typed_calls: @rite.typed_calls)
      add_basic_abs_selection(@extra)
      add_basic_empty_selection(@extra)
      IVAR_REFLECTION_ENTRY_GROUPS.each do |feature, method_names|
        next unless method_names.any? { |name| symbol?(name) }
        @extra << feature
        @extra.merge(%w[op_object op_array op_string op_message op_exception op_intern op_mixin op_class_vars])
      end
      if %w[catch throw UncaughtThrowError].any? { |name| symbol?(name) }
        @extra.merge(ENUMERABLE)
        @extra.merge(%w[op_catch op_exception_details op_exception_backtrace op_message op_exception op_string op_symbol_inspect op_array_join op_array_text op_hash_text op_hash op_float op_float_text op_kernel_hooks])
      end
      if names.include?("CLASS") && %w[Integer Float String Symbol Array Hash NilClass TrueClass FalseClass].any? { |name| symbol?(name) }
        @extra.merge(%w[op_native_methods op_object op_reflect op_mixin op_alias op_sclass op_string op_message op_exception])
      end
      if %w[Method UnboundMethod method instance_method singleton_method bind_call].any? { |name| symbol?(name) }
        @extra.merge(ENUMERABLE)
        @extra.merge(%w[op_method_object op_native_methods op_proc_parameters op_keywords op_kw_splat op_kwrest op_hash op_attr op_alias op_sclass op_intern op_message op_exception_details op_exception_backtrace op_exception op_string op_method_missing op_kernel_hooks op_class_vars op_module_root_mixins op_method_visibility_state op_dynamic_class op_float op_basic_dup op_basic_clone op_basic_to_i op_integer_abs op_float_abs op_array_empty op_string_empty op_hash_empty op_symbol_inspect])
        @extra.merge(PROC_ENTRY_FEATURES)
      end
      if symbol?("Set")
        @extra.merge(ENUMERABLE)
        @extra.merge(%w[op_set op_case_equal op_string_new op_range op_range_each op_dynamic_class op_superclass op_basic_dup op_basic_clone op_basic_to_i op_integer_abs op_float_abs op_array_empty op_string_empty op_hash_empty op_const_store op_module_root_mixins op_method_visibility_state op_class_vars op_sclass op_attr op_alias op_hash op_hash_keys op_string_mut op_string_index op_symbol_inspect op_array_join op_array_text op_hash_text op_float op_float_text op_intern op_message op_exception op_kernel_hooks op_kernel_blocks])
        @extra.merge(PROC_ENTRY_FEATURES)
        @extra.merge(STRING_SCAN_NATIVE_FEATURES)
      end
      uncertain_calls=@rite.calls.reject { |call| call[:literal_block] }.map { |call| call[:method] }
      enum_returns=ENUMERATOR_RETURNS & uncertain_calls
      # Dynamic sends may name a method at runtime. Retain all return paths.
      @rite.calls.each do |call|
        next unless call[:method].nil? || %w[send __send__ public_send].include?(call[:method])
        enum_returns |= call[:dynamic_name] ? (ENUMERATOR_RETURNS & [call[:dynamic_name]]) : ENUMERATOR_RETURNS
      end
      enum_returns.each { |name| @extra << "op_enum_return_#{name.bytes.reduce(2166136261) { |h,b| ((h^b)*16777619)&0xffffffff }}" }
      enum_auto=!enum_returns.empty? || @rite.calls.any? { |call| %w[to_enum enum_for].include?(call[:method]) }
      if !enum_returns.empty? || %w[Enumerator StopIteration].any? { |name| symbol?(name) } || @rite.calls.any? { |call| %w[to_enum enum_for next next_values peek peek_values feed with_index with_object produce chunk chunk_while zip].include?(call[:method]) }
        @extra.merge(ENUMERABLE)
        @extra.merge(%w[op_enumerator op_compare op_instance_exec op_range op_range_each op_dynamic_class op_superclass op_basic_dup op_basic_clone op_basic_to_i op_integer_abs op_float_abs op_array_empty op_string_empty op_hash_empty op_const_store op_module_root_mixins op_method_visibility_state op_class_vars op_sclass op_attr op_alias op_keywords op_kw_splat op_kwrest op_hash op_hash_keys op_hashcat op_string_mut op_string_index op_symbol_inspect op_array_join op_array_text op_hash_text op_float op_float_text op_intern op_message op_exception_details op_exception_backtrace op_exception op_kernel_hooks op_kernel_blocks op_case_equal])
        @extra.merge(PROC_ENTRY_FEATURES)
        @extra << "op_enum_auto" if enum_auto
      end
      if symbol?("Data")
        @extra.merge(ENUMERABLE)
        @extra.merge(%w[op_data op_dynamic_class op_superclass op_basic_dup op_basic_clone op_basic_to_i op_integer_abs op_float_abs op_array_empty op_string_empty op_hash_empty op_const_store op_module_root_mixins op_method_visibility_state op_class_vars op_sclass op_attr op_alias op_keywords op_kw_splat op_kwrest op_hash op_hash_keys op_hashcat op_string_mut op_string_index op_symbol_inspect op_array_join op_array_text op_hash_text op_float op_float_text op_intern op_message op_exception op_kernel_hooks op_kernel_blocks op_range op_case_equal])
      end
      if symbol?("Struct")
        @extra.merge(ENUMERABLE)
        @extra.merge(%w[op_struct op_range op_dynamic_class op_superclass op_basic_dup op_basic_clone op_basic_to_i op_integer_abs op_float_abs op_array_empty op_string_empty op_hash_empty op_const_store op_module_root_mixins op_method_visibility_state op_class_vars op_sclass op_attr op_alias op_keywords op_kw_splat op_hash op_hash_keys op_hashcat op_string_mut op_string_index op_symbol_inspect op_array_join op_array_text op_hash_text op_float op_float_text op_intern op_message op_exception op_kernel_hooks op_kernel_blocks])
      end
      if %w[sprintf format].any? { |name| symbol?(name) } || owner_method?(:string, %w[%])
        @extra.merge(ENUMERABLE)
        @extra.merge(%w[op_sprintf op_integer_chr op_string_repeat chiburu_core_226 chiburu_core_227 op_kernel_hooks op_hash op_hash_keys op_hashcat op_float op_float_to_i op_integer_to_f op_float_to_f op_basic_dup op_basic_clone op_basic_to_i op_integer_abs op_float_abs op_array_empty op_string_empty op_hash_empty op_case_equal op_string_mut op_string_index op_numeric_radix op_intern op_symbol_inspect op_array_join op_array_text op_hash_text op_float_text op_range op_reflect op_message op_exception])
        @extra.merge(STRING_SCAN_NATIVE_FEATURES)
      end
      if %w[tap to_a to_h to_i to_f].any? { |name| symbol?(name) }
        @extra.merge(ENUMERABLE)
        @extra.merge(%w[op_hash op_float op_message op_exception])
      end
      if symbol?("__case_eqq") || names.include?("ARYCAT")
        @extra.merge(ENUMERABLE)
        @extra.merge(%w[op_case_splat op_case_equal op_hash op_string op_reflect op_message op_exception])
      end
      if %w[__pat_values __except].any? { |name| symbol?(name) }
        @extra.merge(ENUMERABLE)
        @extra.merge(%w[op_hash_pattern op_hash op_case_equal op_string op_message op_exception])
      end
      if names.include?("HASHADD")
        @extra.merge(ENUMERABLE)
        @extra.merge(%w[op_hash op_message op_exception op_string])
      end
      if symbol?("`")
        @extra.merge(ENUMERABLE)
        @extra.merge(%w[op_kernel_command op_message op_exception op_string])
      end
      if symbol?("deconstruct_keys")
        @extra.merge(%w[op_hash_deconstruct op_hash op_object op_closure op_message op_exception op_string])
      end
      numeric_order = NUMERIC_ORDER_GROUPS.filter_map { |flag, names| flag if names.any? { |name| symbol?(name) } }
      unless numeric_order.empty?
        @extra.merge(numeric_order)
        @extra.merge(%w[op_float op_object op_closure op_message op_exception op_string])
      end
      if %w[method_added singleton_method_added].any? { |name| symbol?(name) }
        @extra.merge(%w[op_def_hooks op_kernel_hooks op_object op_closure op_blkpush op_sclass op_class_vars op_mixin op_string op_message op_exception])
      end
      if %w[alias_method remove_method undef_method].any? { |name| symbol?(name) }
        @extra.merge(%w[op_native_methods op_object op_reflect op_mixin op_alias op_sclass op_string op_message op_exception])
      end
      if %w[remove_method undef_method].any? { |name| symbol?(name) }
        @extra.merge(ENUMERABLE)
        @extra.merge(%w[op_method_hooks op_module_root_mixins op_method_visibility_state op_basic_dup op_basic_clone op_basic_to_i op_integer_abs op_float_abs op_array_empty op_string_empty op_hash_empty op_class_vars op_sclass op_attr op_alias op_const_store op_intern])
      end
      METHOD_LIST_ENTRY_GROUPS.each do |flag, names|
        next unless names.any? { |name| symbol?(name) }
        @extra << flag
        @extra.merge(ENUMERABLE)
        @extra.merge(%w[op_sclass op_module_root_mixins op_method_visibility_state op_class_vars op_string op_message op_exception op_intern])
      end
      if symbol?("define_singleton_method")
        @extra.merge(ENUMERABLE)
        @extra.merge(%w[op_define_singleton op_sclass op_class_vars op_intern op_string_mut op_hash op_message op_exception])
      end
      LEXICAL_REFLECTION_ENTRY_GROUPS.each do |feature, method_names|
        next unless method_names.any? { |name| symbol?(name) }
        @extra << feature
        @extra.merge(%w[op_lexical_reflect_state op_proc_parameters op_intern op_object op_mixin op_array op_string op_reflect op_message op_exception])
        @extra.merge(PROC_ENTRY_FEATURES)
      end
      @extra.merge(%w[op_singleton_query op_sclass op_object op_mixin op_class_vars op_reflect op_message op_exception op_string]) if symbol?("singleton_class")
      @extra.merge(%w[op_global_list op_globals op_array op_object op_mixin op_message op_exception op_string]) if symbol?("global_variables")
      module_list_features = {
        "constants" => "op_module_constants",
        "included_modules" => "op_module_included_modules"
      }
      module_list_features.each do |name, flag|
        next unless symbol?(name)
        @extra << flag
        @extra.merge(%w[op_object op_mixin op_array op_const_store op_string op_message op_exception])
      end
      cv_features = {
        "class_variable_defined?" => %w[op_cv_defined],
        "class_variable_get" => %w[op_cv_get],
        "class_variable_set" => %w[op_cv_set op_class_vars op_intern],
        "class_variables" => %w[op_cv_list],
        "remove_class_variable" => %w[op_cv_remove op_class_vars]
      }
      cv_features.each do |name, flags|
        next unless symbol?(name)
        @extra.merge(flags)
        @extra.merge(%w[op_object op_mixin op_array op_string op_message op_exception])
      end
      if %w[instance_exec class_exec module_exec instance_eval].any? { |name| symbol?(name) }
        @extra.merge(ENUMERABLE)
        @extra.merge(%w[op_instance_exec op_keywords op_kw_splat op_hash op_message op_exception])
      end
      CLASS_EXT_ENTRY_GROUPS.each do |feature, method_names|
        @extra << feature if method_names.any? { |name| symbol?(name) }
      end
      CLASS_COMPARE_OPCODE_FEATURES.each do |opcode, feature|
        @extra << feature if names.include?(opcode)
      end
      @extra.merge(CLASS_EXT_ENTRY_FEATURES) if unbounded_method_lookup? && %w[Class Module].any? { |name| symbol?(name) }
      if @extra.intersect?(Set.new(CLASS_EXT_ENTRY_FEATURES))
        @extra.merge(%w[op_object op_mixin op_sclass op_array op_reflect op_message op_exception op_string op_closure op_blkpush])
      end
      if %w[class_exec module_exec].any? { |name| symbol?(name) }
        @extra.merge(%w[op_method_visibility_state op_basic_dup op_basic_clone op_basic_to_i op_integer_abs op_float_abs op_array_empty op_string_empty op_hash_empty op_class_vars op_const_store op_alias op_attr op_sclass])
      end
      if %w[Proc proc lambda yield].any? { |name| symbol?(name) } || owner_method?(:proc, %w[lambda? to_proc === yield curry parameters << >> inspect to_s])
        @extra.merge(%w[op_object op_closure op_blkpush op_message op_exception op_string])
      end
      add_proc_entry_dependencies(@extra)
      if owner_method?(:proc, %w[curry << >>])
        @extra.merge(ENUMERABLE)
        @extra.merge(%w[op_lambda op_keywords op_kw_splat op_kwrest op_hash op_message op_exception op_public_send])
      end
      if symbol?("parameters")
        @extra.merge(%w[op_proc_parameters op_intern op_array op_closure op_object op_string op_message op_exception])
      end
      kernel_entry_names = KERNEL_CONVERSION_CORE_FEATURES.keys + KERNEL_NATIVE_ENTRY_GROUPS.values.flatten
      requested_kernel_entries = kernel_entry_names.select { |name| symbol?(name) && (unbounded_method_lookup? || !@rite.constant_only_symbol?(name)) }
      requested_kernel_entries = kernel_entry_names if unbounded_method_lookup? && !requested_kernel_entries.empty?
      unless requested_kernel_entries.empty?
        @extra.merge(ENUMERABLE)
        @extra.merge(%w[op_kernel_hooks op_hash op_hash_keys op_hashcat op_float op_float_to_i op_integer_to_f op_float_to_f op_basic_dup op_basic_clone op_basic_to_i op_integer_abs op_float_abs op_array_empty op_string_empty op_hash_empty op_case_equal op_string_mut op_range op_float_text op_message op_exception])
        requested_kernel_entries.each do |name|
          if (feature = KERNEL_CONVERSION_CORE_FEATURES[name])
            @extra << feature
          else
            KERNEL_NATIVE_ENTRY_GROUPS.each { |entry_feature, names| @extra << entry_feature if names.include?(name) }
          end
        end
      end
      if symbol?("Enumerable") || ENUMERABLE_METHODS.any? { |name| symbol?(name) }
        @extra.merge(ENUMERABLE)
        @extra.merge(%w[op_kernel_hooks op_range op_hash op_hash_keys op_hashcat op_compare op_case_equal op_basic_dup op_basic_clone op_basic_to_i op_integer_abs op_float_abs op_array_empty op_string_empty op_hash_empty op_message op_string_mut op_string_index op_float op_float_text])
        @extra << "op_range_each" if symbol?("Enumerable") || owner_method?(:range, ENUMERABLE_METHODS)
      end
      @extra.merge(ENUMERABLE) if @extra.intersect?(Set.new(%w[op_array_min op_array_max])) && names.intersect?(%w[SENDB SSENDB])
      if symbol?("clamp")
        @extra.merge(ENUMERABLE)
        @extra.merge(%w[op_clamp op_comparable op_compare op_class_vars op_intern op_symbol_inspect op_module_root_mixins op_method_visibility_state op_basic_dup op_basic_clone op_basic_to_i op_integer_abs op_float_abs op_array_empty op_string_empty op_hash_empty op_message op_case_equal op_range op_float op_float_text])
      end
      if symbol?("Comparable")
        @extra.merge(ENUMERABLE)
        @extra.merge(%w[op_comparable op_compare op_class_vars op_module_root_mixins op_method_visibility_state op_basic_dup op_basic_clone op_basic_to_i op_integer_abs op_float_abs op_array_empty op_string_empty op_hash_empty op_message])
      end
      if %w[Exception NameError NoMethodError ScriptError SyntaxError RegexpError ZeroDivisionError exception].any? { |name| symbol?(name) }
        @extra.merge(%w[op_exception_details op_message op_exception op_string op_array op_object op_reflect op_mixin op_symbol_inspect])
      end
      if symbol?("backtrace")
        @extra.merge(%w[op_exception_details op_exception_backtrace op_message op_exception op_string op_array op_object op_reflect op_mixin op_symbol_inspect])
      end
      @extra.merge(ENUMERABLE) if owner_method?(:array, %w[concat])
      if owner_method?(:array, %w[assoc rassoc uniq uniq! - | & union difference intersection intersect? flatten compact! fetch fetch_values fill reverse_each rotate rotate! reject! keep_if select! insert bsearch values_at to_h dig slice! transpose product deconstruct rfind <=> permutation combination repeated_permutation repeated_combination])
        @extra.merge(ENUMERABLE)
        @extra.merge(%w[op_hash_keys op_hash op_hashcat op_case_equal op_basic_dup op_basic_clone op_basic_to_i op_integer_abs op_float_abs op_array_empty op_string_empty op_hash_empty op_string_mut op_range op_float op_float_text op_compare op_string_index op_message op_exception])
      end
      # Hash construction/update uses the basic group below. Extension dispatch
      # needs explicit names, comparison opcodes, or unresolved reflective names.
      if unbounded_method_lookup? || symbol?("to_proc") || @rite.calls.any? { |call| call[:block_argument] && !call[:literal_block] } || owner_method?(:hash, %w[< <= > >= merge! update values_at compact compact! delete_if flatten invert keep_if dig transform_keys transform_keys! transform_values transform_values! slice slice! except])
        @extra.merge(ENUMERABLE)
        @extra.merge(%w[op_hash_keys op_hash op_hashcat op_case_equal op_basic_dup op_basic_clone op_basic_to_i op_integer_abs op_float_abs op_array_empty op_string_empty op_hash_empty op_string_mut op_range op_float op_float_text op_compare op_string_index op_message op_exception])
      end
      if owner_method?(:string, %w[chars each_char codepoints each_codepoint chr lines slice! insert prepend ljust rjust center partition rpartition hex oct delete_prefix delete_prefix! delete_suffix delete_suffix! +@ -@ upto clone dump swapcase swapcase! casecmp count tr tr! tr_s tr_s! squeeze squeeze! delete delete! succ succ! next next! min max]) || (string_extension_dynamic? && (@extra.include?("op_string") || symbol?("String")))
        @extra.merge(ENUMERABLE)
        @extra.merge(%w[op_string_mut op_string_index op_basic_dup op_basic_clone op_basic_to_i op_integer_abs op_float_abs op_array_empty op_string_empty op_hash_empty op_case_equal op_range op_float op_float_text op_compare op_message op_exception])
      end
      numeric_ext = NUMERIC_EXT_GROUPS.filter_map { |flag, method_names| flag if method_names.any? { |name| symbol?(name) } }
      @extra.merge(numeric_ext)
      numeric_zero_active = @extra.intersect?(Set.new(NUMERIC_ZERO_FEATURES))
      unless numeric_ext.empty? && !numeric_zero_active
        @extra.merge(%w[op_array op_string op_object op_reflect op_message op_exception op_blkpush op_closure])
        @extra << 'op_float' if !numeric_ext.empty? || @extra.intersect?(Set.new(%w[op_float_zero op_float_nonzero]))
      end
      string = names.intersect?(%w[STRING STRCAT]) || @extra.intersect?(Set["op_string"])
      add_typed_index_selection(@extra, @rite.typed_calls, opcodes: names)
      if @closed_world_types
        @extra.delete('op_array_copy') unless closed_world_owner_method?(:array, %w[dup])
        @extra.delete('op_hash_copy') unless closed_world_owner_method?(:hash, %w[dup])
        @extra.delete('op_string_dup') unless closed_world_owner_method?(:string, %w[dup])
      end
      @extra.merge(%w[op_array_freeze op_message op_exception op_string]) if closed_world_owner_method?(:array, %w[freeze])
      @extra.merge(%w[op_array_frozen op_message op_exception op_string]) if closed_world_owner_method?(:array, %w[frozen?])
      @extra.merge(%w[op_hash_freeze op_message op_exception op_string]) if closed_world_owner_method?(:hash, %w[freeze])
      @extra.merge(%w[op_hash_frozen op_message op_exception op_string]) if closed_world_owner_method?(:hash, %w[frozen?])
      @extra.merge(%w[op_hash_default_state op_hash op_message op_exception op_closure op_blkpush]) if unbounded_method_lookup? || %w[default default= default_proc].any? { |name| symbol?(name) } || (symbol?("Hash") && symbol?("new"))
      @extra << "op_hash_default_set" if unbounded_method_lookup? || owner_method?(:hash, %w[default=])
      @extra << "op_hash_default_proc" if unbounded_method_lookup? || owner_method?(:hash, %w[default_proc])
      @extra.merge(%w[op_hash_replace op_hash_default_state op_hash op_message op_exception]) if unbounded_method_lookup? || owner_method?(:hash, %w[replace])
      @extra.merge(%w[op_string_replace op_string op_string_mut op_message op_exception]) if unbounded_method_lookup? || owner_method?(:string, %w[replace])
      @extra.merge(%w[op_hash_delete op_hash op_message op_exception]) if unbounded_method_lookup?
      @extra.merge(%w[op_hash_assoc op_array op_message op_exception]) if unbounded_method_lookup? || owner_method?(:hash, %w[assoc])
      @extra.merge(%w[op_hash_rassoc op_array op_message op_exception]) if unbounded_method_lookup? || owner_method?(:hash, %w[rassoc])
      @extra.merge(%w[op_hash op_message op_exception]) if unbounded_method_lookup? || owner_alias_requested?(:hash, '[]=')
      @extra.merge(%w[op_hash_key_query op_hash op_message op_exception]) if unbounded_method_lookup? || owner_method?(:hash, %w[key?])
      @extra.merge(%w[op_hash_to_a op_array op_message op_exception]) if unbounded_method_lookup? || owner_method?(:hash, %w[to_a])
      @extra.merge(%w[op_hash_shift op_array op_message op_exception]) if unbounded_method_lookup? || owner_method?(:hash, %w[shift])
      @extra << "op_hash_class" if symbol?("Hash")
      if symbol?("merge")
        @extra.merge(ENUMERABLE)
        @extra.merge(%w[op_hash])
      end
      array_eql = if @closed_world_hash_key_types
        @closed_world_hash_key_types.include?(:array) || exact_owner_method?(:array, %w[eql?])
      else
        owner_method?(:array, %w[eql?])
      end
      @extra.merge(%w[op_array_eql op_compare op_float op_string op_message op_exception]) if array_eql
      @extra.merge(%w[op_array_cmp op_compare op_float op_string op_message op_exception]) if owner_method?(:array, %w[<=>])
      array_hash = if @closed_world_hash_key_types
        @closed_world_hash_key_types.include?(:array) || exact_owner_method?(:array, %w[hash])
      else
        owner_method?(:array, %w[hash])
      end
      @extra.merge(%w[op_array_hash op_float op_string op_message op_exception]) if array_hash
      @extra.merge(%w[chiburu_core_54 chiburu_core_58]) if @closed_world_hash_key_types&.include?(:array)
      @extra.merge(%w[op_array_initialize op_float op_string_index op_message op_exception op_string]) if owner_method?(:array, %w[initialize])
      @extra.merge(%w[op_array_initialize_copy op_float op_string_index op_message op_exception op_string]) if owner_method?(:array, %w[initialize_copy])
      @extra << "op_array_class_index" if unbounded_method_lookup? || owner_method?(:array_class, %w[[]])
      @extra << "op_array_class_include" if unbounded_method_lookup? || owner_method?(:array_class, %w[include?])
      if unbounded_method_lookup? || owner_method?(:array_class, %w[new])
        @extra.merge(%w[op_array_initialize op_float op_string_index op_message op_exception op_string])
        @extra.merge(ENUMERABLE) if @rite.calls.any? do |call|
          call[:method] == "new" && call[:literal_block] && @rite.receiver_method_usage.fetch(:array_class, Set.new).include?("new")
        end
      end
      @extra << "op_array_push" if owner_method?(:array, %w[push])
      hash_construction = names.intersect?(%w[HASH HASHADD HASHCAT])
      # Shared names such as include? and freeze occur on Regexp/String too.
      # Only a Hash receiver can select its Enumerable-facing API.
      hash_enumerable_api = owner_method?(:hash, %w[default default= default_proc default_proc each_pair each_key each_value include? member? shift assoc rassoc fetch delete key? has_key? freeze frozen?])
      if hash_construction || hash_enumerable_api
        # Hash entry methods are native. Enumerable is selected separately
        # when an Enumerable method itself is reachable.
        @extra.merge(%w[op_hash op_case_equal])
      end
      @extra << 'op_iteration' if owner_method?(:hash, %w[each each_pair each_key each_value])
      if @rite.collection_subclass_possible?
        @extra.merge(ENUMERABLE)
        @extra.merge(%w[op_collection_subclass op_case_equal op_basic_dup op_basic_clone op_basic_to_i op_integer_abs op_float_abs op_array_empty op_string_empty op_hash_empty op_hash op_hashcat op_range op_float op_compare op_string_index op_message op_exception op_string])
      end
      @extra.merge(%w[op_basic_dup op_basic_clone op_basic_to_i op_integer_abs op_float_abs op_array_empty op_string_empty op_hash_empty op_dynamic_class op_object op_reflect op_mixin op_closure op_blkpush op_message op_exception op_string]) if symbol?("Class") || symbol?("Module")
      if %w[dup clone].any? { |name| symbol?(name) } && %w[Array Hash String Range].any? { |name| symbol?(name) }
        # Copying a built-in collection does not invoke Enumerable methods.
        subclass_copy = @snapshot_collection_subclasses || @rite.collection_subclass_possible?
        if subclass_copy
          @extra.merge(%w[op_native_class_copy op_collection_subclass op_hash op_basic_dup op_basic_clone op_basic_to_i op_integer_abs op_float_abs op_array_empty op_string_empty op_hash_empty op_string_mut op_range op_float op_sclass op_class_vars op_message])
        end
      end
      if symbol?("Proc") && (symbol?("Class") || symbol?("define_method"))
        @extra.merge(ENUMERABLE)
        @extra << "op_proc_subclass"
      end
      if %w[include prepend].any? { |name| symbol?(name) }
        @extra.merge(ENUMERABLE)
        @extra.merge(%w[op_basic_dup op_basic_clone op_basic_to_i op_integer_abs op_float_abs op_array_empty op_string_empty op_hash_empty op_class_vars op_message op_exception op_const_store op_alias op_attr op_sclass])
      end
      unknown_module_query = @rite.receiver_method_usage.fetch(:unknown, Set.new).include?("include?")
      @extra << "op_module_include_query" if unbounded_method_lookup? || unknown_module_query
      if unbounded_method_lookup?
        @extra.merge(%w[op_module_include op_module_prepend chiburu_core_61 chiburu_core_62 chiburu_core_267])
        @extra.merge(METHOD_VISIBILITY_ENTRY_FEATURES)
        @extra.merge(METHOD_REMOVAL_ENTRY_FEATURES)
        @extra.merge(%w[chiburu_core_245 chiburu_core_247])
      end
      METHOD_VISIBILITY_ENTRY_GROUPS.each do |flag, methods|
        if methods.any? { |name| symbol?(name) }
          @extra << flag
          @extra << "op_method_visibility_state"
        end
      end
      if symbol?("remove_method")
        @extra << "op_method_remove"
        @extra << "chiburu_core_245"
      end
      if symbol?("undef_method")
        @extra << "op_method_undef"
        @extra << "chiburu_core_247"
      end
      if %w[undef_method remove_method module_function private protected public instance_eval].any? { |name| symbol?(name) }
        @extra.merge(ENUMERABLE)
        @extra.merge(%w[op_method_visibility_state op_basic_dup op_basic_clone op_basic_to_i op_integer_abs op_float_abs op_array_empty op_string_empty op_hash_empty op_class_vars op_message op_exception op_const_store op_alias op_attr op_sclass])
      end
      generic_freeze = if @closed_world_types
        calls = @rite.typed_calls.select { |call| %w[freeze frozen?].include?((call[:method] || call['method']).to_s) }
        calls.any? do |call|
          normalize_type_names(call[:receiver] || call['receiver']).any? do |type|
            type == :unknown || type == :self || type == :object || type.to_s.start_with?('user:')
          end
        end
      else
        symbol?("freeze") || symbol?("frozen?")
      end
      @extra.merge(%w[op_class_vars op_object op_mixin]) if generic_freeze
      @extra << "op_string_to_i" if string && symbol?("to_i")
      # GETIDX/SETIDX are receiver-polymorphic. Their String paths are selected
      # from TypeVM above; the mere presence of a String literal must not pull
      # String Range/Float indexing into an Array/Hash-only program.
      @extra << "op_string_index" if string && owner_method?(:string, %w[[]])
      if string && owner_method?(:string, %w[[]=])
        @extra.merge(%w[op_string_set op_string_mut op_array op_string op_message op_exception op_object op_blkpush op_closure])
      end
      if string && owner_method?(:string, %w[byteslice])
        @extra.merge(%w[op_string_byteslice op_array op_string op_message op_exception op_object op_blkpush op_closure])
        byteslice_types = @rite.typed_calls.select { |call| call[:method] == 'byteslice' }
          .flat_map { |call| Array(call[:arguments]).flatten.map(&:to_sym) }
        if @closed_world_types
          byteslice_types |= @closed_world_types.to_a if byteslice_types.include?(:unknown)
          @extra << 'op_range' if byteslice_types.include?(:range)
          @extra << 'op_float' if byteslice_types.include?(:float)
        else
          @extra.merge(%w[op_range op_float])
        end
      end
      if string && owner_method?(:string, %w[bytesplice])
        @extra.merge(%w[op_string_bytesplice op_string_mut op_range op_float op_array op_string op_message op_exception op_object op_blkpush op_closure])
      end
      if string
        @extra << "op_string_freeze" if owner_method?(:string, %w[freeze])
        @extra << "op_string_frozen" if owner_method?(:string, %w[frozen?])
        @extra << "op_string_inspect" if owner_method?(:string, %w[inspect])
        if @extra.intersect?(Set.new(%w[op_string_freeze op_string_frozen]))
          @extra.merge(%w[op_string_mut op_array op_string op_message op_exception op_object op_blkpush op_closure])
        elsif @extra.include?("op_string_inspect")
          @extra.merge(%w[op_array op_string op_message op_exception op_object op_blkpush op_closure])
        end
      end
      @extra << "op_string_repeat" if string && (names.include?("MUL") || symbol?("*"))
      if @extra.include?("op_array")
        @extra << "op_array_repeat" if names.include?("MUL") || symbol?("*")
      end
      text_names = %w[to_s inspect]
      if unbounded_method_lookup?
        @extra.merge(COLLECTION_TEXT_ENTRY_FEATURES)
      else
        unresolved_join = unresolved_method_call?(%w[join])
        unresolved_text = unresolved_method_call?(text_names)
        @extra << "op_array_join" if owner_method?(:array, %w[join]) || (@extra.include?("op_array") && unresolved_join)
        @extra << "op_array_text" if owner_method?(:array, text_names) || (@extra.include?("op_array") && unresolved_text)
        @extra << "op_hash_text" if owner_method?(:hash, text_names) || (@extra.include?("op_hash") && unresolved_text)
      end
      collection_text_active = @extra.include?("op_array_repeat") || @extra.intersect?(Set.new(COLLECTION_TEXT_ENTRY_FEATURES))
      if collection_text_active
        @extra.merge(%w[op_array op_hash op_string op_symbol_inspect op_message op_exception])
      end
      add_strcat_selection(@extra) if names.include?("STRCAT")
      float_text_needed = if @closed_world_types
        (collection_text_active && @closed_world_types.include?(:float)) ||
          (@closed_world_types.include?(:float) && text_names.any? { |name| symbol?(name) })
      else
        collection_text_active || text_names.any? { |name| symbol?(name) }
      end
      @extra.merge(%w[op_float_text op_float op_string op_message op_exception]) if float_text_needed
      @extra.merge(ENUMERABLE) if names.include?("LOADSYM") && @rite.calls.any? { |call| call[:block_argument] && !call[:literal_block] }
      if range_ext && range
        requested = RANGE_CORE_ROOTS.keys.select { |name| owner_method?(:range, [name]) }
        requested = RANGE_CORE_ROOTS.keys if unbounded_method_lookup?
        unless requested.empty?
          @extra.merge(ENUMERABLE)
          @extra.merge(%w[op_float op_basic_dup op_basic_clone op_basic_to_i op_integer_abs op_float_abs op_array_empty op_string_empty op_hash_empty op_float_to_i op_integer_to_f op_float_to_f op_kernel_hooks op_compare op_case_equal])
          requested.each { |name| RANGE_CORE_ROOTS.fetch(name).each { |index| @extra << "chiburu_core_#{index}" } }
          @extra << "op_range_each" if requested.intersect?(%w[first last min max])
        end
      end
      @extra.merge(%w[op_blkpush op_closure]) if @extra.include?("op_message")
      @extra.merge(INTEGER_NATIVE_FEATURES) if unbounded_method_lookup?
    end

    def configuration(runtime, host_bridge: false, real_host: false, error_details: false, micro_array: false)
      flags = @extra.dup
      hash_key_types = @closed_world_hash_key_types&.dup
      flags.merge(%w[op_real_host op_message op_exception]) if real_host
      flags.add("op_float") if real_host && @rite.typed_calls.any? { |call| call[:method] == "read" && !%w[rack://env regexp://pattern regexp://match regexp://match/data json://text].include?(call.dig(:argument_literals, 0)) }
      flags.merge(%w[op_host_bridge op_object op_mixin op_keywords op_hash op_array op_string op_splat_call]) if host_bridge
      flags.merge(%w[op_message op_exception op_string op_object op_blkpush op_closure]) if error_details
      if micro_array
        flags.merge(ENUMERABLE)
        flags.merge(%w[op_micro_array op_array op_array_get op_array_set op_array_initialize op_array_initialize_copy op_array_eql op_array_cmp op_array_hash op_array_freeze op_array_frozen op_array_push op_array_class_index op_array_class_include op_string_set op_string_mut op_float op_range op_object op_send])
        add_opcodes(flags, JSON.parse(File.read(File.join(runtime, "core/micro-array-write-opcodes.json"))))
      end
      add_opcodes(flags, @rite.names)
      add_string_extension_dependencies(flags)
      add_string_core_dependencies(flags)
      add_string_access_dependencies(flags)
      add_string_extra_dependencies(flags)
      add_string_native_method_selection(flags)
      add_array_extra_dependencies(flags)
      add_hash_extra_dependencies(flags)
      flags << "op_iteration" if flags.include?("op_enumerable")
      if dynamic_method_selection?
        flags.merge((74..111).map { |i| "chiburu_core_#{i}" })
        flags.merge((113..132).map { |i| "chiburu_core_#{i}" })
        flags.merge((162..216).map { |i| "chiburu_core_#{i}" }) if flags.include?("op_enumerable")
      end
      if string_extension_dynamic? && (flags.include?("op_string") || symbol?("String"))
        flags.merge((133..161).map { |i| "chiburu_core_#{i}" })
      end
      # Core Ruby bodies are owner-aware and are not specific to Enumerable.
      # Close their method/opcode dependencies whenever an application call
      # reaches them; op_enumerable only gates the Enumerable API itself.
      graph = JSON.parse(File.read(File.join(runtime, "core/iteration-enumerable-calls.json")))
        explicit_core_roots = flags.grep(/\Achiburu_core_/).to_set
        # Native features can affect the internal-method roots. Close selection
        # and opcode dependencies together, without importing unused bodies.
        loop do
          before = flags.size
          key_types_before = hash_key_types&.dup
          selection_flags = flags.reject { |flag| flag.start_with?("chiburu_core_") }.to_set | explicit_core_roots
          selected = CoreSelection.flags(
            @rite,
            runtime,
            selection_flags,
            hash_key_types: hash_key_types,
            application_roots: true,
            application_owners: @closed_world_types
          )
          flags.merge(selected)
          flags << "op_module_include" if selected.include?("chiburu_core_61") || selected.include?("chiburu_core_267")
          flags << "op_module_prepend" if selected.include?("chiburu_core_62")
          flags << "op_module_root_mixins" if selected.include?("chiburu_core_267")
          if hash_key_types
            selected.grep(/\Achiburu_core_/).each do |flag|
              node = graph.fetch(Integer(flag.delete_prefix("chiburu_core_")))
              node_types = Array(node["hash_key_types"]).map(&:to_sym)
              if node_types.include?(:unknown)
                hash_key_types.replace([:unknown])
                break
              end
              hash_key_types.merge(node_types)
            end
          end
          selected.grep(/\Achiburu_core_/).each do |flag|
            core_index = Integer(flag.delete_prefix("chiburu_core_"))
            node = graph.fetch(core_index)
            flags.merge(Array(node["operand_features"]))
            add_opcodes(flags, node.fetch("opcodes"))
            add_string_extension_dependencies(flags, node.fetch("symbols"), node.fetch("opcodes"))
            add_string_core_dependencies(flags, node.fetch("symbols"))
            add_string_access_dependencies(flags, node.fetch("symbols"), core_index: core_index, typed_calls: node["typed_calls"])
            add_string_extra_dependencies(flags, node.fetch("symbols"))
            add_array_extra_dependencies(flags, node.fetch("symbols"), core_index: core_index)
            add_hash_extra_dependencies(flags, node.fetch("symbols"), core_index: core_index)
            add_array_native_selection(flags, core_index, node.fetch("symbols"), node.fetch("opcodes"), node["typed_calls"], hash_key_types: hash_key_types)
            add_hash_native_selection(flags, core_index, node.fetch("symbols"))
            add_hash_core_native_selection(flags, node.fetch("symbols"))
            add_string_native_selection(flags, core_index, node.fetch("symbols"), node["typed_calls"], hash_key_types: hash_key_types)
            add_ivar_reflection_dependencies(flags, node.fetch("symbols"))
            add_type_query_selection(flags, node.fetch("symbols"))
            flags.merge(%w[op_case_equal op_reflect op_object]) if node.fetch("symbols").include?('===')
            if core_index == 223
              flags.merge(%w[op_hash_to_a op_range_to_a])
            elsif core_index == 226
              flags << 'op_kernel_parse_integer'
              flags << 'chiburu_core_225'
              explicit_core_roots << 'chiburu_core_225'
            elsif core_index == 227
              flags << 'op_kernel_parse_float'
            elsif core_index == 228
              flags.merge(%w[op_kernel_proc op_proc_lambda_query])
            end
            add_range_native_selection(flags, core_index, node.fetch("symbols"), node.fetch("opcodes"))
            add_range_entry_selection(flags, core_index, node.fetch("symbols"))
            add_integer_native_selection(flags, node.fetch("symbols"))
            add_numeric_native_selection(flags, node.fetch("symbols"), node["typed_calls"])
            add_numeric_conversion_selection(flags, symbols: node.fetch("symbols"), typed_calls: node["typed_calls"])
            add_numeric_zero_selection(flags, symbols: node.fetch("symbols"), typed_calls: node["typed_calls"])
            add_numeric_unary_selection(flags, symbols: node.fetch("symbols"), typed_calls: node["typed_calls"])
            add_basic_abs_selection(flags, symbols: node.fetch("symbols"), typed_calls: node["typed_calls"])
            add_basic_empty_selection(flags, symbols: node.fetch("symbols"), typed_calls: node["typed_calls"])
            flags << "op_enum_auto" if node.fetch("symbols").intersect?(%w[to_enum enum_for __vm_enum_wrap])
          end
        break if flags.size == before && hash_key_types == key_types_before
      end
      flags << "op_hash_singleton" if flags.include?("op_sclass") && flags.include?("op_hash") && hash_singleton_sdef_possible?
      add_hash_native_dependencies(flags)
      flags << "op_hash" unless (flags & HASH_CORE_NATIVE_FEATURES).empty?
      add_array_native_dependencies(flags)
      add_string_native_dependencies(flags)
      add_range_native_dependencies(flags)
      # Core bodies need the internal irep evaluator even when no public
      # iteration method (or Enumerable API) occurs in the application.
      flags << 'op_iteration' if flags.any? { |flag| flag.start_with?('chiburu_core_') }
      # Snapshot roots can add native methods after ordinary symbol selection.
      flags.merge(%w[op_alias op_reflect]) if flags.include?("op_native_methods")
      flags.merge(%w[op_regexp_backref op_globals op_closure op_object]) if symbol?("$~") || symbol?("__chiburu_backref_get") || symbol?("__chiburu_backref_set")
      flags << "op_rite40"
      flags.to_a.sort
    end

    private

    INDEX_METHODS = %w[[] slice []=].freeze
    INDEX_OPCODES = %w[GETIDX GETIDX0 SETIDX].freeze

    def add_numeric_conversion_selection(flags, symbols: nil, typed_calls: nil)
      methods = NUMERIC_CONVERSION_GROUPS.keys
      if typed_calls
        calls = Array(typed_calls).select { |call| methods.include?((call["method"] || call[:method]).to_s) }
        if calls.empty?
          if symbols
            methods.each do |method|
              next unless symbols.include?(method)
              NUMERIC_CONVERSION_GROUPS.fetch(method).each_value { |feature| flags << feature }
            end
          end
        else
          calls.each do |call|
            method = (call["method"] || call[:method]).to_s
            receivers = Array(call["receiver"] || call[:receiver]).map(&:to_sym).uniq
            group = NUMERIC_CONVERSION_GROUPS.fetch(method)
            if receivers.empty? || receivers.intersect?(%i[unknown self])
              group.each_value { |feature| flags << feature }
            else
              group.each { |owner, feature| flags << feature if receivers.include?(owner) }
            end
          end
        end
      else
        NUMERIC_CONVERSION_GROUPS.each do |method, group|
          group.each do |owner, feature|
            flags << feature if owner_method?(owner, [method], symbols, include_rite: symbols.nil?)
          end
          if unbounded_method_lookup? && (symbols ? symbols.include?(method) : symbol?(method))
            group.each_value { |feature| flags << feature }
          end
        end
      end
      flags << 'op_float' unless (flags & Set.new(%w[op_float_to_i op_integer_to_f op_float_to_f])).empty?
    end

    def add_numeric_zero_selection(flags, symbols: nil, typed_calls: nil)
      methods = NUMERIC_ZERO_GROUPS.keys
      if typed_calls
        calls = Array(typed_calls).select { |call| methods.include?((call["method"] || call[:method]).to_s) }
        if calls.empty?
          methods.each do |method|
            present = symbols ? symbols.include?(method) : symbol?(method)
            next unless present
            NUMERIC_ZERO_GROUPS.fetch(method).each_value { |feature| flags << feature }
          end
        else
          calls.each do |call|
            method = (call["method"] || call[:method]).to_s
            receivers = Array(call["receiver"] || call[:receiver]).map(&:to_sym).uniq
            group = NUMERIC_ZERO_GROUPS.fetch(method)
            if receivers.empty? || receivers.intersect?(%i[unknown self])
              group.each_value { |feature| flags << feature }
            else
              group.each { |owner, feature| flags << feature if receivers.include?(owner) }
            end
          end
        end
      else
        NUMERIC_ZERO_GROUPS.each do |method, group|
          group.each do |owner, feature|
            flags << feature if owner_method?(owner, [method], symbols, include_rite: symbols.nil?)
          end
          if unbounded_method_lookup? && (symbols ? symbols.include?(method) : symbol?(method))
            group.each_value { |feature| flags << feature }
          end
        end
      end
      flags << 'op_float' unless (flags & Set.new(%w[op_float_zero op_float_nonzero])).empty?
    end

    def add_numeric_unary_selection(flags, symbols: nil, typed_calls: nil)
      methods = NUMERIC_UNARY_GROUPS.keys
      if typed_calls
        calls = Array(typed_calls).select { |call| methods.include?((call["method"] || call[:method]).to_s) }
        if calls.empty?
          methods.each do |method|
            present = symbols ? symbols.include?(method) : symbol?(method)
            next unless present
            NUMERIC_UNARY_GROUPS.fetch(method).each_value { |feature| flags << feature }
          end
        else
          calls.each do |call|
            method = (call["method"] || call[:method]).to_s
            receivers = Array(call["receiver"] || call[:receiver]).map(&:to_sym).uniq
            group = NUMERIC_UNARY_GROUPS.fetch(method)
            if receivers.empty? || receivers.intersect?(%i[unknown self])
              group.each_value { |feature| flags << feature }
            else
              group.each { |owner, feature| flags << feature if receivers.include?(owner) }
            end
          end
        end
      else
        NUMERIC_UNARY_GROUPS.each do |method, group|
          group.each do |owner, feature|
            flags << feature if owner_method?(owner, [method], symbols, include_rite: symbols.nil?)
          end
          if unbounded_method_lookup? && (symbols ? symbols.include?(method) : symbol?(method))
            group.each_value { |feature| flags << feature }
          end
        end
      end
      flags << 'op_float' unless (flags & Set.new(%w[op_float_negate op_float_positive])).empty?
    end

    def add_basic_abs_selection(flags, symbols: nil, typed_calls: nil)
      if typed_calls
        calls = typed_calls.select { |call| (call["method"] || call[:method]).to_s == "abs" }
        if calls.empty?
          flags.merge(BASIC_ABS_FEATURES) if symbols&.include?("abs")
          flags << "op_float" if flags.include?("op_float_abs")
          return
        end
        receivers = calls.flat_map { |call| Array(call["receiver"] || call[:receiver]) }.map(&:to_sym).uniq
        if receivers.empty? || receivers.intersect?(%i[unknown self])
          flags.merge(BASIC_ABS_FEATURES)
        else
          BASIC_ABS_GROUPS.each { |feature, owner| flags << feature if receivers.include?(owner) }
        end
        flags << "op_float" if flags.include?("op_float_abs")
        return
      end

      BASIC_ABS_GROUPS.each do |feature, owner|
        flags << feature if owner_method?(owner, %w[abs], symbols, include_rite: symbols.nil?)
      end
      flags.merge(BASIC_ABS_FEATURES) if unbounded_method_lookup? && (symbols ? symbols.include?("abs") : symbol?("abs"))
      flags << "op_float" if flags.include?("op_float_abs")
    end

    def add_basic_empty_selection(flags, symbols: nil, typed_calls: nil)
      if typed_calls
        calls = typed_calls.select { |call| (call["method"] || call[:method]).to_s == "empty?" }
        if calls.empty?
          flags.merge(BASIC_EMPTY_FEATURES) if symbols&.include?("empty?")
          return
        end
        receivers = calls.flat_map { |call| Array(call["receiver"] || call[:receiver]) }.map(&:to_sym).uniq
        if receivers.empty? || receivers.intersect?(%i[unknown self])
          flags.merge(BASIC_EMPTY_FEATURES)
          return
        end
        BASIC_EMPTY_GROUPS.each { |feature, owner| flags << feature if receivers.include?(owner) }
        return
      end

      BASIC_EMPTY_GROUPS.each do |feature, owner|
        flags << feature if owner_method?(owner, %w[empty?], symbols, include_rite: symbols.nil?)
      end
      flags.merge(BASIC_EMPTY_FEATURES) if unbounded_method_lookup? && (symbols ? symbols.include?("empty?") : symbol?("empty?"))
    end

    def add_type_query_selection(flags, symbols)
      TYPE_QUERY_ENTRY_GROUPS.each do |feature, method_names|
        next unless method_names.any? { |name| symbols.include?(name) }
        flags << feature
        case feature
        when 'op_type_is_a'
          flags.merge(%w[op_reflect op_object op_mixin op_exception])
        when 'op_type_instance_of'
          flags.merge(%w[op_reflect op_object])
        when 'op_type_ancestors'
          flags.merge(%w[op_reflect op_object op_mixin op_array])
        end
      end
    end

    def add_ivar_reflection_dependencies(flags, symbols)
      selected = IVAR_REFLECTION_ENTRY_GROUPS.filter_map do |feature, method_names|
        feature if method_names.any? { |name| symbols.include?(name) }
      end
      return if selected.empty?
      flags.merge(selected)
      flags.merge(%w[op_object op_array op_string op_message op_exception op_intern op_mixin op_class_vars])
    end

    def add_strcat_selection(flags)
      types = @rite.strcat_operand_types
      possible = types.dup
      if possible.include?(:unknown)
        if @closed_world_types
          possible.delete(:unknown)
          possible.merge(@closed_world_types)
        else
          possible.merge(%i[array hash float range])
        end
      end
      collection_text = false
      if possible.include?(:array)
        flags << "op_array_text"
        collection_text = true
      end
      if possible.include?(:hash)
        flags << "op_hash_text"
        collection_text = true
      end
      flags.merge(%w[op_array op_hash op_string op_symbol_inspect op_message op_exception]) if collection_text
      flags.merge(%w[op_float_text op_float op_string op_message op_exception]) if possible.include?(:float)
      flags << "op_range_to_s" if possible.include?(:range)
    end

    def add_typed_index_selection(flags, calls, opcodes: [], self_owner: nil, receiver_features: true)
      calls = Array(calls).select do |call|
        method = (call[:method] || call["method"]).to_s
        INDEX_METHODS.include?(method)
      end
      typed_opcode_count = calls.count do |call|
        INDEX_OPCODES.include?((call[:opcode] || call["opcode"]).to_s)
      end
      expected_opcode_count = if @closed_world_types
        typed_opcode_count
      else
        Array(opcodes).count { |opcode| INDEX_OPCODES.include?(opcode.to_s) }
      end
      add_conservative_index_selection(flags) if typed_opcode_count < expected_opcode_count

      calls.each do |call|
        opcode = (call[:opcode] || call["opcode"]).to_s
        method = (call[:method] || call["method"]).to_s
        receivers = normalize_type_names(call[:receiver] || call["receiver"])
        receivers = [self_owner] if self_owner && receivers == [:self]
        arguments = call.key?(:arguments) ? call[:arguments] : call["arguments"]
        arguments = arguments&.map { |types| normalize_type_names(types) }
        index_types = arguments&.first || [:unknown]
        unknown_receiver = receivers.empty? || receivers.intersect?([:unknown, :self])

        if receiver_features
          if unknown_receiver
            flags.merge(%w[op_array op_hash op_string op_string_index op_integer_bit]) if method != "[]="
            flags.merge(%w[op_array op_hash op_string]) if method == "[]="
          else
            flags << "op_array" if receivers.include?(:array)
            flags << "op_hash" if receivers.include?(:hash)
            if receivers.include?(:string)
              flags << "op_string"
              flags << (method == "[]=" ? "op_string_set" : "op_string_index")
            end
            flags << "op_integer_bit" if method != "[]=" && receivers.include?(:integer)
          end
        end

        array_possible = unknown_receiver || receivers.include?(:array)
        generic_array = array_possible && (!INDEX_OPCODES.include?(opcode) || !only_integer_types?(index_types))
        if generic_array
          flags << (method == "[]=" ? "op_array_set" : "op_array_get")
          if index_types.include?(:unknown)
            if @closed_world_types
              flags << "op_array_index_range" if @closed_world_types.include?(:range)
              flags << "op_array_index_float" if @closed_world_types.include?(:float)
            else
              flags.merge(%w[op_array_index_range op_array_index_float])
            end
          else
            flags << "op_array_index_range" if index_types.include?(:range)
            flags << "op_array_index_float" if index_types.include?(:float) || index_types.include?(:range)
          end
        end

        string_possible = receiver_features && (unknown_receiver || receivers.include?(:string))
        if string_possible && method != "[]="
          flags << "op_range" if index_types.include?(:range)
          flags << "op_float" if index_types.include?(:float) || index_types.include?(:range)
        end
      end

      if !@closed_world_types && %w[[] []= slice].any? { |name| symbol?(name) } && calls.empty?
        add_conservative_index_selection(flags)
      end
    end

    def add_conservative_index_selection(flags)
      flags.merge(%w[op_array_get op_array_set op_array_index_range op_array_index_float op_range op_float op_string_index op_message op_exception op_string op_integer_bit])
    end

    def normalize_type_names(types)
      Array(types).map { |type| type.to_sym }
    end

    def only_integer_types?(types)
      !types.empty? && !types.include?(:unknown) && types.all? { |type| type == :integer }
    end

    def add_integer_native_selection(flags, symbols)
      flags << "op_integer_mod" if symbols.include?("%")
      flags << "op_integer_and" if symbols.include?("&")
      flags << "op_integer_or" if symbols.include?("|")
      flags << "op_integer_xor" if symbols.include?("^")
      flags << "op_integer_not" if symbols.include?("~")
      flags << "op_integer_lshift" if symbols.include?("<<")
      flags << "op_integer_rshift" if symbols.include?(">>")
      flags << "op_integer_bit" if symbols.include?("[]")
    end

    def add_numeric_native_selection(flags, symbols, typed_calls = nil)
      NUMERIC_NATIVE_GROUPS.each do |flag, methods|
        next unless methods.any? { |method| symbols.include?(method) }
        if flag == "op_numeric_mod" && typed_calls
          modulo_calls = typed_calls.select { |call| (call["method"] || call[:method]).to_s == "%" }
          next if !modulo_calls.empty? && modulo_calls.all? { |call| Array(call["receiver"] || call[:receiver]).map(&:to_sym) == [:integer] }
        end
        flags << flag
      end
      flags << "op_float_finite" if symbols.include?("finite?")
      flags << "op_float_infinite" if symbols.include?("infinite?")
      flags << "op_float_nan" if symbols.include?("nan?")
    end

    def add_range_native_selection(flags, core_index, symbols, opcodes = [])
      return unless RANGE_NATIVE_CORE_RANGES.any? { |range| range.cover?(core_index) }
      flags << "op_range_eq" if opcodes.include?("EQ") || symbols.include?("==")
      flags << "op_range_eql" if symbols.include?("eql?")
      flags << "op_range_hash" if symbols.include?("hash")
      flags << "op_range_dup" if symbols.include?("dup")
      flags << "op_range_clone" if symbols.include?("clone")
      flags << "op_range_to_s" if opcodes.include?("STRCAT") || symbols.include?("to_s")
      flags << "op_range_inspect" if symbols.include?("inspect")
      flags << "op_range_to_a" if symbols.include?("to_a")
    end

    def add_range_entry_selection(flags, core_index, symbols)
      return unless RANGE_NATIVE_CORE_RANGES.any? { |range| range.cover?(core_index) }
      RANGE_ENTRY_GROUPS.each do |feature, methods|
        flags << feature if methods.any? { |name| symbols.include?(name) }
      end
    end

    def add_range_native_dependencies(flags)
      return if (flags & RANGE_NATIVE_FEATURES).empty?
      flags << "op_range"
      flags << "op_float" if flags.intersect?(%w[op_range_eq op_range_eql op_range_hash op_range_new op_range_initialize op_range_initialize_copy op_range_to_s op_range_inspect])
      flags << "op_string" if flags.intersect?(%w[op_range_hash op_range_new op_range_initialize op_range_initialize_copy op_range_to_s op_range_inspect])
      flags << "op_float_text" if flags.intersect?(%w[op_range_to_s op_range_inspect])
      flags << "op_array" if flags.include?("op_range_to_a")
    end

    def add_array_native_selection(flags, core_index, symbols, opcodes, typed_calls = nil, hash_key_types: nil)
      array_body = ARRAY_NATIVE_CORE_RANGES.any? { |range| range.cover?(core_index) }
      if typed_calls
        add_typed_index_selection(flags, typed_calls, opcodes: opcodes, self_owner: (array_body ? :array : nil), receiver_features: false)
      elsif opcodes.intersect?(%w[GETIDX GETIDX0 SETIDX]) || owner_method?(:array, %w[[] []=], symbols)
        add_conservative_index_selection(flags)
      end
      flags << "op_array_freeze" if array_body && symbols.include?("freeze")
      flags << "op_array_frozen" if array_body && symbols.include?("frozen?")
      # Hash keys can themselves be Arrays. After focus, however, every Hash
      # key source is closed over RITE + host/RBS and the snapshot is known to
      # contain no live Hash heap objects. In the Hash lookup/store helpers, a
      # finite non-Array key set therefore makes the old symbol-only fallback
      # unnecessary. Unknown keys keep the conservative behavior.
      finite_hash_keys = hash_key_types && !hash_key_types.include?(:unknown)
      hash_key_body = [50, 51].include?(core_index)
      array_hash_key_possible = !finite_hash_keys || hash_key_types.include?(:array)
      conservative_key_receiver = array_body || (hash_key_body && array_hash_key_possible)
      flags << "op_array_eql" if symbols.include?("eql?") && conservative_key_receiver
      flags << "op_array_cmp" if symbols.include?("<=>") && conservative_key_receiver
      flags << "op_array_hash" if symbols.include?("hash") && conservative_key_receiver
      flags << "op_array_initialize" if array_body && (symbols.include?("initialize") || (symbols.include?("Array") && symbols.include?("new")))
      flags << "op_array_initialize_copy" if array_body && symbols.include?("initialize_copy")
      flags << "op_array_push" if array_body && owner_method?(:array, %w[push], symbols)
      if array_body
        ARRAY_SET_OPERATION_GROUPS.each do |flag, names|
          flags << flag if symbols.intersect?(names)
        end
      end
      flags << "op_array_min" if array_body && symbols.include?("min")
      flags << "op_array_max" if array_body && symbols.include?("max")
      flags << "op_array_minmax" if array_body && symbols.include?("minmax")
      class_call = lambda do |name|
        !typed_calls || typed_calls.any? do |call|
          call.fetch('method') == name && (Array(call['receiver']) & %w[array_class unknown]).any?
        end
      end
      flags << "op_array_class_index" if array_body && symbols.include?("Array") && symbols.include?("[]") && class_call.call('[]')
      flags << "op_array_class_include" if array_body && symbols.include?("Array") && symbols.include?("include?") && class_call.call('include?')
    end

    def add_hash_core_native_selection(flags, symbols)
      HASH_CORE_NATIVE_GROUPS.each do |flag, names|
        flags << flag if symbols.intersect?(names)
      end
    end

    def add_hash_native_selection(flags, core_index, symbols)
      return unless HASH_NATIVE_CORE_RANGES.any? { |range| range.cover?(core_index) }
      flags << "op_hash_freeze" if symbols.include?("freeze")
      flags << "op_hash_frozen" if symbols.include?("frozen?")
      flags << "op_hash_default_proc_value" if symbols.include?("__vm_hash_default_proc")
      flags << "op_hash_default_value" if symbols.include?("__vm_hash_default_value")
      flags << "op_hash_delete" if symbols.include?("__vm_hash_delete")
      flags << "op_hash_key_query" if owner_method?(:hash, %w[key?], symbols)
      flags << "op_hash_to_a" if symbols.include?("to_a")
      flags << "op_hash_shift" if symbols.include?("shift")
    end

    def add_string_native_selection(flags, core_index, symbols, typed_calls = nil, hash_key_types: nil)
      # Comparison callbacks are also called by collection bodies. Their
      # receiver is an element/key, not necessarily the body's own class.
      STRING_COMPARE_GROUPS.each do |flag, names|
        next unless symbols.intersect?(names)
        receivers = if typed_calls
          typed_calls.select { |call| names.include?(call.fetch('method')) }.flat_map { |call| Array(call['receiver']).map(&:to_sym) }
        else
          [:unknown]
        end
        receivers = receivers.flat_map { |owner| owner == :self ? CoreSelection::ROOT_OWNERS.fetch(core_index, [:unknown]) : owner }
        if [50, 51].include?(core_index) && hash_key_types && !hash_key_types.include?(:unknown)
          receivers = receivers.flat_map { |owner| owner == :unknown ? hash_key_types.to_a : owner }
        end
        supported = flag == 'op_string_eql' ? %i[string integer float unknown] : %i[string unknown]
        flags << flag if receivers.intersect?(supported)
      end
      return unless STRING_NATIVE_CORE_RANGES.any? { |range| range.cover?(core_index) }
      add_string_native_method_selection(flags, symbols)
    end

    def add_string_native_method_selection(flags, symbols = [])
      dynamic = string_extension_dynamic?
      STRING_COMPARE_GROUPS.each { |flag, names| flags << flag if dynamic || owner_method?(:string, names, symbols, include_rite: true) }
      STRING_INIT_GROUPS.each { |flag, names| flags << flag if dynamic || owner_method?(:string, names, symbols, include_rite: true) }
      flags << "op_string_replace" if dynamic || owner_method?(:string, %w[replace], symbols, include_rite: true)
    end

    def add_string_native_dependencies(flags)
      return if (flags & STRING_NATIVE_FEATURES).empty?
      flags << "op_string"
      flags << "op_string_mut" if flags.intersect?(Set.new(STRING_INIT_GROUPS.keys + %w[op_string_replace]))
    end

    def add_hash_native_dependencies(flags)
      return if (flags & HASH_NATIVE_FEATURES).empty?
      flags << "op_hash"
      flags << "op_hash_default_state" unless (flags & HASH_DEFAULT_METHOD_FEATURES).empty?
      flags << "op_hash_default_state" if flags.include?("op_hash_replace")
      flags << "op_array" if flags.intersect?(%w[op_hash_assoc op_hash_rassoc op_hash_shift op_hash_to_a op_hash_values op_hash_flatten_fallback])
      flags << "op_hashcat" if flags.intersect?(%w[op_hash_copy op_hash_merge_fallback])
    end

    def add_array_native_dependencies(flags)
      return if (flags & ARRAY_NATIVE_FEATURES).empty?
      flags << "op_array"
      flags << "op_range" if flags.include?("op_array_index_range")
      flags << "op_float" if flags.include?("op_array_index_float")
      flags.merge(%w[op_float op_string_index]) if flags.intersect?(%w[op_array_initialize op_array_initialize_copy])
      flags.merge(%w[op_compare op_float op_string]) if flags.intersect?(%w[op_array_eql op_array_cmp])
      flags.merge(%w[op_float op_string]) if flags.include?("op_array_hash")
      flags.merge(%w[op_compare op_float op_string]) if flags.intersect?(%w[op_array_min op_array_max op_array_minmax])
    end

    def add_array_extra_dependencies(flags, symbols = nil, core_index: nil)
      return if core_index && ARRAY_NATIVE_CORE_RANGES.none? { |range| range.cover?(core_index) }
      dynamic = symbols.nil? && (unbounded_method_lookup? || @rite.names.intersect?(%w[INTERN SYMBOL]) ||
        %w[to_proc to_enum enum_for].any? { |name| symbol?(name) } ||
        @rite.calls.any? { |call| call[:block_argument] && !call[:literal_block] })
      ARRAY_EXTRA_GROUPS.each do |flag, names|
        needed = owner_method?(:array, names, symbols)
        flags << flag if dynamic || needed
      end
      flags << 'op_array' unless (flags & ARRAY_EXTRA_FEATURES).empty?
    end

    def add_hash_extra_dependencies(flags, symbols = nil, core_index: nil)
      dynamic = symbols.nil? && (unbounded_method_lookup? || @rite.names.intersect?(%w[INTERN SYMBOL]) ||
        %w[to_proc to_enum enum_for].any? { |name| symbol?(name) } ||
        @rite.calls.any? { |call| call[:block_argument] && !call[:literal_block] })
      HASH_EXTRA_GROUPS.each do |flag, names|
        flags << flag if dynamic || owner_method?(:hash, names, symbols)
      end
      if dynamic
        flags << 'op_hash_merge_fallback'
        flags << 'op_hash_flatten_fallback'
      end
      flags << 'op_hash_class' if dynamic || (symbols && symbols.include?('Hash'))
      flags << 'op_hash' unless (flags & HASH_EXTRA_FEATURES).empty?
    end

    def add_string_extra_dependencies(flags, symbols = [])
      dynamic = string_extension_dynamic?
      STRING_EXTRA_GROUPS.each do |flag, names|
        flags << flag if dynamic || owner_method?(:string, names, symbols, include_rite: true)
      end
      return if (flags & STRING_EXTRA_GROUPS.keys).empty?
      flags << 'op_string'
      flags << 'op_array' if flags.intersect?(Set.new(%w[op_string_bytes op_string_chars]))
      flags << 'op_float' if flags.include?('op_string_parse')
      mutable = %w[op_string_upcase_bang op_string_downcase_bang op_string_append op_string_clear op_string_setbyte op_string_slice_bang op_string_lstrip_bang op_string_rstrip_bang op_string_strip_bang]
      flags << 'op_string_mut' if flags.intersect?(Set.new(mutable))
    end

    def add_string_core_dependencies(flags, symbols = [])
      dynamic = string_extension_dynamic?
      STRING_CORE_GROUPS.each do |flag, names|
        flags << flag if dynamic || owner_method?(:string, names, symbols, include_rite: true)
      end
      return if (flags & STRING_CORE_GROUPS.keys).empty?
      flags << 'op_string'
      mutable = %w[op_string_capitalize_bang op_string_chop_bang op_string_chomp_bang op_string_reverse_bang]
      flags << 'op_string_mut' if flags.intersect?(Set.new(mutable))
    end

    def add_string_access_dependencies(flags, symbols = [], core_index: nil, typed_calls: nil)
      dynamic = string_extension_dynamic?
      STRING_ACCESS_GROUPS.each do |flag, names|
        selected = if flag == 'op_string_frozen' && core_index && typed_calls
          internal_typed_owner_method?(:string, names, core_index, typed_calls, symbols)
        else
          owner_method?(:string, names, symbols, include_rite: true)
        end
        flags << flag if dynamic || selected
      end
      return if (flags & STRING_ACCESS_GROUPS.keys).empty?
      flags << 'op_string'
      flags << 'op_string_mut' if flags.intersect?(Set.new(%w[op_string_set op_string_bytesplice op_string_freeze op_string_frozen]))
      if flags.intersect?(Set.new(%w[op_string_set op_string_byteslice op_string_bytesplice]))
        flags.merge(%w[op_range op_float]) unless @closed_world_types
      end
    end

    def add_proc_entry_dependencies(flags, symbols = nil)
      PROC_ENTRY_GROUPS.each do |feature, method_names|
        selected = if feature == 'op_kernel_proc'
          symbols ? symbols.include?('proc') : symbol?('proc')
        else
          owner_method?(:proc, method_names, symbols, include_rite: symbols.nil?)
        end
        flags << feature if selected
      end
    end

    def add_string_extension_dependencies(flags, symbols = [], opcodes = @rite.names)
      # Preserve the complete old bundle when names or symbol blocks may be
      # supplied dynamically. Literal method names remain conservative across
      # all receiver classes; retained internal bodies extend the same closure.
      [STRING_NATIVE_GROUPS, STRING_EXTENSION_DEPENDENCIES, STRING_SCAN_NATIVE_GROUPS].each do |mapping|
        mapping.each do |flag, names|
          flags << flag if string_extension_dynamic? || owner_method?(:string, names, symbols, include_rite: true)
        end
      end
      flags << 'op_string_repeat' if opcodes.include?('MUL')
      flags << 'op_string_mut' if flags.intersect?(Set.new(STRING_NATIVE_MUTATING_FEATURES))
    end

    def internal_typed_owner_method?(owner, names, core_index, typed_calls, symbols)
      names = Array(names).map(&:to_s)
      calls = Array(typed_calls).select { |call| names.include?((call["method"] || call[:method]).to_s) }
      return symbols.any? { |name| names.include?(name.to_s) } if calls.empty?

      self_owners = CoreSelection::ROOT_OWNERS.fetch(core_index, [])
      calls.any? do |call|
        receivers = Array(call["receiver"] || call[:receiver]).map(&:to_sym)
        receivers.include?(:unknown) || receivers.include?(owner) ||
          (receivers.include?(:self) && self_owners.include?(owner))
      end
    end

    def hash_singleton_sdef_possible?
      @rite.records.any? do |record|
        annotations = @rite.type_annotations.fetch(record[:position], {})
        @rite.send(:instructions_for, record).any? do |ins|
          next false unless ins[:name] == 'SDEF'
          types = Array(annotations.dig(ins[:pc], :sdef_receiver)).map(&:to_sym)
          types.empty? || types.include?(:unknown) || types.include?(:hash)
        end
      end
    end

    def unresolved_method_call?(names)
      names = Array(names).map(&:to_s)
      all = @rite.calls.count { |call| names.include?((call[:method] || call["method"]).to_s) }
      typed = @rite.typed_calls.count { |call| names.include?((call[:method] || call["method"]).to_s) }
      all > typed
    end

    def owner_method?(owner, names, symbols = nil, include_rite: symbols.nil?)
      equivalents = if MethodAliases::ALIASES.key?(owner)
        names.flat_map { |name| MethodAliases.equivalent_names(owner, name) }.uniq
      else
        names.map(&:to_s).uniq
      end
      return true if symbols && equivalents.any? { |name| symbols.include?(name) }
      include_rite && @rite.receiver_calls?(owner, equivalents)
    end

    def exact_owner_method?(owner, names)
      names = Array(names).map(&:to_s)
      @rite.typed_calls.any? do |call|
        names.include?((call[:method] || call['method']).to_s) &&
          normalize_type_names(call[:receiver] || call['receiver']).include?(owner.to_sym)
      end
    end

    def closed_world_owner_method?(owner, names)
      return owner_method?(owner, names) unless @closed_world_types
      exact_owner_method?(owner, names) ||
        (unresolved_method_call?(names) && @closed_world_types.include?(owner.to_sym))
    end

    def owner_alias_requested?(owner, canonical_name, symbols = nil, include_rite: symbols.nil?)
      MethodAliases.aliases_for(owner, canonical_name).any? do |name|
        (symbols && symbols.include?(name)) || (include_rite && symbol?(name))
      end
    end

    def dynamic_method_selection?
      unbounded_method_lookup? || @rite.names.intersect?(%w[INTERN SYMBOL]) ||
        %w[to_proc to_enum enum_for].any? { |name| symbol?(name) } ||
        @rite.calls.any? { |call| call[:block_argument] && !call[:literal_block] }
    end

    def string_extension_dynamic?
      if @string_extension_dynamic.nil?
        @string_extension_dynamic = unbounded_method_lookup? ||
          @rite.names.intersect?(%w[INTERN SYMBOL]) ||
          %w[to_proc to_enum enum_for Enumerator eval load require].any? { |name| symbol?(name) } ||
          @rite.calls.any? { |call| call[:block_argument] && !call[:literal_block] }
      end
      @string_extension_dynamic
    end

    def unbounded_method_lookup?
      lists = %w[methods private_methods protected_methods public_methods
        singleton_methods instance_methods private_instance_methods
        protected_instance_methods public_instance_methods]
      @rite.calls.any? do |call|
        call[:method].nil? || lists.include?(call[:method]) ||
          (Rite::NAMED_METHOD_LOOKUPS.include?(call[:method]) && call[:dynamic_name].nil?)
      end
    end

    def add_opcodes(flags, names)
      names.uniq.each { |name| flags.merge(OPCODE_FEATURES.fetch(name) { raise ArgumentError, "unsupported opcode: #{name}" }) }
    end

    def symbol?(name)
      @rite.symbol?(name)
    end

    def read_operands
      @extra.merge(OperandFeatures.for(@rite, @rite.instructions))
    end
  end
end
