# frozen_string_literal: true
module ChiburuPrototype
  # Kinds 11/12/13 already belong to ClassRef/Float/Range.
  module NativeValues
    PROC_KIND=14
    ENUM_KIND=15
    # Mutex uses a separate, additive contract. Keep native-values-v4 stable
    # so snapshots containing only Proc/Enumerator remain byte compatible.
    MUTEX_KIND=17
    def self.mutex_contract
      {'version'=>'native-mutex-v1','kind'=>MUTEX_KIND,'header_bytes'=>32,
       'locked_flag'=>2,'state'=>'serialized boolean; no host Mutex pointer',
       'threading'=>'single guest thread'}
    end
    ENUM_STEP_METHODS=%w[each each_index reverse_each permutation combination repeated_combination repeated_permutation each_byte each_char each_codepoint each_line upto].freeze
    ENUM_METHODS=%w[each each_pair each_key each_value select filter reject select! filter! reject! delete_if keep_if transform_keys transform_keys! transform_values transform_values! reverse_each each_index map collect map! collect! bsearch bsearch_index permutation combination repeated_combination repeated_permutation find rfind sort_by sort_by! each_byte each_char each_codepoint each_line upto gsub gsub!].freeze
    def self.array_contract
      value=v3_contract
      value['version']='native-values-v2'
      value['methods']=ENUM_METHODS.first(32)
      value
    end
    def self.legacy_contract
      value=v3_contract
      value['version']='native-values-v1'
      value['methods']=ENUM_METHODS.first(16)
      value['enumerator'].delete('arguments_array')
      value.delete('array_iterator')
      value['continuation']='native-hash-iteration-data-v1'
      value
    end
    def self.contract
      value=v3_contract
      value['version']='native-values-v4'
      value['method_encoding']='catalog index or negative interned Symbol ID'
      value['continuation']='native iterators or suspended frame chain v1'
      value
    end
    def self.v3_contract
      {'version'=>'native-values-v3','proc_kind'=>PROC_KIND,'proc_bytes'=>48,
       'proc'=>{'receiver'=>32,'method'=>40,'arity'=>44},'proc_lookup_opcode'=>'GETIDX',
       'enumerator_kind'=>ENUM_KIND,'enumerator_bytes'=>72,
       'enumerator'=>{'receiver'=>32,'method'=>40,'cursor'=>44,'sequence'=>48,'peek'=>56,'state'=>64,'arguments_array'=>68},
       'methods'=>ENUM_METHODS,'array_iterator'=>{'state'=>48,'peek_value'=>56,'state_flags'=>64,'mode'=>2,'peek_flag'=>4},'continuation'=>'native-hash-or-array-iterator-data-v2'}
    end
  end
end
