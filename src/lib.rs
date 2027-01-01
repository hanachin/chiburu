mod binary_codecs;
mod binary_literals;
pub mod builtins;
mod constant_float;
mod conversions;
mod core_bytes;
mod core_calls;
mod saved_argument;
mod native_blocks;
mod native_cfg;
mod activation_cycles;
mod native_ambient;
mod native_arguments;
mod native_results;
mod native_return_abi;
mod fresh_result;
mod recursive_methods;
mod exception_union;
mod exception_phi;
mod class_union;
mod identity_use;
mod native_transfers;
mod middleware_reads;
mod request_resources;
mod request_environment;
pub mod flow;
mod call_operands;
mod guarded_store;
mod call_prefix;
mod method_reanalysis;
mod method_resume;
mod source_leaf;
mod hash_delegate_prefix;
mod runtime_classes;
pub mod state;
pub mod value;
pub mod load_hints;
pub mod world;

pub mod admission;
pub mod application;
pub mod returning_boundary;
pub mod returning_host;
pub mod time_vm_format;
pub mod dynamic;
mod object_copy;
mod hash_api;
mod hash_index;
mod hash_defaults;
mod hash_keys;
mod hash_constructor;
mod hash_selection;
pub mod expr;
pub mod ids;
pub mod input;
pub mod machine;
pub mod opcode;
pub mod plan;
mod pattern_matching;
pub mod reuse;
pub mod sealed_code;
mod sealed_evidence;
mod sealed_body;
mod fact_keys;
pub mod review_plan;
pub mod symbolic;
mod source_while;
pub mod wasm;
mod wasm_commands;
pub mod wasm_compact;

pub mod boundary;

pub mod host;
pub mod row_map;
mod host_delegation;

mod host_patterns;
mod json_host;
mod function_locals;
mod wasm_temporaries;
mod wasm_prune;
mod cfg_results;
mod analysis_limits;
mod convergence;
mod analysis_details;
mod join_diagnostics;
mod wasm_host;
mod host_frames;
mod js_string;
mod wit_output;
mod wit_values;
mod wit_value_lower;
mod residual_contract;
pub mod uri_host;

mod capture;
mod exceptions;
mod shared_exceptions;
mod concrete_exception_phi;
mod method_value;
mod numeric;

mod saved;
mod saved_instance;
mod opaque_identity;

mod queries;

mod reflection;
mod register_spans;

mod input_lengths;
mod native_error_messages;
mod stdio_host;
mod rack_error_close;
mod rack_response;
mod response_values;
mod rack_input;
mod rack_multipart;
mod rack_query;
mod runtime_hashes;

mod array_contents;
mod array_edits;
mod array_slices;
mod array_symbol;
mod arrays;
mod host_each;
mod hash_iteration;
mod hash_promotion;
mod native_postconditions;
mod binding_postconditions;
mod hash_iteration_effects;

mod assignment_prefix;
mod empty_iteration;
mod read_predicates;
mod guarded_call;
mod string_case;
mod string_composition;
mod string_edits;
mod string_encoding;
mod string_facts;
mod heap_strings;
mod heap_regions;
mod scalar_objects;
mod literal_borrows;
mod string_identity;
mod string_mutability;
mod string_padding;
mod string_repeat;
mod string_replace;
mod string_transforms;
mod extension_adapters;
mod string_substitution;
mod string_units;
mod string_lines;
mod string_web;
mod structured_lower;

mod regexp;
mod ranges;
mod float_text;
mod argument_writes;
mod array_facts;
mod array_core;
mod array_sets;
mod introspection;
mod iteration;
mod struct_values;
mod collection_text;
mod loop_backref;

mod text_loop;
mod environment_instances;
mod current_fiber;
mod source_literal_identity;
mod regexp_finite;
mod regexp_finite_trie;
mod regexp_metadata;

mod regexp_absence;
mod regexp_ascii;
mod regexp_syntax;
mod regexp_binary_atoms;
mod regexp_binary_dfa;
mod regexp_binary_dotstar;
mod regexp_byte_masks;
mod regexp_prefix_capture;
mod regexp_lookahead;
mod compact_substitution;
mod bulk_substitution;
mod ivar_decimal;
mod regexp_byte_exclusion;
mod regexp_constant;
mod regexp_cursor_pattern;
mod regexp_constant_host;
mod regexp_capture_bytes;
mod regexp_index;

mod regexp_split;

mod string_ascii;
mod string_scanner;

mod analysis_profile;
mod analysis_refusal;
pub mod analysis_log;

mod ascii_outputs;
mod branch_facts;
mod branch_census;
mod observed_shapes;
mod lower_presence;
mod predicate_values;

mod constant_names;

mod byte_format;
mod decimal_format;

mod integer_limits;
mod ivar_getter;

mod finite_array_index;
mod finite_tables;
mod frame_liveness;

mod local_join;
mod pure_summaries;
mod memo_summaries;
mod residual;
mod return_join;
mod value_join;
mod return_region;

mod byte_comparisons;

mod continuation_boundary;
mod method_definitions;
mod ivar_reflection;
mod class_copy;
mod class_objects;
mod namespaces;
mod request_globals;
mod proc_support;
mod boolean_operators;
mod handler_flow;
mod join_partition;
mod control_context;

mod cfg_cleanup;
mod cfg_partition;
mod cfg_sharing;
mod cfg_regions;
mod cfg_structure;
mod scalar_emission;
mod residual_cfg;
mod ir_headers;

mod time_clock;
mod process_clock;
mod ordinal_format;
pub mod timestamp_host;
mod timestamp_lower;

mod backtrace_values;
mod frame_files;
mod generated_code;
mod staged_call;
mod collection_equality;
mod collection_hash;
mod collection_ports;
mod collection_fetch;

mod string_join;

mod data_values;
mod decimal_integer;
mod hex_substitution;


mod block_reuse;
mod branch_reuse;
mod source_followups;
mod source_pairs;
mod immutable_references;
mod reference_scan;
mod structural_keys;
mod character_bounds;
mod character_strings;
mod byte_boundaries;
mod hash_read_facts;
mod effect_properties;
mod continuation_demand;
mod effect_join;
mod instance_projection;
mod projection_reads;
mod native_admission;
pub mod native_byte_facts;
mod native_specialization;
mod block_flow;
mod predicate_type_phi;
