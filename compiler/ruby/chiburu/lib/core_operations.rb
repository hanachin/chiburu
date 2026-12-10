# frozen_string_literal: true
module ChiburuPrototype
  # These are compiler-owned operations, not methods installed on guest classes.
  # Only install_core annotates their call sites. User SENDs never gain authority
  # merely by spelling an internal name. Native callbacks remain ordinary SENDs.
  module CoreOperations
    VERSION='core-operations-v1'
    CATALOG={
      '__core_range_begin'=>['Range','begin',0,'read',[]],
      '__core_range_end'=>['Range','end',0,'read',[]],
      '__core_range_exclude'=>['Range','exclude_end?',0,'read',[]],
      '__core_range_initialize'=>['Range','__range_initialize',3,'write',[]],
      '__core_mutex_lock'=>['Mutex','lock',0,'native',[]],
      '__core_mutex_unlock'=>['Mutex','unlock',0,'native',[]],
      '__core_mutex_try_lock'=>['Mutex','try_lock',0,'native',[]],
      '__core_mutex_locked'=>['Mutex','locked?',0,'native',[]],
      '__core_mutex_owned'=>['Mutex','owned?',0,'native',[]],
      '__core_mutex_validate_yield'=>['Mutex','__mutex_validate_yield',0,'frame',[]],
      '__core_all_symbols'=>['Object','__all_symbols',0,'read',[]],
      '__core_symbol_text'=>['Object','__symbol_text',0,'allocate',[]],
      '__core_string_intern'=>['String','__string_intern',0,'allocate',[]],
      '__core_string_encode'=>['String','__string_encode',2,'native',[]],
      '__core_string_split_regexp'=>['String','__string_split_regexp',2,'native',[]],
      '__core_regexp_options'=>['String','__regexp_options',0,'native',[]],
      '__core_array_length'=>['Array','length',0,'read',[]],
      '__core_array_get'=>['Array','[]',1,'read',[]],
      '__core_array_set'=>['Array','[]=',2,'write',[]],
      '__core_array_push'=>['Array','<<',1,'write',[]],
      '__core_array_replace'=>['Array','replace',1,'write',[]],
      '__core_array_join'=>['Array','join',1,'allocate',['to_str','to_ary','to_s']],
      '__core_hash_size'=>['Hash','size',0,'read',[]],
      '__core_hash_get'=>['Hash','[]',1,'read',['hash','eql?','default']],
      '__core_hash_set'=>['Hash','[]=',2,'write',['hash','eql?']],
      '__core_hash_keys'=>['Hash','keys',0,'allocate',[]],
      '__core_hash_has_key'=>['Hash','has_key?',1,'read',['hash','eql?']],
      '__core_hash_delete'=>['Hash','__delete',1,'write',['hash','eql?']],
      '__core_identity'=>['Object','equal?',1,'pure',[]],
      '__core_nil'=>['Object','nil?',0,'pure',[]],
      '__core_type'=>['Object','is_a?',1,'read',[]],
      '__core_frozen'=>['Object','frozen?',0,'read',[]],
      '__core_block_given'=>['Object','block_given?',0,'frame',[]],
    }.merge(%w[succ_info unicode_case bytesize char_slice codepoint utf8_chr binary_copy binary? ascii? force_encoding decode length byte setbyte slice replace mutable add chr float empty].zip([1,1,0,2,1,1,0,0,0,1,1,0,1,2,2,1,0,1,1,0,0]).to_h{|suffix,argc|
      ["__core_string_#{suffix}",['String',"__string_#{suffix}",argc,'native',[]]]
    }).freeze

    def self.annotate!(record)
      key=record.key?(:instructions) ? ->(name){name.to_sym} : ->(name){name}
      symbols=record.fetch(key.call('symbols'))
      record.fetch(key.call('instructions')).each do |ins|
        next unless %w[SEND SEND0 SSEND SSEND0].include?(ins[key.call('op')])
        name=symbols[ins[key.call('args')][1]];entry=CATALOG[name];next unless entry
        argc=ins[key.call('op')].end_with?('0') ? 0 : ins[key.call('args')][2]
        raise Unsupported,"invalid core operation arity: #{name}" unless argc==entry[2]
        index=symbols.index(entry[1]) || symbols.length.tap{symbols << entry[1]}
        ins[key.call('args')][1]=index
        ins[key.call('core_operation')]=name
      end
      record
    end

    def self.validate_aot!(snapshot)
      # Until a backend directly lowers an internal operation, ordinary AOT
      # lowering is legal only when it cannot select an overriding method.
      snapshot['ireps'].each do |record|
        record['instructions'].each do |ins|
          next unless (name=ins['core_operation'])
          raise Unsupported,'String/Regexp shared native primitive is not lowered by full AOT' if %w[__core_string_encode __core_string_binary_copy __core_string_char_slice __core_regexp_options __core_string_split_regexp __core_string_empty].include?(name)
          owner,selector=CATALOG.fetch(name)
          next if owner=='Object' && selector=='block_given?' # common block proof
          if snapshot['methods'].keys.any?{|key|key.split('#',2).last==selector}
            raise Unsupported,"core operation #{name} needs direct AOT lowering with overrides"
          end
        end
      end
    end
  end
end
