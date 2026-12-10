# frozen_string_literal: true
require_relative 'closure_values'
require_relative 'native_values'
module ChiburuPrototype
  # Schema4 extends the data graph. Existing header kinds and collection entry
  # offsets stay stable; Hash metadata follows its ordered entries.
  module ObjectGraph
    VERSION = 'object-graph-v2'
    SCHEMA = 4
    HASH_TRAILER_BYTES = 24
    INSTANCE_STATE_VERSION = 'instance-fields-presence-v1'
    def self.instance_runtime_layout(slots:, defined:, saved_shape_id:, runtime_shape_id:)
      slots=slots.uniq.sort
      raise Unsupported,'instance runtime layout exceeds field budget' if slots.length>1024
      presence_offset=32+slots.length*8
      fields=slots.each_with_index.to_h do |name,index|
        [name,{'value_offset'=>32+index*8,'presence_offset'=>presence_offset+(index/64)*8,'presence_mask'=>1<<(index%64)}]
      end
      {'version'=>INSTANCE_STATE_VERSION,'slots'=>slots,'defined'=>defined.sort,'saved_shape_id'=>saved_shape_id,'runtime_shape_id'=>runtime_shape_id,
       'presence_offset'=>presence_offset,'presence_bytes'=>8*((slots.length+63)/64),'payload_bytes'=>slots.length*8+8*((slots.length+63)/64),'fields'=>fields}
    end
    def self.float_contract
      {'version'=>'binary64-bits-v1','kind'=>12,'header_bytes'=>32,'bits_offset'=>32,'payload_bytes'=>8,'frozen'=>true}
    end
    def self.contract
      {'version'=>VERSION, 'schema'=>SCHEMA, 'symbol_tag'=>3,
       'symbol_identity'=>'snapshot-intern-id', 'instance_kind'=>4,
       'instance_slots'=>'shape-sorted-ivar-names', 'hash_kind'=>3,
       'hash_entry_offset'=>40, 'hash_entry_bytes'=>16,
       'hash_trailer_bytes'=>HASH_TRAILER_BYTES,
       'hash_trailer'=>{'default'=>0,'default_proc'=>8,'mode'=>16,'flags'=>{'offset'=>20,'compare_by_identity'=>1,'ruby2_keywords'=>2,'known_mask'=>3}},
       'visibility_scope'=>{'kind'=>16,'bytes'=>48,'owner'=>32,'default'=>36,'self'=>40},
       'frozen_flag'=>1, 'restore'=>'allocate-then-relocate'}
    end
  end
end
