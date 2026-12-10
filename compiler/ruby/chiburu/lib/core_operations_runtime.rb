# frozen_string_literal: true
require_relative 'core_operations'
module ChiburuPrototype
  module CoreOperationsRuntime
    def generic_value_runtime_wat
      used=@active_ireps.flat_map{|r|r['instructions'].filter_map{|i|i['core_operation']}}.uniq
      fixed_targets=@active_ireps.flat_map{|r|r['instructions'].filter_map{|i|i['core_fixed']}}.uniq
      # The full interpreter contains CORECALL/FIXEDCALL handlers even when
      # the application has no active core calls. Keep their dispatchers
      # defined; normal reachability pruning removes unused functions.
      arms=used.map do |operation|
        kind,selector,argc=CoreOperations::CATALOG.fetch(operation)
        id=CoreOperations::CATALOG.keys.index(operation)
        if operation=='__core_mutex_validate_yield'
          next "(if (i32.eq (local.get $op) (i32.const #{id})) (then (if (i32.ne (call $vm_kind (local.get $self)) (i32.const #{NativeValues::MUTEX_KIND})) (then (return (i32.const 1) (call $vm_error (i32.const #{type_error_class})) (i64.const 0)))) (if (i32.ne (local.get $argc) (i32.const 0)) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) (return (call $vm_native_mutex_validate_yield (local.get $parent)))))"
        end
        if operation=='__core_regexp_options'
          next "(if (i32.eq (local.get $op) (i32.const #{id})) (then (if (i32.ne (call $vm_kind (local.get $self)) (i32.const 1)) (then (return (i32.const 1) (call $vm_error (i32.const #{type_error_class})) (i64.const 0)))) (if (i32.ne (local.get $argc) (i32.const 0)) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) (return (call $vm_regexp_options (local.get $self)))))"
        end
        if operation=='__core_string_split_regexp'
          next "(if (i32.eq (local.get $op) (i32.const #{id})) (then (if (i32.ne (local.get $argc) (i32.const 2)) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) (return (call $vm_native_string_split_regexp (local.get $self) (local.get $argv) (local.get $parent)))))"
        end
        check=kind=='Object' ? '' : "(if (i32.ne (call $vm_kind (local.get $self)) (i32.const #{ {'String'=>1,'Array'=>2,'Hash'=>3,'Range'=>13,'Mutex'=>NativeValues::MUTEX_KIND}.fetch(kind)})) (then (return (i32.const 1) (call $vm_error (i32.const #{type_error_class})) (i64.const 0))))"
        if kind=='Array' && %w[[] []=].include?(selector)
          check+=' (if (i64.ne (i64.and (i64.load (local.get $argv)) (i64.const 7)) (i64.const 1)) (then (return (i32.const 1) (call $vm_error (i32.const '+type_error_class.to_s+')) (i64.const 0))))'
        end
        # The one-shot native-only flag is consumed by vm_send before any
        # native callback. Pass no block, so block conversion cannot consume it.
        "(if (i32.eq (local.get $op) (i32.const #{id})) (then #{check} (if (i32.ne (local.get $argc) (i32.const #{argc})) (then (return (i32.const 1) (call $vm_error (i32.const #{argument_error_class})) (i64.const 0)))) (global.set $vm_object_native_only (i32.const 1)) (global.set $vm_object_allow_private (i32.const 1)) (return (call $vm_send (local.get $self) #{sid(selector)} (local.get $argv) (local.get $argc) (local.get $parent) (i64.const 0)))))"
      end.join("\n")
      fixed=fixed_targets.map do |target|
        "(if (i32.eq (local.get $id) (i32.const #{target['id']})) (then (if (i32.eqz (call $vm_class_descendant (call $vm_object_dispatch_class (local.get $self)) (i32.const #{cid(target['owner'])}))) (then (return (i32.const 1) (call $vm_error (i32.const #{type_error_class})) (i64.const 0)))) (return (call $vm_object_exec_method (local.get $id) (local.get $self) (local.get $args) (local.get $argc) (local.get $block) (i32.const #{cid(target['owner'])}) #{sid(target['name'])} (i64.const 0)))))"
      end.join("\n")
      fixed_func="\n(func $core_fixed_send (param $id i32) (param $self i64) (param $args i32) (param $argc i32) (param $block i64) (result i32 i64 i64) #{fixed} unreachable)"
      regexp_option_errors=(0..255).filter_map do |byte|
        next if [105,109,120].include?(byte)
        char=byte<128 ? byte.chr : "\\x%02X"%byte
        message="unknown regexp option: #{char}".b
        at=blob(message)
        "(if (i32.eq (local.get $byte) (i32.const #{byte})) (then (return (i32.const 1) (call $vm_exception_new (i32.const #{cid('ArgumentError')}) (call $string_copy (i32.const #{at}) (i32.const #{message.bytesize})) (i32.const 1) (i64.const 0) (i64.const 0)) (i64.const 0))))"
      end.join
      regexp_options_func=<<~WAT
        (func $vm_regexp_options (param $value i64) (result i32 i64 i64)
          (local $p i32) (local $n i32) (local $i i32) (local $byte i32) (local $bits i32)
          (local.set $p (i32.wrap_i64 (local.get $value)))
          (local.set $n (i32.load offset=32 (local.get $p)))
          (block $done (loop $scan
            (br_if $done (i32.ge_u (local.get $i) (local.get $n)))
            (local.set $byte (i32.load8_u (i32.add (call $vm_string_data (local.get $value)) (local.get $i))))
            (if (i32.eq (local.get $byte) (i32.const 105)) (then (local.set $bits (i32.or (local.get $bits) (i32.const 1))))
            (else (if (i32.eq (local.get $byte) (i32.const 109)) (then (local.set $bits (i32.or (local.get $bits) (i32.const 4))))
            (else (if (i32.eq (local.get $byte) (i32.const 120)) (then (local.set $bits (i32.or (local.get $bits) (i32.const 2))))
            (else #{regexp_option_errors}))))))
            (local.set $i (i32.add (local.get $i) (i32.const 1)))
            (br $scan)))
          (i32.const 0) (i64.or (i64.shl (i64.extend_i32_u (local.get $bits)) (i64.const 3)) (i64.const 1)) (i64.const 0))
      WAT
      split_regexp_func=used.include?('__core_string_split_regexp') ? string_split_regexp_runtime_wat : ''
      super+fixed_func+"\n"+regexp_options_func+"\n"+split_regexp_func+"\n(func $core_internal_send (param $op i32) (param $self i64) (param $argv i32) (param $argc i32) (param $parent i32) (result i32 i64 i64) #{arms} unreachable)"
    end

    def string_split_regexp_runtime_wat
      classes=@snapshot.fetch('classes',{})
      match_data=classes['MatchData'];object=classes['Object']
      match_data_id=match_data && match_data['id']
      unique_match_data=match_data_id.is_a?(Integer) && match_data_id>0 && match_data_id<=0xffffffff && classes.values.count{|entry|entry['id']==match_data_id}==1
      valid_object=object && object['id'].is_a?(Integer) && object['id']>0 && object['id']<=0xffffffff && !object['module'] && classes.values.count{|entry|entry['id']==object['id']}==1
      unless unique_match_data && valid_object && !match_data['module'] && match_data['super']==object['id'] && %w[@regexp @string @spans].all?{|name|@ivars.include?(name) && @symbol_ids[name]}
        raise Unsupported,'native Regexp split requires exact MatchData class layout and @regexp/@string/@spans slots'
      end
      url='regexp://split/data';url_at=blob(url.b);url_bytes=url.bytesize
      receiver_message='String#split regexp receiver is not String'.b;receiver_at=blob(receiver_message)
      limit_message='String#split regexp limit is not Integer'.b;limit_at=blob(limit_message)
      separator_message='String#split regexp separator is not Regexp'.b;separator_at=blob(separator_message)
      separator_class_message='String#split regexp separator has unexpected class'.b;separator_class_at=blob(separator_class_message)
      source_message='String#split regexp source is not String'.b;source_at=blob(source_message)
      options_message='String#split regexp options are not Integer'.b;options_at=blob(options_message)
      result_message='regexp://split/data returned an invalid split state'.b;result_at=blob(result_message)
      limit_prefix='integer '.b;limit_prefix_at=blob(limit_prefix)
      limit_big_suffix=" too big to convert to 'int'".b;limit_big_suffix_at=blob(limit_big_suffix)
      limit_small_suffix=" too small to convert to 'int'".b;limit_small_suffix_at=blob(limit_small_suffix)
      <<~WAT
        (func $vm_native_split_regexp_limit_error (param $limit i64) (param $big i32) (result i32 i64 i64)
          (local $message i64)
          (local.set $message (call $string_concat
            (call $string_concat (call $string_copy (i32.const #{limit_prefix_at}) (i32.const #{limit_prefix.bytesize})) (call $app_integer_to_s (local.get $limit)))
            (if (result i64) (local.get $big)
              (then (call $string_copy (i32.const #{limit_big_suffix_at}) (i32.const #{limit_big_suffix.bytesize})))
              (else (call $string_copy (i32.const #{limit_small_suffix_at}) (i32.const #{limit_small_suffix.bytesize}))))))
          (i32.const 1) (call $vm_exception_new (i32.const #{cid('RangeError')}) (local.get $message) (i32.const 1) (i64.const 0) (i64.const 0)) (i64.const 0))
        (func $vm_native_split_regexp_bad_state (result i32 i64 i64)
          (i32.const 1) (call $vm_exception_new (i32.const #{cid('RuntimeError')}) (call $string_copy (i32.const #{result_at}) (i32.const #{result_message.bytesize})) (i32.const 1) (i64.const 0) (i64.const 0)) (i64.const 0))
        (func $vm_native_string_split_regexp (param $self i64) (param $argv i32) (param $parent i32) (result i32 i64 i64)
          (local $separator i64) (local $limit i64) (local $source i64) (local $options i64)
          (local $payload i64) (local $frame i64) (local $data i32)
          (local $status i32) (local $value i64) (local $target i64) (local $limit_value i64)
          (local $source_mode i32) (local $subject_mode i32) (local $items i32) (local $count i32) (local $i i32) (local $item i64)
          (local $spans i64) (local $parts i64) (local $span_count i32) (local $span_data i32) (local $span_item i64)
          (local $pair_data i32) (local $pair_count i32) (local $lo i64) (local $hi i64) (local $lo_bytes i64) (local $hi_bytes i64)
          (local $match_data i64) (local $match_string i64)
          (if (i32.ne (call $vm_kind (local.get $self)) (i32.const 1))
            (then (return (i32.const 1) (call $vm_exception_new (i32.const #{cid('TypeError')}) (call $string_copy (i32.const #{receiver_at}) (i32.const #{receiver_message.bytesize})) (i32.const 1) (i64.const 0) (i64.const 0)) (i64.const 0))))
          (local.set $limit (i64.load offset=8 (local.get $argv)))
          (if (i64.ne (i64.and (local.get $limit) (i64.const 7)) (i64.const 1))
            (then (return (i32.const 1) (call $vm_exception_new (i32.const #{cid('TypeError')}) (call $string_copy (i32.const #{limit_at}) (i32.const #{limit_message.bytesize})) (i32.const 1) (i64.const 0) (i64.const 0)) (i64.const 0))))
          (local.set $separator (i64.load (local.get $argv)))
          (if (i32.ne (call $vm_kind (local.get $separator)) (i32.const 4))
            (then (return (i32.const 1) (call $vm_exception_new (i32.const #{cid('TypeError')}) (call $string_copy (i32.const #{separator_at}) (i32.const #{separator_message.bytesize})) (i32.const 1) (i64.const 0) (i64.const 0)) (i64.const 0))))
          (if (i32.ne (i32.load offset=8 (i32.wrap_i64 (local.get $separator))) (i32.const #{cid('Regexp')}))
            (then (return (i32.const 1) (call $vm_exception_new (i32.const #{cid('TypeError')}) (call $string_copy (i32.const #{separator_class_at}) (i32.const #{separator_class_message.bytesize})) (i32.const 1) (i64.const 0) (i64.const 0)) (i64.const 0))))
          (local.set $limit_value (i64.shr_s (local.get $limit) (i64.const 3)))
          (if (i64.gt_s (local.get $limit_value) (i64.const 2147483647))
            (then (return (call $vm_native_split_regexp_limit_error (local.get $limit) (i32.const 1))))
            (else (if (i64.lt_s (local.get $limit_value) (i64.const -2147483648))
              (then (return (call $vm_native_split_regexp_limit_error (local.get $limit) (i32.const 0)))))))
          (local.set $subject_mode (i32.and (i32.load offset=4 (i32.wrap_i64 (local.get $self))) (i32.const 12)))
          (if (i32.eqz (i32.load offset=32 (i32.wrap_i64 (local.get $self))))
            (then
              (if (i64.ne (local.get $limit) (i64.const 9))
                (then
                  (call $vm_backref_set (call $vm_backref_parent (call $vm_backref_parent (local.get $parent))) (i64.const 0))
                  (local.set $target) (local.set $value) (local.set $status)
                  (if (local.get $status) (then (return (local.get $status) (local.get $value) (local.get $target))))))
              (return (i32.const 0) (call $new_array (i32.const 0)) (i64.const 0))))
          (if (i64.eq (local.get $limit) (i64.const 9))
            (then
              (local.set $value (call $new_array (i32.const 1)))
              (i64.store (call $vm_array_data (local.get $value))
                (call $vm_string_char_slice (local.get $self) (i64.const 1) (call $vm_string_char_length (local.get $self))))
              (return (i32.const 0) (local.get $value) (i64.const 0))))
          (call $vm_object_ivar (local.get $separator) #{sid('@source')} (i64.const 0) (i32.const 0))
          (local.set $target) (local.set $source) (local.set $status)
          (if (local.get $status) (then (return (local.get $status) (local.get $source) (local.get $target))))
          (if (i32.ne (call $vm_kind (local.get $source)) (i32.const 1))
            (then (return (i32.const 1) (call $vm_exception_new (i32.const #{cid('TypeError')}) (call $string_copy (i32.const #{source_at}) (i32.const #{source_message.bytesize})) (i32.const 1) (i64.const 0) (i64.const 0)) (i64.const 0))))
          (call $vm_object_ivar (local.get $separator) #{sid('@options')} (i64.const 0) (i32.const 0))
          (local.set $target) (local.set $options) (local.set $status)
          (if (local.get $status) (then (return (local.get $status) (local.get $options) (local.get $target))))
          (if (i64.ne (i64.and (local.get $options) (i64.const 7)) (i64.const 1))
            (then (return (i32.const 1) (call $vm_exception_new (i32.const #{cid('TypeError')}) (call $string_copy (i32.const #{options_at}) (i32.const #{options_message.bytesize})) (i32.const 1) (i64.const 0) (i64.const 0)) (i64.const 0))))
          (local.set $source_mode (i32.and (i32.load offset=4 (i32.wrap_i64 (local.get $source))) (i32.const 12)))
          (local.set $payload (call $new_array (i32.const 6)))
          (local.set $data (call $vm_array_data (local.get $payload)))
          (i64.store (local.get $data) (local.get $source))
          (i64.store offset=8 (local.get $data) (local.get $options))
          (i64.store offset=16 (local.get $data) (local.get $self))
          (i64.store offset=24 (local.get $data) (local.get $limit))
          (i64.store offset=32 (local.get $data) (i64.or (i64.shl (i64.extend_i32_u (local.get $source_mode)) (i64.const 3)) (i64.const 1)))
          (i64.store offset=40 (local.get $data) (i64.or (i64.shl (i64.extend_i32_u (local.get $subject_mode)) (i64.const 3)) (i64.const 1)))
          (local.set $frame (call $new_array (i32.const 2)))
          (local.set $data (call $vm_array_data (local.get $frame)))
          (i64.store (local.get $data) (call $string_copy (i32.const #{url_at}) (i32.const #{url_bytes})))
          (i64.store offset=8 (local.get $data) (local.get $payload))
          (call $host_read (i32.const 2) (local.get $frame))
          (local.set $target) (local.set $value) (local.set $status)
          (if (local.get $status) (then (return (local.get $status) (local.get $value) (local.get $target))))
          (if (i32.ne (call $vm_kind (local.get $value)) (i32.const 2)) (then (return (call $vm_native_split_regexp_bad_state))))
          (if (i32.ne (i32.load offset=32 (i32.wrap_i64 (local.get $value))) (i32.const 2)) (then (return (call $vm_native_split_regexp_bad_state))))
          (local.set $data (call $vm_array_data (local.get $value)))
          (local.set $parts (i64.load (local.get $data)))
          (local.set $spans (i64.load offset=8 (local.get $data)))
          (if (i32.ne (call $vm_kind (local.get $parts)) (i32.const 2)) (then (return (call $vm_native_split_regexp_bad_state))))
          (if (i32.and (i64.ne (local.get $spans) (i64.const 0)) (i32.ne (call $vm_kind (local.get $spans)) (i32.const 2))) (then (return (call $vm_native_split_regexp_bad_state))))
          (local.set $count (i32.load offset=32 (i32.wrap_i64 (local.get $parts))))
          (if (i32.gt_u (local.get $count) (i32.const 4096)) (then (return (call $vm_native_split_regexp_bad_state))))
          (local.set $items (call $vm_array_data (local.get $parts)))
          (block $items_done (loop $items_loop
            (br_if $items_done (i32.ge_u (local.get $i) (local.get $count)))
            (local.set $item (i64.load (i32.add (local.get $items) (i32.mul (local.get $i) (i32.const 8)))))
            (if (i32.ne (call $vm_kind (local.get $item)) (i32.const 1)) (then (return (call $vm_native_split_regexp_bad_state))))
            (i32.store offset=4 (i32.wrap_i64 (local.get $item))
              (i32.or (i32.and (i32.load offset=4 (i32.wrap_i64 (local.get $item))) (i32.const -13)) (local.get $subject_mode)))
            (local.set $i (i32.add (local.get $i) (i32.const 1)))
            (br $items_loop)))
          (if (i64.eqz (local.get $spans))
            (then
              (call $vm_backref_set (call $vm_backref_parent (call $vm_backref_parent (local.get $parent))) (i64.const 0))
              (local.set $target) (local.set $value) (local.set $status)
              (if (local.get $status) (then (return (local.get $status) (local.get $value) (local.get $target))))
              (return (i32.const 0) (local.get $parts) (i64.const 0))))
          (local.set $span_count (i32.load offset=32 (i32.wrap_i64 (local.get $spans))))
          (if (i32.or (i32.eqz (local.get $span_count)) (i32.gt_u (local.get $span_count) (i32.const 4096))) (then (return (call $vm_native_split_regexp_bad_state))))
          (local.set $span_data (call $vm_array_data (local.get $spans)))
          (local.set $i (i32.const 0))
          (block $spans_done (loop $spans_loop
            (br_if $spans_done (i32.ge_u (local.get $i) (local.get $span_count)))
            (local.set $span_item (i64.load (i32.add (local.get $span_data) (i32.mul (local.get $i) (i32.const 8)))))
            (if (i64.eqz (local.get $span_item))
              (then (if (i32.eqz (local.get $i)) (then (return (call $vm_native_split_regexp_bad_state)))))
              (else
                (if (i32.ne (call $vm_kind (local.get $span_item)) (i32.const 2)) (then (return (call $vm_native_split_regexp_bad_state))))
                (local.set $pair_count (i32.load offset=32 (i32.wrap_i64 (local.get $span_item))))
                (if (i32.ne (local.get $pair_count) (i32.const 2)) (then (return (call $vm_native_split_regexp_bad_state))))
                (local.set $pair_data (call $vm_array_data (local.get $span_item)))
                (local.set $lo (i64.load (local.get $pair_data))) (local.set $hi (i64.load offset=8 (local.get $pair_data)))
                (if (i32.or (i64.ne (i64.and (local.get $lo) (i64.const 7)) (i64.const 1)) (i64.ne (i64.and (local.get $hi) (i64.const 7)) (i64.const 1))) (then (return (call $vm_native_split_regexp_bad_state))))
                (local.set $lo_bytes (i64.shr_s (local.get $lo) (i64.const 3))) (local.set $hi_bytes (i64.shr_s (local.get $hi) (i64.const 3)))
                (if (i32.or (i64.lt_s (local.get $lo_bytes) (i64.const 0)) (i32.or (i64.lt_s (local.get $hi_bytes) (local.get $lo_bytes)) (i64.gt_u (local.get $hi_bytes) (i64.extend_i32_u (i32.load offset=32 (i32.wrap_i64 (local.get $self))))))) (then (return (call $vm_native_split_regexp_bad_state))))))
            (local.set $i (i32.add (local.get $i) (i32.const 1))) (br $spans_loop)))
          ;; MatchData's core initializer stores these exact three fields. The
          ;; native VM creates the base class directly, duplicates/freezes the
          ;; subject with a fresh shared String header, and skips Ruby callbacks.
          (local.set $match_data (call $vm_instance (i32.const #{match_data_id})))
          (local.set $match_string (call $vm_string_share (local.get $self)))
          (i32.store offset=4 (i32.wrap_i64 (local.get $match_string)) (i32.or (i32.load offset=4 (i32.wrap_i64 (local.get $match_string))) (i32.const 1)))
          (call $vm_object_ivar (local.get $match_data) #{sid('@regexp')} (local.get $separator) (i32.const 1)) (local.set $target) (local.set $value) (local.set $status)
          (if (local.get $status) (then (return (local.get $status) (local.get $value) (local.get $target))))
          (call $vm_object_ivar (local.get $match_data) #{sid('@string')} (local.get $match_string) (i32.const 1)) (local.set $target) (local.set $value) (local.set $status)
          (if (local.get $status) (then (return (local.get $status) (local.get $value) (local.get $target))))
          (call $vm_object_ivar (local.get $match_data) #{sid('@spans')} (local.get $spans) (i32.const 1)) (local.set $target) (local.set $value) (local.set $status)
          (if (local.get $status) (then (return (local.get $status) (local.get $value) (local.get $target))))
          (call $vm_backref_set (call $vm_backref_parent (call $vm_backref_parent (local.get $parent))) (local.get $match_data)) (local.set $target) (local.set $value) (local.set $status)
          (if (local.get $status) (then (return (local.get $status) (local.get $value) (local.get $target))))
          (i32.const 0) (local.get $parts) (i64.const 0))
      WAT
    end
  end
  GenericGenerator.prepend(CoreOperationsRuntime)
end
