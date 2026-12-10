# frozen_string_literal: true
require 'set'

module ChiburuPrototype
  # The first gate's component contracts. Selection is driven by the semantic
  # operations recorded while lowering reached methods, never WAT text search.
  module Components
    VERSION = 2
    ABI = 'chiburu-wat-v1'
    RUNTIME_ERROR_CLASS_ID = 10 # guest-runtime-error-v1 wire/heap profile; Host decoder validates this ID.
    FEATURES = %w[multi-value mutable-globals bulk-memory].freeze
    EFFECT_KEYS = %i[reads writes allocs ruby_raises traps suspend control].freeze
    CONTRACT_KEYS = %i[id version receiver method opcodes args result semantic_op effects preconditions proof
      locations memory error lowering component dependencies conformance abi features].freeze
    BASE_REGISTRY = {
      'core46.identity' => { requires: ['value.tags'], provides: ['$core46_identity'] },
      'core46.succ' => { requires: ['integer.add'], provides: ['$core46_succ'] },
      'core46.pred' => { requires: ['integer.subtract'], provides: ['$core46_pred'] },
      'core46.abs' => { requires: ['integer.subtract'], provides: ['$core46_abs'] },
      'core46.zero' => { requires: [], provides: ['$core46_zero'] },
      'core46.positive' => { requires: [], provides: ['$core46_positive'] },
      'core46.negative' => { requires: [], provides: ['$core46_negative'] },
      'core46.odd' => { requires: [], provides: ['$core46_odd'] },
      'core46.even' => { requires: [], provides: ['$core46_even'] },
      'core46.array_empty' => { requires: ['array.length'], provides: ['$core46_array_empty'] },
      'core46.hash_length' => { requires: [], provides: ['$core46_hash_length'] },
      'core46.hash_empty' => { requires: ['core46.hash_length'], provides: ['$core46_hash_empty'] },
      'core46.chop' => { requires: ['string.web_slice', 'string.length'], provides: ['$core46_chop'] },
      'core46.reverse' => { requires: ['string.web_slice', 'string.length'], provides: ['$core46_reverse'] },
      'core46.chomp_default' => { requires: ['string.web_slice'], provides: ['$core46_chomp_default'] },
      'core46.chomp' => { requires: ['string.web_slice', 'core46.chomp_default', 'bytes.equal'], provides: ['$core46_chomp'] },
      'core46.copy' => { requires: ['string.web_slice'], provides: ['$core46_copy'] },
      'value.tags' => { requires: [], provides: ['tagged_value'] },
      'heap.alloc' => { requires: [], provides: ['$alloc'] },
      'heap.header32' => { requires: ['heap.alloc'], provides: ['$init_header'] },
      'capture.cell' => { requires: ['heap.header32'], provides: %w[$capture_new_cell $capture_cell_get $capture_cell_set $capture_validate_object] },
      'capture.env' => { requires: ['capture.cell'], provides: %w[$capture_new_env $capture_init_slot $capture_find_cell $capture_close_env $capture_bind_closure $capture_closure_env] },
      'string.copy' => { requires: ['heap.header32'], provides: ['$string_copy'] },
      'array.new' => { requires: ['heap.header32'], provides: ['$new_array'] },
      'hash.new' => { requires: ['heap.header32'], provides: ['$new_hash'] },
      'exception.new' => { requires: ['heap.header32'], provides: ['$new_exception'] },
      'exception.runtime_error' => { requires: ['heap.header32'], provides: ['$new_runtime_error'] },
      'control.truthy' => { requires: ['value.tags'], provides: ['$false_value'] },
      'integer.multiply' => { requires: ['value.tags'], provides: ['$int_mul'] },
      'integer.divide' => { requires: ['value.tags', 'exception.zero_division', 'string.copy'], provides: ['$int_div'] },
      'integer.less_equal' => { requires: ['value.tags'], provides: ['$int_le'] },
      'integer.greater' => { requires: ['value.tags'], provides: ['$int_gt'] },
      'integer.greater_equal' => { requires: ['value.tags'], provides: ['$int_ge'] },
      'exception.zero_division' => { requires: ['heap.header32'], provides: ['$new_zero_division_error'] },
      'integer.subtract' => { requires: ['value.tags'], provides: ['$int_sub'] },
      'integer.add' => { requires: ['value.tags'], provides: ['$int_add'] },
      'symbol.equal' => { requires: ['value.tags'], provides: ['$symbol_equal'] },
      'integer.equal' => { requires: ['value.tags'], provides: ['$int_equal'] },
      'singleton.and' => { requires: ['value.tags'], provides: ['$singleton_and'] },
      'singleton.or' => { requires: ['value.tags'], provides: ['$singleton_or'] },
      'singleton.xor' => { requires: ['value.tags'], provides: ['$singleton_xor'] },
      'singleton.equal' => { requires: ['value.tags'], provides: ['$singleton_equal'] },
      'integer_nil.equal' => { requires: ['value.tags'], provides: ['$integer_nil_equal'] },
      'integer.less' => { requires: ['value.tags'], provides: ['$int_lt'] },
      'integer.is_a' => { requires: ['value.tags'], provides: ['$value_is_integer'] },
      'array.split_index' => { requires: ['index.get'], provides: ['$web_split_array_get'] },
      'string.split_limit' => { requires: ['string.web_slice','bytes.equal','array.new','array.write'], provides: ['$web_string_split_limit','$web_split_find'] },
      'string.split' => { requires: ['string.split_limit'], provides: ['$web_string_split'] },
      'object.nil' => { requires: ['value.tags'], provides: ['$value_nil'] },
      'array.join' => { requires: ['string.web_data','index.get','heap.header32'], provides: ['$web_array_join'] },
      'array.length' => { requires: ['value.tags'], provides: ['$array_length'] },
      'string.web_data' => { requires: ['string.bytesize'], provides: ['$web_string_data'] },
      'string.web_slice' => { requires: ['string.web_data', 'string.copy'], provides: ['$web_string_slice'] },
      'string.web_trim' => { requires: ['string.web_slice'], provides: ['$web_string_trim', '$web_string_space'] },
      'string.strip' => { requires: ['string.web_trim'], provides: ['$web_string_strip'] },
      'string.lstrip' => { requires: ['string.web_trim'], provides: ['$web_string_lstrip'] },
      'string.rstrip' => { requires: ['string.web_trim'], provides: ['$web_string_rstrip'] },
      'string.delete_prefix' => { requires: ['string.web_slice', 'string.prefix'], provides: ['$web_string_delete_prefix'] },
      'string.delete_suffix' => { requires: ['string.web_slice', 'string.suffix'], provides: ['$web_string_delete_suffix'] },
      'string.identity' => { requires: ['string.bytesize'], provides: ['$web_string_identity'] },
      'string.empty' => { requires: ['string.bytesize'], provides: ['$string_empty'] },
      'string.prefix' => { requires: ['string.boundary', 'bytes.equal'], provides: ['$string_prefix'] },
      'string.suffix' => { requires: ['string.boundary', 'bytes.equal'], provides: ['$string_suffix'] },
      'string.includes' => { requires: ['string.boundary', 'bytes.equal'], provides: ['$string_includes'] },
      'string.boundary' => { requires: ['string.length'], provides: ['$string_boundary'] },
      'string.length' => { requires: ['string.bytesize'], provides: ['$string_length','$string_utf8_decode'] },
      'string.bytesize' => { requires: ['value.tags'], provides: ['$string_bytesize'] },
      'index.get' => { requires: ['hash.lookup_string', 'value.tags'], provides: ['$index_get'] },
      'index.write' => { requires: ['array.write', 'hash.write_string'], provides: ['$index_set'] },
      'array.write' => { requires: ['value.tags'], provides: ['$array_set_existing'] },
      'hash.write_string' => { requires: ['bytes.equal'], provides: ['$hash_set_existing'] },
      'string.equal' => { requires: ['bytes.equal'], provides: ['$value_eq'] },
      'hash.typed_comparison' => { requires: ['string.equal'], provides: ['hash.typed_comparison'] },
      'hash.lookup_string' => { requires: ['bytes.equal'], provides: ['$hash_get'] },
      'bytes.equal' => { requires: [], provides: ['$bytes_equal'] },
      'string.concat' => { requires: ['heap.header32'], provides: ['$string_concat'] },
      'host.read' => { requires: ['string.copy', 'exception.new'], provides: ['$host_read'] }
    }.freeze

    def self.effect(reads: [], writes: [], allocs: [], ruby_raises: [], traps: [], suspend: false, control: ['NORMAL'])
      { reads: reads, writes: writes, allocs: allocs, ruby_raises: ruby_raises, traps: traps, suspend: suspend, control: control }
    end
    COMPONENT_DETAILS = {
      'core46.identity'=>['core-v46','trap-on-contract',effect(reads:['receiver.Value','receiver.Collection.length'],traps:['KindMismatch','IntegerOverflow']),['core-v46']],
      'core46.succ'=>['core-v46','trap-on-contract',effect(reads:['receiver.Value','receiver.Collection.length'],traps:['KindMismatch','IntegerOverflow']),['core-v46']],
      'core46.pred'=>['core-v46','trap-on-contract',effect(reads:['receiver.Value','receiver.Collection.length'],traps:['KindMismatch','IntegerOverflow']),['core-v46']],
      'core46.abs'=>['core-v46','trap-on-contract',effect(reads:['receiver.Value','receiver.Collection.length'],traps:['KindMismatch','IntegerOverflow']),['core-v46']],
      'core46.zero'=>['core-v46','trap-on-contract',effect(reads:['receiver.Value','receiver.Collection.length'],traps:['KindMismatch','IntegerOverflow']),['core-v46']],
      'core46.positive'=>['core-v46','trap-on-contract',effect(reads:['receiver.Value','receiver.Collection.length'],traps:['KindMismatch','IntegerOverflow']),['core-v46']],
      'core46.negative'=>['core-v46','trap-on-contract',effect(reads:['receiver.Value','receiver.Collection.length'],traps:['KindMismatch','IntegerOverflow']),['core-v46']],
      'core46.odd'=>['core-v46','trap-on-contract',effect(reads:['receiver.Value','receiver.Collection.length'],traps:['KindMismatch','IntegerOverflow']),['core-v46']],
      'core46.even'=>['core-v46','trap-on-contract',effect(reads:['receiver.Value','receiver.Collection.length'],traps:['KindMismatch','IntegerOverflow']),['core-v46']],
      'core46.array_empty'=>['core-v46','trap-on-contract',effect(reads:['receiver.Value','receiver.Collection.length'],traps:['KindMismatch','IntegerOverflow']),['core-v46']],
      'core46.hash_length'=>['core-v46','trap-on-contract',effect(reads:['receiver.Value','receiver.Collection.length'],traps:['KindMismatch','IntegerOverflow']),['core-v46']],
      'core46.hash_empty'=>['core-v46','trap-on-contract',effect(reads:['receiver.Value','receiver.Collection.length'],traps:['KindMismatch','IntegerOverflow']),['core-v46']],
      'core46.chop'=>['core-v46','trap-on-contract',effect(reads:['receiver.String.bytes','argument.String.bytes'],writes:['new.String'],allocs:['String'],traps:['OOM','KindMismatch']),['core-v46']],
      'core46.reverse'=>['core-v46','trap-on-contract',effect(reads:['receiver.String.bytes','argument.String.bytes'],writes:['new.String'],allocs:['String'],traps:['OOM','KindMismatch']),['core-v46']],
      'core46.chomp_default'=>['core-v46','trap-on-contract',effect(reads:['receiver.String.bytes','argument.String.bytes'],writes:['new.String'],allocs:['String'],traps:['OOM','KindMismatch']),['core-v46']],
      'core46.chomp'=>['core-v46','trap-on-contract',effect(reads:['receiver.String.bytes','argument.String.bytes'],writes:['new.String'],allocs:['String'],traps:['OOM','KindMismatch']),['core-v46']],
      'core46.copy'=>['core-v46','trap-on-contract',effect(reads:['receiver.String.bytes','argument.String.bytes'],writes:['new.String'],allocs:['String'],traps:['OOM','KindMismatch']),['core-v46']],
      'value.tags'=>['none','reject-invalid-tag',effect(traps:['InvalidTag']),['gate1-value']],
      'heap.alloc'=>['request-arena-grow16','trap-on-oom',effect(reads:['heap.global','memory.size'],writes:['heap.global','memory.pages'],traps:['OOM']),['gate1-alloc']],
      'heap.header32'=>['header32-v1','trap-on-object-id-overflow',effect(reads:['next_object_id'],writes:['next_object_id','object.header'],traps:['ObjectIdOverflow']),['gate1-header']],
      'capture.cell'=>['capture-cell40-v1','trap-on-internal-contract',effect(reads:['Cell.kind','Cell.value'],writes:['Cell.value'],allocs:['internal.Cell'],traps:['InternalCaptureContract','OOM']),['gate36-capture']],
      'capture.env'=>['capture-env48-entry16-v1','trap-on-internal-contract',effect(reads:['Env.kind','Env.parent','Env.slots','closure.activation'],writes:['Env.closed','Env.slots','closure.Env.binding'],allocs:['internal.Env','internal.ClosureEnvBinding'],traps:['InternalCaptureContract','OOM']),['gate36-capture']],
      'string.copy'=>['string-bytes-v1','trap-on-oom',effect(reads:['source.bytes'],writes:['new.String'],allocs:['String'],traps:['OOM']),['gate1-string']],
      'array.new'=>['array-slots-v1','trap-on-oom',effect(writes:['new.Array'],allocs:['Array'],traps:['OOM']),['gate1-array']],
      'hash.new'=>['hash-entries-v1','trap-on-oom',effect(writes:['new.Hash'],allocs:['Hash'],traps:['OOM']),['gate1-hash']],
      'exception.new'=>['exception-v1','trap-on-oom',effect(writes:['new.Exception'],allocs:['Exception'],traps:['OOM']),['gate1-host']],
      'exception.runtime_error'=>['runtime-error-v1','trap-on-oom',effect(reads:['message.String'],writes:['new.RuntimeError'],allocs:['RuntimeError'],ruby_raises:['RuntimeError'],traps:['OOM'],control:['RAISE']),['gate28-raise']],
      'control.truthy'=>['none','none',effect,['gate1-control']],
      'integer.multiply'=>['none','trap-on-type-or-overflow',effect(reads:['left.Value.tag','right.Value.tag'],traps:['TypeMismatch','IntegerOverflow']),['arithmetic-opcodes']],
      'integer.divide'=>['none','RAISE ZeroDivisionError; trap-on-type-or-overflow',effect(reads:['left.Value.tag','right.Value.tag'],traps:['TypeMismatch','IntegerOverflow'],ruby_raises:['ZeroDivisionError'],allocs:['ZeroDivisionError','String'],control:['NORMAL','RAISE']),['arithmetic-opcodes']],
      'integer.less_equal'=>['none','trap-on-type',effect(reads:['left.Value.tag','right.Value.tag'],traps:['TypeMismatch']),['arithmetic-opcodes']],
      'integer.greater'=>['none','trap-on-type',effect(reads:['left.Value.tag','right.Value.tag'],traps:['TypeMismatch']),['arithmetic-opcodes']],
      'integer.greater_equal'=>['none','trap-on-type',effect(reads:['left.Value.tag','right.Value.tag'],traps:['TypeMismatch']),['arithmetic-opcodes']],
      'exception.zero_division'=>['exception-v1','trap-on-oom',effect(writes:['new.ZeroDivisionError'],allocs:['ZeroDivisionError'],traps:['OOM']),['arithmetic-opcodes']],
      'integer.subtract'=>['none','trap-on-type-or-overflow',effect(reads:['left.Value.tag','right.Value.tag'],traps:['TypeMismatch','IntegerOverflow']),['core-integer-ops']],
      'integer.add'=>['none','trap-on-type-or-overflow',effect(reads:['left.Value.tag','right.Value.tag'],traps:['TypeMismatch','IntegerOverflow']),['gate5-integer','core-integer-ops']],
      'symbol.equal'=>['none','trap-on-type',effect(reads:['left.Value.tag','right.Value.tag'],traps:['TypeMismatch']),['singleton-definition-result']],
      'integer.equal'=>['none','trap-on-type',effect(reads:['left.Value.tag','right.Value.tag'],traps:['TypeMismatch']),['core-integer-ops']],
      'singleton.and'=>['none','trap-on-type',effect(reads:['left.Value.tag','right.Value.tag'],traps:['TypeMismatch']),['singleton-logic-v44']],
      'singleton.or'=>['none','trap-on-type',effect(reads:['left.Value.tag','right.Value.tag'],traps:['TypeMismatch']),['singleton-logic-v44']],
      'singleton.xor'=>['none','trap-on-type',effect(reads:['left.Value.tag','right.Value.tag'],traps:['TypeMismatch']),['singleton-logic-v44']],
      'singleton.equal'=>['none','trap-on-type',effect(reads:['left.Value.tag','right.Value.tag'],traps:['TypeMismatch']),['singleton-equality-v44']],
      'integer_nil.equal'=>['none','trap-on-type',effect(reads:['left.Value.tag','right.Value.tag'],traps:['TypeMismatch']),['persistent-integer-nil-equality']],
      'integer.less'=>['none','trap-on-type',effect(reads:['left.Value.tag','right.Value.tag'],traps:['TypeMismatch']),['core-integer-ops']],
      'integer.is_a'=>['none','none',effect(reads:['receiver.Value.tag']),['gate5-is-a','core-is-a-guard']],
      'string.split'=>['array-slots-v1','trap-on-contract',effect(reads:['receiver.String.bytes','argument.String.bytes'],writes:['new.Array.slots','new.String'],allocs:['Array','String'],traps:['OOM','KindMismatch']),['literal-string-split-v45']],
      'array.split_index'=>['array-slots-v1','trap-on-contract',effect(reads:['receiver.Array.slots','key.Value.tag'],traps:['KindMismatch']),['split-array-index-v45']],
      'string.split_limit'=>['array-slots-v1','trap-on-contract',effect(reads:['receiver.String.bytes','argument.String.bytes'],writes:['new.Array.slots','new.String'],allocs:['Array','String'],traps:['OOM','KindMismatch']),['literal-string-split-v45']],
      'object.nil'=>['none','none',effect(reads:['receiver.Value.tag']),['rack-nullable-v45']],
      'array.join'=>['array-slots-v1','trap-on-contract',effect(reads:['receiver.Array.slots','argument.String.bytes'],writes:['new.String'],allocs:['String'],traps:['OOM','KindMismatch']),['string-array-join-v45']],
      'array.length'=>['array-slots-v1','trap-on-kind-mismatch',effect(reads:['receiver.Value.tag','receiver.Array.kind@0','receiver.Array.length@32'],traps:['KindMismatch']),['collections']],
      'string.bytesize'=>['string-bytes-v1','trap-on-kind-mismatch',effect(reads:['receiver.Value.tag','receiver.String.kind@0','receiver.String.byte_length@32'],traps:['KindMismatch']),['core-bytesize']],
      'string.web_data'=>['string-bytes-v1','trap-on-kind-or-oom',effect(reads:['receiver.String.header','receiver.String.bytes','argument.String.header','argument.String.bytes'],traps:['KindMismatch']),['web-request-normalization']],
      'string.web_slice'=>['string-bytes-v1','trap-on-kind-or-oom',effect(reads:['receiver.String.header','receiver.String.bytes','argument.String.header','argument.String.bytes'],writes:['new.String'],allocs:['String'],traps:['KindMismatch','OOM']),['web-request-normalization']],
      'string.web_trim'=>['string-bytes-v1','trap-on-kind-or-oom',effect(reads:['receiver.String.header','receiver.String.bytes','argument.String.header','argument.String.bytes'],writes:['new.String'],allocs:['String'],traps:['KindMismatch','OOM']),['web-request-normalization']],
      'string.strip'=>['string-bytes-v1','trap-on-kind-or-oom',effect(reads:['receiver.String.header','receiver.String.bytes','argument.String.header','argument.String.bytes'],writes:['new.String'],allocs:['String'],traps:['KindMismatch','OOM']),['web-request-normalization']],
      'string.lstrip'=>['string-bytes-v1','trap-on-kind-or-oom',effect(reads:['receiver.String.header','receiver.String.bytes','argument.String.header','argument.String.bytes'],writes:['new.String'],allocs:['String'],traps:['KindMismatch','OOM']),['web-request-normalization']],
      'string.rstrip'=>['string-bytes-v1','trap-on-kind-or-oom',effect(reads:['receiver.String.header','receiver.String.bytes','argument.String.header','argument.String.bytes'],writes:['new.String'],allocs:['String'],traps:['KindMismatch','OOM']),['web-request-normalization']],
      'string.delete_prefix'=>['string-bytes-v1','trap-on-kind-or-oom',effect(reads:['receiver.String.header','receiver.String.bytes','argument.String.header','argument.String.bytes'],writes:['new.String'],allocs:['String'],traps:['KindMismatch','OOM']),['web-request-normalization']],
      'string.delete_suffix'=>['string-bytes-v1','trap-on-kind-or-oom',effect(reads:['receiver.String.header','receiver.String.bytes','argument.String.header','argument.String.bytes'],writes:['new.String'],allocs:['String'],traps:['KindMismatch','OOM']),['web-request-normalization']],
      'string.identity'=>['string-bytes-v1','trap-on-kind-or-oom',effect(reads:['receiver.String.header','receiver.String.bytes','argument.String.header','argument.String.bytes'],traps:['KindMismatch']),['web-request-normalization']],
      'string.empty'=>['string-bytes-v1','trap-on-kind-mismatch',effect(reads:['receiver.String.header','receiver.String.bytes','argument.String.header','argument.String.bytes'],traps:['KindMismatch']),['web-string-predicates']],
      'string.prefix'=>['string-bytes-v1','trap-on-kind-mismatch',effect(reads:['receiver.String.header','receiver.String.bytes','argument.String.header','argument.String.bytes'],traps:['KindMismatch']),['web-string-predicates']],
      'string.suffix'=>['string-bytes-v1','trap-on-kind-mismatch',effect(reads:['receiver.String.header','receiver.String.bytes','argument.String.header','argument.String.bytes'],traps:['KindMismatch']),['web-string-predicates']],
      'string.includes'=>['string-bytes-v1','trap-on-kind-mismatch',effect(reads:['receiver.String.header','receiver.String.bytes','argument.String.header','argument.String.bytes'],traps:['KindMismatch']),['web-string-predicates']],
      'string.boundary'=>['string-bytes-v1','trap-on-kind-mismatch',effect(reads:['receiver.String.header','receiver.String.bytes'],traps:['KindMismatch']),['web-string-predicates']],
      'string.length'=>['string-bytes-v1','trap-on-kind-mismatch',effect(reads:['receiver.Value.tag','receiver.String.kind@0','receiver.String.byte_length@32','receiver.String.flags@4','receiver.String.bytes'],traps:['KindMismatch']),['core-string-length']],
      'index.get'=>['collection-v1','trap-on-kind-or-type',effect(reads:['receiver.Value.tag','receiver.collection.kind@0','receiver.collection.length@32','receiver.collection.payload','key.Value.tag'],traps:['KindMismatch','TypeMismatch']),['collections','core-index-read']],
      'index.write'=>['collection-v1','trap-on-contract',effect(reads:['receiver.Value.tag','receiver.collection.kind@0','receiver.collection.flags@4','receiver.collection.length@32','key.Value.tag','value.Value.tag'],writes:['receiver.collection.existing_value'],traps:['ContractViolation','KindMismatch','TypeMismatch']),['graph-mutation','core-index-write']],
      'array.write'=>['array-slots-v1','trap-on-contract',effect(reads:['receiver.Array.kind@0','receiver.Array.flags@4','receiver.Array.length@32','key.Value.tag','value.Value.tag'],writes:['receiver.Array.existing_slot'],traps:['ContractViolation']),['graph-mutation','core-index-write']],
      'hash.write_string'=>['hash-entries-v1','trap-on-contract',effect(reads:['receiver.Hash.kind@0','receiver.Hash.flags@4','receiver.Hash.length@32','receiver.Hash.entries','key.String.kind@0','key.String.byte_length@32','key.String.bytes','value.Value.tag'],writes:['receiver.Hash.existing_entry.value'],traps:['ContractViolation']),['graph-mutation','core-index-write']],
      'string.equal'=>['string-bytes-v1','none',effect(reads:['left.Value.tag','right.Value.tag','left.String.kind@0','right.String.kind@0','left.String.byte_length@32','right.String.byte_length@32','left.String.bytes','right.String.bytes']),['collections','core-string-ops']],
      'hash.typed_comparison'=>['object-graph-v1','trap-on-unsupported-default-proc',effect(reads:['Hash.ordered.entries','Hash.default','Hash.default_mode','Value.tag'],traps:['UnsupportedDefaultProc']),['gate38-graph']],
      'hash.lookup_string'=>['hash-entries-v1','trap-on-kind',effect(reads:['receiver.Hash.kind@0','receiver.Hash.length@32','receiver.Hash.entries','key.String.kind@0','key.String.byte_length@32','key.String.bytes'],traps:['KindMismatch']),['collections']],
      'bytes.equal'=>['bounded-by-caller','caller-validated',effect(reads:['bytes']),['collections']],
      'string.concat'=>['string-bytes-v1','trap-on-oom-overflow-or-kind',effect(reads:['left.Value.tag','right.Value.tag','left.String.kind@0','right.String.kind@0','left.String.byte_length@32','right.String.byte_length@32','left.String.bytes','right.String.bytes'],writes:['new.String.header','new.String.bytes'],allocs:['String'],traps:['OOM','LengthOverflow','KindMismatch']),['gate1-direct','core-string-ops']],
      'host.read'=>['host-wire-v1','RAISE HostError',effect(reads:['Host.argument'],writes:['Host.result'],allocs:['String','Exception'],ruby_raises:['HostError'],suspend:true,control:['NORMAL','RAISE']),['gate1-async']]
    }.freeze
    REGISTRY = BASE_REGISTRY.to_h do |id, base|
      memory,error,effects,conformance = COMPONENT_DETAILS.fetch(id)
      [id, base.merge(imports: (id=='host.read' ? ['tiny_host.call'] : []), features: (id=='host.read' ? ['jspi'] : []),
        abi: ABI, memory: memory, error: error, effects: effects, conformance: conformance)]
    end.freeze
    OUTCOME_CONTRACTS = {
      'integer.divide' => { id: 'rite.integer.divide.outcomes.v1', version: 1, outcomes: ['NORMAL','RAISE'], raise_payload: 'guest-zero-division-error-v1', lowering: 'checked-divide-or-raise-triple', component: 'integer.divide', abi: ABI },
      'host.read' => { id: 'boundary.host.read.outcomes.v1', version: 1,
        outcomes: ['NORMAL','RAISE'], raise_payload: 'opaque-host-error-v1',
        lowering: 'propagate-nonzero-triple', component: 'host.read', abi: ABI },
      'exception.runtime_error' => { id: 'builtin.kernel.raise.outcomes.v1', version: 1,
        outcomes: ['RAISE'], raise_payload: 'guest-runtime-error-v1',
        lowering: 'new-runtime-error-return-triple', component: 'exception.runtime_error', abi: ABI }
    }.freeze

    def self.resolve_outcome_contract(component)
      contract=OUTCOME_CONTRACTS[component] or raise Unsupported,"component #{component} missing outcome contract"
      validate_outcome_contract!(component,contract)
      contract
    end

    def self.validate_outcome_contract!(component,contract,registry: REGISTRY,abi: ABI)
      raise Unsupported,"outcome contract #{contract[:id]} missing component" unless registry.key?(component)
      raise Unsupported,"outcome contract #{contract[:id]} ABI mismatch" unless contract[:abi]==abi
      declared=registry.fetch(component).fetch(:effects).fetch(:control)
      raise Unsupported,"outcome contract #{contract[:id]} control mismatch" unless declared==contract[:outcomes]
      raise Unsupported,"outcome contract #{contract[:id]} unknown outcome" unless (contract[:outcomes]-%w[NORMAL RAISE RETURN_TO BREAK_TO THROW_TO]).empty?
      true
    end

    CORE_CONTRACTS = [
      {id: 'core.v46.integer.to_i.0.0',version:1,receiver:'integer',method:'to_i',opcodes:[],args:[],result:'integer',semantic_op:'CoreAPI46',effects:COMPONENT_DETAILS['core46.identity'][2],preconditions:['sealed builtin lookup','proven receiver and argument types'],proof:'sealed_builtin',locations:COMPONENT_DETAILS['core46.identity'][2][:reads],memory:'core-v46',error:'trap-on-contract',lowering:'call_binary_value_helper',component:'core46.identity',dependencies:BASE_REGISTRY['core46.identity'][:requires],conformance:['core-v46'],abi:ABI,features:[]},
      {id: 'core.v46.integer.to_int.0.1',version:1,receiver:'integer',method:'to_int',opcodes:[],args:[],result:'integer',semantic_op:'CoreAPI46',effects:COMPONENT_DETAILS['core46.identity'][2],preconditions:['sealed builtin lookup','proven receiver and argument types'],proof:'sealed_builtin',locations:COMPONENT_DETAILS['core46.identity'][2][:reads],memory:'core-v46',error:'trap-on-contract',lowering:'call_binary_value_helper',component:'core46.identity',dependencies:BASE_REGISTRY['core46.identity'][:requires],conformance:['core-v46'],abi:ABI,features:[]},
      {id: 'core.v46.integer.ceil.0.2',version:1,receiver:'integer',method:'ceil',opcodes:[],args:[],result:'integer',semantic_op:'CoreAPI46',effects:COMPONENT_DETAILS['core46.identity'][2],preconditions:['sealed builtin lookup','proven receiver and argument types'],proof:'sealed_builtin',locations:COMPONENT_DETAILS['core46.identity'][2][:reads],memory:'core-v46',error:'trap-on-contract',lowering:'call_binary_value_helper',component:'core46.identity',dependencies:BASE_REGISTRY['core46.identity'][:requires],conformance:['core-v46'],abi:ABI,features:[]},
      {id: 'core.v46.integer.floor.0.3',version:1,receiver:'integer',method:'floor',opcodes:[],args:[],result:'integer',semantic_op:'CoreAPI46',effects:COMPONENT_DETAILS['core46.identity'][2],preconditions:['sealed builtin lookup','proven receiver and argument types'],proof:'sealed_builtin',locations:COMPONENT_DETAILS['core46.identity'][2][:reads],memory:'core-v46',error:'trap-on-contract',lowering:'call_binary_value_helper',component:'core46.identity',dependencies:BASE_REGISTRY['core46.identity'][:requires],conformance:['core-v46'],abi:ABI,features:[]},
      {id: 'core.v46.integer.round.0.4',version:1,receiver:'integer',method:'round',opcodes:[],args:[],result:'integer',semantic_op:'CoreAPI46',effects:COMPONENT_DETAILS['core46.identity'][2],preconditions:['sealed builtin lookup','proven receiver and argument types'],proof:'sealed_builtin',locations:COMPONENT_DETAILS['core46.identity'][2][:reads],memory:'core-v46',error:'trap-on-contract',lowering:'call_binary_value_helper',component:'core46.identity',dependencies:BASE_REGISTRY['core46.identity'][:requires],conformance:['core-v46'],abi:ABI,features:[]},
      {id: 'core.v46.integer.truncate.0.5',version:1,receiver:'integer',method:'truncate',opcodes:[],args:[],result:'integer',semantic_op:'CoreAPI46',effects:COMPONENT_DETAILS['core46.identity'][2],preconditions:['sealed builtin lookup','proven receiver and argument types'],proof:'sealed_builtin',locations:COMPONENT_DETAILS['core46.identity'][2][:reads],memory:'core-v46',error:'trap-on-contract',lowering:'call_binary_value_helper',component:'core46.identity',dependencies:BASE_REGISTRY['core46.identity'][:requires],conformance:['core-v46'],abi:ABI,features:[]},
      {id: 'core.v46.integer.succ.0.6',version:1,receiver:'integer',method:'succ',opcodes:[],args:[],result:'integer',semantic_op:'CoreAPI46',effects:COMPONENT_DETAILS['core46.succ'][2],preconditions:['sealed builtin lookup','proven receiver and argument types'],proof:'sealed_builtin',locations:COMPONENT_DETAILS['core46.succ'][2][:reads],memory:'core-v46',error:'trap-on-contract',lowering:'call_binary_value_helper',component:'core46.succ',dependencies:BASE_REGISTRY['core46.succ'][:requires],conformance:['core-v46'],abi:ABI,features:[]},
      {id: 'core.v46.integer.next.0.7',version:1,receiver:'integer',method:'next',opcodes:[],args:[],result:'integer',semantic_op:'CoreAPI46',effects:COMPONENT_DETAILS['core46.succ'][2],preconditions:['sealed builtin lookup','proven receiver and argument types'],proof:'sealed_builtin',locations:COMPONENT_DETAILS['core46.succ'][2][:reads],memory:'core-v46',error:'trap-on-contract',lowering:'call_binary_value_helper',component:'core46.succ',dependencies:BASE_REGISTRY['core46.succ'][:requires],conformance:['core-v46'],abi:ABI,features:[]},
      {id: 'core.v46.integer.pred.0.8',version:1,receiver:'integer',method:'pred',opcodes:[],args:[],result:'integer',semantic_op:'CoreAPI46',effects:COMPONENT_DETAILS['core46.pred'][2],preconditions:['sealed builtin lookup','proven receiver and argument types'],proof:'sealed_builtin',locations:COMPONENT_DETAILS['core46.pred'][2][:reads],memory:'core-v46',error:'trap-on-contract',lowering:'call_binary_value_helper',component:'core46.pred',dependencies:BASE_REGISTRY['core46.pred'][:requires],conformance:['core-v46'],abi:ABI,features:[]},
      {id: 'core.v46.integer.abs.0.9',version:1,receiver:'integer',method:'abs',opcodes:[],args:[],result:'integer',semantic_op:'CoreAPI46',effects:COMPONENT_DETAILS['core46.abs'][2],preconditions:['sealed builtin lookup','proven receiver and argument types'],proof:'sealed_builtin',locations:COMPONENT_DETAILS['core46.abs'][2][:reads],memory:'core-v46',error:'trap-on-contract',lowering:'call_binary_value_helper',component:'core46.abs',dependencies:BASE_REGISTRY['core46.abs'][:requires],conformance:['core-v46'],abi:ABI,features:[]},
      {id: 'core.v46.integer.zero?.0.10',version:1,receiver:'integer',method:'zero?',opcodes:[],args:[],result:'bool',semantic_op:'CoreAPI46',effects:COMPONENT_DETAILS['core46.zero'][2],preconditions:['sealed builtin lookup','proven receiver and argument types'],proof:'sealed_builtin',locations:COMPONENT_DETAILS['core46.zero'][2][:reads],memory:'core-v46',error:'trap-on-contract',lowering:'call_binary_value_helper',component:'core46.zero',dependencies:BASE_REGISTRY['core46.zero'][:requires],conformance:['core-v46'],abi:ABI,features:[]},
      {id: 'core.v46.integer.positive?.0.11',version:1,receiver:'integer',method:'positive?',opcodes:[],args:[],result:'bool',semantic_op:'CoreAPI46',effects:COMPONENT_DETAILS['core46.positive'][2],preconditions:['sealed builtin lookup','proven receiver and argument types'],proof:'sealed_builtin',locations:COMPONENT_DETAILS['core46.positive'][2][:reads],memory:'core-v46',error:'trap-on-contract',lowering:'call_binary_value_helper',component:'core46.positive',dependencies:BASE_REGISTRY['core46.positive'][:requires],conformance:['core-v46'],abi:ABI,features:[]},
      {id: 'core.v46.integer.negative?.0.12',version:1,receiver:'integer',method:'negative?',opcodes:[],args:[],result:'bool',semantic_op:'CoreAPI46',effects:COMPONENT_DETAILS['core46.negative'][2],preconditions:['sealed builtin lookup','proven receiver and argument types'],proof:'sealed_builtin',locations:COMPONENT_DETAILS['core46.negative'][2][:reads],memory:'core-v46',error:'trap-on-contract',lowering:'call_binary_value_helper',component:'core46.negative',dependencies:BASE_REGISTRY['core46.negative'][:requires],conformance:['core-v46'],abi:ABI,features:[]},
      {id: 'core.v46.integer.odd?.0.13',version:1,receiver:'integer',method:'odd?',opcodes:[],args:[],result:'bool',semantic_op:'CoreAPI46',effects:COMPONENT_DETAILS['core46.odd'][2],preconditions:['sealed builtin lookup','proven receiver and argument types'],proof:'sealed_builtin',locations:COMPONENT_DETAILS['core46.odd'][2][:reads],memory:'core-v46',error:'trap-on-contract',lowering:'call_binary_value_helper',component:'core46.odd',dependencies:BASE_REGISTRY['core46.odd'][:requires],conformance:['core-v46'],abi:ABI,features:[]},
      {id: 'core.v46.integer.even?.0.14',version:1,receiver:'integer',method:'even?',opcodes:[],args:[],result:'bool',semantic_op:'CoreAPI46',effects:COMPONENT_DETAILS['core46.even'][2],preconditions:['sealed builtin lookup','proven receiver and argument types'],proof:'sealed_builtin',locations:COMPONENT_DETAILS['core46.even'][2][:reads],memory:'core-v46',error:'trap-on-contract',lowering:'call_binary_value_helper',component:'core46.even',dependencies:BASE_REGISTRY['core46.even'][:requires],conformance:['core-v46'],abi:ABI,features:[]},
      {id: 'core.v46.symbol.to_sym.0.15',version:1,receiver:'symbol',method:'to_sym',opcodes:[],args:[],result:'symbol',semantic_op:'CoreAPI46',effects:COMPONENT_DETAILS['core46.identity'][2],preconditions:['sealed builtin lookup','proven receiver and argument types'],proof:'sealed_builtin',locations:COMPONENT_DETAILS['core46.identity'][2][:reads],memory:'core-v46',error:'trap-on-contract',lowering:'call_binary_value_helper',component:'core46.identity',dependencies:BASE_REGISTRY['core46.identity'][:requires],conformance:['core-v46'],abi:ABI,features:[]},
      {id: 'core.v46.symbol.intern.0.16',version:1,receiver:'symbol',method:'intern',opcodes:[],args:[],result:'symbol',semantic_op:'CoreAPI46',effects:COMPONENT_DETAILS['core46.identity'][2],preconditions:['sealed builtin lookup','proven receiver and argument types'],proof:'sealed_builtin',locations:COMPONENT_DETAILS['core46.identity'][2][:reads],memory:'core-v46',error:'trap-on-contract',lowering:'call_binary_value_helper',component:'core46.identity',dependencies:BASE_REGISTRY['core46.identity'][:requires],conformance:['core-v46'],abi:ABI,features:[]},
      {id: 'core.v46.array.size.0.17',version:1,receiver:'array',method:'size',opcodes:[],args:[],result:'integer',semantic_op:'CoreAPI46',effects:COMPONENT_DETAILS['array.length'][2],preconditions:['sealed builtin lookup','proven receiver and argument types'],proof:'sealed_builtin',locations:COMPONENT_DETAILS['array.length'][2][:reads],memory:'core-v46',error:'trap-on-contract',lowering:'call_binary_value_helper',component:'array.length',dependencies:BASE_REGISTRY['array.length'][:requires],conformance:['core-v46'],abi:ABI,features:[]},
      {id: 'core.v46.array.empty?.0.18',version:1,receiver:'array',method:'empty?',opcodes:[],args:[],result:'bool',semantic_op:'CoreAPI46',effects:COMPONENT_DETAILS['core46.array_empty'][2],preconditions:['sealed builtin lookup','proven receiver and argument types'],proof:'sealed_builtin',locations:COMPONENT_DETAILS['core46.array_empty'][2][:reads],memory:'core-v46',error:'trap-on-contract',lowering:'call_binary_value_helper',component:'core46.array_empty',dependencies:BASE_REGISTRY['core46.array_empty'][:requires],conformance:['core-v46'],abi:ABI,features:[]},
      {id: 'core.v46.string_array.empty?.0.19',version:1,receiver:'string_array',method:'empty?',opcodes:[],args:[],result:'bool',semantic_op:'CoreAPI46',effects:COMPONENT_DETAILS['core46.array_empty'][2],preconditions:['sealed builtin lookup','proven receiver and argument types'],proof:'sealed_split_array',locations:COMPONENT_DETAILS['core46.array_empty'][2][:reads],memory:'core-v46',error:'trap-on-contract',lowering:'call_binary_value_helper',component:'core46.array_empty',dependencies:BASE_REGISTRY['core46.array_empty'][:requires],conformance:['core-v46'],abi:ABI,features:[]},
      {id: 'core.v46.hash.size.0.20',version:1,receiver:'hash',method:'size',opcodes:[],args:[],result:'integer',semantic_op:'CoreAPI46',effects:COMPONENT_DETAILS['core46.hash_length'][2],preconditions:['sealed builtin lookup','proven receiver and argument types'],proof:'sealed_builtin',locations:COMPONENT_DETAILS['core46.hash_length'][2][:reads],memory:'core-v46',error:'trap-on-contract',lowering:'call_binary_value_helper',component:'core46.hash_length',dependencies:BASE_REGISTRY['core46.hash_length'][:requires],conformance:['core-v46'],abi:ABI,features:[]},
      {id: 'core.v46.hash.length.0.21',version:1,receiver:'hash',method:'length',opcodes:[],args:[],result:'integer',semantic_op:'CoreAPI46',effects:COMPONENT_DETAILS['core46.hash_length'][2],preconditions:['sealed builtin lookup','proven receiver and argument types'],proof:'sealed_builtin',locations:COMPONENT_DETAILS['core46.hash_length'][2][:reads],memory:'core-v46',error:'trap-on-contract',lowering:'call_binary_value_helper',component:'core46.hash_length',dependencies:BASE_REGISTRY['core46.hash_length'][:requires],conformance:['core-v46'],abi:ABI,features:[]},
      {id: 'core.v46.hash.empty?.0.22',version:1,receiver:'hash',method:'empty?',opcodes:[],args:[],result:'bool',semantic_op:'CoreAPI46',effects:COMPONENT_DETAILS['core46.hash_empty'][2],preconditions:['sealed builtin lookup','proven receiver and argument types'],proof:'sealed_builtin',locations:COMPONENT_DETAILS['core46.hash_empty'][2][:reads],memory:'core-v46',error:'trap-on-contract',lowering:'call_binary_value_helper',component:'core46.hash_empty',dependencies:BASE_REGISTRY['core46.hash_empty'][:requires],conformance:['core-v46'],abi:ABI,features:[]},
      {id: 'core.v46.string.chop.0.23',version:1,receiver:'string',method:'chop',opcodes:[],args:[],result:'string',semantic_op:'CoreAPI46',effects:COMPONENT_DETAILS['core46.chop'][2],preconditions:['sealed builtin lookup','proven receiver and argument types'],proof:'sealed_builtin',locations:COMPONENT_DETAILS['core46.chop'][2][:reads],memory:'core-v46',error:'trap-on-contract',lowering:'call_binary_value_helper',component:'core46.chop',dependencies:BASE_REGISTRY['core46.chop'][:requires],conformance:['core-v46'],abi:ABI,features:[]},
      {id: 'core.v46.string.reverse.0.24',version:1,receiver:'string',method:'reverse',opcodes:[],args:[],result:'string',semantic_op:'CoreAPI46',effects:COMPONENT_DETAILS['core46.reverse'][2],preconditions:['sealed builtin lookup','proven receiver and argument types'],proof:'sealed_builtin',locations:COMPONENT_DETAILS['core46.reverse'][2][:reads],memory:'core-v46',error:'trap-on-contract',lowering:'call_binary_value_helper',component:'core46.reverse',dependencies:BASE_REGISTRY['core46.reverse'][:requires],conformance:['core-v46'],abi:ABI,features:[]},
      {id: 'core.v46.string.chomp.0.25',version:1,receiver:'string',method:'chomp',opcodes:[],args:[],result:'string',semantic_op:'CoreAPI46',effects:COMPONENT_DETAILS['core46.chomp_default'][2],preconditions:['sealed builtin lookup','proven receiver and argument types'],proof:'sealed_builtin',locations:COMPONENT_DETAILS['core46.chomp_default'][2][:reads],memory:'core-v46',error:'trap-on-contract',lowering:'call_binary_value_helper',component:'core46.chomp_default',dependencies:BASE_REGISTRY['core46.chomp_default'][:requires],conformance:['core-v46'],abi:ABI,features:[]},
      {id: 'core.v46.string.chomp.1.26',version:1,receiver:'string',method:'chomp',opcodes:[],args:['string_or_nil'],result:'string',semantic_op:'CoreAPI46',effects:COMPONENT_DETAILS['core46.chomp'][2],preconditions:['sealed builtin lookup','proven receiver and argument types'],proof:'sealed_builtin',locations:COMPONENT_DETAILS['core46.chomp'][2][:reads],memory:'core-v46',error:'trap-on-contract',lowering:'call_binary_value_helper',component:'core46.chomp',dependencies:BASE_REGISTRY['core46.chomp'][:requires],conformance:['core-v46'],abi:ABI,features:[]},
      { id: 'core.string.web.strip.v1', version: 1, receiver: 'string', method: 'strip', opcodes: [], args: [], result: 'string', semantic_op: 'StringWebOperation',
        effects: COMPONENT_DETAILS['string.strip'][2], preconditions: ['sealed builtin String lookup','String operands proven'], proof: 'sealed_builtin', locations: COMPONENT_DETAILS['string.strip'][2][:reads],
        memory: 'string-bytes-v1', error: COMPONENT_DETAILS['string.strip'][1], lowering: 'call_binary_value_helper', component: 'string.strip', dependencies: ['string.web_trim'], conformance: ['web-request-normalization'], abi: ABI, features: [] },
      { id: 'core.string.web.lstrip.v1', version: 1, receiver: 'string', method: 'lstrip', opcodes: [], args: [], result: 'string', semantic_op: 'StringWebOperation',
        effects: COMPONENT_DETAILS['string.lstrip'][2], preconditions: ['sealed builtin String lookup','String operands proven'], proof: 'sealed_builtin', locations: COMPONENT_DETAILS['string.lstrip'][2][:reads],
        memory: 'string-bytes-v1', error: COMPONENT_DETAILS['string.lstrip'][1], lowering: 'call_binary_value_helper', component: 'string.lstrip', dependencies: ['string.web_trim'], conformance: ['web-request-normalization'], abi: ABI, features: [] },
      { id: 'core.string.web.rstrip.v1', version: 1, receiver: 'string', method: 'rstrip', opcodes: [], args: [], result: 'string', semantic_op: 'StringWebOperation',
        effects: COMPONENT_DETAILS['string.rstrip'][2], preconditions: ['sealed builtin String lookup','String operands proven'], proof: 'sealed_builtin', locations: COMPONENT_DETAILS['string.rstrip'][2][:reads],
        memory: 'string-bytes-v1', error: COMPONENT_DETAILS['string.rstrip'][1], lowering: 'call_binary_value_helper', component: 'string.rstrip', dependencies: ['string.web_trim'], conformance: ['web-request-normalization'], abi: ABI, features: [] },
      { id: 'core.string.web.delete_prefix.v1', version: 1, receiver: 'string', method: 'delete_prefix', opcodes: [], args: ['string'], result: 'string', semantic_op: 'StringWebOperation',
        effects: COMPONENT_DETAILS['string.delete_prefix'][2], preconditions: ['sealed builtin String lookup','String operands proven'], proof: 'sealed_builtin', locations: COMPONENT_DETAILS['string.delete_prefix'][2][:reads],
        memory: 'string-bytes-v1', error: COMPONENT_DETAILS['string.delete_prefix'][1], lowering: 'call_binary_value_helper', component: 'string.delete_prefix', dependencies: ['string.web_slice', 'string.prefix'], conformance: ['web-request-normalization'], abi: ABI, features: [] },
      { id: 'core.string.web.delete_suffix.v1', version: 1, receiver: 'string', method: 'delete_suffix', opcodes: [], args: ['string'], result: 'string', semantic_op: 'StringWebOperation',
        effects: COMPONENT_DETAILS['string.delete_suffix'][2], preconditions: ['sealed builtin String lookup','String operands proven'], proof: 'sealed_builtin', locations: COMPONENT_DETAILS['string.delete_suffix'][2][:reads],
        memory: 'string-bytes-v1', error: COMPONENT_DETAILS['string.delete_suffix'][1], lowering: 'call_binary_value_helper', component: 'string.delete_suffix', dependencies: ['string.web_slice', 'string.suffix'], conformance: ['web-request-normalization'], abi: ABI, features: [] },
      { id: 'core.string.web.size.v1', version: 1, receiver: 'string', method: 'size', opcodes: [], args: [], result: 'integer', semantic_op: 'StringWebOperation',
        effects: COMPONENT_DETAILS['string.length'][2], preconditions: ['sealed builtin String lookup','String operands proven'], proof: 'sealed_builtin', locations: COMPONENT_DETAILS['string.length'][2][:reads],
        memory: 'string-bytes-v1', error: COMPONENT_DETAILS['string.length'][1], lowering: 'call_binary_value_helper', component: 'string.length', dependencies: ['string.bytesize'], conformance: ['web-request-normalization'], abi: ABI, features: [] },
      { id: 'core.string.web.to_s.v1', version: 1, receiver: 'string', method: 'to_s', opcodes: [], args: [], result: 'string', semantic_op: 'StringWebOperation',
        effects: COMPONENT_DETAILS['string.identity'][2], preconditions: ['sealed builtin String lookup','String operands proven'], proof: 'sealed_builtin', locations: COMPONENT_DETAILS['string.identity'][2][:reads],
        memory: 'string-bytes-v1', error: COMPONENT_DETAILS['string.identity'][1], lowering: 'call_binary_value_helper', component: 'string.identity', dependencies: ['string.bytesize'], conformance: ['web-request-normalization'], abi: ABI, features: [] },
      { id: 'core.string.web.to_str.v1', version: 1, receiver: 'string', method: 'to_str', opcodes: [], args: [], result: 'string', semantic_op: 'StringWebOperation',
        effects: COMPONENT_DETAILS['string.identity'][2], preconditions: ['sealed builtin String lookup','String operands proven'], proof: 'sealed_builtin', locations: COMPONENT_DETAILS['string.identity'][2][:reads],
        memory: 'string-bytes-v1', error: COMPONENT_DETAILS['string.identity'][1], lowering: 'call_binary_value_helper', component: 'string.identity', dependencies: ['string.bytesize'], conformance: ['web-request-normalization'], abi: ABI, features: [] },

      { id: 'core.string.empty.v1', version: 1, receiver: 'string', method: 'empty?', opcodes: [], args: [], result: 'bool', semantic_op: 'StringPredicate',
        effects: COMPONENT_DETAILS['string.empty'][2], preconditions: ['sealed builtin String lookup','String operands proven'], proof: 'sealed_builtin', locations: COMPONENT_DETAILS['string.empty'][2][:reads],
        memory: 'string-bytes-v1', error: 'trap-on-kind-mismatch', lowering: 'call_binary_value_helper', component: 'string.empty', dependencies: ['string.bytesize'], conformance: ['web-string-predicates'], abi: ABI, features: [] },
      { id: 'core.string.prefix.v1', version: 1, receiver: 'string', method: 'start_with?', opcodes: [], args: ['string'], result: 'bool', semantic_op: 'StringPredicate',
        effects: COMPONENT_DETAILS['string.prefix'][2], preconditions: ['sealed builtin String lookup','String operands proven'], proof: 'sealed_builtin', locations: COMPONENT_DETAILS['string.prefix'][2][:reads],
        memory: 'string-bytes-v1', error: 'trap-on-kind-mismatch', lowering: 'call_binary_value_helper', component: 'string.prefix', dependencies: ['string.boundary', 'bytes.equal'], conformance: ['web-string-predicates'], abi: ABI, features: [] },
      { id: 'core.string.suffix.v1', version: 1, receiver: 'string', method: 'end_with?', opcodes: [], args: ['string'], result: 'bool', semantic_op: 'StringPredicate',
        effects: COMPONENT_DETAILS['string.suffix'][2], preconditions: ['sealed builtin String lookup','String operands proven'], proof: 'sealed_builtin', locations: COMPONENT_DETAILS['string.suffix'][2][:reads],
        memory: 'string-bytes-v1', error: 'trap-on-kind-mismatch', lowering: 'call_binary_value_helper', component: 'string.suffix', dependencies: ['string.boundary', 'bytes.equal'], conformance: ['web-string-predicates'], abi: ABI, features: [] },
      { id: 'core.string.includes.v1', version: 1, receiver: 'string', method: 'include?', opcodes: [], args: ['string'], result: 'bool', semantic_op: 'StringPredicate',
        effects: COMPONENT_DETAILS['string.includes'][2], preconditions: ['sealed builtin String lookup','String operands proven'], proof: 'sealed_builtin', locations: COMPONENT_DETAILS['string.includes'][2][:reads],
        memory: 'string-bytes-v1', error: 'trap-on-kind-mismatch', lowering: 'call_binary_value_helper', component: 'string.includes', dependencies: ['string.boundary', 'bytes.equal'], conformance: ['web-string-predicates'], abi: ABI, features: [] },

      { id: 'core.integer.multiply.v1', version: 1, receiver: 'integer', method: '*', opcodes: ['MUL'], args: ['integer'], result: 'integer', semantic_op: 'IntegerMultiply',
        effects: COMPONENT_DETAILS['integer.multiply'][2], preconditions: ['sealed builtin Integer#* lookup','both operands signed int61 immediate Values'], proof: 'sealed_builtin', locations: ['left.Value.tag','right.Value.tag'],
        memory: 'none', error: 'trap-on-type-or-overflow', lowering: 'call_binary_value_helper', component: 'integer.multiply', dependencies: ['value.tags'], conformance: ['arithmetic-opcodes'], abi: ABI, features: [] },
      { id: 'core.integer.divide.v1', version: 1, receiver: 'integer', method: '/', opcodes: ['DIV'], args: ['integer'], result: 'integer', semantic_op: 'IntegerDivide',
        effects: COMPONENT_DETAILS['integer.divide'][2], preconditions: ['sealed builtin Integer#/ lookup','both operands signed int61 immediate Values'], proof: 'sealed_builtin', locations: ['left.Value.tag','right.Value.tag'],
        memory: 'none', error: 'RAISE ZeroDivisionError; trap-on-type-or-overflow', lowering: 'call_binary_value_helper_with_raise', component: 'integer.divide', dependencies: ['value.tags', 'exception.zero_division', 'string.copy'], conformance: ['arithmetic-opcodes'], abi: ABI, features: [] },
      { id: 'core.integer.less_equal.v1', version: 1, receiver: 'integer', method: '<=', opcodes: ['LE'], args: ['integer'], result: 'bool', semantic_op: 'CompareInteger',
        effects: COMPONENT_DETAILS['integer.less_equal'][2], preconditions: ['sealed builtin Integer#<= lookup','both operands signed int61 immediate Values'], proof: 'sealed_builtin', locations: ['left.Value.tag','right.Value.tag'],
        memory: 'none', error: 'trap-on-type', lowering: 'call_binary_value_helper', component: 'integer.less_equal', dependencies: ['value.tags'], conformance: ['arithmetic-opcodes'], abi: ABI, features: [] },
      { id: 'core.integer.greater.v1', version: 1, receiver: 'integer', method: '>', opcodes: ['GT'], args: ['integer'], result: 'bool', semantic_op: 'CompareInteger',
        effects: COMPONENT_DETAILS['integer.greater'][2], preconditions: ['sealed builtin Integer#> lookup','both operands signed int61 immediate Values'], proof: 'sealed_builtin', locations: ['left.Value.tag','right.Value.tag'],
        memory: 'none', error: 'trap-on-type', lowering: 'call_binary_value_helper', component: 'integer.greater', dependencies: ['value.tags'], conformance: ['arithmetic-opcodes'], abi: ABI, features: [] },
      { id: 'core.integer.greater_equal.v1', version: 1, receiver: 'integer', method: '>=', opcodes: ['GE'], args: ['integer'], result: 'bool', semantic_op: 'CompareInteger',
        effects: COMPONENT_DETAILS['integer.greater_equal'][2], preconditions: ['sealed builtin Integer#>= lookup','both operands signed int61 immediate Values'], proof: 'sealed_builtin', locations: ['left.Value.tag','right.Value.tag'],
        memory: 'none', error: 'trap-on-type', lowering: 'call_binary_value_helper', component: 'integer.greater_equal', dependencies: ['value.tags'], conformance: ['arithmetic-opcodes'], abi: ABI, features: [] },
      { id: 'core.symbol.equal.v1', version: 1, receiver: 'symbol', method: '==', opcodes: ['EQ'], args: ['symbol'], result: 'bool', semantic_op: 'CompareSymbol',
        effects: COMPONENT_DETAILS['symbol.equal'][2], preconditions: ['sealed builtin Symbol#== lookup','both operands interned Symbol immediate Values'], proof: 'sealed_builtin', locations: COMPONENT_DETAILS['symbol.equal'][2][:reads],
        memory: 'none', error: 'trap-on-type', lowering: 'call_binary_value_helper', component: 'symbol.equal', dependencies: ['value.tags'], conformance: ['singleton-definition-result'], abi: ABI, features: [] },
      { id: 'core.integer.equal.v1', version: 1, receiver: 'integer', method: '==', opcodes: ['EQ'], args: ['integer'], result: 'bool', semantic_op: 'CompareInteger',
        effects: COMPONENT_DETAILS['integer.equal'][2], preconditions: ['sealed builtin Integer#== lookup','both operands signed int61 immediate Values'], proof: 'sealed_builtin', locations: COMPONENT_DETAILS['integer.equal'][2][:reads],
        memory: 'none', error: 'trap-on-type', lowering: 'call_binary_value_helper', component: 'integer.equal', dependencies: ['value.tags'], conformance: ['core-integer-ops'], abi: ABI, features: [] },
      { id: 'core.singleton.and.v1', version: 1, receiver: 'bool|nil', method: '&', opcodes: [], args: ['tagged_value'], result: 'bool', semantic_op: 'SingletonLogic',
        effects: COMPONENT_DETAILS['singleton.and'][2], preconditions: ['sealed NilClass/TrueClass/FalseClass method lookup'], proof: 'sealed_singleton_equality', locations: ['left.Value.tag','right.Value.tag'],
        memory: 'none', error: 'trap-on-type', lowering: 'call_binary_value_helper', component: 'singleton.and', dependencies: ['value.tags'], conformance: ['singleton-logic-v44'], abi: ABI, features: [] },
      { id: 'core.singleton.or.v1', version: 1, receiver: 'bool|nil', method: '|', opcodes: [], args: ['tagged_value'], result: 'bool', semantic_op: 'SingletonLogic',
        effects: COMPONENT_DETAILS['singleton.or'][2], preconditions: ['sealed NilClass/TrueClass/FalseClass method lookup'], proof: 'sealed_singleton_equality', locations: ['left.Value.tag','right.Value.tag'],
        memory: 'none', error: 'trap-on-type', lowering: 'call_binary_value_helper', component: 'singleton.or', dependencies: ['value.tags'], conformance: ['singleton-logic-v44'], abi: ABI, features: [] },
      { id: 'core.singleton.xor.v1', version: 1, receiver: 'bool|nil', method: '^', opcodes: [], args: ['tagged_value'], result: 'bool', semantic_op: 'SingletonLogic',
        effects: COMPONENT_DETAILS['singleton.xor'][2], preconditions: ['sealed NilClass/TrueClass/FalseClass method lookup'], proof: 'sealed_singleton_equality', locations: ['left.Value.tag','right.Value.tag'],
        memory: 'none', error: 'trap-on-type', lowering: 'call_binary_value_helper', component: 'singleton.xor', dependencies: ['value.tags'], conformance: ['singleton-logic-v44'], abi: ABI, features: [] },
      { id: 'core.singleton.equal.v1', version: 1, receiver: 'bool|nil', method: '==', opcodes: ['EQ'], args: ['tagged_value'], result: 'bool', semantic_op: 'CompareSingleton',
        effects: COMPONENT_DETAILS['singleton.equal'][2], preconditions: ['sealed NilClass/TrueClass/FalseClass equality lookup'], proof: 'sealed_singleton_equality', locations: ['left.Value.tag','right.Value.tag'],
        memory: 'none', error: 'trap-on-type', lowering: 'call_binary_value_helper', component: 'singleton.equal', dependencies: ['value.tags'], conformance: ['singleton-equality-v44'], abi: ABI, features: [] },
      { id: 'core.integer_nil.equal.v1', version: 1, receiver: 'integer|nil', method: '==', opcodes: ['EQ'], args: ['integer'], result: 'bool', semantic_op: 'CompareIntegerOrNil',
        effects: COMPONENT_DETAILS['integer_nil.equal'][2], preconditions: ['sealed Integer/NilClass equality lookup','Integer right operand'], proof: 'sealed_integer_nil_equality', locations: ['left.Value.tag','right.Value.tag'],
        memory: 'none', error: 'trap-on-type', lowering: 'call_binary_value_helper', component: 'integer_nil.equal', dependencies: ['value.tags'], conformance: ['persistent-integer-nil-equality'], abi: ABI, features: [] },
      { id: 'core.integer.add.v1', version: 1, receiver: 'integer', method: '+', opcodes: ['ADD','ADDI','ADDILV'], args: ['integer'], result: 'integer', semantic_op: 'IntegerAdd',
        effects: { reads: ['left.Value.tag','right.Value.tag'], writes: [], allocs: [], ruby_raises: [], traps: ['TypeMismatch','IntegerOverflow'], suspend: false, control: ['NORMAL'] },
        preconditions: ['sealed builtin Integer#+ lookup','both operands signed int61 immediate Values'], proof: 'sealed_builtin', locations: ['left.Value.tag','right.Value.tag'],
        memory: 'none', error: 'trap-on-type-or-overflow', lowering: 'call_binary_value_helper', component: 'integer.add', dependencies: ['value.tags'], conformance: ['core-integer-ops'], abi: ABI, features: [] },
      { id: 'core.integer.subtract.v1', version: 1, receiver: 'integer', method: '-', opcodes: ['SUB','SUBI','SUBILV'], args: ['integer'], result: 'integer', semantic_op: 'IntegerSubtract',
        effects: { reads: ['left.Value.tag','right.Value.tag'], writes: [], allocs: [], ruby_raises: [], traps: ['TypeMismatch','IntegerOverflow'], suspend: false, control: ['NORMAL'] },
        preconditions: ['sealed builtin Integer#- lookup','both operands signed int61 immediate Values'], proof: 'sealed_builtin', locations: ['left.Value.tag','right.Value.tag'],
        memory: 'none', error: 'trap-on-type-or-overflow', lowering: 'call_binary_value_helper', component: 'integer.subtract', dependencies: ['value.tags'], conformance: ['core-integer-ops'], abi: ABI, features: [] },
      { id: 'core.integer.less.v1', version: 1, receiver: 'integer', method: '<', opcodes: ['LT'], args: ['integer'], result: 'bool', semantic_op: 'CompareInteger',
        effects: { reads: ['left.Value.tag','right.Value.tag'], writes: [], allocs: [], ruby_raises: [], traps: ['TypeMismatch'], suspend: false, control: ['NORMAL'] },
        preconditions: ['sealed builtin Integer#< lookup','both operands signed int61 immediate Values'], proof: 'sealed_builtin', locations: ['left.Value.tag','right.Value.tag'],
        memory: 'none', error: 'trap-on-type', lowering: 'call_binary_value_helper', component: 'integer.less', dependencies: ['value.tags'], conformance: ['core-integer-ops'], abi: ABI, features: [] },
      { id: 'core.object.is_a_integer_guard.v1', version: 1, receiver: 'integer|string|nil|bool', method: 'is_a?', opcodes: [], args: ['builtin_integer_class'], result: 'bool', semantic_op: 'CheckType',
        effects: { reads: ['receiver.Value.tag'], writes: [], allocs: [], ruby_raises: [], traps: [], suspend: false, control: ['NORMAL'] },
        preconditions: ['argument is non-escaping compiler Integer class token','predicate feeds immediate branch','tested ValueId is unchanged'], proof: 'sealed_builtin_integer_guard', locations: ['receiver.Value.tag'],
        refinement: { tested: 'receiver.ValueId', true_edge: 'intersect(integer)', false_edge: 'subtract(integer)', lifetime: 'immediate_branch_block_local' },
        memory: 'none', error: 'none', lowering: 'call_binary_value_helper', component: 'integer.is_a', dependencies: ['value.tags'], conformance: ['core-is-a-guard'], abi: ABI, features: [] },
      { id: 'core.object.is_a_integer_array_guard.v1', version: 1, receiver: 'integer|string|array', method: 'is_a?', opcodes: [], args: ['builtin_integer_class'], result: 'bool', semantic_op: 'CheckType',
        effects: { reads: ['receiver.Value.tag'], writes: [], allocs: [], ruby_raises: [], traps: [], suspend: false, control: ['NORMAL'] },
        preconditions: ['sealed builtin Integer/Object/Array lookup','argument non-escaping Integer class token','predicate feeds immediate branch'], proof: 'sealed_builtin_integer_guard', locations: ['receiver.Value.tag'],
        refinement: { tested: 'receiver.ValueId', true_edge: 'intersect(integer)', false_edge: 'subtract(integer)', lifetime: 'immediate_branch_block_local' },
        memory: 'none', error: 'none', lowering: 'call_binary_value_helper', component: 'integer.is_a', dependencies: ['value.tags'], conformance: ['core-is-a-guard'], abi: ABI, features: [] },
      { id: 'core.array.index.getidx.v1', version: 1, receiver: 'array', method: nil, opcodes: ['GETIDX'], args: ['integer'], result: 'site_resolved', semantic_op: 'ReadArray',
        effects: { reads: ['receiver.Value.tag','receiver.Array.kind@0','receiver.Array.length@32','receiver.Array.slot[index]'], writes: [], allocs: [], ruby_raises: [], traps: ['KindMismatch','TypeMismatch'], suspend: false, control: ['NORMAL'] },
        preconditions: ['RITE GETIDX does not dispatch Array#[]','saved Array exact object','literal in-bounds index or existing bounded-loop dynamic index','dynamic result homogeneous across saved slots'], proof: 'verified_rite_opcode', locations: ['receiver.Value.tag','receiver.Array.kind@0','receiver.Array.length@32','receiver.Array.slot[index]'],
        memory: 'array-slots-v1', error: 'trap-on-kind-or-type', lowering: 'call_binary_value_helper', component: 'index.get', dependencies: ['hash.lookup_string','value.tags'], conformance: ['core-index-read'], abi: ABI, features: [] },
      { id: 'core.hash.index.getidx.v1', version: 1, receiver: 'hash', method: nil, opcodes: ['GETIDX'], args: ['string'], result: 'site_resolved', semantic_op: 'ReadHash',
        effects: { reads: ['receiver.Value.tag','receiver.Hash.kind@0','receiver.Hash.length@32','receiver.Hash.entries','key.Value.tag','key.String.kind@0','key.String.byte_length@32','key.String.bytes'], writes: [], allocs: [], ruby_raises: [], traps: ['KindMismatch','TypeMismatch'], suspend: false, control: ['NORMAL'] },
        preconditions: ['RITE GETIDX does not dispatch Hash#[]','saved Hash exact object','literal existing String key'], proof: 'verified_rite_opcode', locations: ['receiver.Value.tag','receiver.Hash.kind@0','receiver.Hash.length@32','receiver.Hash.entries','key.String.bytes'],
        memory: 'hash-entries-v1', error: 'trap-on-kind-or-type', lowering: 'call_binary_value_helper', component: 'index.get', dependencies: ['hash.lookup_string','value.tags'], conformance: ['core-index-read'], abi: ABI, features: [] },
      { id: 'core.array.index.send.v1', version: 1, receiver: 'array', method: '[]', opcodes: [], args: ['integer'], result: 'site_resolved', semantic_op: 'ReadArray',
        effects: { reads: ['receiver.Value.tag','receiver.Array.kind@0','receiver.Array.length@32','receiver.Array.slot[index]'], writes: [], allocs: [], ruby_raises: [], traps: ['KindMismatch','TypeMismatch'], suspend: false, control: ['NORMAL'] },
        preconditions: ['sealed builtin Array#[] lookup','saved Array exact object','literal in-bounds index or existing bounded-loop dynamic index','dynamic result homogeneous across saved slots'], proof: 'snapshot_fixed_builtin_location', locations: ['receiver.Value.tag','receiver.Array.kind@0','receiver.Array.length@32','receiver.Array.slot[index]'],
        memory: 'array-slots-v1', error: 'trap-on-kind-or-type', lowering: 'call_binary_value_helper', component: 'index.get', dependencies: ['hash.lookup_string','value.tags'], conformance: ['core-index-read'], abi: ABI, features: [] },
      { id: 'core.hash.index.send.v1', version: 1, receiver: 'hash', method: '[]', opcodes: [], args: ['string'], result: 'site_resolved', semantic_op: 'ReadHash',
        effects: { reads: ['receiver.Value.tag','receiver.Hash.kind@0','receiver.Hash.length@32','receiver.Hash.entries','key.Value.tag','key.String.kind@0','key.String.byte_length@32','key.String.bytes'], writes: [], allocs: [], ruby_raises: [], traps: ['KindMismatch','TypeMismatch'], suspend: false, control: ['NORMAL'] },
        preconditions: ['sealed builtin Hash#[] lookup','saved Hash exact object','literal existing String key'], proof: 'snapshot_fixed_builtin_location', locations: ['receiver.Value.tag','receiver.Hash.kind@0','receiver.Hash.length@32','receiver.Hash.entries','key.String.bytes'],
        memory: 'hash-entries-v1', error: 'trap-on-kind-or-type', lowering: 'call_binary_value_helper', component: 'index.get', dependencies: ['hash.lookup_string','value.tags'], conformance: ['core-index-read'], abi: ABI, features: [] },
      { id: 'core.array.index.setidx.v1', version: 1, receiver: 'array', method: nil, opcodes: ['SETIDX'], args: ['integer','site_same_type'], result: 'assigned_value', semantic_op: 'WriteArray',
        effects: { reads: ['receiver.Value.tag','receiver.Array.kind@0','receiver.Array.flags@4','receiver.Array.length@32','key.Value.tag','value.Value.tag'], writes: ['receiver.Array.slot[index]'], allocs: [], ruby_raises: [], traps: ['ContractViolation','KindMismatch','TypeMismatch'], suspend: false, control: ['NORMAL'] },
        preconditions: ['RITE SETIDX opcode semantics','exact saved Array','literal existing in-bounds slot','assigned value has existing site type'], proof: 'verified_rite_opcode', locations: ['receiver.Array.slot[index]'],
        memory: 'array-slots-v1', error: 'trap-on-contract', lowering: 'call_ternary_value_helper', component: 'index.write', dependencies: ['array.write','hash.write_string'], conformance: ['core-index-write'], abi: ABI, features: [] },
      { id: 'core.hash.index.setidx.v1', version: 1, receiver: 'hash', method: nil, opcodes: ['SETIDX'], args: ['string','site_same_type'], result: 'assigned_value', semantic_op: 'WriteHash',
        effects: { reads: ['receiver.Value.tag','receiver.Hash.kind@0','receiver.Hash.flags@4','receiver.Hash.length@32','receiver.Hash.entries','key.Value.tag','key.String.kind@0','key.String.byte_length@32','key.String.bytes','value.Value.tag'], writes: ['receiver.Hash.entry[key].value'], allocs: [], ruby_raises: [], traps: ['ContractViolation','KindMismatch','TypeMismatch'], suspend: false, control: ['NORMAL'] },
        preconditions: ['RITE SETIDX opcode semantics','exact saved Hash','literal existing String key','assigned value has existing site type'], proof: 'verified_rite_opcode', locations: ['receiver.Hash.entry[key].value'],
        memory: 'hash-entries-v1', error: 'trap-on-contract', lowering: 'call_ternary_value_helper', component: 'index.write', dependencies: ['array.write','hash.write_string'], conformance: ['core-index-write'], abi: ABI, features: [] },
      { id: 'core.array.index.setidx.scalar_replace.v2', version: 2, receiver: 'array', method: nil, opcodes: [], args: ['integer','scalar_integer_or_string'], result: 'assigned_value', semantic_op: 'WriteArray',
        effects: { reads: ['receiver.Value.tag','receiver.Array.kind@0','receiver.Array.flags@4','receiver.Array.length@32','key.Value.tag','value.Value.tag'], writes: ['receiver.Array.slot[index].type_and_value'], allocs: [], ruby_raises: [], traps: ['ContractViolation','KindMismatch','TypeMismatch'], suspend: false, control: ['NORMAL'] },
        preconditions: ['RITE SETIDX opcode semantics','one exact saved Array','literal existing in-bounds slot','old and assigned values are Integer or String scalars','abstract heap strong-replaces type and value; multi-target type-changing write unsupported'], proof: 'verified_rite_opcode_plus_abstract_heap_transfer', locations: ['receiver.Array.slot[index].type_and_value'],
        memory: 'array-slots-v1', error: 'trap-on-contract', lowering: 'call_ternary_value_helper', component: 'index.write', dependencies: ['array.write','hash.write_string'], conformance: ['heap-type-change'], abi: ABI, features: [] },
      { id: 'core.hash.index.setidx.scalar_replace.v2', version: 2, receiver: 'hash', method: nil, opcodes: [], args: ['string','scalar_integer_or_string'], result: 'assigned_value', semantic_op: 'WriteHash',
        effects: { reads: ['receiver.Value.tag','receiver.Hash.kind@0','receiver.Hash.flags@4','receiver.Hash.length@32','receiver.Hash.entries','key.Value.tag','key.String.kind@0','key.String.byte_length@32','key.String.bytes','value.Value.tag'], writes: ['receiver.Hash.entry[key].type_and_value'], allocs: [], ruby_raises: [], traps: ['ContractViolation','KindMismatch','TypeMismatch'], suspend: false, control: ['NORMAL'] },
        preconditions: ['RITE SETIDX opcode semantics','one exact saved Hash','literal existing String key','old and assigned values are Integer or String scalars','abstract heap strong-replaces type and value; multi-target type-changing write unsupported'], proof: 'verified_rite_opcode_plus_abstract_heap_transfer', locations: ['receiver.Hash.entry[key].type_and_value'],
        memory: 'hash-entries-v1', error: 'trap-on-contract', lowering: 'call_ternary_value_helper', component: 'index.write', dependencies: ['array.write','hash.write_string'], conformance: ['heap-type-change'], abi: ABI, features: [] },
      { id: 'core.array.index.setidx.scalar_weak_replace.v3', version: 3, receiver: 'array', method: nil, opcodes: [], args: ['integer','scalar_integer_or_string'], result: 'assigned_value', semantic_op: 'WriteArray',
        effects: { reads: ['receiver.Value.tag','receiver.Array.kind@0','receiver.Array.flags@4','receiver.Array.length@32','key.Value.tag','value.Value.tag'], writes: ['candidate.receiver.Array.slot[index].type_and_value.may'], allocs: [], ruby_raises: [], traps: ['ContractViolation','KindMismatch','TypeMismatch'], suspend: false, control: ['NORMAL'] },
        preconditions: ['RITE SETIDX opcode semantics','finite multiple saved Array candidates','literal existing in-bounds slot in every candidate','candidate old types are one homogeneous Integer or String scalar type and assigned value is the other','candidate-local weak old-or-assigned type/value/version join'], proof: 'verified_rite_opcode_plus_abstract_heap_weak_transfer', locations: ['candidate.receiver.Array.slot[index].type_and_value'],
        memory: 'array-slots-v1', error: 'trap-on-contract', lowering: 'call_ternary_value_helper', component: 'index.write', dependencies: ['array.write','hash.write_string'], conformance: ['heap-type-weak-change'], abi: ABI, features: [] },
      { id: 'core.hash.index.setidx.scalar_weak_replace.v3', version: 3, receiver: 'hash', method: nil, opcodes: [], args: ['string','scalar_integer_or_string'], result: 'assigned_value', semantic_op: 'WriteHash',
        effects: { reads: ['receiver.Value.tag','receiver.Hash.kind@0','receiver.Hash.flags@4','receiver.Hash.length@32','receiver.Hash.entries','key.Value.tag','key.String.kind@0','key.String.byte_length@32','key.String.bytes','value.Value.tag'], writes: ['candidate.receiver.Hash.entry[key].type_and_value.may'], allocs: [], ruby_raises: [], traps: ['ContractViolation','KindMismatch','TypeMismatch'], suspend: false, control: ['NORMAL'] },
        preconditions: ['RITE SETIDX opcode semantics','finite multiple saved Hash candidates','literal existing String key in every candidate','candidate old types are one homogeneous Integer or String scalar type and assigned value is the other','candidate-local weak old-or-assigned type/value/version join'], proof: 'verified_rite_opcode_plus_abstract_heap_weak_transfer', locations: ['candidate.receiver.Hash.entry[key].type_and_value'],
        memory: 'hash-entries-v1', error: 'trap-on-contract', lowering: 'call_ternary_value_helper', component: 'index.write', dependencies: ['array.write','hash.write_string'], conformance: ['heap-type-weak-change'], abi: ABI, features: [] },
      { id: 'core.array.index.write.send.v1', version: 1, receiver: 'array', method: '[]=', opcodes: [], args: ['integer','site_same_type'], result: 'assigned_value', semantic_op: 'WriteArray',
        effects: { reads: ['receiver.Value.tag','receiver.Array.kind@0','receiver.Array.flags@4','receiver.Array.length@32','key.Value.tag','value.Value.tag'], writes: ['receiver.Array.slot[index]'], allocs: [], ruby_raises: [], traps: ['ContractViolation','KindMismatch','TypeMismatch'], suspend: false, control: ['NORMAL'] },
        preconditions: ['sealed builtin Array#[]= lookup','exact saved Array','literal existing in-bounds slot','assigned value has existing site type'], proof: 'snapshot_fixed_builtin_location', locations: ['receiver.Array.slot[index]'],
        memory: 'array-slots-v1', error: 'trap-on-contract', lowering: 'call_ternary_value_helper', component: 'index.write', dependencies: ['array.write','hash.write_string'], conformance: ['core-index-write'], abi: ABI, features: [] },
      { id: 'core.hash.index.write.send.v1', version: 1, receiver: 'hash', method: '[]=', opcodes: [], args: ['string','site_same_type'], result: 'assigned_value', semantic_op: 'WriteHash',
        effects: { reads: ['receiver.Value.tag','receiver.Hash.kind@0','receiver.Hash.flags@4','receiver.Hash.length@32','receiver.Hash.entries','key.Value.tag','key.String.kind@0','key.String.byte_length@32','key.String.bytes','value.Value.tag'], writes: ['receiver.Hash.entry[key].value'], allocs: [], ruby_raises: [], traps: ['ContractViolation','KindMismatch','TypeMismatch'], suspend: false, control: ['NORMAL'] },
        preconditions: ['sealed builtin Hash#[]= lookup','exact saved Hash','literal existing String key','assigned value has existing site type'], proof: 'snapshot_fixed_builtin_location', locations: ['receiver.Hash.entry[key].value'],
        memory: 'hash-entries-v1', error: 'trap-on-contract', lowering: 'call_ternary_value_helper', component: 'index.write', dependencies: ['array.write','hash.write_string'], conformance: ['core-index-write'], abi: ABI, features: [] },
      { id: 'core.string.split.v1', version: 1, receiver: 'string', method: 'split', opcodes: [], args: ['string'], result: 'string_array', semantic_op: 'SplitLiteralString',
        effects: COMPONENT_DETAILS['string.split'][2], preconditions: ['sealed String#split','literal nonempty non-space String separator','UTF-8 profile'], proof: 'sealed_builtin', locations: ['receiver.String.bytes','argument.String.bytes'],
        memory: 'array-slots-v1', error: 'trap-on-contract', lowering: 'call_binary_value_helper', component: 'string.split', dependencies: ['string.split_limit'], conformance: ['literal-string-split-v45'], abi: ABI, features: [] },
      { id: 'core.string.split_limit.v1', version: 1, receiver: 'string', method: 'split', opcodes: [], args: ['string','integer'], result: 'string_array', semantic_op: 'SplitLiteralString',
        effects: COMPONENT_DETAILS['string.split_limit'][2], preconditions: ['sealed String#split','literal nonempty non-space String separator','UTF-8 profile'], proof: 'sealed_builtin', locations: ['receiver.String.bytes','argument.String.bytes'],
        memory: 'array-slots-v1', error: 'trap-on-contract', lowering: 'call_ternary_value_helper', component: 'string.split_limit', dependencies: ['string.web_slice','bytes.equal','array.new','array.write'], conformance: ['literal-string-split-v45'], abi: ABI, features: [] },
      { id: 'core.split_array.join.v1', version: 1, receiver: 'string_array', method: 'join', opcodes: [], args: ['string'], result: 'string', semantic_op: 'ReadSplitArray',
        effects: COMPONENT_DETAILS['array.join'][2], preconditions: ['immutable split result String elements','sealed Array method lookup'], proof: 'sealed_split_array', locations: ['receiver.Array.slots'],
        memory: 'array-slots-v1', error: 'trap-on-contract', lowering: 'call_binary_value_helper', component: 'array.join', dependencies: BASE_REGISTRY['array.join'][:requires], conformance: ['literal-string-split-v45'], abi: ABI, features: [] },
      { id: 'core.split_array.length.v1', version: 1, receiver: 'string_array', method: 'length', opcodes: [], args: [], result: 'integer', semantic_op: 'ReadSplitArray',
        effects: {reads:['receiver.Array.slots'],writes:[],allocs:[],ruby_raises:[],traps:['KindMismatch'],suspend:false,control:['NORMAL']}, preconditions: ['immutable split result String elements','sealed Array method lookup'], proof: 'sealed_split_array', locations: ['receiver.Array.slots'],
        memory: 'array-slots-v1', error: 'trap-on-contract', lowering: 'call_binary_value_helper', component: 'array.length', dependencies: BASE_REGISTRY['array.length'][:requires], conformance: ['literal-string-split-v45'], abi: ABI, features: [] },
      { id: 'core.split_array.size.v1', version: 1, receiver: 'string_array', method: 'size', opcodes: [], args: [], result: 'integer', semantic_op: 'ReadSplitArray',
        effects: {reads:['receiver.Array.slots'],writes:[],allocs:[],ruby_raises:[],traps:['KindMismatch'],suspend:false,control:['NORMAL']}, preconditions: ['immutable split result String elements','sealed Array method lookup'], proof: 'sealed_split_array', locations: ['receiver.Array.slots'],
        memory: 'array-slots-v1', error: 'trap-on-contract', lowering: 'call_binary_value_helper', component: 'array.length', dependencies: BASE_REGISTRY['array.length'][:requires], conformance: ['literal-string-split-v45'], abi: ABI, features: [] },
      { id: 'core.split_array.[].v1', version: 1, receiver: 'string_array', method: '[]', opcodes: [], args: ['integer'], result: 'string|nil', semantic_op: 'ReadSplitArray',
        effects: {reads:['receiver.Array.slots'],writes:[],allocs:[],ruby_raises:[],traps:['KindMismatch'],suspend:false,control:['NORMAL']}, preconditions: ['immutable split result String elements','sealed Array method lookup'], proof: 'sealed_split_array', locations: ['receiver.Array.slots'],
        memory: 'array-slots-v1', error: 'trap-on-contract', lowering: 'call_binary_value_helper', component: 'array.split_index', dependencies: BASE_REGISTRY['array.split_index'][:requires], conformance: ['literal-string-split-v45'], abi: ABI, features: [] },
      { id: 'core.object.nil.v1', version: 1, receiver: 'nil|bool|integer|symbol|string|array|hash|string_array', method: 'nil?', opcodes: [], args: [], result: 'bool', semantic_op: 'CheckNil',
        effects: COMPONENT_DETAILS['object.nil'][2], preconditions: ['sealed scalar/collection nil? lookup'], proof: 'sealed_nil_predicate', locations: ['receiver.Value.tag'],
        memory: 'none', error: 'none', lowering: 'call_binary_value_helper', component: 'object.nil', dependencies: ['value.tags'], conformance: ['rack-nullable-v45'], abi: ABI, features: [] },
      { id: 'core.array.join.v1', version: 1, receiver: 'array', method: 'join', opcodes: [], args: ['string'], result: 'string', semantic_op: 'JoinStringArray',
        effects: COMPONENT_DETAILS['array.join'][2], preconditions: ['sealed Array#join','complete current String/Integer/nil element facts; sealed Integer#to_s','explicit String separator'], proof: 'sealed_builtin', locations: ['receiver.Array.slots','argument.String.bytes'],
        memory: 'array-slots-v1', error: 'trap-on-contract', lowering: 'call_binary_value_helper', component: 'array.join', dependencies: ['string.web_data','index.get','heap.header32'], conformance: ['string-array-join-v45'], abi: ABI, features: [] },
      { id: 'core.array.length.v1', version: 1, receiver: 'array', method: 'length', opcodes: [], args: [], result: 'integer',
        semantic_op: 'ArrayLength', effects: { reads: ['receiver.Value.tag','receiver.Array.kind@0','receiver.Array.length@32'], writes: [], allocs: [], ruby_raises: [], traps: ['KindMismatch'], suspend: false, control: ['NORMAL'] },
        preconditions: ['receiver validated Array'], proof: 'snapshot_exact_builtin', locations: ['receiver.Value.tag','receiver.Array.kind@0','receiver.Array.length@32'],
        memory: 'array-slots-v1', error: 'trap-on-kind-mismatch', lowering: 'call_binary_value_helper', component: 'array.length',
        dependencies: ['value.tags'], conformance: ['collections'], abi: ABI, features: [] },
      { id: 'core.string.bytesize.v1', version: 1, receiver: 'string', method: 'bytesize', opcodes: [], args: [], result: 'integer',
        semantic_op: 'StringBytesize', effects: { reads: ['receiver.Value.tag','receiver.String.kind@0','receiver.String.byte_length@32'], writes: [], allocs: [], ruby_raises: [], traps: ['KindMismatch'], suspend: false, control: ['NORMAL'] },
        preconditions: ['sealed builtin String lookup', 'receiver String header validated'], proof: 'sealed_builtin', locations: ['receiver.Value.tag','receiver.String.kind@0','receiver.String.byte_length@32'],
        memory: 'string-bytes-v1', error: 'trap-on-kind-mismatch', lowering: 'call_binary_value_helper', component: 'string.bytesize',
        dependencies: ['value.tags'], conformance: ['core-bytesize'], abi: ABI, features: [] },
      { id: 'core.string.length.v1', version: 1, receiver: 'string', method: 'length', opcodes: [], args: [], result: 'integer',
        semantic_op: 'StringLength', effects: COMPONENT_DETAILS['string.length'][2],
        preconditions: ['sealed builtin String lookup', 'receiver String header validated'], proof: 'sealed_builtin', locations: COMPONENT_DETAILS['string.length'][2][:reads],
        memory: 'string-bytes-v1', error: 'trap-on-kind-mismatch', lowering: 'call_binary_value_helper', component: 'string.length',
        dependencies: ['string.bytesize'], conformance: ['core-string-length'], abi: ABI, features: [] },
      { id: 'core.string.concat.plus.v1', version: 1, receiver: 'string', method: '+', opcodes: ['ADD'], args: ['string'], result: 'string', semantic_op: 'StringConcat',
        effects: COMPONENT_DETAILS['string.concat'][2], preconditions: ['sealed builtin String#+ lookup','both operands String'], proof: 'sealed_builtin', locations: COMPONENT_DETAILS['string.concat'][2][:reads] + COMPONENT_DETAILS['string.concat'][2][:writes],
        memory: 'string-bytes-v1', error: 'trap-on-oom-overflow-or-kind', lowering: 'call_binary_value_helper', component: 'string.concat', dependencies: ['heap.header32'], conformance: ['core-string-ops'], abi: ABI, features: [] },
      { id: 'core.string.concat.strcat.v1', version: 1, receiver: 'string', method: nil, opcodes: ['STRCAT'], args: ['string'], result: 'string', semantic_op: 'StringInterpolateConcat',
        effects: COMPONENT_DETAILS['string.concat'][2], preconditions: ['RITE STRCAT operands proven String'], proof: 'verified_rite_opcode', locations: COMPONENT_DETAILS['string.concat'][2][:reads] + COMPONENT_DETAILS['string.concat'][2][:writes],
        memory: 'string-bytes-v1', error: 'trap-on-oom-overflow-or-kind', lowering: 'call_binary_value_helper', component: 'string.concat', dependencies: ['heap.header32'], conformance: ['core-string-ops'], abi: ABI, features: [] },
      { id: 'core.string.equal.v1', version: 1, receiver: 'string', method: '==', opcodes: ['EQ'], args: ['string'], result: 'bool', semantic_op: 'CompareString',
        effects: COMPONENT_DETAILS['string.equal'][2], preconditions: ['sealed builtin String#== lookup','both operands String'], proof: 'sealed_builtin', locations: COMPONENT_DETAILS['string.equal'][2][:reads],
        memory: 'string-bytes-v1', error: 'none', lowering: 'call_binary_value_helper', component: 'string.equal', dependencies: ['bytes.equal'], conformance: ['core-string-ops'], abi: ABI, features: [] },
      { id: 'core.string_nil.equal.v1', version: 1, receiver: 'nil|string', method: '==', opcodes: ['EQ'], args: ['string'], result: 'bool', semantic_op: 'CompareString',
        effects: COMPONENT_DETAILS['string.equal'][2], preconditions: ['sealed builtin String/NilClass#== lookup','String or nil receiver and String right operand'], proof: 'sealed_string_nil_equality', locations: COMPONENT_DETAILS['string.equal'][2][:reads],
        memory: 'string-bytes-v1', error: 'none', lowering: 'call_binary_value_helper', component: 'string.equal', dependencies: ['bytes.equal'], conformance: ['core-string-ops'], abi: ABI, features: [] }
    ].then do |contracts|
      # RITE SEND encodes 0..14 direct arguments; 15 is the splat marker.
      variants=%w[start_with? end_with?].flat_map do |method|
        base=contracts.find{|entry|entry[:receiver]=='string' && entry[:method]==method}
        (0..14).reject{|argc|argc==1}.map do |argc|
          base.merge(id:base[:id].sub('.v1',".arity#{argc}.v1"),args:Array.new(argc,'string'),lowering:'call_string_predicate_list')
        end
      end
      contracts+variants
    end.freeze

    HOST_BOUNDARY = %w[value.tags heap.alloc string.copy array.new hash.new].freeze

    def self.validate!(registry: REGISTRY, contracts: CORE_CONTRACTS, abi: ABI, features: FEATURES)
      provided = {}
      registry.each do |id, component|
        %i[requires provides imports features abi memory error effects conformance].each { |key| raise Unsupported, "component #{id} missing #{key}" unless component.key?(key) }
        missing_component_effects = EFFECT_KEYS - component[:effects].keys
        raise Unsupported, "component #{id} missing effects #{missing_component_effects.join(',')}" unless missing_component_effects.empty?
        raise Unsupported, "component #{id} ABI #{component[:abi]} != #{abi}" unless component[:abi] == abi
        raise Unsupported, "component #{id} unsupported feature" unless (component[:features] - (features + ['jspi'])).empty?
        raise Unsupported, "component #{id} missing import contract" unless (component[:imports] - ['tiny_host.call']).empty?
        component[:provides].each do |symbol|
          raise Unsupported, "duplicate provide #{symbol}: #{provided[symbol]},#{id}" if provided.key?(symbol)
          provided[symbol] = id
        end
        component[:requires].each { |dep| raise Unsupported, "component #{id} missing dependency #{dep}" unless registry.key?(dep) }
      end
      visiting = Set.new; done = Set.new
      visit = lambda do |id|
        raise Unsupported, "component dependency cycle at #{id}" if visiting.include?(id)
        return if done.include?(id)
        visiting << id; registry.fetch(id)[:requires].each { |dep| visit.call(dep) }; visiting.delete(id); done << id
      end
      registry.each_key { |id| visit.call(id) }
      ids = Set.new
      contracts.each do |contract|
        missing = CONTRACT_KEYS - contract.keys
        raise Unsupported, "core contract #{contract[:id] || '<unknown>'} missing #{missing.join(',')}" unless missing.empty?
        missing_effects = EFFECT_KEYS - contract[:effects].keys
        raise Unsupported, "core contract #{contract[:id]} missing effects #{missing_effects.join(',')}" unless missing_effects.empty?
        raise Unsupported, "duplicate core contract #{contract[:id]}" unless ids.add?(contract[:id])
        raise Unsupported, "core contract #{contract[:id]} ABI #{contract[:abi]} != #{abi}" unless contract[:abi] == abi
        raise Unsupported, "core contract #{contract[:id]} missing component #{contract[:component]}" unless registry.key?(contract[:component])
        unless (contract[:dependencies] - registry.fetch(contract[:component])[:requires]).empty?
          raise Unsupported, "core contract #{contract[:id]} dependency mismatch"
        end
        raise Unsupported, "core contract #{contract[:id]} unsupported feature" unless (contract[:features] - features).empty?
        raise Unsupported, "core contract #{contract[:id]} unsupported lowering #{contract[:lowering]}" unless %w[call_binary_value_helper call_binary_value_helper_with_raise call_ternary_value_helper call_string_predicate_list].include?(contract[:lowering])
        raise Unsupported, "core contract #{contract[:id]} unsupported proof #{contract[:proof]}" unless %w[snapshot_exact_builtin snapshot_fixed_builtin_location sealed_builtin sealed_builtin_integer_guard sealed_integer_nil_equality sealed_string_nil_equality sealed_singleton_equality sealed_nil_predicate sealed_split_array rite_numeric_opcode verified_rite_opcode verified_rite_opcode_plus_abstract_heap_transfer verified_rite_opcode_plus_abstract_heap_weak_transfer].include?(contract[:proof])
        division=contract[:component]=='integer.divide' && contract[:effects][:ruby_raises]==['ZeroDivisionError'] && contract[:effects][:control]==['NORMAL','RAISE']
        unsupported_effect = !division && (!contract[:effects][:ruby_raises].empty? || contract[:effects][:suspend] || contract[:effects][:control] != ['NORMAL'])
        raise Unsupported, "core contract #{contract[:id]} unsupported effect capability" if unsupported_effect
      end
      OUTCOME_CONTRACTS.each do |component, contract|
        validate_outcome_contract!(component,contract,registry:registry,abi:abi)
      end
      true
    end

    def self.resolve_core(receiver_kind, method, argc)
      receiver = receiver_kind.to_s.split('|').map do |kind|
        kind.start_with?('saved_array_') ? 'array' : (kind.start_with?('saved_hash_') ? 'hash' : kind)
      end.uniq.join('|')
      CORE_CONTRACTS.find do |contract|
        accepted = contract[:receiver].split('|')
        actual = receiver.split('|')
        (actual - accepted).empty? && contract[:method] == method && contract[:args].length == argc
      end
    end

    def self.resolve_core_opcode(receiver_kind, opcode)
      receiver = if receiver_kind.to_s.start_with?('saved_array_') then 'array'
                 elsif receiver_kind.to_s.start_with?('saved_hash_') then 'hash'
                 else receiver_kind.to_s end
      contract=CORE_CONTRACTS.find { |entry| entry[:receiver] == receiver && entry[:opcodes].include?(opcode) }
      contract=CORE_CONTRACTS.find{|entry|entry[:id]=='core.singleton.equal.v1'} if opcode=='EQ' && !receiver.empty? && (receiver.split('|')-%w[bool nil]).empty?
      # RITE numerical opcodes bypass Integer method lookup. SEND contracts do not.
      if contract && receiver=='integer' && %w[ADD ADDI ADDILV SUB SUBI SUBILV MUL DIV EQ LT LE GT GE].include?(opcode)
        contract.merge(id:contract[:id].sub('.v1','.opcode.v1'),proof:'rite_numeric_opcode',
          preconditions:['input RITE numeric opcode','both operands signed int61 immediate Values'])
      else
        contract
      end
    end

    def self.resolve_core_scalar_write(receiver_kind, opcode, old_type, assigned_type, candidate_count:)
      return resolve_core_opcode(receiver_kind,opcode) if old_type.to_sym==assigned_type.to_sym
      return nil unless opcode=='SETIDX' && [old_type.to_sym,assigned_type.to_sym].all?{|type|%i[integer string].include?(type)}
      receiver = receiver_kind.to_s.start_with?('saved_array_') ? 'array' : (receiver_kind.to_s.start_with?('saved_hash_') ? 'hash' : receiver_kind.to_s)
      proof=candidate_count>1 ? 'verified_rite_opcode_plus_abstract_heap_weak_transfer':'verified_rite_opcode_plus_abstract_heap_transfer'
      CORE_CONTRACTS.find do |contract|
        contract[:receiver]==receiver && contract[:proof]==proof &&
          contract[:args].last=='scalar_integer_or_string'
      end
    end

    def self.contract_manifest(contract)
      local = contract[:effects]
      effective = merge_effects([local, effective_component_effects(contract[:component])])
      contract.transform_keys(&:to_s).merge('effects' => local.transform_keys(&:to_s),
        'effect_scope' => 'local lowering plus dependency closure',
        'effective_effects' => effective.transform_keys(&:to_s))
    end

    def self.merge_effects(items)
      { reads: items.flat_map { |e| e[:reads] }.uniq.sort,
        writes: items.flat_map { |e| e[:writes] }.uniq.sort,
        allocs: items.flat_map { |e| e[:allocs] }.uniq.sort,
        ruby_raises: items.flat_map { |e| e[:ruby_raises] }.uniq.sort,
        traps: items.flat_map { |e| e[:traps] }.uniq.sort,
        suspend: items.any? { |e| e[:suspend] },
        control: items.flat_map { |e| e[:control] }.uniq.sort }
    end

    def self.effective_component_effects(id, seen = Set.new)
      raise Unsupported, "component effect cycle at #{id}" if seen.include?(id)
      component = REGISTRY.fetch(id)
      nested = component[:requires].map { |dep| effective_component_effects(dep, seen | [id]) }
      merge_effects([component[:effects], *nested])
    end

    def self.closure(roots)
      validate!
      selected = Set.new
      pending = roots.dup
      until pending.empty?
        id = pending.pop
        next if selected.include?(id)
        component = REGISTRY[id] or raise Unsupported, "unknown component #{id}"
        selected << id
        pending.concat(component.fetch(:requires))
      end
      selected.to_a.sort
    end

    def self.manifest(selected)
      selected.map do |id|
        c = REGISTRY.fetch(id)
        { 'id' => id, 'version' => VERSION, 'provides' => c.fetch(:provides),
          'requires' => c.fetch(:requires), 'imports' => c.fetch(:imports), 'features' => c.fetch(:features),
          'abi' => c.fetch(:abi), 'memory' => c.fetch(:memory), 'error' => c.fetch(:error),
          'effect_scope' => 'local plus dependency closure',
          'local_effects' => c.fetch(:effects).transform_keys(&:to_s),
          'effective_effects' => effective_component_effects(id).transform_keys(&:to_s),
          'conformance' => c.fetch(:conformance) }
      end
    end
  end
end
