//! Compile the analyzed graph to native Wasm control flow and scalar functions.
use crate::{
    application::Application,
    cfg_results::{self, Results as ControlResults},
    expr::{self, Encoding, Expr, Expressions, Iteration, PureOp, Types},
    ids::{ExprId, NodeId},
    plan::{ArrayEach, EachNode, Node},
    value::Value,
};
use num_traits::ToPrimitive;
use crate::wasm_commands::{Builder, Code};
use crate::wasm_temporaries::placement::{Pending, Plan};
use std::{borrow::Cow, collections::{BTreeMap, BTreeSet, HashMap, HashSet}};
type R<T> = Result<T, String>;
// These are the canonical US-ASCII strings returned by the scalar runtime.
const EMPTY_STRING_ADDRESS: usize = 40;
const TRUE_STRING_ADDRESS: usize = 48;
const FALSE_STRING_ADDRESS: usize = 64;

fn split_byte(separator: &Value, delimiter: u8) -> Option<u8> {
    if let (Value::Bytes(bytes), 0) = (separator, delimiter) {
        if let [byte] = bytes.as_slice() {
            if byte.is_ascii() && *byte != b' ' { return Some(*byte); }
        }
    }
    None
}

include!("recursive_wasm.rs");
pub struct Output {
    pub release_plan: crate::wasm_compact::ReleasePlan,
    pub wasm: Vec<u8>,
    pub live_expressions: usize,
    pub literal_bytes: usize,
    pub host_imports: Vec<(String, String)>,
    pub static_regexp_patterns: crate::host_patterns::Inventory,
    pub emission_optimization: serde_json::Value,
    pub function_locals: crate::function_locals::Report,
    pub emitted_control_nodes: usize,
    pub control_layout: crate::cfg_sharing::Report,
    pub structured_control: crate::cfg_structure::Report,
    pub wit_outputs: crate::wit_output::Report,
    pub host_frames: crate::host_frames::Report,
    pub lower_presence: crate::lower_presence::Report,
}

/// Allocate one name arena per lowering. Dropping the analyzed application
/// before assembly is safe because the module only borrows from this arena.
#[derive(Default)]
pub struct Symbols(bumpalo::Bump);

mod edit;
pub use edit::EditSession;

/// The generated module is independent of the symbolic analysis arena.
pub struct LoweredModule<'a> {
    revision: Option<edit::Revision<'a>>,
    placement: Plan<'a>,
    details: bool,
    projected_header_loads: usize,
    emission_facts: serde_json::Map<String, serde_json::Value>,
    live_expressions: usize,
    literal_bytes: usize,
    host_imports: Vec<(String, String)>,
    static_regexp_patterns: crate::host_patterns::Inventory,
    emitted_control_nodes: usize,
    control_layout: crate::cfg_sharing::Report,
    structured_control: crate::cfg_structure::Report,
    wit_outputs: crate::wit_output::Report,
    host_frames: crate::host_frames::Report,
    lower_presence: crate::lower_presence::Report,
}

struct Transfers<'a> {
    source: usize,
    shared: &'a crate::cfg_sharing::Layout,
    structured: &'a crate::cfg_structure::Layout,
    results: &'a [ControlResults],
    region_reads: Option<&'a HashSet<u32>>,
}

#[chiburu_wasm_templates::lower]
impl Transfers<'_> {
    fn tail(&self, target: NodeId) -> Code {
        self.structured.transfer(self.source, self.shared.target(target), true)
    }

    fn exit(&self, target: NodeId) -> Code {
        self.structured.transfer(self.source, self.shared.target(target), false)
    }

    fn result(&self) -> ControlResults { self.results[self.source] }

    fn failure(&self) -> Code { format!("(i32.const 1){}", self.result().padding()) }
}

mod field_storage;
mod instance_storage;
mod frozen_literals;
mod js_text;
mod array_tuples;
mod text_loop;
mod index_fold;
mod scan;
mod request_index;
use frozen_literals::FrozenLiterals;

pub(crate) struct Emitter<'a> {
    pending: Vec<(Pending, Code)>,
    pub(crate) app: &'a Application,
    presence: crate::lower_presence::Facts,
    presence_report: crate::lower_presence::Report,
    native_cfg: crate::native_cfg::Report,
    native_specializations: crate::native_specialization::Specializations,
    direct_hash_pairs: bool,
    literal_hash_reads: bool,
    native_status_sets: HashMap<Vec<u32>, usize>,
    native_status_maps: HashMap<(u32, Vec<(u32, u32)>), usize>,
    native_return_abi: crate::native_return_abi::NativeReturnAbi,
    native_value_only_calls: BTreeSet<u32>,
    region_reads: HashSet<u32>,
    control_results: cfg_results::Report,
    direct_values: usize,
    scalar_plan: crate::scalar_emission::Plan,
    literal_borrows: crate::literal_borrows::Borrows,
    borrowed_literal_sites: usize,
    literal_observations: Option<Vec<bool>>,
    direct_scalars: usize,
    direct_integers: usize,
    direct_conditions: usize,
    data: Vec<u8>,
    saved_arrays: BTreeMap<u64, u32>,
    saved_hashes: BTreeMap<crate::expr::HashPartition, u32>,
    constants: HashMap<Value, u32>,
    frozen_literals: FrozenLiterals,
    request_index: Option<request_index::Index>,
    computed_fields: bool,
    input_fields: HashMap<(std::rc::Rc<Vec<u8>>, Encoding), usize>,
    frame_files: Option<crate::frame_files::Files>,
    live: BTreeSet<u32>,
    scan_demands: BTreeMap<u32, scan::Demand>,
    needs_finite_string_lookup: bool,
    finite_lookup_tables: Vec<u8>,
    finite_lookup_offsets: HashMap<Vec<u8>, usize>,
    needs_finite_match_trie: bool,
    pub(crate) imports: BTreeMap<(String, String), usize>,
    host_functions: Code,
    pub(crate) regexp_inventory: crate::host_patterns::Inventory,
    handler_slots: BTreeSet<u32>,
    exception_cause_runtime: bool,
    scanner_runtime: bool,
    scanner_spans: bool,
    string_freeze_runtime: bool,
    string_replace_runtime: bool,
    observes_string_identity: bool,
    structured_heap_runtime: bool,
    scalar_header_loads: usize,
    pub(crate) wit_outputs: crate::wit_output::Outputs,
    js_text: js_text::Text,
    edit_predicates: BTreeSet<u32>,
    pub(crate) js_target: bool,
    pub(crate) js_strings: bool,
    pub(crate) host_frames: crate::host_frames::Frames,
    pub(crate) host_decoders: HashMap<(crate::host::Scalar, Vec<u32>), u32>,
    pub(crate) wit_encoders: crate::wit_value_lower::Encoders,
    parameters: Vec<Vec<u32>>,
    pub(crate) active_parameters: BTreeSet<u32>,
    pub(crate) needs_arrays: bool,
    array_store_eight: bool,
    needs_split_views: bool,
    binding_runtime: bool,
    storage: field_storage::Storage,
    instances: instance_storage::Instances,
    needs_array_prefix: bool,
    needs_array_edits: bool,
    needs_array_slices: bool,
    needs_array_transforms: bool,
    needs_array_equality: bool,
    pub(crate) needs_uri_decoder: bool,
    pub(crate) host_contract: bool,
    pub(crate) needs_runtime_hashes: bool,
    pub(crate) needs_json_values: bool,
    pub(crate) needs_symbolized_json: bool,
    needs_symbol_text: bool,
    needs_hash_edits: bool,
    needs_hash_api: bool,
    needs_hash_merge: bool,
    needs_table_substitution: bool,
    needs_byte_substitution: bool,
    pub(crate) needs_js_decode: bool,
    needs_js_byte_substitution: bool,
    pub(crate) needs_bulk_substitution: bool,
    needs_compact_substitution: bool,
    needs_hex_substitution: bool,
    text_loops: HashMap<(std::rc::Rc<crate::text_loop::Program>, bool), usize>,
    needs_ascii_string_ops: bool,
    needs_request_body: bool,
    unicode_case_modes: [bool; 2],
    needs_string_successor: bool,
    needs_backtraces: bool,
    needs_backtrace_join: bool,
    needs_string_dump: bool,
    needs_string_inspect: bool,
    needs_collection_inspect: bool,
    needs_string_units: bool,
    needs_string_web: bool,
    needs_base64_codec: bool,
    needs_binary_integer_codec: bool,
    needs_pack_unicode: bool,
    needs_hash_format: bool,
    needs_hash_compare: bool,
    needs_string_split: bool,
    needs_string_lines: bool,
    needs_string_unit_array: bool,
    needs_sha256: bool,
    needs_ascii_case_variants: bool,
    needs_string_boundaries: bool,
    needs_utf8_length: bool,
    needs_string_repeat: bool,
    needs_non_ascii_octet: bool,
    needs_string_padding: bool,
    needs_byte_comparison: bool,
    needs_string_search: bool,
    needs_string_hash: bool,
    needs_collection_integer_hash: bool,
    collection_array_hash_domains: BTreeSet<u16>,
    needs_string_edits: bool,
    needs_integer_limits: bool,
    needs_strict_integer: bool,
    needs_checked_join: bool,
    needs_concat_encoding: bool,
    needs_string_encoding_error: bool,
    needs_time: bool,
    needs_byte_masks: bool,
    needs_prefix_capture: bool,
    needs_affix_capture: bool,
    needs_lookahead: bool,
    needs_binary_dfa: bool,
    needs_text_dfa: bool,
    needs_first_substitution: bool,
}
#[chiburu_wasm_templates::lower]
impl<'a> Emitter<'a> {
    pub(crate) fn expressions(&self) -> std::cell::Ref<'_, crate::expr::Expressions> {
        self.app.plan.expressions.borrow()
    }


    fn new(app: &'a Application, proven_borrows: Option<crate::literal_borrows::Borrows>) -> Self {
        let mut data = vec![0; 80];
        data[8..12].copy_from_slice(&2u32.to_le_bytes());
        data[24..28].copy_from_slice(&2u32.to_le_bytes());
        data[28..32].copy_from_slice(&1u32.to_le_bytes());
        for (p, s) in [(EMPTY_STRING_ADDRESS, ""), (TRUE_STRING_ADDRESS, "true"), (FALSE_STRING_ADDRESS, "false")] {
            data[p..p + 4].copy_from_slice(&(crate::string_mutability::literal_tag(s.as_bytes()) | ((Encoding::Ascii as u32) << 8)).to_le_bytes());
            data[p + 4..p + 8].copy_from_slice(&(s.len() as u32).to_le_bytes());
            data[p + 8..p + 8 + s.len()].copy_from_slice(s.as_bytes());
        }
        let js_target = matches!(std::env::var("CHIBURU_JS_STRINGS").as_deref(), Ok("1" | "builtins"));
        let arena = app.plan.expressions.borrow();
        let parameters = expression_parameters(&arena);
        let observes_string_identity = arena.nodes.iter()
            .any(|expr| matches!(expr, Expr::StringFrozen { .. }))
            || arena.mutates_strings()
            || app.plan.nodes.iter().any(crate::string_mutability::node_freezes)
            || app.plan.native_functions.iter().any(|function| function.body.as_ref()
                .is_some_and(|plan| plan.nodes.iter().any(crate::string_mutability::node_freezes)));
        let scalar_plan = crate::scalar_emission::Plan::new(&arena, &parameters, observes_string_identity);
        let retry = proven_borrows.is_none();
        let literal_borrows = proven_borrows.unwrap_or_else(|| crate::literal_borrows::Borrows::analyze(&app.plan, &arena, None));
        let literal_observations = (retry && matches!(literal_borrows.skipped,
            Some("unbound identity-sensitive parameter" | "unmodeled identity-sensitive value")))
            .then(|| vec![false; arena.nodes.len()]);
        Self {
            pending: Vec::new(),
            app,
            presence: Default::default(),
            presence_report: Default::default(),
            native_cfg: Default::default(),
            native_specializations: crate::native_specialization::Specializations::for_plan(&app.plan),
            direct_hash_pairs: std::env::var("CHIBURU_STATIC_HASH_DIRECT_PAIRS").as_deref() == Ok("1"),
            literal_hash_reads: std::env::var("CHIBURU_STATIC_HASH_LITERAL_READS").as_deref() == Ok("1"),
            native_status_sets: HashMap::new(),
            native_status_maps: HashMap::new(),
            native_return_abi: crate::native_return_abi::NativeReturnAbi::new(&app.plan),
            native_value_only_calls: BTreeSet::new(),
            region_reads: HashSet::new(),
            control_results: Default::default(),
            direct_values: 0,
            scalar_plan,
            literal_borrows,
            borrowed_literal_sites: 0,
            literal_observations,
            direct_scalars: 0,
            direct_integers: 0,
            direct_conditions: 0,
            data,
            saved_arrays: BTreeMap::new(),
            saved_hashes: BTreeMap::new(),
            constants: HashMap::new(),
            frozen_literals: FrozenLiterals::default(),
            request_index: request_index::Index::new(&arena),
            computed_fields: arena.nodes.iter().any(|node| matches!(node,
                Expr::Apply { op: PureOp::RequestRead { .. }, .. })),
            input_fields: HashMap::new(),
            frame_files: crate::frame_files::enabled().then(Default::default),
            live: BTreeSet::new(),
            scan_demands: BTreeMap::new(),
            needs_finite_string_lookup: false,
            finite_lookup_tables: Vec::new(),
            finite_lookup_offsets: HashMap::new(),
            needs_finite_match_trie: false,
            imports: BTreeMap::new(),
            host_functions: Code::new(),
            regexp_inventory: Default::default(),
            handler_slots: BTreeSet::new(),
            exception_cause_runtime: false,
            scanner_runtime: false,
            scanner_spans: false,
            string_freeze_runtime: false,
            string_replace_runtime: false,
            observes_string_identity,
            structured_heap_runtime: false,
            scalar_header_loads: 0,
            wit_outputs: Default::default(),
            js_text: js_text::Text::new(&arena, js_target),
            edit_predicates: BTreeSet::new(),
            js_target,
            js_strings: false,
            host_frames: Default::default(),
            host_decoders: HashMap::new(),
            wit_encoders: Default::default(),
            parameters,
            active_parameters: BTreeSet::new(),
            needs_arrays: false,
            array_store_eight: false,
            needs_split_views: false,
            binding_runtime: false,
            storage: field_storage::Storage::analyze(app, &arena),
            instances: instance_storage::Instances::analyze(&arena),
            needs_array_prefix: false,
            needs_array_edits: false,
            needs_array_slices: false,
            needs_array_transforms: false,
            needs_array_equality: false,
            needs_uri_decoder: false,
            host_contract: false,
            needs_runtime_hashes: false,
            needs_json_values: false,
            needs_symbolized_json: false,
            needs_symbol_text: false,
            needs_hash_edits: false,
            needs_hash_api: false,
            needs_hash_merge: false,
            needs_table_substitution: false,
            needs_byte_substitution: false,
            needs_js_decode: false,
            needs_js_byte_substitution: false,
            needs_bulk_substitution: false,
            needs_compact_substitution: false,
            needs_hex_substitution: false,
            text_loops: HashMap::new(),
            needs_ascii_string_ops: false,
            needs_request_body: false,
            unicode_case_modes: [false; 2],
            needs_string_successor: false,
            needs_backtraces: false,
            needs_backtrace_join: false,
            needs_string_dump: false,
            needs_string_inspect: false,
            needs_collection_inspect: false,
            needs_string_units: false,
            needs_string_web: false,
            needs_base64_codec: false,
            needs_binary_integer_codec: false,
            needs_pack_unicode: false,
            needs_hash_format: false,
            needs_hash_compare: false,
            needs_string_split: false,
            needs_string_lines: false,
            needs_string_unit_array: false,
            needs_sha256: false,
            needs_ascii_case_variants: false,
            needs_string_boundaries: false,
            needs_utf8_length: false,
            needs_string_repeat: false,
            needs_non_ascii_octet: false,
            needs_string_padding: false,
            needs_byte_comparison: false,
            needs_string_search: false,
            needs_string_hash: false,
            needs_collection_integer_hash: false,
            collection_array_hash_domains: BTreeSet::new(),
            needs_string_edits: false,
            needs_integer_limits: false,
            needs_strict_integer: false,
            needs_checked_join: false,
            needs_concat_encoding: false,
            needs_string_encoding_error: false,
            needs_time: false,
            needs_byte_masks: false,
            needs_prefix_capture: false,
            needs_affix_capture: false,
            needs_lookahead: false,
            needs_binary_dfa: false,
            needs_text_dfa: false,
            needs_first_substitution: false,
        }
    }
    fn string_freeze_runtime(&mut self) {
        if !self.string_freeze_runtime {
            self.host_functions.push_str(crate::string_mutability::freeze_wat());
            self.string_freeze_runtime = true;
        }
    }

    fn substitution_table(&mut self, table: &Value) -> R<Code> {
        let Value::Bytes(bytes) = table else {
            return Err("substitution table must be static".into());
        };
        self.needs_arrays = true;
        self.needs_table_substitution = true;
        self.needs_compact_substitution |= bytes.starts_with(&u32::MAX.to_le_bytes());
        self.value(table)
    }

    pub(crate) fn projected_keys(&mut self, slot: &crate::host::Slot) -> R<Vec<u32>> {
        let keys = self.storage.fields(&slot.value).unwrap_or_default().to_vec();
        let mut addresses = Vec::new();
        if let Some(map) = slot.kind.map_list() {
            // Require the whole-program proof that no alias can mutate
            // these rows. The build driver retries with ordinary Hashes.
            if !map.columns.is_empty() && keys.is_empty() {
                return Err("row contract requires read-only projection".into());
            }
            for column in &map.columns {
                addresses.push(self.constant(&Value::text(&column.key))?);
            }
        }
        for key in keys {
            addresses.push(self.constant(&Value::Bytes(key.into()))?);
        }
        Ok(addresses)
    }

    fn constant(&mut self, v: &Value) -> R<u32> {
        match v {
            Value::Nil => return Ok(0),
            Value::Bool(b) => return Ok(if *b { 24 } else { 8 }),
            _ => {}
        }
        if let Some(p) = self.constants.get(v) {
            return Ok(*p);
        }
        let p = self.data.len();
        match v {
            Value::Integer(n) => {
                let n = n
                    .to_i64()
                    .ok_or("runtime Integer outside i64 requires bigint lowering")?;
                self.data.extend(1u32.to_le_bytes());
                self.data.extend(0u32.to_le_bytes());
                self.data.extend(n.to_le_bytes());
            }
            Value::Symbol(name) => {
                self.data.extend(11u32.to_le_bytes());
                self.data.extend((name.len() as u32).to_le_bytes());
                self.data.extend(name.as_bytes());
            }
            Value::Bytes(s) => {
                self.data.extend(crate::string_mutability::literal_tag(s).to_le_bytes());
                self.data.extend((s.len() as u32).to_le_bytes());
                self.data.extend(s.as_slice());
            }
            _ => return Err(format!("value not lowered to Wasm: {v:?}")),
        }
        while self.data.len() % 8 != 0 {
            self.data.push(0)
        }
        self.constants.insert(v.clone(), p as u32);
        Ok(p as u32)
    }

    fn frame_constant(&mut self, value: &Value) -> R<crate::frame_files::Address> {
        if let Some(address) = self.frame_files.as_mut().and_then(|files| files.frame(value)) {
            return Ok(address);
        }
        self.constant(value).map(crate::frame_files::Address::Inline)
    }

    pub(crate) fn raw_bytes(&mut self, bytes: Vec<u8>) -> R<Code> {
        if let Some(files) = &mut self.frame_files {
            return Ok(files.push_bytes(bytes));
        }
        let address = self.constant(&Value::Bytes(bytes.into()))? + 8;
        Ok(format!("(i32.const {address})"))
    }
    fn concat_array(&mut self, left: &Value, right: &Value) -> R<Code> {
        let Value::Dynamic { id, .. } = left else {
            return Ok(format!("(call $array_concat {} {})", self.value(left)?, self.value(right)?));
        };
        let prefix = {
            let arena = self.expressions();
            match &arena.nodes[id.0 as usize] {
                Expr::ArrayLiteral { items } if arena.heap_regions(left).is_none() => {
                    let constant = items.iter().all(|item| matches!(item,
                        Value::Nil | Value::Bool(_) | Value::Integer(_) | Value::Bytes(_)));
                    // An unparameterized literal may already memoize its
                    // dynamic elements. Keep its original evaluation boundary.
                    let per_use = !self.parameters[id.0 as usize].is_empty();
                    (constant || (per_use && items.len() <= 2))
                        .then(|| (items.clone(), arena.source_frames.contains(id)))
                }
                _ => None,
            }
        };
        let Some((items, frames)) = prefix else {
            return Ok(format!("(call $array_concat {} {})", self.value(left)?, self.value(right)?));
        };
        match items.as_slice() {
            [] => Ok(format!("(call $array_clone {})", self.value(right)?)),
            [_] | [_, _] => {
                let mut args = Code::new();
                for item in &items {
                    let value = if frames && matches!(item, Value::Bytes(_)) {
                        self.frame_constant(item)?.wat()
                    } else {
                        self.value(item)?
                    };
                    args.push_str(&value);
                }
                let helper = if items.len() == 1 { "one" } else { "two" };
                Ok(format!("(call $array_prepend_{helper} {args}{})", self.value(right)?))
            }
            _ => {
                let table = if frames && self.frame_files.is_some() {
                    let cells = items.iter().map(|item| self.frame_constant(item)).collect::<R<_>>()?;
                    self.frame_files.as_mut().unwrap().push_cells(cells)
                } else {
                    let mut cells = Vec::with_capacity(items.len() * 4);
                    for item in &items {
                        cells.extend(self.constant(item)?.to_le_bytes());
                    }
                    self.raw_bytes(cells)?
                };
                Ok(format!("(call $array_prepend_data {table}(i32.const {}){})",
                            items.len(), self.value(right)?))
            }
        }
    }
    fn array_i32(&mut self, value: &Value) -> R<Code> {
        Ok(match value.small() {
            Ok(number) => format!("(i32.const {number})"),
            Err(_) => format!("(i32.wrap_i64 (i64.load offset=8 {}))", self.value(value)?),
        })
    }
    // A projection can remain in the consuming instruction when the
    // original helper already evaluates it on every call. Keep memoized
    // snapshots and freezing helpers at their original evaluation boundary.
    fn projection(expr: &Expr, id: ExprId) -> Option<Code> {
        Some(match expr {
            Expr::IterationIndex { .. } =>
                format!("(call $integer (i64.extend_i32_u (local.get $p{})))", id.0),
            Expr::Parameter { .. } | Expr::HeapParameter { .. } | Expr::HashPairParameter { .. }
            | Expr::ArrayParameter { .. } | Expr::StackParameter { .. } =>
                format!("(local.get $p{})", id.0),
            Expr::HostSlot { event, slot, .. } if *slot == u32::MAX =>
                format!("(global.get $h{event}_error)"),
            Expr::HostSlot { event, slot, .. } => format!("(global.get $h{event}_{slot})"),
            Expr::EachArray { event, .. } | Expr::EachHash { event, .. } =>
                format!("(global.get $each{}_array)", event.0),
            Expr::EachValue { event, .. } => format!("(global.get $each{}_value)", event.0),
            Expr::EachCursor { event, .. } => format!("(global.get $each{}_cursor)", event.0),
            Expr::ScannerCount { event } | Expr::HashReadSlot { event, .. } | Expr::HashShiftSlot { event, .. } | Expr::CollectionSlot { event, .. }
            | Expr::Snapshot { event, .. } | Expr::NativeValue { event, field: 0 | 4, .. } =>
                format!("(global.get $hr{event})"),
            Expr::HandlerValue { event, field, .. } => format!("(global.get $handler{event}_{field})"),
            Expr::RegionValue { event, field: None, .. } => format!("(global.get $region{event})"),
            Expr::TextInput => "(global.get $text_input)".into(),
            Expr::Body => "(call $input_body)".into(),
            _ => return None,
        })
    }

    fn memoize_binary_body(&self, id: ExprId) -> bool {
        let arena = self.expressions();
        let Expr::Encoded { value, encoding: Encoding::Binary, .. } = &arena.nodes[id.0 as usize] else {
            return false;
        };
        is_request_body(&arena, value)
            && self.parameters[id.0 as usize].is_empty()
            && !(self.observes_string_identity && arena.frozen_strings.contains(&id))
            && !crate::predicate_values::reads_mutable_text(
                &arena, &Value::Dynamic { id, types: Types::BYTES },
            )
    }

    fn input_field(&mut self, id: ExprId, allow_frozen: bool) -> R<Option<Code>> {
        let (key, encoding) = {
            let arena = self.expressions();
            if !allow_frozen && self.observes_string_identity && arena.frozen_strings.contains(&id) {
                return Ok(None);
            }
            match &arena.nodes[id.0 as usize] {
                Expr::Field(key) => (key.clone(), Encoding::Utf8),
                Expr::Encoded { value: Value::Dynamic { id, .. }, encoding, request_input: true } => {
                    let Expr::Field(key) = &arena.nodes[id.0 as usize] else {
                        return Err("encoded request input must name a field".into());
                    };
                    (key.clone(), *encoding)
                }
                _ => return Ok(None),
            }
        };
        let key = std::rc::Rc::new(key);
        let field = (key.clone(), encoding);
        let index = if let Some(&index) = self.input_fields.get(&field) {
            index
        } else {
            let index = self.input_fields.len();

            // Resolved values belong to the input environment, keyed by
            // field and initial encoding. -1 is unresolved and 0 is nil.
            let offset = index * 4;
            let lookup = if let Some(layout) = &self.request_index {
                let Some(slot) = layout.slot(&key) else { return Ok(Some("(i32.const 0)".into())) };
                let offset = layout.offset(slot, self.js_target);
                format!("(call $lookup (i32.add (global.get $table)(i32.const {offset}))(i32.const {}))", encoding as u32)
            } else if self.computed_fields {
                let name = self.value(&Value::Bytes(key.clone()))?;
                format!("(call $read_field {name}(i32.const {}))", encoding as u32)
            } else {
                // Keep just the low bits for the largest possible mask
                // (two slots per field, at most 4096 fields).
                let slot = key.iter().fold(2_166_136_261u32, |hash, &byte| {
                    (hash ^ u32::from(byte)).wrapping_mul(16_777_619)
                }) & 8191;
                let length = key.len();
                let bytes = self.raw_bytes(key.as_ref().clone())?;
                format!("(call $lookup {bytes}(i32.const {length})(i32.const {slot})(i32.const {}))", encoding as u32)
            };
            self.input_fields.insert(field, index);
            self.host_functions.push_str(&format!(
                "(func $env_value{index} (result i32)(local $value i32)
                 (if (i32.eq (local.tee $value (i32.load offset={offset} (global.get $env_values)))(i32.const -1))
                   (then (i32.store offset={offset} (global.get $env_values)
                     (local.tee $value {lookup}))))
                 (local.get $value))\n"));
            index
        };
        Ok(Some(format!("(call $env_value{index})")))
    }

    fn backtrace_join_inputs(&self, array: &Value) -> Option<(Value, Value)> {
        let arena = self.expressions();
        let node = |value: &Value| match value {
            Value::Dynamic { id, .. } => arena.nodes.get(id.0 as usize),
            _ => None,
        };
        if let Some(Expr::ReadBacktrace { value }) = node(array) {
            return Some((Value::Nil, value.clone()));
        }
        let Value::Dynamic { id, .. } = array else { return None };
        // Only bypass a prefix that the existing lowering evaluates per use.
        // A memoized concatenation can retain an earlier snapshot of the Array.
        if self.parameters[id.0 as usize].is_empty() || arena.heap_regions(array).is_some() {
            return None;
        }
        let Some(Expr::ArrayConcat { left, right }) = node(array) else { return None };
        if arena.heap_regions(left).is_some() {
            return None;
        }
        let (Some(Expr::ArrayLiteral { items }), Some(Expr::ReadBacktrace { value })) =
            (node(left), node(right)) else { return None };
        let [item] = items.as_slice() else { return None };
        let Value::Dynamic { id: left_id, .. } = left else { return None };
        if !matches!(item, Value::Bytes(_)) && self.parameters[left_id.0 as usize].is_empty() {
            return None;
        }
        (crate::expr::types(item) == Some(Types::BYTES)).then(|| (item.clone(), value.clone()))
    }

    fn backtrace_join(&mut self, op: PureOp, args: &[Value]) -> R<Option<Code>> {
        let (mode, separator) = match (op, args) {
            (PureOp::ArrayJoin | PureOp::JoinEncoding, [_, separator]) => (None, separator),
            (PureOp::JoinWithEncoding, [_, mode, separator]) => (Some(mode), separator),
            _ => return Ok(None),
        };
        let Some((prefix, trace)) = self.backtrace_join_inputs(&args[0]) else {
            return Ok(None);
        };
        let uses_same_inputs = mode.is_some_and(|value| {
            let Value::Dynamic { id, .. } = value else { return false };
            // Only combine a plan that is evaluated per use. A memoized
            // plan can belong to an earlier observation of these values.
            !self.parameters[id.0 as usize].is_empty()
                && matches!(&self.expressions().nodes[id.0 as usize],
                    Expr::Apply { op: PureOp::JoinEncoding, args: inputs }
                    if matches!(inputs.as_slice(), [array, delim] if array == &args[0] && delim == separator))
        });
        self.needs_backtrace_join = true;
        self.needs_arrays = true;
        self.needs_checked_join = true;
        let prefix = self.value(&prefix)?;
        let trace = self.value(&trace)?;
        let mode = mode.filter(|_| !uses_same_inputs).map(|mode| self.value(mode)).transpose()?;
        let separator = self.value(separator)?;
        Ok(Some(if op == PureOp::JoinEncoding {
            format!("(call $integer (i64.extend_i32_u (call $backtrace_join_encoding {prefix} {trace} {separator})))")
        } else if uses_same_inputs {
            format!("(call $backtrace_join_checked {prefix} {trace} {separator})")
        } else {
            let mode = mode.map_or_else(
                || "(i32.const -1)".into(),
                |value| format!("(i32.wrap_i64 (i64.load offset=8 {value}))"),
            );
            format!("(call $backtrace_join_text {prefix} {trace} {mode} {separator})")
        }))
    }

    // These snapshots carry a raw Wasm predicate. Box it only for Ruby value uses.
    fn promotion_guard(&self, value: &Value) -> Option<u32> {
        let Value::Dynamic { id, .. } = value else { return None };
        self.app.plan.hash_promotion_guards.contains(id).then_some(id.0)
    }

    #[track_caller]
    pub(crate) fn value(&mut self, v: &Value) -> R<Code> {
        if let Some(event) = self.promotion_guard(v) {
            return Ok(format!("(call $bool (global.get $hr{event}))"));
        }
        if let (Some(observed), Value::Dynamic { id, .. }) = (&mut self.literal_observations, v) {
            observed[id.0 as usize] = true;
        }
        let (condition, present) = {
            let arena = self.expressions();
            (self.presence.condition(&arena, v), self.presence.present(&arena, v))
        };
        if let Some(condition) = condition {
            self.presence_report.class_nil_guards_removed += 1;
            return self.value(&Value::Bool(condition));
        }
        if present == Some(false) {
            self.presence_report.nil_slots += 1;
            return self.value(&Value::Nil);
        }
        if let Value::Dynamic { id, .. } = v {
            if let Some(field) = self.input_field(*id, false)? {
                return Ok(field);
            }
            if self.literal_borrows.allows(*id) {
                let Expr::Copy { value } = self.expressions().nodes[id.0 as usize].clone() else { unreachable!() };
                self.borrowed_literal_sites += 1;
                return self.value(&value);
            }
        }
        if let Some(event) = self.character_position_slot(v) {
            return Ok(format!("(call $character_position_value (global.get $hr{event}))"));
        }
        if present == Some(true) && !self.observes_string_identity {
            let wrapped = match v {
                Value::Dynamic { id, .. } => match &self.expressions().nodes[id.0 as usize] {
                    Expr::Encoded { value, encoding, request_input: false } if !self.memoize_binary_body(*id) =>
                        Some((value.clone(), Some(*encoding))),
                    Expr::Copy { value } => Some((value.clone(), None)),
                    _ => None,
                },
                _ => None,
            };
            if let Some((source, encoding)) = wrapped {
                self.presence_report.nonnull_slots += 1;
                let source = self.value(&source)?;
                return Ok(match encoding {
                    Some(encoding) => format!("(call $reencode_present {source} (i32.const {}))", encoding as u32),
                    None => format!("(call $copy_present {source})"),
                });
            }
        }
        match v {
            Value::Dynamic { id, .. } => {
                let saved_hash = match self.expressions().nodes[id.0 as usize] {
                    Expr::SavedHash(object) => Some(object),
                    _ => None,
                };
                if let Some(object) = saved_hash {
                    self.needs_runtime_hashes = true;
                    let address = self.saved_hashes.entry(object).or_insert_with(|| {
                        let address = self.data.len();
                        self.data.resize(address + 24, 0);
                        address as u32
                    });
                    return Ok(format!("(i32.const {address})"));
                }
                let saved_array = match self.expressions().nodes[id.0 as usize] {
                    Expr::SavedArray(object) => Some(object),
                    _ => None,
                };
                if let Some(object) = saved_array {
                    self.needs_arrays = true;
                    self.needs_runtime_hashes = true;
                    let address = self.saved_arrays.entry(object).or_insert_with(|| {
                        let address = self.data.len();
                        // The writable header occupies an aligned slot in the instance.
                        self.data.resize(address + 16, 0);
                        address as u32
                    });
                    return Ok(format!("(i32.const {address})"));
                }
                if let Some(scalar) = self.direct_scalar(*id) {
                    self.direct_scalars += 1;
                    return self.render_scalar(scalar, false);
                }
                let params = &self.parameters[id.0 as usize];
                if params.iter().any(|p| !self.active_parameters.contains(p)) {
                    return Err("iterator parameter escaped its lexical scope".into());
                }
                let (request_body, projected, region) = {
                    let arena = self.expressions();
                    let node = &arena.nodes[id.0 as usize];
                    let request_body = matches!(node, Expr::Body);
                    let projected = match node {
                        Expr::Apply { op: PureOp::ToString, args } => {
                            let address = match args.as_slice() {
                                [Value::Nil] => Some(EMPTY_STRING_ADDRESS),
                                [Value::Bool(true)] => Some(TRUE_STRING_ADDRESS),
                                [Value::Bool(false)] => Some(FALSE_STRING_ADDRESS),
                                _ => None,
                            };
                            address.map(|address| format!("(i32.const {address})"))
                        }
                        _ => Self::projection(node, *id).filter(|_| {
                            !(self.observes_string_identity && arena.frozen_strings.contains(id))
                                && (request_body || !params.is_empty() || crate::predicate_values::reads_mutable_text(&arena, v))
                        }),
                    };
                    let region = match node {
                        Expr::RegionValue { event, .. } => Some(*event),
                        _ => None,
                    };
                    (request_body, projected, region)
                };
                self.needs_request_body |= request_body;
                if let Some(projected) = projected {
                    self.region_reads.extend(region);
                    self.direct_values += 1;
                    return Ok(projected);
                }
                self.live.insert(id.0);
                let args = params
                    .iter()
                    .map(|p| format!(" (local.get $p{p})"))
                    .collect::<Code>();
                Ok(format!("(call $e{}{args})", id.0))
            }
            _ => {
                let location = std::panic::Location::caller();
                let constant = self.constant(v).map_err(|error| format!("{error} at {location}"))?;
                Ok(format!("(i32.const {constant})"))
            }
        }
    }

    fn direct_scalar(&self, id: ExprId) -> Option<crate::scalar_emission::Scalar> {
        self.scalar_plan.get(&self.expressions(), id)
    }

    pub(crate) fn condition(&mut self, value: &Value) -> R<Code> {
        if let Some(event) = self.promotion_guard(value) {
            return Ok(format!("(global.get $hr{event})"));
        }
        if let Some(event) = self.character_position_slot(value) {
            return Ok(format!("(i32.ne (global.get $hr{event}) (i32.const 0))"));
        }
        if let Value::Dynamic { id, .. } = value {
            if let Some(scalar) = self.direct_scalar(*id) {
                let known = self.presence.condition(&self.expressions(), value);
                if let Some(known) = known {
                    self.presence_report.class_nil_guards_removed += 1;
                    return Ok(format!("(i32.const {})", u8::from(known)));
                }
                self.direct_conditions += 1;
                return self.render_scalar(scalar, true);
            }
            // Parameterized producers already evaluate on every use. Read
            // their native status directly at the branch, without boxing a
            // Ruby boolean or introducing a predicate-only helper.
            let parameters = &self.parameters[id.0 as usize];
            if !parameters.is_empty() && parameters.iter().all(|p| self.active_parameters.contains(p)) {
                let native_test = match &self.expressions().nodes[id.0 as usize] {
                    Expr::NativeErrorIn { status, accepted } if self.native_status_event(status).is_some() => {
                        Some((status.clone(), accepted.clone()))
                    }
                    _ => None,
                };
                if let Some((status, accepted)) = native_test {
                    let known = self.presence.condition(&self.expressions(), value);
                    if let Some(known) = known {
                        self.presence_report.class_nil_guards_removed += 1;
                        return Ok(format!("(i32.const {})", u8::from(known)));
                    }
                    self.direct_conditions += 1;
                    return self.native_status_test(&status, accepted);
                }
            }
        }
        Ok(format!("(call $truth {})", self.value(value)?))
    }

    fn render_scalar(&mut self, scalar: crate::scalar_emission::Scalar, condition: bool) -> R<Code> {
        // The original helper is lowered outside the caller's flow facts.
        // Keep the same operand producers when placing its computation here.
        let presence = std::mem::take(&mut self.presence);
        let result = (|| {
            use crate::scalar_emission::Scalar;
            let test = match scalar {
                Scalar::Truth(value) => self.condition(&value)?,
                Scalar::Not(value) => format!("(i32.eqz {})", self.condition(&value)?),
                Scalar::IsNil(value) => self.nil_test(&value)?,
                Scalar::Equal(Value::Nil, value) | Scalar::Equal(value, Value::Nil) => self.nil_test(&value)?,
                Scalar::Equal(left, right) if self.index_comparison(&left, &right) => {
                    format!("(i64.eq {} {})", self.integer_operand(&left)?, self.integer_operand(&right)?)
                }
                Scalar::Equal(left, right) => {
                    let (a, b) = (self.value(&left)?, self.value(&right)?);
                    self.text_equal(&left, &right, &a, &b)
                }
                Scalar::TypeTest(value, accepted) => self.class_condition(&value, accepted)?,
                Scalar::EncodingIs(value, encoding) => {
                    let tag = 3 | ((encoding as u32) << 8);
                    format!("(i32.eq (i32.load16_u {})(i32.const {tag}))", self.value(&value)?)
                }
                Scalar::Empty(value) => {
                    let (source, count) = crate::scalar_objects::length_source(&self.expressions(), &value);
                    self.scalar_header_loads += count;
                    format!("(i32.eqz (i32.load offset=4 {}))", self.value(&source)?)
                }
                Scalar::StringTest(value, op) => self.string_test(&value, op, None)?,
                Scalar::Contains(left, right, mode) => format!(
                    "(call $contains {} {} (i32.const {mode}))", self.value(&left)?, self.value(&right)?,
                ),
                Scalar::IntegerCompare(left, right, comparison) => {
                    format!("({comparison} {} {})", self.integer_operand(&left)?, self.integer_operand(&right)?)
                }
                Scalar::Select { test, yes, no } => {
                    let test = self.condition(&test)?;
                    let (yes, no) = if condition {
                        (self.condition(&yes)?, self.condition(&no)?)
                    } else {
                        (self.value(&yes)?, self.value(&no)?)
                    };
                    return Ok(format!("(if (result i32) {test}(then {yes})(else {no}))"));
                }
            };
            Ok(if condition { test } else { format!("(call $bool {test})") })
        })();
        self.presence = presence;
        result
    }

    fn class_condition(&mut self, value: &Value, accepted: u16) -> R<Code> {
        let types = expr::types(value).unwrap_or(Types(0));
        let possible = expr::CLASS_DOMAINS.iter().filter(|(domain, _, _)| types.contains(*domain))
            .fold(0, |bits, (_, tag, _)| bits | tag);
        let yes = possible & accepted;
        let no = possible & !accepted;
        let input = self.value(value)?;
        // nil, false and true are the three reserved singleton pointers.
        // All other represented Ruby objects live above the true object.
        if yes != 0 && no != 0 {
            for (bit, address) in [(1, 0), (4, 8), (32, 24)] {
                if yes == bit {
                    return Ok(if address == 0 { format!("(i32.eqz {input})") }
                        else { format!("(i32.eq {input}(i32.const {address}))") });
                }
                if no == bit {
                    return Ok(if address == 0 { input }
                        else { format!("(i32.ne {input}(i32.const {address}))") });
                }
            }
            const SINGLETONS: u16 = 1 | 4 | 32;
            if yes & SINGLETONS == 0 && no & !SINGLETONS == 0 {
                return Ok(format!("(i32.gt_u {input}(i32.const 24))"));
            }
            if no & SINGLETONS == 0 && yes & !SINGLETONS == 0 {
                return Ok(format!("(i32.le_u {input}(i32.const 24))"));
            }
        }
        Ok(format!("(i32.and (call $class_bit {input})(i32.const {accepted}))"))
    }

    fn nil_test(&mut self, value: &Value) -> R<Code> {
        if let Some(event) = self.character_position_slot(value) {
            return Ok(format!("(i32.eqz (global.get $hr{event}))"));
        }
        Ok(format!("(i32.eqz {})", self.value(value)?))
    }

    fn string_test(&mut self, value: &Value, op: PureOp, input: Option<&Code>) -> R<Code> {
        let facts = self.expressions().string_facts(value);
        let function = match op {
            PureOp::AsciiOnly if !facts.ascii() => "ascii",
            PureOp::ValidEncoding if !facts.ruby_valid() => "valid_string",
            PureOp::AsciiOnly | PureOp::ValidEncoding => return Ok("(i32.const 1)".into()),
            _ => unreachable!(),
        };
        let lowered;
        let input = if let Some(input) = input { input } else {
            lowered = self.value(value)?;
            &lowered
        };
        Ok(format!("(call ${function} {input})"))
    }

    fn character_length(&mut self, source: &Value, input: &Code) -> Code {
        let facts = self.expressions().string_facts(source);
        if facts.single_byte() {
            format!("(i32.load offset=4 {input})")
        } else if facts.counts_utf8() {
            self.needs_utf8_length = true;
            format!("(call $utf8_length {input})")
        } else {
            format!("(call $characters {input})")
        }
    }

    fn character_position_source<'b>(arena: &'b Expressions, value: &Value) -> Option<&'b Expr> {
        let Value::Dynamic { id, .. } = value else { return None };
        let expr = &arena.nodes[id.0 as usize];
        matches!(expr, Expr::StringIndex { .. }
            | Expr::Apply { op: PureOp::CharacterLength, .. }).then_some(expr)
    }

    // Encode nonnegative positions as n + 1 and reserve zero for nil.
    // Only a consumer that uses a Ruby value needs to materialize the Integer.
    fn character_position_slot(&self, value: &Value) -> Option<u32> {
        let Value::Dynamic { id, .. } = value else { return None };
        let arena = self.expressions();
        let Expr::Snapshot { event, value, .. } = &arena.nodes[id.0 as usize] else { return None };
        Self::character_position_source(&arena, value).map(|_| *event)
    }

    fn string_index_position(
        &mut self, value: &Value, needle: &Value, start: i64, offset: Option<&Value>,
    ) -> R<Code> {
        let value = self.value(value)?;
        let needle = self.value(needle)?;
        let start = match offset {
            Some(offset) => self.integer_operand(offset)?,
            None => format!("(i64.const {start})"),
        };
        Ok(format!("(call $string_index_position {value} {needle} {start})"))
    }

    fn index_comparison(&self, left: &Value, right: &Value) -> bool {
        matches!(left, Value::Dynamic { id, .. } if matches!(self.expressions().nodes[id.0 as usize], Expr::IterationIndex { .. }))
            && expr::types(right) == Some(Types::INT)
    }

    fn render_integer(&mut self, integer: crate::scalar_emission::Integer) -> R<Code> {
        use crate::scalar_emission::Integer;
        match integer {
            Integer::Constant(n) => Ok(format!("(i64.const {n})")),
            Integer::Length(value) => Ok(format!("(i64.extend_i32_u (i32.load offset=4 {}))", self.value(&value)?)),
            Integer::Binary(op, left, right) => {
                let operation = match op {
                    PureOp::Add => "i64.add",
                    PureOp::Subtract => "i64.sub",
                    PureOp::Multiply => "i64.mul",
                    _ => unreachable!(),
                };
                Ok(format!("({operation} {} {})", self.render_integer(*left)?, self.render_integer(*right)?))
            }
            Integer::Choice(test, yes, no) => {
                let condition = self.condition(&test)?;
                let yes = self.render_integer(*yes)?;
                let no = self.render_integer(*no)?;
                Ok(format!("(if (result i64) {condition} (then {yes})(else {no}))"))
            }
        }
    }

    fn integer_operand(&mut self, value: &Value) -> R<Code> {
        if let Value::Dynamic { id, .. } = value {
            if matches!(self.expressions().nodes[id.0 as usize], Expr::IterationIndex { .. }) {
                return Ok(format!("(i64.extend_i32_u (local.get $p{}))", id.0));
            }
        }
        if let Value::Integer(n) = value {
            if let Some(number) = n.to_i64() {
                return Ok(format!("(i64.const {number})"));
            }
        }
        if crate::expr::types(value) == Some(Types::INT) {
            let direct = crate::scalar_emission::Integer::plan(&self.expressions(), value);
            if let Some(integer) = direct {
                self.direct_integers += 1;
                return self.render_integer(integer);
            }
            if let Some(event) = self.character_position_slot(value) {
                return Ok(format!("(i64.extend_i32_u (i32.sub (global.get $hr{event}) (i32.const 1)))"));
            }
        }
        let body = match value {
            Value::Dynamic { id, .. } => {
                let arena = self.expressions();
                match &arena.nodes[id.0 as usize] {
                    Expr::Apply { op: PureOp::ByteSize, args } if !arena.shared_string_writes => {
                        let (source, _) = crate::scalar_objects::length_source(&arena, &args[0]);
                        is_request_body(&arena, &source).then_some(source)
                    }
                    _ => None,
                }
            }
            _ => None,
        };
        if let Some(body) = body {
            return Ok(format!("(i64.extend_i32_u (i32.load offset=4 {}))", self.value(&body)?));
        }
        Ok(format!("(i64.load offset=8 {})", self.value(value)?))
    }

    fn finite_string_lookup(&mut self, key: &Value, entries: &[(Vec<u8>, Value)]) -> R<Code> {
        let slots = (entries.len() + entries.len().div_ceil(4)).next_power_of_two();
        let mut data = vec![(0u32, 0u32); slots];
        let mut outputs = Vec::new();
        let mut ids = HashMap::new();
        for (bytes, value) in entries {
            let key = self.constant(&Value::Bytes(bytes.clone().into()))?;
            let hash = bytes.iter().fold(2_166_136_261u32, |hash, &byte| {
                (hash ^ u32::from(byte)).wrapping_mul(16_777_619)
            });
            let next = outputs.len();
            let index = *ids.entry(value).or_insert(next);
            if index == next { outputs.push(value); }
            let mut slot = hash as usize & (slots - 1);
            while data[slot].0 != 0 { slot = (slot + 1) & (slots - 1); }
            data[slot] = (key, index as u32);
        }
        let mut bytes = Vec::with_capacity(4 + slots * 8);
        bytes.extend(((slots - 1) as u32).to_le_bytes());
        for &(key, output) in &data {
            bytes.extend(key.to_le_bytes());
            bytes.extend(output.to_le_bytes());
        }
        let (lookup, table) = if let Some(buckets) = self.frame_files.as_ref()
            .and_then(|_| packed_lookup_buckets(&data, &bytes))
        {
            // Reusing an immutable table offset also lets the expression
            // optimizer merge dispatch bodies with the same result code.
            let offset = self.finite_lookup_offsets.entry(buckets).or_insert_with_key(|buckets| {
                let offset = self.finite_lookup_tables.len();
                self.finite_lookup_tables.extend_from_slice(buckets);
                offset
            });
            ("finite_string_index_passive", format!("(i32.const {offset})(i32.const {})", slots - 1))
        } else {
            let table = self.raw_bytes(bytes)?;
            if !self.needs_finite_string_lookup {
                self.host_functions.push_str(include_str!("finite_string_lookup.wat"));
                self.needs_finite_string_lookup = true;
            }
            ("finite_string_index", table)
        };
        let key = self.value(key)?;
        let mut code = "(block $lookup_done (result i32)(block $lookup_miss".to_owned();
        for i in (0..outputs.len()).rev() { code.push_str(&format!("(block $lookup{i}")); }
        code.push_str("(br_table");
        for i in 0..outputs.len() { code.push_str(&format!(" $lookup{i}")); }
        code.push_str(&format!(" $lookup_miss (call ${lookup} {key}{table}))"));
        for value in outputs {
            code.push_str(&format!(")(br $lookup_done {})", self.value(value)?));
        }
        code.push_str(")(i32.const 0))");
        Ok(code)
    }

    fn expression(&mut self, id: u32) -> R<Code> {
        let e = self
            .app
            .plan
            .expressions
            .borrow()
            .nodes
            .get(id as usize)
            .ok_or("expression missing")?
            .clone();
        if let Expr::RegionValue { event, .. } = &e {
            self.region_reads.insert(*event);
        }
        let parameters = self.parameters[id as usize].clone();
        let literal = if parameters.is_empty() && self.observes_string_identity {
            frozen_string_literal(&self.expressions(), ExprId(id))
        } else {
            None
        };
        if let Some((bytes, encoding)) = literal {
            let share = self.literal_borrows.shares_frozen_header(ExprId(id));
            let address = self.frozen_literals.literal(&mut self.data, id, bytes, encoding, share);
            return Ok(format!("(func $e{id} (result i32) (i32.const {address}))\n"));
        }
        self.active_parameters = parameters.iter().copied().collect();
        if let Expr::Iterate {
            array,
            parameter,
            body,
            guard,
            mode,
        } = e
        {
            let definition = self.iterator(id, &array, parameter, &body, guard.as_deref(), mode)?;
            self.active_parameters.clear();
            return Ok(definition);
        }
        if let Expr::ScanOutput { scan, part } = &e {
            let source = self.expressions().scan_source(scan).ok_or("missing scan")?;
            let slot = self.scan_demands.entry(source.0).or_default().observe(*part);
            let scan = self.value(scan)?;
            self.active_parameters.clear();
            return Ok(self.expression_function(id, Code::new(),
                &format!("(call $array_item {scan}(i32.const {slot}))")));
        }
        if let Expr::Scan { array, parameter, previous, history, seed, update, capture, .. } = &e {
            let result = self.scan(id, array, *parameter, *previous, *history, seed.as_deref(), update, capture.as_deref())?;
            self.active_parameters.clear();
            return Ok(result);
        }
        if let Expr::FoldFields { array, parameter, fields } = e {
            let definition = self.fold_fields(id, &array, parameter, &fields)?;
            self.active_parameters.clear();
            return Ok(definition);
        }
        if let Expr::Fold {
            array,
            initial,
            parameter,
            accumulator,
            body,
            halt_on_false,
            halt_on_nil,
        } = e
        {
            let definition = self.fold(
                id,
                &array,
                &initial,
                parameter,
                accumulator,
                &body,
                if halt_on_false { Some(8) } else if halt_on_nil { Some(0) } else { None },
            )?;
            self.active_parameters.clear();
            return Ok(definition);
        }
        let body = if let Some(projection) = Self::projection(&e, ExprId(id)) {
            projection
        } else { match e {
            Expr::TextParameter(key) => {
                if !self.js_target || !crate::wasm_compact::request_gc_enabled() {
                    return Err("link-time text requires string builtins and request GC".into());
                }
                self.js_strings = true;
                let slot = self.js_text.parameter(key);
                format!("(call $js_spill (global.get $js_lit{slot}) (i32.const -1))")
            }
            Expr::AddressText(_) => return Err("Ruby string contents depend on a runtime object address".into()),
            Expr::FiniteStringLookup { key, entries, .. } => self.finite_string_lookup(&key, &entries)?,
            Expr::ClassName { display, .. } => {
                let text = self.value(&Value::text(&display))?;
                if display.is_ascii() {
                    format!("(call $reencode {text} (i32.const 8))")
                } else {
                    format!("(call $copy {text})")
                }
            }
            Expr::WireField { value, index, .. } => {
                self.needs_arrays = true;
                let value = self.value(&value)?;
                format!("(call $array_item {value} (i32.const {index}))")
            }
            Expr::HashFromPairs { pairs } => {
                self.needs_arrays = true;
                self.needs_runtime_hashes = true;
                self.needs_hash_compare = true;
                format!("(call $hash_from_comparison_pairs {})", self.value(&pairs)?)
            }
            Expr::HashSearch { hash, query, kind, .. } => {
                use crate::expr::HashLookupKind::*;
                self.needs_arrays = true;
                self.needs_runtime_hashes = true;
                self.needs_hash_api = true;
                let hash = self.value(&hash)?;
                let query = self.value(&query)?;
                let offset = if kind == Assoc { 4 } else { 8 };
                let entry = format!("(call $runtime_hash_search_ordered {hash} {query} (i32.const {offset}))");
                match kind {
                    Assoc | Rassoc => format!("(call $runtime_hash_entry_pair {entry})"),
                    Key => format!("(call $runtime_hash_entry_key {entry})"),
                    HasValue => format!("(call $bool (i32.ne {entry} (i32.const 0)))"),
                }
            }
            Expr::HashPairs { hash, .. } => {
                self.needs_arrays = true;
                self.needs_hash_format = true;
                self.string_freeze_runtime();
                format!("(call $hash_pair_array {})", self.value(&hash)?)
            }
            Expr::HashValues { hash, keys, .. } => {
                self.needs_arrays = true;
                self.needs_hash_format = true;
                self.string_freeze_runtime();
                let offset = if keys { 4 } else { 8 };
                format!("(call $hash_member_array {} (i32.const {offset}))", self.value(&hash)?)
            }
            Expr::Flatten { value, depth } => {
                self.needs_arrays = true;
                self.string_freeze_runtime();
                self.needs_hash_format = true;
                format!("(call $collection_flatten {} (i32.const {depth}))", self.value(&value)?)
            }
            Expr::StringCharacter { value } => {
                self.needs_string_units = true;
                format!("(call $string_first_character {})", self.value(&value)?)
            }
            Expr::StringOrdinal { value } => {
                self.needs_string_units = true;
                format!("(call $string_ordinal {})", self.value(&value)?)
            }
            Expr::StringUnits { value, mode } => {
                use crate::expr::StringUnitKind::*;
                self.needs_arrays = true;
                self.needs_string_units = true;
                self.needs_string_unit_array = true;
                let mode = match mode { Byte => 0, Character => 1, Codepoint => 2 };
                format!("(call $string_units {} (i32.const {mode}))", self.value(&value)?)
            }
            Expr::DiagnosticText {
                value,
                byte_escapes,
                lowercase_hex,
            } => {
                let value = self.value(&value)?;
                if byte_escapes {
                    self.needs_string_dump = true;
                    let letter = if lowercase_hex { 87 } else { 55 };
                    format!("(call $string_dump {value} (i32.const {letter}))")
                } else {
                    self.needs_string_inspect = true;
                    format!("(call $string_inspect {value})")
                }
            }
            Expr::MatchCapture {
                subject,
                spans,
                indices,
                allow_whole_negative,
                ..
            } => {
                self.needs_arrays = true;
                let subject = self.value(&subject)?;
                let spans = self.value(&spans)?;
                if let [index] = indices.as_slice() {
                    format!("(call $match_capture {subject} {spans} (i64.const {index}) (i32.const {}))",
                        u8::from(allow_whole_negative))
                } else {
                    let indices = Value::Bytes(
                        indices
                            .iter()
                            .flat_map(|i| i.to_le_bytes())
                            .collect::<Vec<_>>()
                            .into(),
                    );
                    let table = self.value(&indices)?;
                    format!("(call $match_captures {subject} {spans} {table})")
                }
            }
            Expr::SpanPairs { value, .. } => {
                self.needs_arrays = true;
                format!("(call $span_pairs {})", self.value(&value)?)
            }
            Expr::CaptureList { subject, spans } => {
                self.needs_arrays = true;
                format!(
                    "(call $capture_list {} {})",
                    self.value(&subject)?,
                    self.value(&spans)?
                )
            }
            Expr::ArrayWindow { array, start, count } => {
                self.needs_arrays = true;
                self.needs_array_slices = true;
                format!("(call $array_window {} {} {})",
                        self.value(&array)?, self.array_i32(&start)?, self.array_i32(&count)?)
            }
            Expr::ArrayEdit { array, edit } => {
                use crate::expr::ArrayEdit;
                self.needs_arrays = true;
                match std::rc::Rc::unwrap_or_clone(edit) {
                    ArrayEdit::Clear => "(call $array_new (i32.const 0))".into(),
                    ArrayEdit::Pop => {
                        self.needs_array_edits = true;
                        format!("(call $array_pop_version {})", self.value(&array)?)
                    }
                    ArrayEdit::Reverse => {
                        self.needs_array_transforms = true;
                        format!("(call $array_reverse {})", self.value(&array)?)
                    }
                    ArrayEdit::UniqueIntegers => {
                        self.needs_array_transforms = true;
                        format!("(call $array_uniq_integers {})", self.value(&array)?)
                    }
                    ArrayEdit::Rotate(count) => {
                        self.needs_array_transforms = true;
                        let count = match count.small() {
                            Ok(count) => format!("(i64.const {count})"),
                            Err(_) => format!("(i64.load offset=8 {})", self.value(&count)?),
                        };
                        format!("(call $array_rotate {} {count})", self.value(&array)?)
                    }
                    ArrayEdit::Set { index, item, .. } => {
                        self.needs_array_edits = true;
                        let index = self.array_i32(&index)?;
                        format!("(call $array_set_version {} {index} {})",
                                self.value(&array)?, self.value(&item)?)
                    }
                    ArrayEdit::Splice { start, count, replacement, .. } => {
                        self.needs_array_slices = true;
                        let replacement = self.value(&replacement.unwrap_or(Value::Nil))?;
                        format!("(call $array_splice {} {} {} {replacement})",
                                self.value(&array)?, self.array_i32(&start)?, self.array_i32(&count)?)
                    }
                    ArrayEdit::Append(values) => self.concat_array(&array, &values)?,
                    ArrayEdit::Replace(value) => format!("(call $array_clone {})", self.value(&value)?),
                }
            }
            Expr::ArrayWithPrefix { original, prefix } => {
                self.needs_arrays = true;
                self.needs_array_prefix = true;
                let original = self.value(&original)?;
                let prefix = self.value(&prefix)?;
                format!("(call $array_with_prefix {original} {prefix})")
            }
            Expr::SharedArrayContents { array, .. } => {
                self.needs_arrays = true;
                format!("(i32.load offset=8 {})", self.value(&array)?)
            }
            Expr::ArrayCopy { value } => {
                self.needs_arrays = true;
                format!("(call $array_clone {})", self.value(&value)?)
            }
            Expr::StringFrozen { value } => {
                self.string_freeze_runtime();
                format!("(call $bool (call $string_frozen {}))", self.value(&value)?)
            }
            Expr::CollectionFrozen { value } => {
                format!("(call $bool (i32.and (i32.shr_u (i32.load {}) (i32.const 8)) (i32.const 1)))", self.value(&value)?)
            }
            Expr::InstanceView { row, .. } => self.value(&row)?,
            Expr::LoadField { row, field, .. } => {
                let index = self.instances.access(&self.expressions(), &row, &field).ok_or("missing instance read in storage plan")?;
                self.needs_arrays = true;
                format!("(call $array_item {} (i32.const {index}))", self.value(&row)?)
            }
            Expr::SamePointer { left, right } => format!(
                "(call $bool (i32.eq {} {}))", self.value(&left)?, self.value(&right)?,
            ),
            Expr::EncodingIs { value, encoding } => {
                let tag = 3 | ((encoding as u32) << 8);
                format!(
                    "(call $bool (i32.eq (i32.load16_u {})(i32.const {tag})))",
                    self.value(&value)?
                )
            }
            Expr::CharClassIndex { value, mask, position } => {
                self.needs_byte_masks = true;
                self.needs_arrays = true;
                format!("(call $char_class_index {} {} (i64.load offset=8 {}))",
                    self.value(&value)?, self.value(&mask)?, self.value(&position)?)
            }
            Expr::StringIndex {
                value,
                needle,
                start,
                offset,
            } => {
                let position = self.string_index_position(&value, &needle, start, offset.as_deref())?;
                format!("(call $character_position_value {position})")
            }
            Expr::StringSplice { value, replacement, span } => {
                self.needs_string_edits = true;
                let source = self.value(&value)?;
                let replacement = self.value(&replacement)?;
                match span {
                    crate::expr::StringEditSpan::Index { start, count, bytes } => {
                        let start = self.integer_operand(&start)?;
                        let count = self.integer_operand(&count)?;
                        format!("(call $string_splice_index {source} {replacement} {start} {count} (i32.const {}))", u8::from(bytes))
                    }
                    crate::expr::StringEditSpan::Match { needle } => {
                        format!("(call $string_splice_match {source} {replacement} {})", self.value(&needle)?)
                    }
                }
            }
            Expr::StringSetByte { value, index, byte } => {
                self.needs_string_edits = true;
                format!(
                    "(call $string_setbyte_copy {} {} {})",
                    self.value(&value)?,
                    self.integer_operand(&index)?,
                    self.integer_operand(&byte)?,
                )
            }
            Expr::StringSearch { value, needle, offset, reverse } => {
                self.needs_string_search = true;
                let offset = self.integer_operand(&offset)?;
                let search = if reverse { "string_rindex" } else { "string_index" };
                format!(
                    "(call ${search} {} {} {offset})",
                    self.value(&value)?,
                    self.value(&needle)?
                )
            }
            Expr::StringRange {
                value,
                start,
                end,
                inclusive,
                bytes,
            } => {
                let start = self.integer_operand(&start)?;
                let end = self.integer_operand(&end)?;
                format!(
                    "(call $string_range {} {start}{end}(i32.const {})(i32.const {}))",
                    self.value(&value)?,
                    u8::from(inclusive),
                    u8::from(bytes)
                )
            }
            Expr::SharedEmptyArray => {
                self.needs_runtime_hashes = true;
                self.needs_arrays = true;
                format!("(call $runtime_shared_array_new)")
            }
            Expr::ArrayLiteral { items } => {
                self.needs_arrays = true;
                let size = items.len();
                let frames = self.frame_files.is_some() && self.expressions().source_frames.contains(&ExprId(id));
                if size >= 3 && items.iter().all(|item| {
                    matches!(item, Value::Nil | Value::Bool(_) | Value::Integer(_) | Value::Bytes(_))
                }) {
                    let table = if frames {
                        let cells = items.iter().map(|item| self.frame_constant(item)).collect::<R<_>>()?;
                        self.frame_files.as_mut().unwrap().push_cells(cells)
                    } else {
                        let mut cells = Vec::with_capacity(size * 4);
                        for item in items.iter() {
                            cells.extend(self.constant(item)?.to_le_bytes());
                        }
                        self.raw_bytes(cells)?
                    };
                    let code = format!("(call $array_from_data {table}(i32.const {size}))");
                    let definition = self.expression_function(id, Code::new(), &code);
                    self.active_parameters.clear();
                    return Ok(definition);
                }
                let mut code = format!(
                    "(local.set $array (call $array_new (i32.const {size})))\
                     (i32.store offset=4 (local.get $array)(i32.const {size}))"
                );
                // A fresh dense array is private until this expression returns.
                // Wasm evaluates call arguments left to right, including the last partial batch.
                let batch = if size >= 32 { 8 } else { 1 };
                if batch == 8 && !self.array_store_eight {
                    self.array_store_eight = true;
                    self.host_functions.push_str(include_str!("array_literal_store.wat"));
                }
                for (group, chunk) in items.chunks(batch).enumerate() {
                    let index = group * batch;
                    let values = chunk.iter().map(|item| {
                        if frames && matches!(item, Value::Bytes(_)) {
                            Ok(self.frame_constant(item)?.wat())
                        } else {
                            self.value(item)
                        }
                    }).collect::<R<Vec<_>>>()?;
                    if chunk.len() == 8 {
                        code.push_str(&format!(
                            "(call $array_store_eight (i32.add (local.get $array) (i32.const {})) {})",
                            8 + index * 4, values.into_iter().collect::<Code>(),
                        ));
                    } else {
                        for (slot, value) in (index..).zip(values) {
                            code.push_str(&format!("(call $array_put (local.get $array)(i32.const {slot}) {value})"));
                        }
                    }
                }
                code.push_str("(local.get $array)");
                let definition = self.expression_function(id, "(local $array i32)", &code);
                self.active_parameters.clear();
                return Ok(definition);
            }
            Expr::ArrayConcat { left, right } => {
                self.needs_arrays = true;
                self.concat_array(&left, &right)?
            }
            Expr::BacktracePrefix { items, tail, .. } => {
                self.needs_backtraces = true;
                self.needs_arrays = true;
                let count = items.len();
                let table = if items.is_empty() {
                    "(i32.const 0)".into()
                } else if self.frame_files.is_some() {
                    let cells = items.iter().map(|item| self.frame_constant(item)).collect::<R<_>>()?;
                    self.frame_files.as_mut().unwrap().push_cells(cells)
                } else {
                    let mut cells = Vec::with_capacity(count * 4);
                    for item in &items {
                        cells.extend(self.constant(item)?.to_le_bytes());
                    }
                    self.raw_bytes(cells)?
                };
                format!("(call $backtrace_prefix {table} (i32.const {count}) {})", self.value(&tail)?)
            }
            Expr::BacktraceConcat { left, right } => {
                self.needs_backtraces = true;
                self.needs_arrays = true;
                format!("(call $backtrace_concat {} {})", self.value(&left)?, self.value(&right)?)
            }
            Expr::ReadBacktrace { value } => {
                self.needs_backtraces = true;
                self.needs_arrays = true;
                format!("(call $backtrace_read {})", self.value(&value)?)
            }
            Expr::TypeTest { value, accepted } => {
                format!("(call $bool {})", self.class_condition(&value, accepted)?)
            }
            Expr::StackEmpty { .. } => {
                self.needs_arrays = true;
                "(call $stack_empty)".into()
            }
            Expr::StackPush { stack, item } => {
                self.needs_arrays = true;
                format!(
                    "(call $stack_push {} {})",
                    self.value(&stack)?,
                    self.value(&item)?
                )
            }
            Expr::StackPop { stack } => {
                self.needs_arrays = true;
                format!("(call $stack_pop {})", self.value(&stack)?)
            }
            Expr::CalendarTime {
                seconds,
                offset,
                separator,
            } => {
                self.needs_time = true;
                let seconds = self.value(&seconds)?;
                let offset = self.value(&offset)?;
                format!("(call $calendar_time (i64.load offset=8 {seconds})(i64.load offset=8 {offset})(i32.const {separator}))")
            }
            Expr::DecimalCompare {
                value,
                limit,
                relation,
            } => {
                let value = self.value(&value)?;
                let relation = match relation {
                    PureOp::Equal => "i64.eq",
                    PureOp::Less => "i64.lt_s",
                    PureOp::LessEqual => "i64.le_s",
                    PureOp::Greater => "i64.gt_s",
                    PureOp::GreaterEqual => "i64.ge_s",
                    _ => return Err("invalid decimal relation".into()),
                };
                format!("(call $bool ({relation} (call $decimal_compare_value {value})(i64.const {limit})))")
            }
            Expr::InputLength { value } => {
                let value = self.value(&value)?;
                format!("(call $integer (call $parse_decimal {value} (i64.const -9223372036854775808)(i32.const 1)))")
            }
            Expr::FiniteMatch {
                value,
                table,
                start,
                end,
                spans,
            } => {
                self.needs_arrays = true;
                let value = self.value(&value)?;
                let compact = matches!(&table, Value::Bytes(bytes) if bytes.starts_with(&u32::MAX.to_le_bytes()));
                let table = self.value(&table)?;
                if compact {
                    if !self.needs_finite_match_trie {
                        self.host_functions.push_str(include_str!("regexp_finite_trie.wat"));
                        self.needs_finite_match_trie = true;
                    }
                    format!("(call $compact_finite_match {value} (i32.add {table}(i32.const 8))(i32.const {})(i32.const {}))", u8::from(end == 2), u8::from(spans))
                } else {
                    format!("(call $finite_match {value} (i32.add {table}(i32.const 8))(i32.const {start})(i32.const {end})(i32.const {}))", u8::from(spans))
                }
            }
            Expr::DfaSpans {
                value,
                table,
                states,
                columns,
            } => {
                self.needs_arrays = true;
                self.needs_binary_dfa = true;
                let value = self.value(&value)?;
                let table = self.value(&table)?;
                format!("(call $binary_dfa_spans {value}(i32.add {table}(i32.const 8))(i32.const {states})(i32.const {columns}))")
            }
            Expr::DfaTest { value, table, states, columns } => {
                self.needs_text_dfa = true;
                let value = self.value(&value)?;
                let table = self.value(&table)?;
                format!("(call $bool (call $text_dfa_test {value}(i32.add {table}(i32.const 8))(i32.const {states})(i32.const {columns})))")
            }
            Expr::LookaheadSpans { value, table } => {
                self.needs_arrays = true;
                self.needs_lookahead = true;
                let value = self.value(&value)?;
                let table = self.value(&table)?;
                format!("(call $lookahead_spans {value}(i32.add {table}(i32.const 8)))")
            }
            Expr::PrefixCaptureSpans { value, table, newline, allow_empty } => {
                self.needs_arrays = true;
                self.needs_prefix_capture = true;
                let value = self.value(&value)?;
                let table = self.value(&table)?;
                format!("(call $prefix_capture_spans {value} (i32.add {table} (i32.const 8)) (i32.const {}) (i32.const {}))", u8::from(newline), u8::from(allow_empty))
            }
            Expr::AffixCaptureSpans { value, table, newline, allow_empty } => {
                self.needs_arrays = true;
                self.needs_prefix_capture = true; // Shared span constructor.
                self.needs_affix_capture = true;
                let value = self.value(&value)?;
                let table = self.value(&table)?;
                format!("(call $affix_capture_spans {value} (i32.add {table} (i32.const 8)) (i32.const {}) (i32.const {}))", u8::from(newline), u8::from(allow_empty))
            }
            Expr::ByteMaskSpans {
                value,
                table,
                capture,
            } => {
                self.needs_arrays = true;
                self.needs_byte_masks = true;
                let value = self.value(&value)?;
                let Value::Bytes(masks) = &table else {
                    return Err("byte regexp masks must be static".into());
                };
                let width = masks.len() / 32;
                let table = self.value(&table)?;
                format!("(call $byte_mask_spans {value}(i32.add {table}(i32.const 8))(i32.const {width})(i32.const {}))",
                    u8::from(capture))
            }
            Expr::DotStarSpans {
                value,
                prefix,
                dot_all,
                final_newline,
            } => {
                self.needs_arrays = true;
                let value = self.value(&value)?;
                let prefix = if prefix.is_empty() {
                    "(i32.const 0)".into()
                } else {
                    self.value(&Value::Bytes(prefix.into()))?
                };
                format!(
                    "(call $dotstar_spans {value} {prefix} (i32.const {})(i32.const {}))",
                    u8::from(dot_all),
                    u8::from(final_newline)
                )
            }
            Expr::LineLiteralSpans { value, literal } => {
                self.needs_arrays = true;
                self.needs_binary_dfa = true;
                let subject = self.value(&value)?;
                let literal = self.value(&Value::Bytes(literal.into()))?;
                format!("(call $line_literal_spans {subject} {literal})")
            }
            Expr::WordSlashSpans { value } => {
                self.needs_arrays = true;
                self.needs_binary_dfa = true;
                format!("(call $word_slash_spans {})", self.value(&value)?)
            }
            Expr::Substitute {
                value,
                pattern,
                replacement,
                fold_ascii,
                global,
            } => {
                self.needs_arrays = true;
                let value = self.value(&value)?;
                let pattern = self.value(&pattern)?;
                let replacement = self.value(&replacement)?;
                format!("(call $substitute {value} {pattern} {replacement} (i32.const {})(i32.const {}))", u8::from(fold_ascii), u8::from(global))
            }
            Expr::FirstSubstitute {
                value,
                spans,
                replacement,
            } => {
                self.needs_arrays = true;
                self.needs_first_substitution = true;
                format!(
                    "(call $first_substitute {} {} {})",
                    self.value(&value)?,
                    self.value(&spans)?,
                    self.value(&replacement)?
                )
            }
            Expr::TableMatched { value, table } => {
                let value = self.value(&value)?;
                let table = self.substitution_table(&table)?;
                format!("(call $bool (call $table_matched {value} (i32.add {table}(i32.const 8))))")
            }
            Expr::TranslateAscii {
                value,
                table,
                unicode,
                ..
            } => {
                let value = self.value(&value)?;
                let table = self.substitution_table(&table)?;
                format!(
                    "(call $translate_ascii {value} (i32.add {table}(i32.const 8)) (i32.const {}))",
                    u8::from(unicode)
                )
            }
            Expr::AsciiStringOp { value, from, to } => {
                self.needs_ascii_string_ops = true;
                let value = self.value(&value)?;
                if let Some(to) = to {
                    format!("(call $ascii_tr {value} (i32.const {from})(i32.const {to}))")
                } else {
                    format!("(call $ascii_count {value} (i32.const {from}))")
                }
            }
            Expr::TextLoop { input, program, key } => {
                // The field is memoized once per RubyState. Content writes
                // require a byte snapshot comparison. A retag alone is
                // detected by comparing the current encoding on each hit.
                let stable = {
                    let arena = self.expressions();
                    !arena.shared_string_writes && crate::branch_facts::field(&arena, &input).is_some()
                };
                let function = self.text_loop(program, stable)?;
                format!("(call $text_loop{function} {} (i32.const {key}))", self.value(&input)?)
            }
            Expr::HexSubstitute { value } => {
                self.needs_arrays = true;
                self.needs_hex_substitution = true;
                format!("(call $hex_substitute {})", self.value(&value)?)
            }
            Expr::TableSubstitute { value, table, line_start } => {
                let byte_table = match &table {
                    Value::Bytes(bytes) if !line_start => crate::regexp_finite::byte_replacement_table(bytes.as_slice()),
                    _ => None,
                };
                let value = self.value(&value)?;
                if let Some((byte_table, ascii)) = byte_table {
                    self.needs_arrays = true;
                    self.needs_byte_substitution = true;
                    let ascii = ascii && self.js_target;
                    self.needs_js_byte_substitution |= ascii;
                    let table = self.raw_bytes(byte_table)?;
                    format!("(call $byte_substitute {value} {table} (i32.const {}))", u8::from(ascii))
                } else {
                    let table = self.substitution_table(&table)?;
                    format!("(call $table_substitute {value} (i32.add {table}(i32.const 8)) (i32.const {}))", u8::from(line_start))
                }
            }
            Expr::SplitSpans { value } => {
                self.needs_arrays = true;
                format!("(call $split_spans {})", self.value(&value)?)
            }
            Expr::SplitFields { value, .. } => self.value(&value)?,
            Expr::Split {
                value,
                separator,
                limit,
                delimiter,
            } => {
                self.needs_arrays = true;
                self.needs_split_views = self.frame_files.is_some();
                let value = self.value(&value)?;
                if let Some(byte) = split_byte(&separator, delimiter) {
                    format!("(call $split_literal_byte {value} (i32.const {byte})(i32.const {limit})(i32.const 0))")
                } else {
                    let web_split = delimiter == 0
                        && matches!(&separator, Value::Bytes(bytes) if bytes.len() > 1);
                    let separator = self.value(&separator)?;
                    if web_split {
                        self.needs_string_split = true;
                        if limit == 0 {
                            format!("(call $web_string_split {value} {separator})")
                        } else {
                            format!("(call $web_string_split_limit {value} {separator} (i64.const {limit}))")
                        }
                    } else {
                        format!("(call $split {value} {separator} (i32.const {limit})(i32.const {delimiter}))")
                    }
                }
            }
            Expr::HashLookup {
                hash,
                key,
                contains,
            } => self.hash_lookup(&hash, &key, contains)?,
            Expr::IvarDecimalSnapshot { source } => {
                format!("(call $copy {})", self.value(&source)?)
            }
            Expr::RegionPack { items } => {
                let size = items.len() * 4;
                let mut code = format!("(local.set $pack (call $alloc (i32.const {size})))");
                for (index, item) in items.iter().enumerate() {
                    let offset = index * 4;
                    code.push_str(&format!("(i32.store offset={offset} (local.get $pack) {})", self.value(item)?));
                }
                code.push_str("(local.get $pack)");
                let definition = self.expression_function(id, "(local $pack i32)", &code);
                self.active_parameters.clear();
                return Ok(definition);
            }
            Expr::RegionValue { event, field, .. } => match field {
                Some(field) => format!("(i32.load offset={} (global.get $region{event}))", field * 4),
                None => unreachable!("handled by projection"),
            },
            Expr::NativeErrorField { pointer, field, .. } => {
                format!("(i32.load offset={} {})", (field - 1) * 4, self.value(&pointer)?)
            }
            Expr::NativeErrorIn { status, accepted } => {
                format!("(call $bool {})", self.native_status_test(&status, accepted)?)
            }
            Expr::NativeValue { event, field, .. } => match field {
                0 | 4 => unreachable!("handled by projection"),
                1 => format!("(call $integer (i64.extend_i32_u {}))", self.native_status_operand(event)),
                2 | 3 => format!("(i32.load offset={} (global.get $hr{event}))", (field - 1) * 4),
                _ => return Err("unknown recursive result field".into()),
            },
            Expr::ResponseField { packed, index, .. } => {
                self.needs_arrays = true;
                let packed = self.value(&packed)?;
                let code = format!(
                    "(local.set $tuple {packed})
                     (if (i32.eq (i32.load (local.get $tuple))(i32.const 8))
                      (then (local.set $tuple (i32.load offset=8 (local.get $tuple)))))
                     (call $array_at (local.get $tuple) (i64.const {index}))"
                );
                let definition = self.expression_function(id, "(local $tuple i32)", &code);
                self.active_parameters.clear();
                return Ok(definition);
            }
            Expr::SavedHash(object) => self.value(&Value::Dynamic { id: ExprId(id), types: Types::HASH })
                .map_err(|error| format!("saved Hash {object:?}: {error}"))?,
            Expr::SavedArray(object) => self.value(&Value::Dynamic { id: ExprId(id), types: Types::ARRAY })
                .map_err(|error| format!("saved Array {object}: {error}"))?,
            Expr::KnownBytes { value, .. } => self.value(&value)?,
            Expr::Field(_) | Expr::Encoded { request_input: true, .. } => self.input_field(ExprId(id), true)?
                .ok_or("request field missing")?,
            Expr::Encoded { value, encoding, .. } => {
                let v = self.value(&value)?;
                if self.memoize_binary_body(ExprId(id)) {
                    self.active_parameters.clear();
                    return Ok(format!("(func $e{id} (result i32) (call $binary_request_body {v}))\n"));
                }
                format!("(call $reencode {v} (i32.const {}))", encoding as u32)
            }
            Expr::Copy { value } => {
                let v = if self.frame_files.is_some() && matches!(value, Value::Bytes(_))
                    && self.expressions().source_frames.contains(&ExprId(id))
                {
                    self.frame_constant(&value)?.wat()
                } else {
                    self.value(&value)?
                };
                format!("(call $copy {v})")
            }
            Expr::ScanRead { history, position, .. } => {
                let buffer = self.value(&history)?;
                let position = self.integer_operand(&position)?;
                scan::read(&buffer, &position, false)
            }
            Expr::Select { test, yes, no } => {
                let (t, y, n) = (self.condition(&test)?, self.value(&yes)?, self.value(&no)?);
                format!("(if (result i32) {t}(then {y})(else {n}))")
            }
            Expr::Apply { op, args } => if let Some(join) = self.backtrace_join(op, &args)? {
                join
            } else if op == PureOp::Concat && self.js_target && (self.js_strings || !self.input_fields.is_empty()) {
                self.text_concat(&args, false)?
            } else if let Some(width) = match op {
                PureOp::ByteSize | PureOp::Empty => self.text_width(&args[0])?,
                _ => None,
            } {
                if op == PureOp::Empty {
                    format!("(call $bool (i32.eqz {width}))")
                } else {
                    format!("(call $integer (i64.extend_i32_u {width}))")
                }
            } else if let Some(length) = (op == PureOp::CharacterLength).then(|| self.text_length(&args[0])).flatten() {
                format!("(call $integer (i64.extend_i32_u {length}))")
            } else if let PureOp::EditPredicate { key } = op {
                if !crate::wasm_compact::request_gc_enabled() || std::env::var_os("CHIBURU_EDIT_SESSION").is_none() {
                    return Err("unlinked edit predicate outside editor".into());
                }
                self.edit_predicates.insert(key);
                let left = self.integer_operand(&args[0])?;
                let right = self.integer_operand(&args[1])?;
                format!("(call $bool (call $edit_{key} {left} {right}))")
            } else if op == PureOp::Equal && self.index_comparison(&args[0], &args[1]) {
                format!("(call $bool (i64.eq {} {}))", self.integer_operand(&args[0])?, self.integer_operand(&args[1])?)
            } else if op == PureOp::ToString && expr::types(&args[0]) == Some(Types::INT) {
                format!("(call $integer_text {})", self.integer_operand(&args[0])?)
            } else if op == PureOp::StringRepeat {
                self.needs_string_repeat = true;
                let source = self.value(&args[0])?;
                let count = self.integer_operand(&args[1])?;
                format!("(call $string_repeat {source} {count})")
            } else if matches!(op, PureOp::CharSlice | PureOp::Slice) {
                let source = self.value(&args[0])?;
                let start = self.integer_operand(&args[1])?;
                let count = args.get(2).map(|n| self.integer_operand(n))
                    .transpose()?.unwrap_or_else(|| "(i64.const 1)".into());
                if op == PureOp::Slice {
                    format!("(call $byteslice {source} {start} {count})")
                } else {
                    format!("(call $char_slice {source} {start} {count} (i32.const {}))", u8::from(args.len() == 2))
                }
            } else {
                if matches!(op, PureOp::Add | PureOp::Subtract | PureOp::Multiply) {
                    let bounds = self
                        .app
                        .plan
                        .expressions
                        .borrow()
                        .integer_interval(
                            &Value::Dynamic {
                                id: ExprId(id),
                                types: crate::expr::Types::INT,
                            },
                            4096,
                        )
                        .ok_or("Integer interval not proven")?;
                    if bounds.0 < i64::MIN as i128 || bounds.1 > i64::MAX as i128 {
                        return Err("Integer operation needs bigint runtime".into());
                    }
                }
                let mut args = args;
                if matches!(op, PureOp::ByteSize | PureOp::Empty) {
                    let (source, count) = crate::scalar_objects::length_source(&self.expressions(), &args[0]);
                    args[0] = source;
                    self.scalar_header_loads += count;
                }
                let v = args.iter().map(|a| self.value(a)).collect::<R<Vec<_>>>()
                    .map_err(|error| format!("{error} in {op:?}"))?;
                let a = &v[0];
                let b = v.get(1).cloned().unwrap_or_default();
                match op {
                    PureOp::Equal => format!("(call $bool {})", self.text_equal(&args[0], &args[1], a, &b)),
                    PureOp::Truth => format!("(call $bool (call $truth {a}))"),
                    PureOp::Not => format!("(call $bool (i32.eqz (call $truth {a})))"),
                    PureOp::RequestRead { encoding, presence } => {
                        if presence {
                            format!("(call $bool (i32.ne (call $read_field {a}(i32.const -1))(i32.const 0)))")
                        } else {
                            format!("(call $read_field {a}(i32.const {}))", encoding as u32)
                        }
                    }
                    PureOp::IsNil => format!("(call $bool (i32.eqz {a}))"),
                    PureOp::ToString if expr::types(&args[0]).is_some_and(|ty| ty.contains(Types::SYMBOL)) => {
                        self.needs_symbol_text = true;
                        format!("(call $scalar_or_symbol_text {a})")
                    }
                    PureOp::ToString => format!("(call $to_s {a})"),
                    PureOp::SymbolText => { self.needs_symbol_text = true; format!("(call $symbol_text {a})") },
                    PureOp::StringSymbol => { self.needs_symbol_text = true; format!("(call $string_symbol {a})") },
                    PureOp::Concat => format!("(call $concat {a} {b})"),
                    PureOp::PathJoin => format!("(call $path_join {a} {b})"),
                    PureOp::Add | PureOp::Subtract | PureOp::Multiply | PureOp::GuardedMultiply | PureOp::BitXor => format!(
                        "(call $integer ({} (i64.load offset=8 {a})(i64.load offset=8 {b})))",
                        match op {
                            PureOp::Add => "i64.add",
                            PureOp::Subtract => "i64.sub",
                            PureOp::BitXor => "i64.xor",
                            _ => "i64.mul",
                        }
                    ),
                    PureOp::Divide | PureOp::Modulo => {
                        self.needs_integer_limits = true;
                        let function = if op == PureOp::Divide { "int61_divide" } else { "int61_modulo" };
                        format!("(call $integer (call ${function} (i64.load offset=8 {a})(i64.load offset=8 {b})))")
                    }
                    PureOp::Absolute => {
                        self.needs_integer_limits = true;
                        format!("(call $integer (call $int61_abs (i64.load offset=8 {a})))")
                    }
                    PureOp::Int61Fits => {
                        self.needs_integer_limits = true;
                        format!("(call $bool (call $int61_fits (i64.load offset=8 {a})))")
                    }
                    PureOp::ParseInteger { radix, strict } => {
                        self.needs_strict_integer = true;
                        format!("(call $parse_integer {a} (i32.const {radix}) (i32.const {}))", i32::from(strict))
                    }
                    PureOp::ExactDecimal => {
                        format!("(call $integer (call $decimal_compare_value {a}))")
                    }
                    PureOp::Int61ProductFits => {
                        self.needs_integer_limits = true;
                        format!("(call $bool (call $int61_product_fits (i64.load offset=8 {a})(i64.load offset=8 {b})))")
                    }
                    PureOp::BoundedInteger { .. } | PureOp::KnownIntegers(_) => a.clone(),
                    PureOp::Less | PureOp::LessEqual | PureOp::Greater | PureOp::GreaterEqual => {
                        format!(
                            "(call $bool ({} (i64.load offset=8 {a})(i64.load offset=8 {b})))",
                            match op {
                                PureOp::Less => "i64.lt_s",
                                PureOp::LessEqual => "i64.le_s",
                                PureOp::Greater => "i64.gt_s",
                                _ => "i64.ge_s",
                            }
                        )
                    }
                    PureOp::CharacterLength => {
                        let count = self.character_length(&args[0], a);
                        format!("(call $integer (i64.extend_i32_u {count}))")
                    }
                    PureOp::ByteSize | PureOp::ArrayLength => {
                        format!("(call $integer (i64.extend_i32_u (i32.load offset=4 {a})))")
                    }
                    PureOp::CountByte(byte) => format!(
                        "(call $integer (i64.extend_i32_u (call $count_byte {a} (i32.const {byte}))))"
                    ),
                    PureOp::ByteSliceOne => format!(
                        "(if (result i32) (i64.eq (i64.load offset=8 {b})(i64.extend_i32_u (i32.load offset=4 {a}))) (then (i32.const 0)) (else (call $byteslice {a} (i64.load offset=8 {b})(i64.const 1))))"
                    ),
                    PureOp::LineEnd=>format!("(call $integer (i64.extend_i32_u (call $line_end {a} (i64.load offset=8 {b}))))"),
                    PureOp::GetByte=>format!("(call $byte_at {a} (i64.load offset=8 {b}))"),
                    PureOp::StartsWith|PureOp::EndsWith|PureOp::Include=>format!("(call $bool (call $contains {a} {b} (i32.const {})))",match op{PureOp::StartsWith=>0,PureOp::EndsWith=>1,_=>2}),
                    PureOp::Strip | PureOp::LStrip | PureOp::RStrip => {
                        self.needs_arrays = true;
                        self.needs_string_web = true;
                        let mut mode = match op {
                            PureOp::LStrip => 1,
                            PureOp::RStrip => 2,
                            _ => 3,
                        };
                        if mode & 2 != 0 && args.get(1) != Some(&Value::Bool(true)) { mode |= 4; }
                        format!("(call $web_string_trim {a} (i32.const {mode}))")
                    }
                    PureOp::Sha256Hex => {
                        self.needs_sha256 = true;
                        let table = self.raw_bytes(crate::extension_adapters::sha256_table())?;
                        format!("(call $sha256_hex {a} {table})")
                    }
                    PureOp::Base64Encode { line, mode } => {
                        self.needs_base64_codec = true;
                        format!("(call $codec_base64_encode {a} (i32.const {line})(i32.const {mode}))")
                    }
                    PureOp::Base64Decode { mode } => {
                        self.needs_base64_codec = true;
                        format!("(call $codec_base64_decode {a} (i32.wrap_i64 (i64.load offset=8 {b}))(i32.const {mode}))")
                    }
                    PureOp::Base64End => {
                        self.needs_base64_codec = true;
                        format!("(call $codec_base64_end {a} (i32.wrap_i64 (i64.load offset=8 {b})))")
                    }
                    PureOp::PackUnicode => {
                        self.needs_pack_unicode = true;
                        format!("(call $pack_unicode (i32.load offset=8 {a}))")
                    }
                    PureOp::PackInteger { width, big } => {
                        self.needs_arrays = true;
                        self.needs_binary_integer_codec = true;
                        format!("(call $codec_pack_integer (i64.load offset=8 {a})(i32.const {width})(i32.const {}))", u8::from(big))
                    }
                    PureOp::UnpackIntegers { width, big, signed, count } => {
                        self.needs_arrays = true;
                        self.needs_binary_integer_codec = true;
                        format!("(call $codec_unpack_integers {a} (i32.wrap_i64 (i64.load offset=8 {b}))(i32.const {count})(i32.const {width})(i32.const {})(i32.const {}))",
                            u8::from(big), u8::from(signed))
                    }
                    PureOp::StringLines { chomp } => {
                        self.needs_arrays = true;
                        self.needs_string_lines = true;
                        format!("(call $string_lines {a} {b} (i32.const {}))", u8::from(chomp))
                    }
                    PureOp::StringSplitLimit => {
                        self.needs_arrays = true;
                        self.needs_string_split = true;
                        format!("(call $web_string_split_limit {a} {b} (i64.load offset=8 {}))", v[2])
                    }
                    PureOp::StringDeleteEdge { suffix } => {
                        self.needs_arrays = true;
                        self.needs_string_web = true;
                        format!("(call $web_string_delete_edge {a} {b} (i32.const {}))", u8::from(suffix))
                    }
                    PureOp::MatchPrefix | PureOp::MatchSuffix | PureOp::MatchLastGroup => {
                        self.needs_arrays = true;
                        if op == PureOp::MatchLastGroup {
                            format!("(call $match_last_group {a} {b})")
                        } else {
                            format!("(call $match_side {a} {b} (i32.const {}))", u8::from(op == PureOp::MatchSuffix))
                        }
                    }
                    PureOp::StringScrub | PureOp::StringReverse | PureOp::StringReverseShort |
                    PureOp::StringChopLength | PureOp::StringChompLength => {
                        self.needs_string_boundaries = true;
                        match op {
                            PureOp::StringScrub => format!("(call $string_scrub {a} {b})"),
                            PureOp::StringReverse => format!("(call $string_reverse {a})"),
                            PureOp::StringReverseShort => format!("(call $bool (call $string_reverse_short {a}))"),
                            PureOp::StringChopLength => format!("(call $integer (i64.extend_i32_u (call $string_chop_length {a})))"),
                            PureOp::StringChompLength => format!("(call $integer (i64.extend_i32_u (call $string_chomp_length {a} {b})))"),
                            _ => unreachable!("String boundary operation"),
                        }
                    }
                    PureOp::StringSuccessor => {
                        self.needs_string_successor = true;
                        self.needs_string_boundaries = true;
                        format!("(call $string_successor {a})")
                    }
                    PureOp::UnicodeCase { upper } => {
                        let mode = usize::from(upper);
                        self.unicode_case_modes[mode] = true;
                        format!("(call $unicode_case_mode_{mode} {a})")
                    }
                    PureOp::ValidEncoding | PureOp::AsciiOnly =>
                        format!("(call $bool {})", self.string_test(&args[0], op, Some(a))?),
                    PureOp::CapitalizeAscii | PureOp::SwapcaseAscii => {
                        self.needs_ascii_case_variants = true;
                        format!("(call $ascii_case_variant {a} (i32.const {}))",
                            u8::from(op == PureOp::SwapcaseAscii))
                    }
                    PureOp::Upcase | PureOp::Downcase => {
                        self.needs_ascii_string_ops = true;
                        format!("(call $ascii_case {a} (i32.const {}))", u8::from(op == PureOp::Upcase))
                    }
                    PureOp::StringOrder | PureOp::StringNeedleSlice => {
                        self.needs_string_search = true;
                        let function = if op == PureOp::StringOrder {
                            "string_order"
                        } else {
                            "string_needle_slice"
                        };
                        format!("(call ${function} {a} {b})")
                    }
                    PureOp::StringHash => {
                        self.needs_string_hash = true;
                        format!("(call $string_hash {a})")
                    }

                    PureOp::IntegerHash => {
                        self.needs_collection_integer_hash = true;
                        format!("(call $integer (i64.extend_i32_u (call $collection_integer_hash (i64.load offset=8 {a}))))")
                    }
                    PureOp::CollectionHashMix { shift } => format!(
                        "(call $integer (i64.xor (i64.load offset=8 {a})(i64.extend_i32_u (i32.shl (i32.load offset=8 {b})(i32.const {shift})))))"
                    ),
                    PureOp::RangeHash { exclusive } => format!(
                        "(call $integer (i64.add (i64.xor (i64.load offset=8 {a})(i64.load offset=8 {b}))(i64.const {})))",
                        u8::from(exclusive)
                    ),
                    PureOp::ScalarArrayHash { elements } => {
                        self.needs_arrays = true;
                        self.needs_collection_integer_hash |= elements.contains(Types::INT);
                        self.needs_string_hash |= elements.contains(Types::BYTES);
                        self.collection_array_hash_domains.insert(elements.0);
                        format!("(call $collection_array_hash_{} {a})", elements.0)
                    }

                    PureOp::Octet => format!("(call $integer (i64.and (i64.load offset=8 {a})(i64.const 255)))"),
                    PureOp::CaseCmp => {
                        self.needs_byte_comparison = true;
                        format!("(call $byte_casecmp {a} {b})")
                    }
                    PureOp::CaseEqual => {
                        self.needs_byte_comparison = true;
                        format!("(call $bool (i64.eqz (i64.load offset=8 (call $byte_casecmp {a} {b}))))")
                    }
                    PureOp::NonAsciiOctet => {
                        self.needs_non_ascii_octet = true;
                        format!("(call $non_ascii_octet {a})")
                    }
                    PureOp::Pad { width, pad, right } => {
                        self.needs_string_padding = true;
                        format!("(call $string_pad {a} (i32.const {width}) (i32.const {pad}) (i32.const {}))", u8::from(right))
                    }
                    PureOp::ArrayAt => {
                        self.needs_arrays = true;
                        format!("(call $array_at {a} (i64.load offset=8 {b}))")
                    }
                    PureOp::HashCompare { mode } => {
                        self.needs_arrays = true;
                        self.needs_runtime_hashes = true;
                        self.needs_hash_compare = true;
                        format!("(call $bool (call $hash_compare {a} {b} (i32.const {mode})))")
                    }
                    PureOp::ArrayEqual | PureOp::SharedArrayEqual { .. } => {
                        self.needs_arrays = true;
                        self.needs_array_equality = true;
                        let equal = format!("(call $array_equal {a} {b})");
                        if matches!(op, PureOp::SharedArrayEqual { invert: true }) {
                            format!("(call $bool (i32.eqz {equal}))")
                        } else {
                            format!("(call $bool {equal})")
                        }
                    }
                    PureOp::ArrayInclude => {
                        self.needs_arrays = true;
                        format!("(call $bool (call $array_include {a} {b}))")
                    }
                    PureOp::ArrayJoin => {
                        self.needs_arrays = true;
                        format!("(call $array_join {a} {b})")
                    }
                    PureOp::JoinEncoding => {
                        self.needs_arrays = true;
                        self.needs_checked_join = true;
                        let separator = v.get(1).cloned().unwrap_or("(i32.const 0)");
                        format!("(call $integer (i64.extend_i32_u (call $join_encoding {a} {separator})))")
                    }
                    PureOp::JoinWithEncoding => {
                        self.needs_arrays = true;
                        self.needs_checked_join = true;
                        let separator = v.get(2).cloned().unwrap_or("(i32.const 40)");
                        format!("(call $join_with_encoding {a} (i32.wrap_i64 (i64.load offset=8 {b})) {separator})")
                    }
                    PureOp::ConcatEncoding => {
                        self.needs_concat_encoding = true;
                        format!("(call $integer (i64.extend_i32_u (call $concat_encoding {a} {b})))")
                    }
                    PureOp::JoinEncodingError => {
                        self.needs_string_encoding_error = true;
                        let mut literals = Code::new();
                        for text in ["incompatible character encodings: ", " and ", "UTF-8", "BINARY (ASCII-8BIT)", "US-ASCII"] {
                            literals.push_str(&format!(" (i32.const {})", self.constant(&Value::text(text))?));
                        }
                        format!("(call $join_encoding_error (i32.wrap_i64 (i64.load offset=8 {a})){literals})")
                    }
                    PureOp::Empty => format!("(call $bool (i32.eqz (i32.load offset=4 {a})))"),
                    _ => return Err(format!("scalar expression not lowered: {op:?}")),
                }
            }
            _ => return Err("Host/body expression not lowered".into()),
        }};
        let body = if self.observes_string_identity && self.expressions().frozen_strings.contains(&ExprId(id)) {
            self.string_freeze_runtime();
            format!("(call $freeze_string {body})")
        } else {
            body
        };
        self.active_parameters.clear();
        Ok(self.expression_function(id, Code::new(), &body))
    }

    // Zero is the Ruby nil pointer. Use it as an empty cache only for
    // expressions whose lowering always produces a nonzero pointer.
    fn memo_result_non_nil(&self, mut id: u32) -> bool {
        let arena = self.expressions();
        loop {
            match &arena.nodes[id as usize] {
                Expr::Copy { value } | Expr::Encoded { value, .. } | Expr::KnownBytes { value, .. } => {
                    match value {
                        Value::Bytes(_) => return true,
                        Value::Dynamic { id: source, .. } if source.0 < id => id = source.0,
                        _ => return false,
                    }
                }
                Expr::ClassName { .. }
                | Expr::ArrayLiteral { .. }
                | Expr::RegionPack { .. }
                | Expr::InputLength { .. }
                | Expr::Apply { op: PureOp::ByteSize | PureOp::ArrayLength | PureOp::CharacterLength, .. } => {
                    return true;
                }
                _ => return false,
            }
        }
    }

    fn expression_function(&mut self, id: u32, locals: Code, body: &Code) -> Code {
        let parameters = &self.parameters[id as usize];
        if !parameters.is_empty() {
            let signature = parameters
                .iter()
                .map(|p| format!("(param $p{p} i32)"))
                .collect::<Code>();
            return format!("(func $e{id} {signature} (result i32) {locals} {body})\n");
        }
        // The trace node caches its own Array. A handler slot can supply a
        // different node on its next activation.
        if matches!(&self.expressions().nodes[id as usize],
            Expr::StringFrozen { .. } | Expr::CollectionFrozen { .. } | Expr::ReadBacktrace { .. }
            | Expr::Apply { op: PureOp::SharedArrayEqual { .. }, .. })
            || crate::predicate_values::reads_mutable_text(&self.expressions(),
                &Value::Dynamic { id: ExprId(id), types: Types(0) })
        {
            return format!("(func $e{id} (result i32) {locals} {body})\n");
        }
        let non_nil = self.memo_result_non_nil(id);
        let (compute, value) = if locals.is_empty() {
            (Code::new(), Cow::Borrowed(body))
        } else {
            (format!("(func $e{id}_compute (result i32) {locals} {body})\n"),
             Cow::Owned(format!("(call $e{id}_compute)")))
        };
        let function = format!("(func $e{id} (result i32) {value})");
        self.pending.push((Pending::new(id, non_nil), function));
        compute
    }

    // Only loops that observe a position need to pass their counter to
    // dependent expressions. Keep it unboxed until a Ruby value is needed.
    fn bind_index<'b>(&mut self, parameter: ExprId, bodies: impl IntoIterator<Item = &'b Value>)
        -> (Code, Code)
    {
        for body in bodies {
            let Value::Dynamic { id, .. } = body else { continue };
            for &slot in &self.parameters[id.0 as usize] {
                if matches!(self.expressions().nodes[slot as usize], Expr::IterationIndex { parameter: p, .. } if p == parameter) {
                    self.active_parameters.insert(slot);
                    return (format!("(local $p{slot} i32)"), format!("(local.set $p{slot} (local.get $i))"));
                }
            }
        }
        (Code::new(), Code::new())
    }

    fn iterator(
        &mut self,
        id: u32,
        array: &Value,
        parameter: ExprId,
        body: &Value,
        guard: Option<&Value>,
        mode: Iteration,
    ) -> R<Code> {
        self.needs_arrays = true;
        let input = self.value(array)?;
        let p = parameter.0;
        self.active_parameters.insert(p);
        let live = match mode {
            Iteration::MapLive(live) => {
                self.active_parameters.insert(live.0);
                Some(live.0)
            }
            _ => None,
        };
        let (index_local, bind_index) = self.bind_index(parameter, [body]);
        let body = self.value(body)?;
        let guard = guard
            .map(|value| {
                self.value(value).map(|value| {
                    let failure = if matches!(mode, Iteration::MapPrefix | Iteration::MapLive(_)) {
                        "(br $done)"
                    } else {
                        "(return (i32.const 0))"
                    };
                    format!("(if (i32.eqz (call $truth {value}))(then {failure}))")
                })
            })
            .transpose()?
            .unwrap_or_default();
        let mut locals = format!(
            "{index_local}(local $p{p} i32)(local $array i32)(local $length i32)(local $i i32)\
            (local $out i32)(local $written i32)(local $result i32)"
        );
        let mut code = format!(
            "(local.set $array (call $array_dense {input}))(local.set $length (i32.load offset=4 (local.get $array)))"
        );
        if let Iteration::FindPosition { first } = mode {
            code.push_str(&format!(
                "(local.set $i (i32.const {first}))
                 (block $done (loop $next
                    (br_if $done (i32.ge_u (local.get $i) (local.get $length)))
                    {bind_index}
                    (if (call $truth {body}) (then (return (call $integer (i64.extend_i32_u (local.get $i))))))
                    (local.set $i (i32.add (local.get $i) (i32.const 1)))
                    (br $next)))
                 (i32.const 0)"
            ));
            return Ok(self.expression_function(id, locals, &code));
        }
        if mode == Iteration::ReverseReturn {
            code.push_str(&format!(
                "(local.set $i (local.get $length))
                 (block $done (loop $next
                    (br_if $done (i32.eqz (local.get $i)))
                    (local.set $i (i32.sub (local.get $i) (i32.const 1)))
                    {bind_index}(local.set $p{p} (call $array_item (local.get $array) (local.get $i)))
                    (local.set $result {body})
                    (if (local.get $result) (then (return (local.get $result))))
                    (br $next)))
                 (i32.const 0)"
            ));
            return Ok(self.expression_function(id, locals, &code));
        }
        let array_result = matches!(mode,
            Iteration::Map | Iteration::MapPrefix | Iteration::MapLive(_)
                | Iteration::Select | Iteration::Reject | Iteration::Compact);
        if let Some(live) = live {
            locals.push_str(&format!("(local $p{live} i32)"));
            code.push_str(&format!(
                "(local.set $out (call $array_clone (local.get $array)))                 (local.set $p{live} (local.get $out))"
            ));
        } else if array_result {
            code.push_str("(local.set $out (call $array_new (local.get $length)))");
        }
        code.push_str(&format!(
            "(block $done (loop $next
             (br_if $done (i32.eq (local.get $i)(local.get $length)))
             {bind_index}(local.set $p{p} (call $array_item (local.get $array)(local.get $i)))
             {guard}
             (local.set $result {body})"
        ));
        let append = |value| {
            format!(
                "(call $array_put (local.get $out)(local.get $written) {value})
            (local.set $written (i32.add (local.get $written)(i32.const 1)))"
            )
        };
        match mode {
            Iteration::ReverseReturn | Iteration::FindPosition { .. } => unreachable!("loop emitted above"),
            Iteration::Map | Iteration::MapPrefix | Iteration::MapLive(_) => {
                code.push_str(&append("(local.get $result)"));
            }
            Iteration::Select | Iteration::Reject => {
                let test = "(call $truth (local.get $result))";
                let test = if mode == Iteration::Reject {
                    format!("(i32.eqz {test})")
                } else {
                    test.into()
                };
                code.push_str(&format!(
                    "(if {test} (then {}))",
                    append(format!("(local.get $p{p})"))
                ));
            }
            Iteration::Compact => {
                code.push_str(&format!(
                    "(if (local.get $p{p}) (then {}))",
                    append(format!("(local.get $p{p})")),
                ));
            }
            Iteration::Any => code
                .push_str("(if (call $truth (local.get $result))(then (return (i32.const 24))))"),
            Iteration::All => code.push_str(
                "(if (i32.eqz (call $truth (local.get $result)))(then (return (i32.const 8))))",
            ),
        }
        code.push_str("(local.set $i (i32.add (local.get $i)(i32.const 1)))(br $next)))");
        if array_result {
            code.push_str(
                "(i32.store offset=4 (local.get $out)(local.get $written))(local.get $out)",
            );
        } else {
            code.push_str(if mode == Iteration::All {
                "(i32.const 24)"
            } else {
                "(i32.const 8)"
            });
        }
        Ok(self.expression_function(id, locals, &code))
    }

    /// A closed chain of proven integer updates can carry an i64 directly.
    /// Restrict operands to literals and the current item's byte length so no
    /// other expression can observe the accumulator as a boxed Ruby value.
    fn integer_fold_body(
        &self, body: &Value, parameter: ExprId, accumulator: ExprId,
    ) -> Option<Code> {
        let arena = self.expressions();
        let (low, high) = arena.integer_interval(body, 4096)?;
        if low < i64::MIN as i128 || high > i64::MAX as i128 {
            return None;
        }
        let mut steps = Vec::new();
        let mut current = body;
        loop {
            let Value::Dynamic { id, types: Types::INT } = current else { return None };
            let Expr::Apply { op, args } = &arena.nodes[id.0 as usize] else { return None };
            if matches!(op, PureOp::BoundedInteger { .. })
                && matches!(args[0], Value::Dynamic { id, .. } if id == accumulator)
            {
                break;
            }
            if !matches!(op, PureOp::Add | PureOp::Subtract) {
                return None;
            }
            let operand = match &args[1] {
                Value::Integer(_) => {
                    let n = args[1].small().ok()?;
                    format!("(i64.const {n})")
                }
                Value::Dynamic { id, .. } => {
                    let Expr::Apply { op: PureOp::ByteSize, args } = &arena.nodes[id.0 as usize]
                        else { return None };
                    if !matches!(args[0], Value::Dynamic { id, types: Types::BYTES } if id == parameter) {
                        return None;
                    }
                    let p = parameter.0;
                    format!("(i64.extend_i32_u (i32.load offset=4 (local.get $p{p})))")
                }
                _ => return None,
            };
            steps.push((*op, operand));
            current = &args[0];
        }
        let a = accumulator.0;
        let mut code = format!("(local.get $p{a})");
        for (op, rhs) in steps.into_iter().rev() {
            code = match op {
                PureOp::Add => format!("(i64.add {code} {rhs})"),
                _ => format!("(i64.sub {code} {rhs})"),
            };
        }
        Some(code)
    }

    // Evaluate all right-hand sides against the previous iteration. Only the
    // final values cross the function boundary as an internal Array.
    fn fold_fields(&mut self, id: u32, array: &Value, parameter: ExprId,
        fields: &[(ExprId, Value, Value)]) -> R<Code>
    {
        self.needs_arrays = true;
        let array = self.value(array)?;
        let p = parameter.0;
        self.active_parameters.insert(p);
        self.active_parameters.extend(fields.iter().map(|(slot, _, _)| slot.0));
        let (index_local, bind_index) = self.bind_index(parameter, fields.iter().map(|(_, _, body)| body));
        let mut locals = format!("{index_local}(local $p{p} i32)(local $array i32)(local $n i32)(local $i i32)(local $out i32)");
        let mut init = Code::new();
        let mut compute = Code::new();
        let mut assign = Code::new();
        let mut pack = Code::new();
        // A general field expression can read any boxed parameter. Use
        // native integers only when every update is closed over its own slot.
        let closed = fields.iter().all(|(slot, _, body)| matches!(body, Value::Bool(_))
            || self.integer_fold_body(body, parameter, *slot).is_some());
        for (i, (slot, initial, body)) in fields.iter().enumerate() {
            let a = slot.0;
            if let Some(next) = closed.then(|| self.integer_fold_body(body, parameter, *slot)).flatten() {
                let initial = self.integer_operand(initial)?;
                locals.push_str(&format!("(local $p{a} i64)"));
                init.push_str(&format!("(local.set $p{a} {initial})"));
                compute.push_str(&format!("(local.set $p{a} {next})"));
                pack.push_str(&format!("(call $array_put (local.get $out)(i32.const {i})(call $integer (local.get $p{a})))"));
                continue;
            }
            let initial = self.value(initial)?;
            let next = self.value(body)?;
            locals.push_str(&format!("(local $p{a} i32)(local $next{a} i32)"));
            init.push_str(&format!("(local.set $p{a} {initial})"));
            compute.push_str(&format!("(local.set $next{a} {next})"));
            assign.push_str(&format!("(local.set $p{a} (local.get $next{a}))"));
            pack.push_str(&format!("(call $array_put (local.get $out)(i32.const {i})(local.get $p{a}))"));
        }
        let n = fields.len();
        let code = format!("
            (local.set $array (call $array_dense {array}))
            (local.set $n (i32.load offset=4 (local.get $array)))
            {init}
            (block $done (loop $next
              (br_if $done (i32.eq (local.get $i)(local.get $n)))
              {bind_index}(local.set $p{p} (call $array_item (local.get $array)(local.get $i)))
              {compute}{assign}
              (local.set $i (i32.add (local.get $i)(i32.const 1)))
              (br $next)))
            (local.set $out (call $array_new (i32.const {n})))
            (i32.store offset=4 (local.get $out)(i32.const {n}))
            {pack}(local.get $out)");
        Ok(self.expression_function(id, locals, &code))
    }

    fn fold(
        &mut self,
        id: u32,
        array: &Value,
        initial: &Value,
        parameter: ExprId,
        accumulator: ExprId,
        body: &Value,
        halt_on: Option<u8>,
    ) -> R<Code> {
        self.needs_arrays = true;
        let source = self.value(array)?;
        let p = parameter.0;
        let a = accumulator.0;
        self.active_parameters.extend([p, a]);
        let (mut index_local, bind_index) = self.bind_index(parameter, [body]);
        let mut init = Code::new();
        let scalar = if halt_on.is_some() {
            None
        } else if !index_local.parts.is_empty() {
            self.indexed_update(array, parameter, accumulator, None, body, &mut index_local, &mut init)?
        } else {
            self.integer_fold_body(body, parameter, accumulator)
        };
        let (initial, body, local, result) = if let Some(update) = scalar {
            (self.integer_operand(initial)?, update, format!("(local $p{a} i64)"),
             format!("(call $integer (local.get $p{a}))"))
        } else {
            (self.value(initial)?, self.value(body)?, format!("(local $p{a} i32)"),
             format!("(local.get $p{a})"))
        };
        let stop = halt_on.map_or_else(Code::new, |sentinel|
            format!("(br_if $done (i32.eq (local.get $p{a})(i32.const {sentinel})))"));

        let locals = format!(
            "{index_local}(local $p{p} i32){local}(local $array i32)(local $n i32)(local $i i32)"
        );
        let code = format!(
            "
            (local.set $array (call $array_dense {source}))
            (local.set $n (i32.load offset=4 (local.get $array)))
            (local.set $p{a} {initial})
            {init}
            (block $done (loop $next
              (br_if $done (i32.eq (local.get $i)(local.get $n)))
              {bind_index}(local.set $p{p} (call $array_item (local.get $array)(local.get $i)))
              (local.set $p{a} {body})
              {stop}
              (local.set $i (i32.add (local.get $i)(i32.const 1)))
              (br $next)))
            {result}"
        );
        Ok(self.expression_function(id, locals, &code))
    }

    fn control_function(
        &mut self,
        function: &crate::cfg_structure::Function,
        shared: &crate::cfg_sharing::Layout,
        structured: &crate::cfg_structure::Layout,
        presence: &[crate::lower_presence::Facts],
        results: &[ControlResults],
        region_reads: Option<&HashSet<u32>>,
    ) -> R<Code> {
        let blocks = &function.blocks;
        let entry = blocks[0];
        let mut locals = Code::from("(local $host_reply i32)");
        let mut body = Code::new();
        for (position, &id) in blocks.iter().enumerate() {
            if position > 0 && !structured.falls_through(blocks[position - 1]) {
                body.push_str(")\n");
            }
            if let Some(openings) = function.openings.get(position) {
                for &end in openings.iter().rev() {
                    body.push_str(&format!("(block $to{}\n", blocks[end]));
                }
            }
            let transfers = Transfers { source: id, shared, structured, results, region_reads };
            self.presence = presence[id].clone();
            let (declarations, code) = self.node_body(id, &transfers)?;
            locals.push_str(&declarations);
            body.push_str(&code);
            if position + 1 != blocks.len() && !structured.falls_through(id) {
                body.push_str("(return)\n");
            }
        }
        let result = results[entry];
        match result {
            ControlResults::Status => self.control_results.status_only_functions += 1,
            ControlResults::Value => self.control_results.status_value_functions += 1,
            ControlResults::Entry => (),
        }
        Ok(format!("(func $n{entry} {} {locals}{body})\n", result.signature()))
    }

    fn node_body(
        &mut self,
        id: usize,
        transfers: &Transfers<'_>,
    ) -> R<(Code, Code)> {
        let mut locals = Code::new();
        let body = match &self.app.plan.nodes[id] {
            Node::Host {
                call,
                success,
                error,
                range,
            } => {
                let call = call.clone();
                let success = transfers.exit(*success);
                let error = transfers.exit(*error);
                let range = transfers.exit(*range);
                locals.push_str(&format!("(local $host_status{id} i32)"));
                let failure = transfers.failure();
                if let Some((definitions, code)) = self.regexp_transfer(
                    &call, &format!("$host_status{id}"), &success, &error, &range,
                    &failure,
                )? {
                    self.host_functions.push_str(&definitions);
                    return Ok((locals, code));
                }
                let helper = self.host(&call, None)?;
                self.host_functions.push_str(&helper);
                format!(
                    "(local.set $host_status{id} (call $h{}))
                     (if (i32.eqz (local.get $host_status{id}))(then {success}))
                     (if (i32.eq (local.get $host_status{id})(i32.const 1))(then {error}))
                     (if (i32.eq (local.get $host_status{id})(i32.const 2))(then {range}))
                     {failure}",
                    call.event
                )
            }
            Node::Branch { test, yes, no } => {
                let t = self.condition(test)?;
                let (yes, no) = (transfers.tail(*yes), transfers.tail(*no));
                if yes == no {
                    // Evaluation can allocate or trap even with one target.
                    format!("(drop {t}){yes}")
                } else {
                    format!("(if {} {t}(then {yes})(else {no}))", transfers.result().signature())
                }
            }
            Node::ArrayEach { iteration, next, failures } => {
                locals.push_str("(local $array i32)(local $length i32)(local $i i32)(local $s i32)");
                if iteration.in_place == Some(crate::plan::InPlace::Filter) { locals.push_str("(local $kept i32)"); }
                locals.push_str(&format!("(local $p{} i32)", iteration.parameter.0));
                self.array_each(iteration, *next, failures, transfers)?
            }
            Node::RegionReturn(value) => {
                let value = self.value(value)?;
                match transfers.result() {
                    ControlResults::Status => format!("(drop {value})(i32.const 0)"),
                    ControlResults::Value => format!("(i32.const 0){value}"),
                    ControlResults::Entry => format!("(i32.const 0){value}(i32.const 0)"),
                }
            }
            Node::RegionExit(index) => {
                if *index == usize::MAX { return Ok((locals, "unreachable".into())); }
                format!("(i32.const {}){}", index + 2, transfers.result().padding())
            }
            Node::Region {
                entry,
                next,
                failures,
            } => {
                let event = id;
                locals.push_str(&format!("(local $status{id} i32)"));
                let entry = transfers.shared.target(*entry);
                let result = transfers.results[entry];
                let mut code = format!("(call $n{entry})");
                if result == ControlResults::Entry {
                    code.push_str("(drop)");
                }
                if let Some(next) = next {
                    let observed = cfg_results::observes_value(transfers.region_reads, event as u32);
                    let on_success = if observed {
                        debug_assert!(result.has_value());
                        self.host_functions.push_str(&format!(
                            "(global $region{event} (mut i32)(i32.const 0))\n"
                        ));
                        locals.push_str(&format!("(local $result{id} i32)"));
                        code.push_str(&format!("(local.set $result{id})"));
                        format!("(global.set $region{event} (local.get $result{id}))")
                    } else {
                        self.control_results.unobserved_region_values += 1;
                        if result.has_value() {
                            code.push_str("(drop)");
                        }
                        Code::new()
                    };
                    let next = transfers.exit(*next);
                    code.push_str(&format!(
                        "(local.set $status{id})
                         (if (i32.eqz (local.get $status{id}))(then
                          {on_success}
                          {next}))"
                    ));
                } else {
                    if result.has_value() {
                        code.push_str("(drop)");
                    }
                    code.push_str(&format!("(local.set $status{id})"));
                }
                for (index, failure) in failures.iter().enumerate() {
                    code.push_str(&format!(
                        "(if (i32.eq (local.get $status{id})(i32.const {}))(then {}))",
                        index + 2, transfers.exit(*failure)
                    ));
                }
                code.push_str(&transfers.failure());
                code
            }
            Node::IteratorHash { action, next } => {
                let action = self.hash_action(action)?;
                format!("{action}{}", transfers.tail(*next))
            }
            Node::RackHeaders { hash, success, failure } => {
                let hash = self.value(hash)?;
                self.wit_outputs.header_snapshot();
                self.host_functions.push_str(&format!("(global $rack_headers{id} (mut i32)(i32.const 0))"));
                let (success, failure) = (transfers.tail(*success), transfers.tail(*failure));
                format!("(global.set $rack_headers{id} (call $wit_output_snapshot_headers {hash}))
                    (if {} (global.get $rack_headers{id})
                     (then {success}) (else {failure}))", transfers.result().signature())
            }
            Node::RackEncode { success, failure, invalid_name } => {
                let response = self.app.responses.get(&id).and_then(Option::as_ref)
                    .ok_or("Rack encoder response missing")?.clone();
                let mut encoder_locals = Code::new();
                let encoder = self.response(&response, &mut encoder_locals, true)?;
                self.host_functions.push_str(&format!(
                    "(global $rack_ptr{id} (mut i32)(i32.const 0))
                     (global $rack_len{id} (mut i32)(i32.const 0))
                     (func $rack_encode{id} (result i32 i32 i32) {encoder_locals}{encoder})"
                ));
                let (success, failure) = (transfers.exit(*success), transfers.tail(*failure));
                let invalid_name = transfers.exit(*invalid_name);
                locals.push_str(&format!("(local $codec_status{id} i32)"));
                format!("(call $rack_encode{id})(global.set $rack_len{id})(global.set $rack_ptr{id})
                    (local.set $codec_status{id})
                    (if (i32.eqz (local.get $codec_status{id}))(then {success}))
                    (if (i32.eq (local.get $codec_status{id})(i32.const 2))
                     (then {invalid_name}))
                    {failure}")
            }
            Node::RackResult(event) => {
                let event = event.0;
                format!("(i32.const 0)(global.get $rack_ptr{event})(global.get $rack_len{event})")
            }
            Node::TextResult(None) => "(i32.const 1)(i32.const 0)(i32.const 0)".into(),
            Node::TextResult(Some(value)) => {
                let value = self.value(value)?;
                format!("(i32.const 0){value}(i32.const 0)")
            }
            Node::Response => {
                let Some(response) = self
                    .app
                    .responses
                    .get(&id)
                    .ok_or("response missing")?
                    .clone()
                else {
                    return Ok((locals, transfers.failure()));
                };
                self.response(&response, &mut locals, false)?
            }
            _ => return Err("residual loop not lowered to Wasm".into()),
        };
        Ok((locals, body))
    }

    pub(crate) fn decimal_source(&self, value: &Value) -> Option<Value> {
        crate::decimal_integer::source(&self.app.plan.expressions.borrow(), value).cloned()
    }

    fn collection_allocations(
        &mut self,
        allocations: &[crate::runtime_hashes::Allocation],
        allocate_first: bool,
    ) -> Result<Code, String> {
        use crate::runtime_hashes::Allocation;
        // A row can refer to its own Array, or to another row being
        // materialized in this same operation. Allocate all headers first.
        let allocate_first = allocate_first || allocations.iter().any(|a| matches!(a, Allocation::Instance { .. }));
        let mut code = Code::new();
        let mut fill = Code::new();
        for allocation in allocations {
            if let Allocation::Binding { event, fields } = allocation {
                if let Some(&cell) = self.storage.declarations.get(event) {
                    if cell.scalar.is_none() {
                        self.host_functions.push_str(&format!("(global $hr{event} (mut i32)(i32.const 0))"));
                    }
                    let mut init = std::array::from_fn(|_| Code::new());
                    for i in cell.fields() { init[i] = self.value(&fields[i])?; }
                    code.push_str(&cell.allocate(*event, init));
                    continue;
                }
                self.request_binding_runtime();
                let fields = fields.iter().map(|value| self.value(value)).collect::<R<Code>>()?;
                self.host_functions.push_str(&format!("(global $hr{event} (mut i32)(i32.const 0))"));
                code.push_str(&format!("(global.set $hr{event} (call $binding_new {fields}))"));
                continue;
            }
            if let Allocation::Hash { event, pairs, .. } = allocation {
                if let Some(width) = self.storage.width(*event) {
                    self.host_functions.push_str(&format!("(global $hr{event} (mut i32)(i32.const 0))"));
                    code.push_str(&format!("(global.set $hr{event} (call $alloc (i32.const {width})))
                        (memory.fill (global.get $hr{event})(i32.const 0)(i32.const {width}))"));
                    let target = if allocate_first { &mut fill } else { &mut code };
                    let owner = Value::Dynamic { id: ExprId(*event), types: Types::HASH };
                    for pair in pairs {
                        let (offset, value) = {
                            let arena = self.expressions();
                            let (key, value) = field_storage::literal_pair(&arena, pair).ok_or("invalid projected pair")?;
                            (self.storage.offset(&arena, &owner, key), value.clone())
                        };
                        let value = self.value(&value)?;
                        if let Some(offset) = offset {
                            target.push_str(&format!("(i32.store offset={offset} (global.get $hr{event}) {value})"));
                        } else {
                            target.push_str(&format!("(drop {value})"));
                        }
                    }
                    continue;
                }
            }
            if let Allocation::SplitArray { event, source } = allocation {
                self.structured_heap_runtime();
                let source = self.value(source)?;
                self.host_functions.push_str(&format!("(global $hr{event} (mut i32)(i32.const 0))\n"));
                code.push_str(&format!("(global.set $hr{event} (call $runtime_share_byte_array {source}))"));
                continue;
            }
            if let Allocation::Exception { event, fields } = allocation {
                self.host_functions.push_str(&format!("(global $hr{event} (mut i32)(i32.const 0))\n"));
                code.push_str(&format!("(global.set $hr{event} (call $alloc (i32.const 16)))"));
                code.push_str(&format!("(i32.store (global.get $hr{event}) (i32.const 12))"));
                for (index, field) in fields.iter().enumerate() {
                    let field = self.value(field)?;
                    code.push_str(&format!("(i32.store offset={} (global.get $hr{event}) {field})", (index + 1) * 4));
                }
                continue;
            }
            if let Allocation::HashCopy { event, source } = allocation {
                self.needs_hash_edits = true;
                let source = self.value(source)?;
                self.host_functions.push_str(&format!("(global $hr{event} (mut i32)(i32.const 0))\n"));
                code.push_str(&format!("(global.set $hr{event} (call $runtime_hash_copy {source} (i32.const 5)))"));
                continue;
            }
            if let Allocation::ArrayCopy { event, source, .. } = allocation {
                self.needs_hash_edits = true;
                let source = self.value(source)?;
                self.host_functions.push_str(&format!("(global $hr{event} (mut i32)(i32.const 0))\n"));
                code.push_str(&format!("(global.set $hr{event} (call $runtime_shared_array_copy {source}))"));
                continue;
            }
            let (event, constructor, values, array, frozen) = match allocation {
                Allocation::Binding { .. } | Allocation::Exception { .. }
                | Allocation::SplitArray { .. } | Allocation::HashCopy { .. } | Allocation::ArrayCopy { .. } => unreachable!(),
                Allocation::Instance { event, fields, items } => {
                    if fields.len() != items.len() { return Err("inconsistent instance initializer".into()); }
                    let capacity = self.instances.reserve(fields);
                    self.needs_arrays = true;
                    self.host_functions.push_str(&format!("(global $hr{event} (mut i32)(i32.const 0))"));
                    code.push_str(&format!("(global.set $hr{event} (call $array_new (i32.const {capacity})))"));
                    let target = if allocate_first { &mut fill } else { &mut code };
                    // Initialize in Ruby evaluation order, even for omitted fields.
                    for (field, item) in fields.iter().zip(items) {
                        let value = self.value(item)?;
                        if let Some(index) = self.instances.slot(field) {
                            target.push_str(&format!("(call $array_put (global.get $hr{event})(i32.const {index}) {value})"));
                        } else {
                            target.push_str(&format!("(drop {value})"));
                        }
                    }
                    continue;
                }
                Allocation::Array { event, items, frozen } =>
                    (event, "runtime_shared_array_new", items.as_slice(), true, *frozen),
                Allocation::Hash { event, pairs, types, frozen } => {
                    let constructor = match *types {
                        Types::QUERY_PARAMS => "runtime_params_new",
                        _ => "runtime_hash_new",
                    };
                    (event, constructor, pairs.as_slice(), false, *frozen)
                }
            };
            self.host_functions
                .push_str(&format!("(global $hr{event} (mut i32)(i32.const 0))\n"));
            code.push_str(&format!("(global.set $hr{event} (call ${constructor}))"));
            if matches!(allocation, Allocation::Hash { types: Types::INDIFFERENT_HASH, .. }) {
                code.push_str(&format!("(i32.store (global.get $hr{event})(i32.const 10))"));
            }
            let target = if allocate_first { &mut fill } else { &mut code };
            for value in values {
                if array {
                    let value = self.value(value)?;
                    target.push_str(&format!("(call $runtime_shared_array_push (global.get $hr{event}) {value})"));
                } else {
                    target.push_str(&self.hash_put_pair(&format!("(global.get $hr{event})"), value)?);
                }
            }
            if frozen {
                target.push_str(&format!("(call $freeze_collection (global.get $hr{event}))"));
            }
        }
        code.push_str(&fill);
        Ok(code)
    }

    // Both fields of a freshly constructed IR pair are already available.
    // Lower the insertion directly, preserving evaluation order and the
    // runtime's key copy/freeze and collision behavior.
    fn hash_put_pair(&mut self, hash: &Code, pair: &Value) -> R<Code> {
        let fields = if self.direct_hash_pairs {
            let arena = self.expressions();
            match pair {
                Value::Dynamic { id, types: Types::ARRAY } if arena.heap_regions(pair).is_none() =>
                    match arena.nodes.get(id.0 as usize) {
                        Some(Expr::ArrayLiteral { items }) => match items.as_slice() {
                            [key, value] => Some((key.clone(), value.clone())),
                            _ => None,
                        },
                        _ => None,
                    },
                _ => None,
            }
        } else {
            None
        };
        if let Some((key, value)) = fields {
            let key = self.value(&key)?;
            let value = self.value(&value)?;
            return Ok(format!("(drop (call $runtime_hash_put {hash} {key} {value} (i32.const 0)))"));
        }
        let pair = self.value(pair)?;
        Ok(format!("(drop (call $runtime_hash_set {hash} {pair}))"))
    }

    fn hash_lookup(&mut self, hash: &Value, key: &Value, contains: bool) -> R<Code> {
        self.needs_runtime_hashes = true;
        let offset = self.storage.offset(&self.expressions(), hash, key);
        if let Some(offset) = offset {
            debug_assert!(!contains);
            let owner = self.value(hash)?;
            return Ok(format!("(i32.load offset={offset} {owner})"));
        }
        let digest = if self.literal_hash_reads && expr::types(key) == Some(Types::BYTES) {
            self.expressions().literal_bytes(key)
                .filter(|bytes| bytes.is_ascii() && bytes.len() >= 4)
                // Match scalar_runtime.wat's $hash, including its empty seed.
                .map(|bytes| bytes.into_iter().fold(0x811c9dc5u32, |hash, byte| {
                    (hash ^ u32::from(byte)).wrapping_mul(0x01000193)
                }))
        } else { None };
        let hash = self.value(hash)?;
        let key = self.value(key)?;
        let contains = u8::from(contains);
        Ok(match digest {
            Some(digest) => format!("(call $runtime_hash_literal_lookup {hash} {key} (i32.const {digest}) (i32.const {contains}))"),
            None => format!("(call $runtime_hash_lookup {hash} {key} (i32.const {contains}))"),
        })
    }

    fn structured_heap_runtime(&mut self) {
        if !self.structured_heap_runtime {
            self.structured_heap_runtime = true;
            self.host_functions.push_str(crate::structured_lower::wat());
        }
    }

    fn request_binding_runtime(&mut self) {
        if self.binding_runtime {
            return;
        }
        self.binding_runtime = true;
        self.host_functions.push_str(r#"
 (func $binding_fill (param $cell i32)(param $value i32)(param $present i32)(param $tag i32)
  (i32.store (local.get $cell)(local.get $value))
  (i32.store offset=4 (local.get $cell)(local.get $present))
  (i32.store offset=8 (local.get $cell)(local.get $tag)))
 (func $binding_new (param $value i32)(param $present i32)(param $tag i32)(result i32)
  (local $cell i32)
  (local.set $cell (call $alloc (i32.const 12)))
  (call $binding_fill (local.get $cell)(local.get $value)(local.get $present)(local.get $tag))
  (local.get $cell))
 (func $binding_set (param $cell i32)(param $value i32)(param $tag i32)
  (call $binding_fill (local.get $cell)(local.get $value)(call $bool (i32.const 1))(local.get $tag)))
 (func $binding_error (param $cell i32)(result i32 i32)
  (i32.load (local.get $cell))(i32.load offset=8 (local.get $cell)))
 (func $binding_delete (param $cell i32)(result i32)
  (i32.load (local.get $cell))
  (call $binding_fill (local.get $cell)(i32.const 0)(call $bool (i32.const 0))(call $integer (i64.const 0))))
"#);
    }

    fn hash_action(&mut self, action: &crate::runtime_hashes::Action) -> R<Code> {
        use crate::runtime_hashes::Action;
        match action {
            Action::ReadBinding { event, binding, presence } => {
                self.host_functions.push_str(&format!("(global $hr{event} (mut i32)(i32.const 0))"));
                if let Some(cell) = self.storage.cell(binding) {
                    let addr = cell.address(self, binding)?;
                    let value = cell.read(&addr, usize::from(*presence));
                    return Ok(format!("(global.set $hr{event} {value})"));
                }
                let binding = self.value(binding)?;
                let offset = u32::from(*presence) * 4;
                return Ok(format!("(global.set $hr{event} (i32.load offset={offset} {binding}))"));
            }
            Action::ReadExceptionBinding { event, binding } => {
                if self.handler_slots.insert(*event) {
                    self.host_functions.push_str(&format!(
                        "(global $handler{event}_0 (mut i32)(i32.const 0))
                         (global $handler{event}_1 (mut i32)(i32.const 0))"));
                }
                if let Some(cell) = self.storage.cell(binding) {
                    let addr = cell.address(self, binding)?;
                    let value = cell.read(&addr, 0);
                    let tag = cell.read(&addr, 2);
                    return Ok(format!("(global.set $handler{event}_0 {value})(global.set $handler{event}_1 {tag})"));
                }
                self.request_binding_runtime();
                let binding = self.value(binding)?;
                return Ok(format!("(call $binding_error {binding})
                    (global.set $handler{event}_1)(global.set $handler{event}_0)"));
            }
            Action::WriteBinding { binding, value, tag, allocations } => {
                let mut allocate = self.collection_allocations(allocations, false)?;
                if let Some(cell) = self.storage.cell(binding) {
                    let addr = cell.address(self, binding)?;
                    let mut fields = std::array::from_fn(|_| Code::new());
                    for i in cell.fields() {
                        fields[i] = match i {
                            0 => self.value(value)?,
                            1 => self.value(&Value::Bool(true))?,
                            _ => self.value(tag.as_ref().unwrap_or(&Value::int(0)))?,
                        };
                    }
                    allocate.push_str(&cell.write(&addr, fields));
                    return Ok(allocate);
                }
                self.request_binding_runtime();
                let value = self.value(value)?;
                let tag = self.value(tag.as_ref().unwrap_or(&Value::int(0)))?;
                let binding = self.value(binding)?;
                return Ok(format!("{allocate}(call $binding_set {binding} {value} {tag})"));
            }
            Action::DeleteBinding { event, binding } => {
                self.host_functions.push_str(&format!("(global $hr{event} (mut i32)(i32.const 0))"));
                if let Some(cell) = self.storage.cell(binding) {
                    let addr = cell.address(self, binding)?;
                    let previous = cell.read(&addr, 0);
                    let clear = cell.write(&addr, [
                        self.value(&Value::Nil)?, self.value(&Value::Bool(false))?, self.value(&Value::int(0))?,
                    ]);
                    return Ok(format!("(global.set $hr{event} {previous}){clear}"));
                }
                self.request_binding_runtime();
                let binding = self.value(binding)?;
                return Ok(format!("(global.set $hr{event} (call $binding_delete {binding}))"));
            }
            _ => {}
        }
        if let Action::HandlerValues { event, values } = action {
            if self.handler_slots.insert(*event) {
                for field in 0..values.len() {
                    self.host_functions.push_str(&format!("(global $handler{event}_{field} (mut i32)(i32.const 0))\n"));
                }
            }
            let mut code = Code::new();
            for value in values { code.push_str(&self.value(value)?); }
            for field in (0..values.len()).rev() { code.push_str(&format!("(global.set $handler{event}_{field})")); }
            return Ok(code);
        }
        if let Action::FreezeString { event, value } = action {
            self.string_freeze_runtime();
            let code = format!("(call $freeze_string {})", self.value(value)?);
            return Ok(if let Some(event) = event {
                self.host_functions.push_str(&format!("(global $hr{event} (mut i32)(i32.const 0))\n"));
                format!("(global.set $hr{event} {code})")
            } else {
                format!("(drop {code})")
            });
        }
        if let Action::ReplaceString { target, source, copy_encoding } = action {
            self.string_replace_runtime = true;
            let function = if *copy_encoding { "$string_replace_encoded" } else { "$string_replace" };
            return Ok(format!("(call {function} {} {})", self.value(target)?, self.value(source)?));
        }
        if let Action::RetagString { target, encoding } = action {
            // force_encoding changes only the encoding byte. In particular,
            // the UTF-8 proof at offset 2 describes the unchanged contents.
            return Ok(format!("(i32.store8 offset=1 {} (i32.const {}))", self.value(target)?, *encoding as u32));
        }
        if let Action::Scanner { event, op, args } = action {
                if !self.scanner_runtime {
                    self.scanner_runtime = true;
                    self.needs_string_boundaries = true;
                    self.host_functions.push_str(include_str!("string_scanner/runtime.wat"));
                }
                if matches!(op, crate::string_scanner::Op::HostFinish(_)) && !self.scanner_spans {
                    self.scanner_spans = true;
                    self.needs_arrays = true;
                    self.host_functions.push_str(include_str!("string_scanner/spans.wat"));
                }
                let args = args.iter().map(|v| self.value(v)).collect::<R<Vec<_>>>()?;
                self.host_functions.push_str(&format!("(global $hr{event} (mut i32)(i32.const 0))"));
                return Ok(format!("(global.set $hr{event} {})",op.wat(&args)));
            }

        self.needs_arrays = true;
        self.needs_runtime_hashes = true;
        match action {
            Action::Materialize { allocations } => self.collection_allocations(allocations, false),
            Action::FreshCollection { allocations } => self.collection_allocations(allocations, true),
            Action::InspectCollection { event, value } => {
                if !self.needs_collection_inspect {
                    self.needs_collection_inspect = true;
                    self.needs_string_inspect = true;
                    let mut literal = |s| self.constant(&Value::text(s));
                    let runtime = include_str!("collection_inspect.wat")
                        .replace("@NIL@", literal("nil")?)
                        .replace("@COMMA@", literal(", ")?)
                        .replace("@ARROW@", literal(" => ")?)
                        .replace("@ARRAY@", literal("[")?)
                        .replace("@ARRAY_END@", literal("]")?)
                        .replace("@RECURSIVE_ARRAY@", literal("[...]")?)
                        .replace("@HASH@", literal("{")?)
                        .replace("@HASH_END@", literal("}")?)
                        .replace("@RECURSIVE_HASH@", literal("{...}")?);
                    self.host_functions.push_str(&runtime);
                }
                let value = self.value(value)?;
                self.host_functions.push_str(&format!("(global $hr{event} (mut i32)(i32.const 0))\n"));
                Ok(format!("(global.set $hr{event} (call $collection_inspect {value}))"))
            }
            Action::JoinArray { event, array, separator } => {
                self.structured_heap_runtime();
                let array = self.value(array)?;
                let separator = self.value(separator)?;
                self.host_functions.push_str(&format!("(global $hr{event} (mut i32)(i32.const 0))\n"));
                Ok(format!("(global.set $hr{event} (call $runtime_shared_array_join {array} {separator}))"))
            }
            Action::ExceptionCause { target, value, allocations } => {
                let allocations = self.collection_allocations(allocations, false)?;
                let target = self.value(target)?;
                let value = self.value(value)?;
                if !self.exception_cause_runtime {
                    self.host_functions.push_str(crate::shared_exceptions::reraise_wat());
                    self.exception_cause_runtime = true;
                }
                Ok(format!("{allocations}(call $exception_set_cause {target} {value})"))
            }
            Action::ReadBinding { .. } | Action::ReadExceptionBinding { .. }
            | Action::WriteBinding { .. } | Action::DeleteBinding { .. }
            | Action::HandlerValues { .. } | Action::FreezeString { .. } | Action::ReplaceString { .. }
            | Action::Scanner { .. } | Action::RetagString { .. } => unreachable!("handled before collection runtime"),
            Action::FreezeCollection { value } => Ok(format!("(call $freeze_collection {})", self.value(value)?)),
            Action::NativeCall { function, event, args, trace, allocations, .. } => {
                let allocate = self.collection_allocations(allocations, false)?;
                let args = args.iter().chain(std::iter::once(trace)).map(|v| {
                    // No address crosses this edge. Unused ABI operands are
                    // removed together with the corresponding formal.
                    if self.storage.cell(v).is_some_and(|cell| cell.scalar.is_some()) { Ok("(i32.const 0)".into()) } else { self.value(v) }
                }).collect::<R<Code>>()?;
                let target = match self.native_specializations.target(*function, *event) {
                    Some(variant) => format!("$native{function}_special{variant}"),
                    None => format!("$native{function}"),
                };
                if self.native_return_abi.value_only_functions.contains(function) {
                    self.native_value_only_calls.insert(*event);
                    self.host_functions.push_str(&format!("(global $hr{event} (mut i32)(i32.const 0))"));
                    return Ok(format!("{allocate}(call {target} {args})(global.set $hr{event})"));
                }
                self.host_functions.push_str(&format!("(global $hr{event} (mut i32)(i32.const 0))(global $native_status{event} (mut i32)(i32.const 0))"));
                Ok(format!("{allocate}(call {target} {args})(global.set $hr{event})(global.set $native_status{event})"))
            }
            Action::Snapshot { event, value } => {
                if let Value::Dynamic { id, .. } = value {
                    if matches!(self.expressions().nodes[id.0 as usize], Expr::Scan { .. }) {
                        self.scan_demands.entry(id.0).or_default();
                    }
                }
                let source = Self::character_position_source(&self.expressions(), value).cloned();
                let value = match source {
                    _ if self.app.plan.hash_promotion_guards.contains(&ExprId(*event)) => self.condition(value)?,
                    Some(Expr::StringIndex { value, needle, start, offset }) =>
                        self.string_index_position(&value, &needle, start, offset.as_deref())?,
                    Some(Expr::Apply { args, .. }) => {
                        let input = self.value(&args[0])?;
                        let count = self.character_length(&args[0], &input);
                        format!("(i32.add {count} (i32.const 1))")
                    }
                    _ => self.value(value)?,
                };
                self.host_functions.push_str(&format!("(global $hr{event} (mut i32)(i32.const 0))\n"));
                Ok(format!("(global.set $hr{event} {value})"))
            }
            Action::Count { event, hash, empty } => {
                let hash = self.value(hash)?;
                let count = format!("(i32.load offset=4 {hash})");
                let result = if *empty {
                    format!("(call $bool (i32.eqz {count}))")
                } else {
                    format!("(call $integer (i64.extend_i32_u {count}))")
                };
                self.host_functions.push_str(&format!("(global $hr{event} (mut i32)(i32.const 0))\n"));
                Ok(format!("(global.set $hr{event} {result})"))
            }
            Action::Read { event, hash, key, contains } => {
                let lookup = self.hash_lookup(hash, key, *contains)?;
                self.host_functions.push_str(&format!("(global $hr{event} (mut i32)(i32.const 0))\n"));
                Ok(format!("(global.set $hr{event} {lookup})"))
            }
            Action::Delete { event, hash, key } => {
                self.needs_hash_edits = true;
                let hash = self.value(hash)?;
                let key = self.value(key)?;
                self.host_functions.push_str(&format!("(global $hr{event} (mut i32)(i32.const 0))\n"));
                Ok(format!("(global.set $hr{event} (call $runtime_hash_delete {hash} {key}))"))
            }
            Action::ShiftHash { event, hash } => {
                self.needs_hash_api = true;
                self.needs_hash_edits = true;
                let hash = self.value(hash)?;
                self.host_functions.push_str(&format!("(global $hr{event} (mut i32)(i32.const 0))\n"));
                Ok(format!("(global.set $hr{event} (call $runtime_hash_shift {hash}))"))
            }
            Action::Clear { hash } => {
                self.needs_hash_edits = true;
                Ok(format!("(call $runtime_hash_clear {})", self.value(hash)?))
            }
            Action::Copy { event, hash, types } => {
                self.needs_hash_edits = true;
                let hash = self.value(hash)?;
                let tag = match *types {
                    Types::QUERY_PARAMS => 9,
                    Types::INDIFFERENT_HASH => 10,
                    _ => 5,
                };
                self.host_functions.push_str(&format!("(global $hr{event} (mut i32)(i32.const 0))\n"));
                Ok(format!("(global.set $hr{event} (call $runtime_hash_copy {hash} (i32.const {tag})))"))
            }
            Action::Merge { hash, inputs, allocations, replace } => {
                use crate::runtime_hashes::MergeInput;
                let hash = self.value(hash)?;
                let mut code = self.collection_allocations(allocations, false)?;
                if *replace {
                    self.needs_hash_edits = true;
                    code.push_str(&format!("(call $runtime_hash_clear {hash})"));
                }
                for input in inputs {
                    match input {
                        MergeInput::Hash(source) => {
                            self.needs_hash_merge = true;
                            let source = self.value(source)?;
                            code.push_str(&format!("(call $runtime_hash_merge {hash} {source})"));
                        }
                        MergeInput::StoredEntries(entries) => {
                            self.needs_hash_merge = true;
                            let entries = self.value(entries)?;
                            code.push_str(&format!("(call $runtime_hash_merge_entries {hash} {entries})"));
                        }
                        MergeInput::Pairs(pairs) => {
                            for pair in pairs {
                                let pair = self.value(pair)?;
                                code.push_str(&format!("(drop (call $runtime_hash_set {hash} {pair}))"));
                            }
                        }
                    }
                }
                Ok(code)
            }
            Action::Write { hash, pair, allocations, .. } => {
                let hash = self.value(hash)?;
                let write = self.hash_put_pair(&hash, pair)?;
                let allocate = self.collection_allocations(allocations, false)?;
                Ok(format!("{allocate}{write}"))
            }
            Action::ClearArray { array } => {
                // Only the header changes. A dup may still use every old cell.
                Ok(format!("(call $runtime_shared_array_init {})", self.value(array)?))
            }
            Action::ConcatArray { array, source } => {
                self.needs_hash_edits = true;
                let array = self.value(array)?;
                let source = self.value(source)?;
                Ok(format!("(call $runtime_shared_array_concat {array} {source})"))
            }
            Action::PushArray { array, items, allocations } => {
                let array = self.value(array)?;
                let mut code = self.collection_allocations(allocations, false)?;
                for item in items {
                    let item = self.value(item)?;
                    code.push_str(&format!("(call $runtime_shared_array_push {array} {item})"));
                }
                Ok(code)
            }
            Action::StoreField { row, field, value, allocations } => {
                let allocate = self.collection_allocations(allocations, false)?;
                self.needs_arrays = true;
                let base = self.value(row)?;
                let stored = self.value(value)?;
                let index = self.instances.access(&self.expressions(), row, field);
                if let Some(index) = index {
                    Ok(format!("{allocate}(call $array_put {base} (i32.const {index}) {stored})"))
                } else if matches!(field, expr::FieldKey::Projection { .. }) {
                    Err("missing instance view in storage plan".into())
                } else {
                    Ok(format!("{allocate}(drop {base})(drop {stored})"))
                }
            }
            Action::ArrayAt { event, array, index } => {
                let array = self.value(array)?;
                let index = self.value(index)?;
                self.host_functions.push_str(&format!("(global $hr{event} (mut i32)(i32.const 0))\n"));
                Ok(format!("(global.set $hr{event} (call $array_at {array} (i64.load offset=8 {index})))"))
            }
            Action::PopArray { event, array } | Action::ShiftArray { event, array } => {
                self.needs_hash_edits = true;
                let array = self.value(array)?;
                let operation = if matches!(action, Action::ShiftArray { .. }) { "shift" } else { "pop" };
                self.host_functions.push_str(&format!("(global $hr{event} (mut i32)(i32.const 0))\n"));
                Ok(format!("(global.set $hr{event} (call $runtime_shared_array_{operation} {array}))"))
            }
            Action::EditArray { event, array, edit } => {
                let operation = match edit {
                    crate::runtime_hashes::ArrayEdit::Compact => "compact",
                    crate::runtime_hashes::ArrayEdit::Flatten => "flatten",
                };
                self.needs_hash_edits = true;
                let array = self.value(array)?;
                self.host_functions.push_str(&format!("(global $hr{event} (mut i32)(i32.const 0))\n"));
                Ok(format!("(global.set $hr{event} (call $runtime_shared_array_{operation} {array}))"))
            }
            Action::LastArray { event, array } => {
                let array = self.value(array)?;
                self.host_functions.push_str(&format!("(global $hr{event} (mut i32)(i32.const 0))\n"));
                Ok(format!("(global.set $hr{event} (call $runtime_shared_array_last {array}))"))
            }
        }
    }

    fn array_each(
        &mut self,
        iteration: &ArrayEach,
        next: NodeId,
        failures: &[NodeId],
        transfers: &Transfers<'_>,
    ) -> R<Code> {
        self.array_each_targets(iteration, transfers.exit(next),
            failures.iter().map(|failure| transfers.exit(*failure)).collect(),
            transfers.failure())
    }

    fn array_each_targets(&mut self, iteration: &ArrayEach, next: Code, failures: Vec<Code>, invalid: Code) -> R<Code> {
        self.needs_arrays = true;
        self.needs_runtime_hashes |= iteration.hash.is_some() || iteration.hash_input;
        let edit_slots = crate::host_each::in_place::private_slots(iteration);
        let filtering = iteration.in_place == Some(crate::plan::InPlace::Filter);
        if edit_slots || filtering {
            self.needs_hash_edits = true;
            self.needs_runtime_hashes = true;
        }
        let p = iteration.parameter.0;
        let source_loop = iteration.source_loop_initial();
        let input = if source_loop.is_some() { "(i32.const 0)".into() } else { self.value(&iteration.array)? };
        let carry_init = source_loop.map(|values| self.hash_action(
            &crate::runtime_hashes::Action::HandlerValues { event: p, values: values.to_vec() }
        )).transpose()?.unwrap_or_default();
        let input_start = iteration.input_start.as_ref().map(|start| self.value(start)).transpose()?;
        if iteration.indexed || input_start.is_some() {
            self.host_functions.push_str(&format!("(global $each{p}_cursor (mut i32)(i32.const 0))\n"));
        }
        self.host_functions.push_str(&format!(
            "(global $each{p}_array (mut i32)(i32.const 0))\n
             (global $each{p}_value (mut i32)(i32.const 0))\n"
        ));
        let entry = 0;
        let done = 1;
        let callback = |id: NodeId| id.0 as usize + 2;
        let root = callback(iteration.root);
        let mut edges = vec![vec![root, done], Vec::new()];
        edges.extend(iteration.nodes.iter().map(|node| match node {
            EachNode::Jump(next) => vec![callback(*next)],
            EachNode::Advance { .. } => vec![entry],
            EachNode::Stop { .. } | EachNode::Invalid => vec![done],
            EachNode::Hash { next, .. } => vec![callback(*next)],
            EachNode::Loop { next, failures, .. } => std::iter::once(callback(*next))
                .chain(failures.iter().map(|id| callback(*id)))
                .chain(std::iter::once(done))
                .collect(),
            EachNode::Branch { yes, no, .. } => vec![callback(*yes), callback(*no)],
            EachNode::Host { success, error, range, .. } =>
                vec![callback(*success), callback(*error), callback(*range), done],
        }));
        let facts = crate::lower_presence::solve(&self.expressions(), edges.len(), entry, |id| {
            let (test, barrier) = if id >= 2 {
                crate::lower_presence::callback(&iteration.nodes[id - 2])
            } else {
                (None, true)
            };
            (test, barrier, edges[id].clone())
        });
        let steps = crate::cfg_regions::structure(entry, &edges)?;
        let branch = |id| format!("(br $cfg{id})");
        self.active_parameters.insert(p);
        let outer_facts = self.presence.clone();
        let loop_code = crate::cfg_regions::emit(&steps, |id| {
            self.presence = facts[id].clone();
            if id == entry {
                if source_loop.is_some() { return Ok(branch(root)); }
                if input_start.is_some() {
                    return Ok(format!(
                        "(br_if $cfg{done} (i32.ge_u (local.get $i)(i32.load offset=4 (local.get $array))))
                         (local.set $length (call $line_end (local.get $array)(i64.extend_i32_u (local.get $i))))
                         (local.set $p{p} (call $byteslice (local.get $array)(i64.extend_i32_u (local.get $i))
                             (i64.extend_i32_u (i32.sub (local.get $length)(local.get $i)))))
                         (local.set $i (local.get $length))
                         (global.set $each{p}_cursor (call $integer (i64.extend_i32_u (local.get $i))))
                         {}", branch(root)
                    ));
                }
                if iteration.hash_input {
                    return Ok(format!(
                        "(br_if $cfg{done} (i32.eqz (local.get $i)))
                         (local.set $p{p} (call $array_new (i32.const 2)))
                         (i32.store offset=4 (local.get $p{p})(i32.const 2))
                         (call $array_put (local.get $p{p})(i32.const 0)(i32.load offset=4 (local.get $i)))
                         (call $array_put (local.get $p{p})(i32.const 1)(i32.load offset=8 (local.get $i)))
                         {}", branch(root)
                    ));
                }
                if edit_slots {
                    return Ok(format!(
                        "(br_if $cfg{done} (i32.eq (local.get $i)(local.get $length)))
                         (local.set $p{p} (i32.load offset=12 (call $array_item (local.get $array)(local.get $i))))
                         {}", branch(root)
                    ));
                }
                if iteration.shared_array_input {
                    let guard = if iteration.reverse {
                        format!("(br_if $cfg{done} (i32.eqz (local.get $i)))
                         (local.set $i (i32.sub (local.get $i)(i32.const 1)))")
                    } else {
                        format!("(br_if $cfg{done} (i32.ge_u (local.get $i)(i32.load offset=4 (local.get $array))))")
                    };
                    let index = if iteration.indexed {
                        format!("(global.set $each{p}_cursor (call $integer (i64.extend_i32_u (local.get $i))))")
                    } else { Code::new() };
                    return Ok(format!(
                        "{guard}{index}(local.set $p{p} (call $array_at (local.get $array)
                            (i64.extend_i32_u (local.get $i)))) {}", branch(root)
                    ));
                }
                return Ok(format!(
                    "(br_if $cfg{done} (i32.eq (local.get $i)(local.get $length)))
                     (local.set $p{p} (call $array_item (local.get $array)(local.get $i)))
                     {}", branch(root)
                ));
            }
            if id == done {
                return Ok(Code::new());
            }
            let mut push = |item: &Option<Value>| -> R<Code> {
                let Some(item) = item else { return Ok(Code::new()) };
                let item = self.value(item)?;
                let index = if filtering { "$kept" } else { "$i" };
                let write = if edit_slots {
                    format!("(i32.store offset=12 (call $array_item (local.get $array)(local.get {index})) {item})")
                } else if iteration.in_place.is_some() {
                    self.needs_hash_edits = true;
                    format!("(call $runtime_shared_array_set (local.get $array) (local.get {index}) {item})")
                } else if iteration.shared_output {
                    format!("(call $runtime_shared_array_push (global.get $each{p}_array) {item})")
                } else {
                    format!("(global.set $each{p}_array (call $stack_push (global.get $each{p}_array) {item}))")
                };
                Ok(if filtering {
                    format!("(if (i32.ne (local.get $kept)(local.get $i))(then {write}))
                        (local.set $kept (i32.add (local.get $kept)(i32.const 1)))")
                } else { write })
            };
            let cursor_update = |emitter: &mut Self, cursor: &Option<Value>| -> R<Code> {
                let Some(cursor) = cursor else { return Ok(Code::new()) };
                let value = emitter.value(cursor)?;
                Ok(format!("(local.set $i (i32.wrap_i64 (i64.load offset=8 {value})))"))
            };
            Ok(match &iteration.nodes[id - 2] {
                EachNode::Jump(next) => branch(callback(*next)),
                EachNode::Advance { append, cursor } => {
                    let append = push(append)?;
                    let cursor = cursor_update(self, cursor)?;
                    let advance = if source_loop.is_some() || input_start.is_some() || iteration.reverse {
                        Code::new()
                    } else if iteration.hash_input {
                        "(local.set $i (i32.load offset=12 (local.get $i)))"
                    } else {
                        "(local.set $i (i32.add (local.get $i)(i32.const 1)))"
                    };
                    format!("{append}{cursor}(local.set $s (i32.const 0)){advance}{}", branch(entry))
                }
                EachNode::Stop { index, value, append, cursor } => {
                    let append = push(append)?;
                    let save = if let Some(value) = value {
                        format!("(global.set $each{p}_value {})", self.value(value)?)
                    } else {
                        Code::new()
                    };
                    let cursor = cursor_update(self, cursor)?;
                    format!("{append}{save}{cursor}(local.set $s (i32.const {})){}", index + 2, branch(done))
                }
                EachNode::Invalid => format!("(local.set $s (i32.const 1)){}", branch(done)),
                EachNode::Hash { action, next } =>
                    format!("{} {}", self.hash_action(action)?, branch(callback(*next))),
                EachNode::Loop { iteration, next, failures } => {
                    let p = iteration.parameter.0;
                    let params = self.active_parameters.iter()
                        .map(|id| format!("(param $p{id} i32)")).collect::<Code>();
                    let args = self.active_parameters.iter()
                        .map(|id| format!("(local.get $p{id})")).collect::<Code>();
                    let targets = failures.iter().enumerate()
                        .map(|(index, _)| format!("(return (i32.const {}))", index + 2))
                        .collect();
                    let code = self.array_each_targets(iteration, "(return (i32.const 0))".into(),
                        targets, "(i32.const 1)".into())?;
                    let kept = if iteration.in_place == Some(crate::plan::InPlace::Filter) { "(local $kept i32)" } else { Code::new() };
                    self.host_functions.push_str(&format!(
                        "(func $nested_each{p} {params}(result i32)
                         (local $array i32)(local $length i32)(local $i i32)(local $s i32)
                         {kept}(local $host_reply i32)(local $p{p} i32){code})"
                    ));
                    let mut dispatch = format!(
                        "(local.set $s (call $nested_each{p} {args}))
                         (br_if $cfg{} (i32.eqz (local.get $s)))", callback(*next),
                    );
                    for (index, failure) in failures.iter().enumerate() {
                        dispatch.push_str(&format!(
                            "(br_if $cfg{} (i32.eq (local.get $s)(i32.const {})))",
                            callback(*failure), index + 2,
                        ));
                    }
                    dispatch.push_str(&format!("(local.set $s (i32.const 1)){}", branch(done)));
                    dispatch
                }
                EachNode::Branch { test, yes, no } => format!(
                    "(if {}(then {})(else {}))",
                    self.condition(test)?,
                    branch(callback(*yes)),
                    branch(callback(*no))
                ),
                EachNode::Host { call, success, error, range } => {
                    if let Some((definitions, code)) = self.regexp_transfer(
                        call, "$s", &branch(callback(*success)), &branch(callback(*error)),
                        &branch(callback(*range)), &format!("(local.set $s (i32.const 1)){}", branch(done)),
                    )? {
                        self.host_functions.push_str(&definitions);
                        return Ok(code);
                    }
                    let helper = self.host(call, Some(p))?;
                    self.host_functions.push_str(&helper);
                    let args = self.active_parameters.iter().map(|p| format!("(local.get $p{p})")).collect::<Code>();
                    format!(
                        "(local.set $s (call $h{} {args}))
                         (br_if $cfg{} (i32.eqz (local.get $s)))
                         (br_if $cfg{} (i32.eq (local.get $s)(i32.const 1)))
                         (br_if $cfg{} (i32.eq (local.get $s)(i32.const 2)))
                         (local.set $s (i32.const 1)){}",
                        call.event, callback(*success), callback(*error), callback(*range), branch(done)
                    )
                }
            })
        });
        self.active_parameters.remove(&p);
        self.presence = outer_facts;
        let loop_code = loop_code?;
        let init = if iteration.collect {
            use crate::plan::HashInitializer;
            match &iteration.hash {
                Some(HashInitializer::New(pairs) | HashInitializer::NewParams(pairs) | HashInitializer::NewIndifferent(pairs)) => {
                    let constructor = match iteration.hash {
                        Some(HashInitializer::NewParams(_)) => "runtime_params_new",
                        _ => "runtime_hash_new",
                    };
                    let mut code = format!("(global.set $each{p}_array (call ${constructor}))");
                    if matches!(iteration.hash, Some(HashInitializer::NewIndifferent(_))) {
                        code.push_str(&format!("(i32.store (global.get $each{p}_array)(i32.const 10))"));
                    }
                    for pair in pairs {
                        let pair = self.value(pair)?;
                        code.push_str(&format!(
                            "(drop (call $runtime_hash_set (global.get $each{p}_array) {pair}))"
                        ));
                    }
                    code
                }
                Some(HashInitializer::Existing(hash)) => {
                    format!("(global.set $each{p}_array {})", self.value(hash)?)
                }
                None if iteration.shared_output => {
                    self.needs_runtime_hashes = true;
                    format!("(global.set $each{p}_array (call $runtime_shared_array_new))")
                }
                None => format!("(global.set $each{p}_array (call $stack_empty))"),
            }
        } else {
            Code::new()
        };
        // Native functions can reach several loops in one activation. The
        // Wasm locals are zeroed on function entry, so initialize them again
        // when control enters each loop. Backedges only enter the loop body.
        let (source, index) = if source_loop.is_some() {
            (Code::new(), "(i32.const 0)".into())
        } else if let Some(start) = input_start.as_ref() {
            (format!("(local.set $array {input})"),
             format!("(i32.wrap_i64 (i64.load offset=8 {start}))"))
        } else if iteration.hash_input {
            (Code::new(), format!("(i32.load offset=16 {input})"))
        } else if edit_slots {
            (format!("(local.set $array (call $runtime_shared_array_edit_slots {input}))
                (local.set $length (i32.load offset=4 (local.get $array)))"), "(i32.const 0)".into())
        } else if iteration.shared_array_input {
            let index = if iteration.reverse {
                "(i32.load offset=4 (local.get $array))"
            } else {
                "(i32.const 0)"
            };
            (format!("(local.set $array {input})"), index.to_owned())
        } else if iteration.shared_output {
            (format!("(local.set $array {input})
                (if (i32.eq (i32.load8_u (local.get $array))(i32.const 8))
                    (then (local.set $array (i32.load offset=8 (local.get $array)))))
                (local.set $array (call $array_dense (local.get $array)))
                (local.set $length (i32.load offset=4 (local.get $array)))"), "(i32.const 0)".into())
        } else {
            (format!("(local.set $array (call $array_dense {input}))
                (local.set $length (i32.load offset=4 (local.get $array)))"), "(i32.const 0)".into())
        };
        let cursor = if input_start.is_some() {
            format!("(global.set $each{p}_cursor (call $integer (i64.extend_i32_u (local.get $i))))")
        } else {
            Code::new()
        };
        let (reset, finish) = if filtering {
            ("(local.set $kept (i32.const 0))", format!(
                "(call $runtime_shared_array_finish_filter {input} (local.get $i)(local.get $kept))"))
        } else { (Code::new(), Code::new()) };
        let mut code = format!(
            "{source}(local.set $s (i32.const 0))(local.set $i {index}){init}{reset}
             {carry_init}{loop_code}{cursor}{finish}
             (if (i32.eqz (local.get $s))(then {}))",
            next
        );
        for (index, failure) in failures.iter().enumerate() {
            code.push_str(&format!(
                "(if (i32.eq (local.get $s)(i32.const {}))(then {}))",
                index + 2,
                failure
            ));
        }
        code.push_str(&invalid);
        Ok(code)
    }
}
fn is_request_body(arena: &Expressions, value: &Value) -> bool {
    matches!(value, Value::Dynamic { id, .. } if matches!(arena.nodes[id.0 as usize], Expr::Body))
}

fn packed_lookup_buckets(entries: &[(u32, u32)], active: &[u8]) -> Option<Vec<u8>> {
    // Estimate the original layout with five-byte active headers and split
    // at longer zero runs. Leave room for the probe helper and its operands.
    let mut previous: Option<usize> = None;
    let mut active_size = 0;
    for (index, &byte) in active.iter().enumerate() {
        if byte != 0 {
            active_size += previous.map_or(1, |prior| (index - prior).min(6));
            previous = Some(index);
        }
    }
    let packed_size = entries.len() * 3;
    if packed_size + 128 >= active_size {
        return None;
    }
    let mut buckets = Vec::with_capacity(packed_size);
    for &(key, output) in entries {
        buckets.extend(u16::try_from(key).ok()?.to_le_bytes());
        buckets.push(u8::try_from(output).ok()?);
    }
    Some(buckets)
}

fn frozen_string_literal(arena: &Expressions, id: ExprId) -> Option<(Vec<u8>, Encoding)> {
    if !arena.frozen_strings.contains(&id) {
        return None;
    }
    let mut expr = &arena.nodes[id.0 as usize];
    let mut encoding = None;
    loop {
        let source = match expr {
            Expr::Copy { value } => value,
            Expr::Encoded { value, encoding: mode, .. } => {
                encoding.get_or_insert(*mode);
                value
            }
            Expr::ClassName { display, .. } => {
                let mode = if display.is_ascii() { Encoding::Ascii } else { Encoding::Utf8 };
                return Some((display.as_bytes().to_vec(), encoding.unwrap_or(mode)));
            }
            _ => return None,
        };
        match source {
            Value::Bytes(bytes) => return Some((bytes.as_ref().clone(), encoding.unwrap_or(Encoding::Utf8))),
            Value::Dynamic { id, .. } if !arena.mutable_string_content(source) =>
                expr = &arena.nodes[id.0 as usize],
            _ => return None,
        }
    }
}

fn expression_parameters(arena: &Expressions) -> Vec<Vec<u32>> {
    let mut parameters: Vec<Vec<u32>> = Vec::with_capacity(arena.nodes.len());
    for (id, expr) in arena.nodes.iter().enumerate() {
        let mut free = BTreeSet::new();
        let add = |free: &mut BTreeSet<u32>, value: &Value| {
            if let Value::Dynamic { id, .. } = value {
                free.extend(parameters[id.0 as usize].iter().copied());
            }
        };
        let bind = |free: &mut BTreeSet<u32>, item: ExprId| {
            free.remove(&item.0);
            free.retain(|&id| !matches!(arena.nodes[id as usize],
                Expr::IterationIndex { parameter, .. } if parameter == item));
        };
        match expr {
            Expr::IterationIndex { .. } | Expr::Parameter { .. } | Expr::HeapParameter { .. } | Expr::HashPairParameter { .. } | Expr::ArrayParameter { .. } | Expr::StackParameter { .. } => {
                free.insert(id as u32);
            }
            Expr::Scan { array, parameter, previous, history, seed, update, capture, .. } => {
                if let Some(seed) = seed { add(&mut free, seed); }
                add(&mut free, update);
                if let Some((slot, _, body)) = capture.as_deref() {
                    add(&mut free, body);
                    free.remove(&slot.0);
                }
                bind(&mut free, *parameter);
                free.remove(&previous.0);
                free.remove(&history.0);
                add(&mut free, array);
                if let Some((_, seed, _)) = capture.as_deref() { add(&mut free, seed); }
            }
            Expr::FoldFields { array, parameter, fields } => {
                for (_, _, body) in fields { add(&mut free, body); }
                bind(&mut free, *parameter);
                for (slot, _, _) in fields { free.remove(&slot.0); }
                add(&mut free, array);
                for (_, initial, _) in fields { add(&mut free, initial); }
            }
            Expr::Fold {
                array,
                initial,
                parameter,
                accumulator,
                body,
                ..
            } => {
                add(&mut free, body);
                bind(&mut free, *parameter);
                free.remove(&accumulator.0);
                add(&mut free, array);
                add(&mut free, initial);
            }
            Expr::Iterate {
                array,
                parameter,
                body,
                guard,
                mode,
            } => {
                add(&mut free, body);
                if let Some(guard) = guard {
                    add(&mut free, guard);
                }
                bind(&mut free, *parameter);
                if let Iteration::MapLive(live) = mode {
                    free.remove(&live.0);
                }
                add(&mut free, array);
            }
            _ => expr.visit_inputs(|value| add(&mut free, value)),
        }
        if let Some(scope) = arena.scopes.get(&ExprId(id as u32)) {
            free.insert(scope.0);
        }
        parameters.push(free.into_iter().collect());
    }
    parameters
}
pub fn emit(app: &Application) -> R<Output> {
    emit_with_log(app, None)
}

pub fn emit_with_log(
    app: &Application, reporter: Option<crate::analysis_log::Reporter>,
) -> R<Output> {
    let symbols = Symbols::default();
    lower(app, reporter, &symbols)?.assemble(reporter)
}

/// Compile the static application from typed fragments, placing memoized
/// expressions after reachability analysis.
pub fn lower<'a>(
    app: &Application, reporter: Option<crate::analysis_log::Reporter>, symbols: &'a Symbols,
) -> R<LoweredModule<'a>> {
    lower_with_facts(app, reporter, None, None, &symbols.0, None)
}

#[chiburu_wasm_templates::lower]
fn lower_with_facts<'a>(
    app: &Application, reporter: Option<crate::analysis_log::Reporter>,
    proven_borrows: Option<crate::literal_borrows::Borrows>,
    region_reads: Option<HashSet<u32>>,
    symbols: &'a bumpalo::Bump,
    session: Option<&'a EditSession<'_>>,
) -> R<LoweredModule<'a>> {
    use crate::analysis_log::phase;
    crate::residual_contract::verify()?;
    let graph = phase(reporter, "residual_graph", || crate::residual_cfg::Graph::application(&app.plan))?;
    let layout = phase(reporter, "control_sharing", || crate::cfg_sharing::share(app, &graph))?;
    let structured = phase(reporter, "control_structure", || crate::cfg_structure::structure(app, &graph, &layout))?;
    let results = cfg_results::for_application(&app.plan.nodes, &graph, &layout, region_reads.as_ref());
    let mut e = phase(reporter, "emitter_setup", || Ok::<_, String>(Emitter::new(app, proven_borrows)))?;
    let text_entry = app.plan.string_export.is_some();
    if text_entry {
        if !e.js_target || !crate::wasm_compact::request_gc_enabled() {
            return Err("Chiburu.export requires JS String Builtins and WasmGC".into());
        }
        e.js_strings = true;
    }
    e.wit_outputs = crate::wit_output::Outputs::new(layout.live_nodes().filter_map(|id| {
        app.responses.get(&id).and_then(Option::as_ref)
    }));
    e.host_frames = crate::host_frames::Frames::new(
        layout.live_nodes().map(|id| &app.plan.nodes[id]),
    );
    let mut functions = Code::new();
    let mut bodies = Builder::default();
    let mut cached = Builder::default();
    let mut expressions = Vec::new();
    let mut offset = 0;
    let mut has_constructor = false;
    let mut inputs = edit::Inputs::default();
    let mut reused = 0;
    let mut emitted_bodies = 0;
    let mut emit_function = |body: Code, cache: bool| -> R<()> {
        has_constructor |= body.has_constructor();
        let builder = if cache { &mut cached } else { &mut bodies };
        if let Some(session) = session {
            if !body.is_empty() {
                let recorded = inputs.functions.record(cache, &body);
                let hit = session.append(symbols, builder, recorded, &mut offset)?;
                emitted_bodies += 1;
                reused += usize::from(hit);
            }
        } else {
            builder.append(symbols, &body, &mut offset)?;
        }
        Ok(())
    };
    phase(reporter, "native_functions", || {
        e.native_cfg.specialized_call_sites = e.native_specializations.sites();
        let variants = std::mem::take(&mut e.native_specializations.by_function);
        for function in &app.plan.native_functions {
            let mut fragments = variants.get(&function.id).map(|_| BTreeMap::new());
            emit_function(e.recursive_function(function, "", None, fragments.as_mut())?, false)?;
            if let Some(variants) = variants.get(&function.id) {
                for (index, guards) in variants.iter().enumerate() {
                    e.native_cfg.specialized_bodies += 1;
                    emit_function(e.recursive_function(
                        function, &format!("_special{index}"), Some(guards), fragments.as_mut(),
                    )?, false)?;
                }
            }
        }
        Ok::<_, String>(())
    })?;
    phase(reporter, "entry_functions", || {
        let facts = crate::lower_presence::solve(&e.expressions(), graph.edges.len(), layout.root, |id| {
            let (test, barrier) = crate::lower_presence::node(&app.plan.nodes[id]);
            (test, barrier, graph.edges[id].ordered().map(|target| layout.canonical(target)).collect())
        });
        for function in &structured.functions {
            emit_function(e.control_function(
                function, &layout, &structured, &facts, &results, region_reads.as_ref(),
            )?, false)?;
        }
        Ok::<_, String>(())
    })?;
    drop(graph);
    e.presence = Default::default();
    let mut emitted = BTreeSet::new();
    loop {
        while let Some(id) = e.js_text.pending.pop() {
            emit_function(e.text_function(id)?, false)?;
        }
        let mut pending = e.live.difference(&emitted).copied().collect::<Vec<_>>();
        // Discover all live projections before choosing scan storage. Scans
        // can consume earlier scans, so lower consumers before producers.
        if !e.scan_demands.is_empty() && pending.len() > 1 {
            let arena = e.expressions();
            let last = *pending.last().unwrap();
            pending.retain(|id| !matches!(arena.nodes[*id as usize], Expr::Scan { .. }));
            if pending.is_empty() { pending.push(last); }
        }
        if pending.is_empty() {
            break;
        }
        if e.observes_string_identity {
            let arena = app.plan.expressions.borrow();
            let literals = pending.iter().copied().filter(|&id| e.parameters[id as usize].is_empty())
                .filter_map(|id| frozen_string_literal(&arena, ExprId(id)).map(|(bytes, enc)| (id, bytes, enc)));
            e.frozen_literals.prepare(&mut e.data, literals);
        }
        for id in pending {
            emit_function(e.expression(id)?, false)?;
            for (item, body) in e.pending.drain(..) {
                emit_function(body, true)?;
                expressions.push(item);
            }
            emitted.insert(id);
        }
    }
    if let Some(observations) = e.literal_observations.take() {
        // Ignore identity expressions abandoned by the symbolic analysis.
        // Only redo lowering when the omitted checks make a borrow legal.
        let borrows = crate::literal_borrows::Borrows::analyze(&app.plan, &e.expressions(), Some(&observations));
        if borrows.allows_any() {
            drop((e, functions, bodies, cached, expressions, structured, layout));
            return lower_with_facts(app, reporter, Some(borrows), region_reads, symbols, session);
        }
        e.literal_borrows = borrows;
    }
    // Only reads reached by emission demand a region's return value.
    // Retry with the same expression lowering and preserve evaluation of the
    // returned expression, even when its value no longer crosses the edge.
    if region_reads.is_none() && layout.live_nodes().any(|id| {
        matches!(app.plan.nodes[id], Node::Region { next: Some(_), .. })
            && !e.region_reads.contains(&(id as u32))
    }) {
        let borrows = std::mem::take(&mut e.literal_borrows);
        let reads = std::mem::take(&mut e.region_reads);
        drop((e, functions, bodies, cached, expressions, structured, layout, results));
        return lower_with_facts(app, reporter, Some(borrows), Some(reads), symbols, session);
    }
    debug_assert!(region_reads.as_ref().is_none_or(|reads| e.region_reads.is_subset(reads)));
    let lookup_scratch = if e.finite_lookup_tables.is_empty() { 0 } else { 8 };
    let reply_scratch = e.wit_outputs.scratch_bytes();
    let case_tables = [0, 1].map(|mode| {
        e.unicode_case_modes[mode].then(|| crate::string_case::table(mode == 1))
    });
    let successor_table = e.needs_string_successor.then(crate::string_transforms::successor_table);
    let case_bytes: usize = case_tables.iter().flatten().copied().chain(successor_table.as_deref())
        .map(|bytes| bytes.len().next_multiple_of(8)).sum();
    if e.computed_fields {
        e.needs_runtime_hashes = true;
        e.host_functions.push_str(include_str!("request_reads.wat"));
    }
    let needs_views = e.needs_split_views || e.needs_runtime_hashes || e.needs_table_substitution || e.needs_byte_substitution
        || e.needs_request_body
        || has_constructor
        || e.host_functions.has_constructor();
    // Check each constrained field on its bounded wire span before any app or
    // host call. Absent entries never visit this code; empty values still do.
    let js_request_fields = !text_entry && e.js_target && (e.js_strings || !e.input_fields.is_empty() || e.computed_fields);
    let deferred_headers = js_request_fields && e.request_index.is_none() && crate::wasm_compact::request_gc_enabled();
    if deferred_headers {
        e.host_functions.push_str(include_str!("js_request_headers.wat"));
    }
    e.js_strings = text_entry || js_request_fields;
    let mut request_field_checks = Code::new();
    let request_index = e.request_index.clone();
    // Open contracts size their hash table at validation time.
    let table_bytes = request_index.as_ref().map_or(0, |index| index.bytes(js_request_fields));
    let fixed_index = request_index.as_ref().map(|index| index.validation(&mut e)).transpose()?;
    for (name, text) in &app.plan.expressions.borrow().optional_request_fields {
        let condition = if let Some(index) = &request_index {
            let slot = index.slot(name.as_bytes()).ok_or("optional key outside request contract")?;
            format!("(i32.eq (local.get $slot)(i32.const {slot}))")
        } else {
            let key = e.raw_bytes(name.as_bytes().to_vec())?;
            let len = name.len();
            format!("(if (result i32) (i32.eq (local.get $len)(i32.const {len}))(then (call $equal_bytes (local.get $name){key}(i32.const {len})))(else (i32.const 0)))")
        };
        let bytes = e.raw_bytes(text.as_bytes().to_vec())?;
        let size = text.len();
        let compare = if js_request_fields {
            format!("(if (i32.eqz (call $request_value_equals (local.get $value){bytes}(i32.const {size})(local.get $cell)))
                (then (return (i32.const 0))))")
        } else {
            format!("(if (i32.ne (i32.load (local.get $value))(i32.const {size}))(then (return (i32.const 0))))
               (if (i32.eqz (call $equal_bytes (i32.add (local.get $value)(i32.const 4)){bytes}(i32.const {size})))
                 (then (return (i32.const 0))))")
        };
        request_field_checks.push_str(&format!(
            "(if {condition}(then
               (local.set $value (i32.add (local.get $name)(local.get $len)))
               {compare}))"
        ));
    }
    let (required_fields, utf8_fields) = {
        let arena = app.plan.expressions.borrow();
        (arena.required_request_fields.clone(), arena.request_fields_utf8)
    };
    for name in required_fields.iter().filter(|_| request_index.is_none()) {
        let key = e.raw_bytes(name.clone())?;
        let len = name.len();
        request_field_checks.push_str(&format!(
            "(if (i32.eq (local.get $len)(i32.const {len}))(then
                (if (call $equal_bytes (local.get $name){key}(i32.const {len}))(then
                  (local.set $required_seen (i32.add (local.get $required_seen)(i32.const 1)))))))"
        ));
    }
    if utf8_fields {
        request_field_checks.push_str("(local.set $value (i32.add (local.get $name)(local.get $len)))");
        if js_request_fields {
            request_field_checks.push_str("(if (i32.ge_s (i32.load (local.get $value))(i32.const 0))(then ");
        }
        request_field_checks.push_str("(if (i32.eqz (call $utf8 (i32.add (local.get $value)(i32.const 4))(i32.load (local.get $value))))
               (then (return (i32.const 0))))");
        if js_request_fields { request_field_checks.push_str("))"); }
    }
    let env_fields_bytes = e.input_fields.len() * 4;
    let text_cache_bytes = 8 * e.text_loops.len();
    let env_values_bytes = (env_fields_bytes + text_cache_bytes).next_multiple_of(8);
    let fetch_input = e.needs_request_body && crate::wasm_compact::request_gc_enabled();
    let lazy_input = fetch_input && e.js_strings;
    // Reserve a single suffix byte after the header for a nonresident body.
    let request_body_bytes = if lazy_input { 24 } else if e.needs_request_body { 16 } else { 0 };
    let string_view_tail = needs_views.then_some(lookup_scratch + table_bytes + env_values_bytes + request_body_bytes + reply_scratch + case_bytes);
    // Establish request-local identities before any Ruby activation. Seed
    // constants must be laid out before the end of immutable data is fixed.
    let mut saved_collection_initializers = Code::new();
    for address in e.saved_hashes.values() {
        writeln!(saved_collection_initializers, "(call $runtime_hash_init (i32.const {address}))").unwrap();
    }
    for (id, address) in e.saved_arrays.clone() {
        writeln!(saved_collection_initializers, "(call $runtime_shared_array_init (i32.const {address}))").unwrap();
        let seeds = e.expressions().saved_array_seeds.get(&id).cloned();
        if let Some(items) = seeds {
            for item in items {
                let pointer = e.constant(&item)?;
                let value = if matches!(item, Value::Bytes(_)) {
                    format!("(call $copy (i32.const {pointer}))")
                } else { format!("(i32.const {pointer})") };
                writeln!(saved_collection_initializers,
                    "(call $runtime_shared_array_push (i32.const {address}) {value})").unwrap();
            }
            writeln!(saved_collection_initializers, "(call $freeze_collection (i32.const {address}))").unwrap();
        }
    }
    // String payloads in this prefix are immutable compiler data. Finalize
    // the bound before laying out lazy frames and writable view slots.
    let literal_end = e.data.len();
    let frame_layout = e.frame_files.as_ref().map(|files| {
        files.layout(&mut e.data, &e.constants, string_view_tail)
    });
    let immutable_end = frame_layout.as_ref().map_or(e.data.len(), |layout| layout.memory_end);
    let table = immutable_end + lookup_scratch;
    let env_values = table + table_bytes;
    let request_body_slot = env_values + env_values_bytes;
    let reply_parts = request_body_slot + request_body_bytes;
    let case_base = reply_parts + reply_scratch;
    let start = case_base + case_bytes;
    if start > 67108864 {
        return Err("immutable data exceeds native memory limit".into());
    }
    let pages = (start + 65535) / 65536;
    let root = layout.root;
    let mut data = Code::new();
    if let Some(range) = frame_layout.as_ref().map(|layout| &layout.string_view_range)
        .filter(|range| !range.is_empty())
    {
        // The descriptor scratch is already zero in a new instance.
        crate::frame_files::active(&mut data, 0, &e.data[..range.start]);
        if range.end != e.data.len() {
            crate::frame_files::active(&mut data, range.end, &e.data[range.end..]);
        }
    } else {
        crate::frame_files::active(&mut data, 0, &e.data);
    }
    let lazy_frames = frame_layout.as_ref().is_some_and(|layout| layout.has_lazy_frames());
    let accessor = if let Some(runtime) = frame_layout.as_ref().and_then(|layout| layout.runtime.as_ref()) {
        e.host_functions.push_str(runtime);
        Some(if lazy_frames { "frame_string_data" } else { "span_string_data" })
    } else if (e.js_strings || e.needs_request_body || e.frozen_literals.shared != 0) && !e.string_replace_runtime {
        e.host_functions.push_str(include_str!("span_string_data.wat"));
        Some("span_string_data")
    } else {
        None
    };
    if e.string_replace_runtime {
        let runtime = crate::string_replace::replace_wat();
        let runtime = if e.js_strings {
            Cow::Owned(runtime.replace(";; JS_REPLACE", crate::js_string::replace()))
        } else {
            Cow::Borrowed(&runtime)
        };
        if lazy_frames {
            e.host_functions.push_str(&runtime.replace(";; LAZY_STRING_DATA",
                "(if (i32.lt_s (local.get $bytes)(i32.const 0))
                   (then (return (call $frame_string_data (local.get $p)))))"));
        } else {
            e.host_functions.push_str(&runtime);
        }
    } else if let Some(accessor) = accessor {
        e.host_functions.push_str(&crate::string_replace::inline_data_wat().replace(
            "(i32.add (local.get $p) (i32.const 8))", &format!("(call ${accessor} (local.get $p))"),
        ));
    } else {
        e.host_functions.push_str(crate::string_replace::inline_data_wat());
    }
    if let Some(layout) = &frame_layout {
        data.push_str(&layout.passive_data);
    }
    if env_fields_bytes != 0 {
        data.push_str(&format!("(global $env_values i32 (i32.const {env_values}))\n"));
        let initialized_bytes = if text_cache_bytes != 0 { env_fields_bytes } else { env_values_bytes };
        crate::frame_files::active(&mut data, env_values, &vec![0xff; initialized_bytes]);
    }
    if text_cache_bytes != 0 {
        let text_cache = env_values + env_fields_bytes;
        data.push_str(&format!("(global $text_cache i32 (i32.const {text_cache}))\n"));
    }
    if e.needs_request_body {
        // Match the borrowed String layout, including its initially empty
        // binary-view link in the word before the header.
        let header = request_body_slot + 4;
        data.push_str(&format!("(global $request_body_header i32 (i32.const {header}))\n"));
    }
    if lazy_frames {
        let copy = include_str!("frame_string_copy.wat");
        if e.string_replace_runtime {
            e.host_functions.push_str(&copy.replace(
                ";; CHECK_STRING_REPLACEMENT",
                "(br_if $materialized (call $string_embedded (local.get $p)))",
            ));
        } else {
            e.host_functions.push_str(copy);
        }
    } else {
        e.host_functions.push_str(
            "(func $string_copy (param $out i32)(param $p i32)(param $length i32)\n\
             (memory.copy (local.get $out)(call $string_data (local.get $p))(local.get $length)))\n",
        );
    }
    if !e.finite_lookup_tables.is_empty() {
        data.push_str(&format!("(global $finite_lookup_scratch i32 (i32.const {immutable_end}))\n"));
        crate::frame_files::passive(&mut data, "finite_lookup_tables", &e.finite_lookup_tables);
        e.host_functions.push_str(include_str!("finite_string_lookup_passive.wat"));
    }
    let mut case_address = case_base;
    for (mode, bytes) in case_tables.into_iter().enumerate() {
        if let Some(bytes) = bytes {
            crate::string_case::emit(mode, case_address, bytes, &mut data, &mut e.host_functions);
            case_address += bytes.len().next_multiple_of(8);
        }
    }
    if let Some(bytes) = successor_table {
        crate::frame_files::passive(&mut data, "successor_data", &bytes);
        e.host_functions.push_str(&include_str!("string_successor.wat")
            .replace("@TABLE@", case_address)
            .replace("@BYTES@", bytes.len()));
    }
    if e.needs_backtraces {
        let backtrace = include_str!("backtrace_runtime.wat");
        if e.string_replace_runtime {
            let (before, cells) = backtrace.split_once(";; BEGIN_BACKTRACE_CELLS").expect("backtrace cells start");
            let (copy, after) = cells.split_once(";; END_BACKTRACE_CELLS").expect("backtrace cells end");
            let before = before.replace(";; EXISTING_BACKTRACE_ARRAY", "(local.set $node (i32.const 0))");
            e.host_functions.push_str(&format!("{before}
                (if (local.get $node)
                 (then (call $copy_frame_strings (local.get $out)(local.get $data)(local.get $count)))
                 (else {copy})){after}"));
        } else {
            e.host_functions.push_str(backtrace);
        }
    }
    if e.needs_backtrace_join {
        e.host_functions.push_str(include_str!("backtrace_join.wat"));
    }
    if e.needs_request_body && !e.string_replace_runtime {
        e.host_functions.push_str(include_str!("request_body.wat"));
    }
    let imports = e
        .imports
        .iter()
        .map(|((module, name), id)| {
            format!(
                "(import {} {} (func $hi{id} (param i32 i32)(result i32 i32 i32)))",format!("{module:?}"),format!("{name:?}")
            )
        })
        .collect::<Code>();
    let view_pool = frame_layout.as_ref().is_some_and(|layout| !layout.string_view_range.is_empty());
    if js_request_fields {
        e.host_functions.push_str(crate::js_string::request_fields(request_index.is_some()));
    }
    if e.js_strings {
        e.host_functions = e.host_functions.replace("(func $string_data ", "(func $byte_string_data ");
        e.host_functions.push_str(crate::js_string::runtime(view_pool, literal_end, !text_entry));
    } else if !e.imports.is_empty() {
        e.host_functions.push_str("(func $put_host_text (param $p i32)(param $s i32)(result i32)
          (call $put_string (local.get $p)(local.get $s)))");
    }
    if !e.imports.is_empty() {
        e.host_functions.push_str(&crate::js_string::reader(e.js_strings));
    }
    // Raw WIT callers do not supply implementation proofs. The linked
    // adapter sets them once, on the first allocation of this RubyState.
    if e.host_contract {
        e.host_functions.push_str(r#"
(global $host_contract (mut i32) (i32.const 0))
(func $alloc_request (export "alloc_request") (param $n i32)(param $flags i32)(result i32)
 (if (global.get $used)(then unreachable))
 (global.set $host_contract (local.get $flags))
 (call $alloc (local.get $n)))"#);
    }
    if e.needs_request_body {
        let virtual_span = if lazy_input {
            "(if (global.get $input_length)(then
               (if (local.get $n)(then unreachable))
               (local.set $n (global.get $input_length))
               (local.set $p (global.get $input_window))))"
        } else { Code::new() };
        e.host_functions.push_str(&format!("(func $set_body_span (param $p i32)(param $n i32)
            {virtual_span}
            (i32.store offset=4 (global.get $request_body_header)(local.get $n))
            (i32.store offset=8 (global.get $request_body_header)(local.get $p)))"));
    }
    if fetch_input {
        e.host_functions.push_str(include_str!("fetch_input.wat"));
    } else if e.needs_request_body {
        e.host_functions.push_str("(func $input_body (result i32) (global.get $request_body_header))");
    }
    if lazy_input {
        e.host_functions = e.host_functions
            .replace("(func $string_data ", "(func $string_span ")
            .replace("(; BORROW_SPAN ;) (call $string_data ", "(call $string_span ")
            .replace(";; MATERIALIZE_SMALL_SPAN", "(local.set $bytes (call $resident (local.get $bytes)))");
        e.host_functions.push_str(include_str!("lazy_input.wat"));
    } else if !e.imports.is_empty() {
        e.host_functions.push_str("(func $host_bytes_omitted (param i32)(result i32)(i32.const 0))
          (func $put_host_bytes (param $p i32)(param $s i32)(result i32)
          (call $put_string (local.get $p)(local.get $s)))");
    }
    let js_byte_substitution = e.js_strings && e.needs_js_byte_substitution;
    let mut js_imports = match (e.js_strings, js_byte_substitution) {
        (_, true) => format!("{}{}", crate::js_string::imports(!text_entry), crate::js_string::substitution_import()),
        (true, false) => crate::js_string::imports(!text_entry).to_owned(),
        (false, false) => Code::new(),
    };
    if e.needs_js_decode {
        if !crate::wasm_compact::request_gc_enabled() {
            js_imports.push_str(crate::js_string::decode_import());
        }
        e.host_functions.push_str(crate::js_string::prepare_text());
    }
    if lazy_input {
        js_imports.push_str(r#"
(import "chiburu:bridge/v1" "materialize-body" (func $materialize_body (param i32 i32)))
(import "chiburu:bridge/v1" "borrow-body" (func $borrow_body (param i32 i32 i32)))
"#);
    }
    if deferred_headers {
        js_imports.push_str(r#"(import "chiburu:bridge/v1" "request-header" (func $request_header (param externref i32)(result externref)))"#);
    }
    if fetch_input {
        js_imports.push_str(r#"(import "chiburu:bridge/v1" "fetch-body" (func $fetch_body (result i32 i32)))"#);
    }
    js_imports.push_str(e.js_text.imports());
    for &key in &e.edit_predicates {
        let name = format!("\"{key}\"");
        js_imports.push_str(&format!(r#"(import "chiburu:edit/guard" {name} (func $edit_{key} (param i64 i64)(result i32)))"#));
    }
    for (&cell, layout) in &e.storage.declarations {
        if layout.scalar.is_none() { continue; }
        for field in layout.fields() {
            e.host_functions.push_str(&format!("(global $cell{cell}_{field} (mut i32)(i32.const 0))"));
        }
    }
    let host_functions = std::mem::take(&mut e.host_functions);
    let (host_frame_functions, host_frames) =
        std::mem::take(&mut e.host_frames).finish(!e.imports.is_empty(), e.js_strings);
    let (wit_output_functions, wit_outputs) = if text_entry {
        (Code::new(), Default::default())
    } else {
        std::mem::take(&mut e.wit_outputs).finish(e.js_strings)
    };
    let arrays = if e.needs_arrays {
        let mut runtime = format!("{}{}", include_str!("array_runtime.wat"), include_str!("array_literal.wat"));
        if e.needs_string_lines {
            runtime.push_str(include_str!("string_lines.wat"));
        }
        runtime
    } else {
        Code::new()
    };
    let scalar_runtime = include_str!("scalar_runtime.wat");
    // GC arrays have byte capacities independent of linear-memory pages.
    // These private operations are consumed by request_gc during sealing.
    let (scalar_runtime, capacity) = if crate::wasm_compact::request_gc_enabled() {
        js_imports.push_str(r#"
(import "chiburu:arena/v1" "capacity" (func $arena_capacity (result i32)))
(import "chiburu:arena/v1" "grow" (func $arena_grow (param i32)))
"#);
        let (before, rest) = scalar_runtime.split_once(";; BEGIN_LINEAR_GROW").unwrap();
        let (_, after) = rest.split_once(";; END_LINEAR_GROW").unwrap();
        (format!("{before}
          (if (i32.gt_u (local.get $next)(call $arena_capacity))
            (then (call $arena_grow (local.get $next))))
          {after}"), "(call $arena_capacity)")
    } else {
        (scalar_runtime, "(i32.shl (memory.size)(i32.const 16))")
    };
    let scalar_runtime = match e.constants.get(&Value::int(-1)) {
        // Integers are immutable. Reuse the existing literal for missing offsets.
        Some(address) => Cow::Owned(scalar_runtime.replace(" ;; INTEGER_MINUS_ONE", &format!(
            "(if (i64.eq (local.get $n)(i64.const -1))(then (return (i32.const {address}))))"
        ))),
        None => Cow::Borrowed(&scalar_runtime),
    };
    let scalar_runtime = if e.string_replace_runtime {
        let (before, storage) = scalar_runtime.split_once(";; BEGIN_STRING_STORAGE").expect("String storage start");
        let (_, after) = storage.split_once(";; END_STRING_STORAGE").expect("String storage end");
        Cow::Owned(format!("{before}{}{after}", crate::string_replace::storage_wat()))
    } else {
        scalar_runtime
    };
    let scalar_runtime = if let Some(index) = fixed_index {
        Cow::Owned(request_index::install(&scalar_runtime, index))
    } else { scalar_runtime };
    let scalar_runtime = if request_field_checks.is_empty() && required_fields.is_empty() { scalar_runtime } else {
        let mut runtime = scalar_runtime.replace(";; OPTIONAL_REQUEST_FIELDS", &request_field_checks);
        if !required_fields.is_empty() {
            runtime = runtime.replace("(; REQUIRED_FIELD_COUNTER ;)", "(local $required_seen i32)")
                .replace(";; REQUIRED_REQUEST_FIELDS", &format!(
                    "(if (i32.ne (local.get $required_seen)(i32.const {}))(then (return (i32.const 0))))",
                    required_fields.len(),
                ));
        }
        std::borrow::Cow::Owned(runtime)
    };
    let scalar_runtime = if e.needs_request_body {
        Cow::Owned(scalar_runtime.replace(
            " ;; REQUEST_BODY",
            r#"
 (if (i32.gt_u (local.get $limit)(global.get $heap))(then (return (i32.const 0))))
 (i32.store (global.get $request_body_header) (i32.const 3))
 (call $set_body_span (local.get $value)(i32.sub (local.get $limit)(local.get $value)))"#,
        ))
    } else {
        scalar_runtime
    };
    let runtime = if view_pool {
        let view = include_str!("string_span_view.wat");
        let view = if e.string_replace_runtime {
            let (before, data) = view.split_once(";; BEGIN_STRING_VIEW_DATA").expect("String view data start");
            let (_, after) = data.split_once(";; END_STRING_VIEW_DATA").expect("String view data end");
            format!("{before}(call $string_set_span (local.get $v)(local.get $p)(local.get $n)){after}")
        } else {
            view
        };
        Cow::Owned(scalar_runtime.replace(" ;; STRING_VIEW_ALLOCATION", &view))
    } else if e.string_replace_runtime {
        Cow::Owned(scalar_runtime.replace(" ;; STRING_VIEW_ALLOCATION",
            " (return (call $new_string_view (local.get $p)(local.get $n)(local.get $tag)))"))
    } else if e.needs_request_body {
        // Rack input already supports indirect String headers. Allocate each
        // slice header on its own when the shared descriptor pool is absent.
        Cow::Owned(scalar_runtime.replace(
            " ;; STRING_VIEW_ALLOCATION",
            " (return (call $request_body (local.get $p)(local.get $n)(local.get $tag)))",
        ))
    } else {
        scalar_runtime
    };
    let runtime = if lazy_input {
        Cow::Owned(runtime
            .replace("(; BORROW_SPAN ;) (call $string_data ", "(call $string_span ")
            .replace(";; BORROW_CHARACTER_SLICE", "(return (call $string_from_span
                (i32.add (call $string_span (local.get $s))(local.get $start))
                (local.get $size)(i32.load16_u (local.get $s))))")
            .replace(";; MATERIALIZE_VIEW_COPY", "(local.set $p (call $resident (local.get $p)))")
            .replace(";; MATERIALIZE_SEARCH", "(local.set $ap (i32.sub (call $resident (i32.add (local.get $ap)(local.get $i)))(local.get $i)))"))
    } else {
        runtime
    };
    let runtime = if e.needs_utf8_length {
        Cow::Owned(format!("{runtime}{}", include_str!("utf8_length.wat")))
    } else { runtime };
    let runtime = if e.js_strings {
        Cow::Owned(crate::js_string::scalar_runtime(&runtime))
    } else { runtime };
    let runtime = if deferred_headers {
        Cow::Owned(runtime.replace(";; DEFERRED_HEADER",
            "(return (call $deferred_header (local.get $name)(local.get $len)(local.get $encoding)))"))
    } else { runtime };
    let runtime = if js_request_fields {
        let cell = if request_index.is_some() { "(local.get $cell)" } else { "(i32.const 0)" };
        Cow::Owned(runtime.replace(";; JS_REQUEST_VALUE", &format!("(if (i32.lt_s (i32.load (local.get $record))(i32.const 0))(then
          (return (call $request_text_header (local.get $record)(local.get $encoding){cell}))))"))
            .replace("(; REQUEST_VALUE ;) (call $request_next (local.get $at)(local.get $limit))",
                "(call $request_value_next (local.get $at)(local.get $limit)(local.get $cell))"))
    } else {
        runtime
    };
    let arrays = if e.needs_split_views && view_pool {
        // The other substring callers can produce results unrelated to split.
        let (before, rest) = arrays.split_once("(func $split ").expect("array split runtime");
        let (split, after) = rest.split_once("(func $split_spans ").expect("array split runtime end");
        let split = split.replace("(call $substring (local.get $s)",
            "(call $split_view (local.get $s)(local.get $p)");
        format!("{before}(func $split {split}(func $split_spans {after}")
    } else {
        arrays.into()
    };
    functions.parts.push(crate::wasm_commands::Part::Functions);
    // The graph uses a common status and two result words. A text entry
    // owns its input header in RubyState and returns the JS reference directly.
    let entry = if text_entry {
        format!(r#"
 (global $text_input (mut i32) (i32.const 0))
 (func (export "wit_call") (param $input externref)(result i32 externref)
  (local $status i32)(local $out i32)
  (if (global.get $used)(then unreachable))
  (global.set $used (i32.const 1))
  (global.set $text_input (call $js_spill (local.get $input)(i32.const -1)))
  (if (i32.gt_u (i32.load offset=4 (global.get $text_input))(i32.const 1048576))
   (then (return (i32.const 2)(local.get $input))))
  {saved_collection_initializers}
  (call $n{root})(drop)(local.set $out)(local.set $status)
  (if (local.get $status)(then (return (local.get $status)(local.get $input))))
  (i32.const 0)(call $js_ref (local.get $out)))"#)
    } else {
        format!(r#" (func (export "wit_call") (param $p i32)(param $n i32)(result i32 i32 i32)
  (if (global.get $used)(then (return (i32.const 1)(i32.const 0)(i32.const 0))))
  (global.set $used (i32.const 1))
  (if (i32.gt_u (local.get $n)(i32.const 1048576))(then (return (i32.const 1)(i32.const 0)(i32.const 0))))
  (if (i32.or (i32.gt_u (local.get $p){capacity})(i32.gt_u (local.get $n)(i32.sub {capacity}(local.get $p))))(then unreachable))
  (if (i32.lt_u (local.get $p)(global.get $request_floor))(then (return (i32.const 1)(i32.const 0)(i32.const 0))))
  (if (i32.eqz (call $validate (local.get $p)(local.get $n)))(then (return (i32.const 1)(i32.const 0)(i32.const 0))))
  {saved_collection_initializers}
  (call $n{root}))"#)
    };
    let wat = format!(
        r#"(module
 {imports}
 {js_imports}
 {host_functions}
 {host_frame_functions}
 {wit_output_functions}
 (memory (export "memory") {pages} 1024)
 (global $heap (mut i32) (i32.const {start}))
 (global $request_floor i32 (i32.const {start}))
 (global $table i32 (i32.const {table}))
 (global $reply_parts i32 (i32.const {reply_parts}))
 (global $used (mut i32) (i32.const 0))
 {data}
 {runtime}
 {arrays}
 {array_prefix}
 {array_edits}
 {array_slices}{array_transforms}
 {array_equality}
 {hash_format}{hash_compare}
 {runtime_hashes}
{symbol_text}
{json_values}
 {literal_hash_reads}
 {hash_edits}{hash_api}
 {hash_merge}
 {byte_masks}
{prefix_capture}
{affix_capture}
 {lookahead}
 {binary_dfa}
 {text_dfa}
 {first_substitution}
 {table_substitution}
 {hex_substitution}
 {ascii_string_ops}{string_boundaries}{string_repeat}
 {utf8_encode}{pack_unicode}{unicode_case}
 {string_dump}{string_inspect}{ascii_case_variants}{sha256}{string_units}{string_unit_array}{string_web}{string_split}
 {non_ascii_octet}
 {string_padding}
 {byte_comparison}{string_search}{string_edits}{string_hash}
 {collection_integer_hash}{collection_array_hash}
 {integer_limits}
 {strict_integer}
 {base64_codec}{binary_integer_codec}
 {checked_join}
 {concat_encoding}
 {string_encoding_error}
 {time}
 {functions}
 {entry}
)"#,
        runtime = runtime,
        utf8_encode = if e.needs_pack_unicode || e.needs_string_successor || e.unicode_case_modes.contains(&true) {
            include_str!("utf8_encode.wat")
        } else { Code::new() },
        pack_unicode = if e.needs_pack_unicode { include_str!("pack_unicode.wat") } else { Code::new() },
        unicode_case = if e.needs_string_successor || e.unicode_case_modes.contains(&true) { include_str!("string_case.wat") } else { Code::new() },
        non_ascii_octet = if e.needs_non_ascii_octet {
            include_str!("non_ascii_octet.wat")
        } else {
            Code::new()
        },
        string_padding = if e.needs_string_padding {
            include_str!("string_padding.wat")
        } else {
            Code::new()
        },
        string_edits = if e.needs_string_edits {
            include_str!("string_edit_runtime.wat")
        } else {
            Code::new()
        },
        string_hash = if e.needs_string_hash {
            include_str!("string_hash.wat")
        } else {
            Code::new()
        },
        collection_integer_hash = if e.needs_collection_integer_hash {
            include_str!("collection_integer_hash.wat")
        } else {
            Code::new()
        },
        collection_array_hash = crate::collection_hash::array_wat(&e.collection_array_hash_domains),
        string_search = if e.needs_string_search {
            include_str!("string_search_runtime.wat")
        } else {
            Code::new()
        },
        byte_comparison = if e.needs_byte_comparison {
            include_str!("byte_comparisons.wat")
        } else {
            Code::new()
        },
        strict_integer = if e.needs_strict_integer { include_str!("strict_integer.wat") } else { Code::new() },
        integer_limits = if e.needs_integer_limits {
            include_str!("integer_limits.wat")
        } else {
            Code::new()
        },
        checked_join = if e.needs_checked_join {
            include_str!("string_join.wat")
        } else {
            Code::new()
        },
        concat_encoding = if e.needs_concat_encoding {
            include_str!("concat_encoding.wat")
        } else {
            Code::new()
        },
        string_encoding_error = if e.needs_string_encoding_error {
            include_str!("string_encoding_error.wat")
        } else {
            Code::new()
        },
        first_substitution = if e.needs_first_substitution {
            include_str!("first_substitution.wat")
        } else {
            Code::new()
        },
        binary_dfa = if e.needs_binary_dfa {
            include_str!("regexp_binary_dfa.wat")
        } else {
            Code::new()
        },
        text_dfa = if e.needs_text_dfa {
            include_str!("regexp_text_dfa.wat")
        } else {
            Code::new()
        },
        lookahead = if e.needs_lookahead {
            include_str!("regexp_lookahead.wat")
        } else {
            Code::new()
        },
        prefix_capture = if e.needs_prefix_capture { include_str!("regexp_prefix_capture.wat") } else { Code::new() },
        affix_capture = if e.needs_affix_capture { include_str!("regexp_affix_capture.wat") } else { Code::new() },
        byte_masks = if e.needs_byte_masks {
            include_str!("regexp_byte_masks.wat")
        } else {
            Code::new()
        },
        time = if e.needs_time {
            include_str!("time_runtime.wat")
        } else {
            Code::new()
        },
        array_edits = if e.needs_array_edits {
            include_str!("array_edits.wat")
        } else {
            Code::new()
        },
        array_slices = if e.needs_array_slices || e.needs_array_transforms {
            include_str!("array_slices.wat")
        } else {
            Code::new()
        },
        array_transforms = if e.needs_array_transforms {
            include_str!("array_transforms.wat")
        } else {
            Code::new()
        },
        array_equality = if e.needs_array_equality {
            include_str!("array_equality.wat")
        } else {
            Code::new()
        },
        array_prefix = if e.needs_array_prefix {
            include_str!("array_prefix.wat")
        } else {
            Code::new()
        },
        runtime_hashes = if e.needs_runtime_hashes {
            include_str!("runtime_hashes.wat")
        } else {
            Code::new()
        },
        symbol_text = if e.needs_symbol_text {
            "(func $symbol_text (param $symbol i32)(result i32)
                (call $string (call $string_data (local.get $symbol))(i32.load offset=4 (local.get $symbol))))
             (func $string_symbol (param $v i32)(result i32)(local $copy i32)
                (if (i32.eq (i32.load8_u (local.get $v))(i32.const 11))
                  (then (return (local.get $v))))
                (local.set $copy (call $symbol_text (local.get $v)))
                (i32.store8 (local.get $copy)(i32.const 11))
                (local.get $copy))
             (func $scalar_or_symbol_text (param $v i32)(result i32)
                (if (local.get $v)
                  (then (if (i32.eq (i32.load8_u (local.get $v))(i32.const 11))
                    (then (return (call $symbol_text (local.get $v)))))))
                (call $to_s (local.get $v)))"
        } else { Code::new() },
        json_values = if e.needs_json_values {
            let reader = include_str!("json_value_decode.wat");
            let writer = crate::js_string::json_writer(e.needs_js_decode);
            if e.needs_symbolized_json {
                let symbol_reader = reader.replace("$read_json_value", "$read_symbolized_json_value")
                    .replace(";; JSON_OBJECT_KEY", "(i32.store8 (local.get $key)(i32.const 11))");
                // String (3) and Symbol (11) carry the same byte layout.
                let writer = writer
                    .replace("(; JSON_VALUE_TAG ;) (local.get $tag)", "(i32.and (local.get $tag)(i32.const -9))")
                    .replace("(; JSON_KEY_TAG ;) (i32.load8_u (local.get $key))",
                        "(i32.and (i32.load8_u (local.get $key))(i32.const -9))");
                format!("{reader}{writer}{symbol_reader}")
            } else {
                format!("{reader}{writer}")
            }
        } else { Code::new() },
        literal_hash_reads = if e.needs_runtime_hashes && e.literal_hash_reads {
            include_str!("runtime_hash_literal_read.wat")
        } else { Code::new() },
        hash_api = if e.needs_hash_api {
            // The shift helper calls the shared deletion routine.
            include_str!("hash_api_runtime.wat")
        } else {
            Code::new()
        },
        hash_edits = if e.needs_hash_edits || e.needs_hash_api {
            include_str!("runtime_hash_edits.wat")
        } else {
            Code::new()
        },
        hash_merge = if e.needs_hash_merge {
            include_str!("runtime_hash_merge.wat")
        } else {
            Code::new()
        },
        ascii_string_ops = if e.needs_ascii_string_ops {
            include_str!("string_ascii.wat")
        } else {
            Code::new()
        },
        string_boundaries = if e.needs_string_boundaries || e.needs_string_web || e.needs_string_split || e.needs_string_inspect || e.needs_string_units || e.needs_string_edits {
            include_str!("string_boundaries.wat")
        } else {
            Code::new()
        },
        string_repeat = if e.needs_string_repeat {
            include_str!("string_repeat.wat")
        } else {
            Code::new()
        },
        hash_format = if e.needs_hash_format {
            include_str!("hash_format_runtime.wat")
        } else {
            Code::new()
        },
        hash_compare = if e.needs_hash_compare {
            include_str!("hash_equal_runtime.wat")
        } else {
            Code::new()
        },
        base64_codec = if e.needs_base64_codec {
            format!("{}{}", include_str!("base64_kernel.wat"), include_str!("base64_codec.wat"))
        } else {
            Code::new()
        },
        binary_integer_codec = if e.needs_binary_integer_codec {
            format!("{}{}", include_str!("binary_integer_kernel.wat"), include_str!("binary_integer_codec.wat"))
        } else {
            Code::new()
        },
        string_web = if e.needs_string_web || e.needs_string_split {
            let source = include_str!("string_web_aot.wat");
            if e.js_strings {
                Cow::Owned(source.replace(";; JS_TRIM", "(if (call $js_id (local.get $s))(then
                  (if (call $js_trim_unchanged (call $js_id (local.get $s))(local.get $mode))
                    (then (return (call $copy_present (local.get $s)))))
                  (return (call $js_trim (local.get $s)(local.get $mode)))))"))
            } else { Cow::Owned(source) }
        } else { Cow::Owned(Code::new()) },
        string_split = if e.needs_string_split {
            include_str!("string_split_aot.wat")
        } else {
            Code::new()
        },
        string_units = if e.needs_string_units {
            include_str!("string_units.wat")
        } else {
            Code::new()
        },
        string_unit_array = if e.needs_string_unit_array {
            include_str!("string_unit_array.wat")
        } else {
            Code::new()
        },
        string_inspect = if e.needs_string_inspect {
            include_str!("string_inspect.wat")
        } else {
            Code::new()
        },
        sha256 = if e.needs_sha256 { include_str!("sha256.wat") } else { Code::new() },
        ascii_case_variants = if e.needs_ascii_case_variants {
            include_str!("string_case_variants.wat")
        } else {
            Code::new()
        },
        string_dump = if e.needs_string_dump || e.needs_string_inspect {
            include_str!("string_dump.wat")
        } else {
            Code::new()
        },
        table_substitution = {
            let mut runtime = Code::new();
            if e.needs_table_substitution {
                runtime.push_str(include_str!("table_substitution.wat"));
            }
            if e.needs_compact_substitution {
                runtime = runtime.replace(";; COMPACT_DISPATCH",
                    "(if (i32.eq (i32.load (local.get $table))(i32.const -1))
                      (then (return (call $compact_rule (local.get $table)(local.get $input)(local.get $end)))))");
                runtime.push_str(include_str!("compact_substitution.wat"));
            }
            if e.needs_byte_substitution {
                let bytes = include_str!("byte_substitution.wat");
                let bytes = if js_byte_substitution {
                    Cow::Owned(bytes.replace(";; JS_BYTE_SUBSTITUTION", crate::js_string::substitute()))
                } else {
                    Cow::Borrowed(&bytes)
                };
                if e.string_replace_runtime {
                    runtime.push_str(&bytes
                        .replace("(local.set $out (global.get $heap))",
                            "(local.set $out (i32.add (global.get $heap)(i32.const 4)))")
                        .replace("(i32.add (local.get $out)(i32.const 8))",
                            "(i32.add (local.get $out)(i32.const 12))")
                        .replace(";; STRING_BUILDER_FINISH",
                            "(call $string_set_span (local.get $out)
                               (i32.add (local.get $out)(i32.const 12))
                               (i32.load offset=4 (local.get $out)))"));
                } else {
                    runtime.push_str(&bytes);
                }
            }
            runtime
        },
        hex_substitution = if e.needs_hex_substitution {
            include_str!("hex_substitution.wat")
        } else {
            Code::new()
        },
    );
    drop((functions, host_functions, data));
    let expressions: std::rc::Rc<[Pending]> = expressions.into();
    let mut shell = Builder::default();
    shell.append(symbols, &wat, &mut offset)?;
    if session.is_some() {
        for builder in [&shell, &bodies, &cached] {
            inputs.addresses.extend(builder.addresses(frame_layout.as_ref())?);
        }
        inputs.shell = wat;
        inputs.expressions = expressions.clone();
        if std::env::var_os("CHIBURU_EDIT_TRACE").is_some() {
            eprintln!("edit wasm fragments {reused}/{emitted_bodies}");
        }
    }
    let (mut module, mut records) = shell.module(bodies, cached, frame_layout.as_ref())?;
    let triples = array_tuples::lower(&app.plan, &mut module, &mut records, e.constants.get(&Value::int(0)).copied());
    let placement = Plan { module, records, expressions };
    let frame_report = frame_layout.map(|layout| layout.report);
    let mut emission_facts = serde_json::Map::new();
    if e.js_strings {
        emission_facts.insert("js_text".into(), e.js_text.report());
    }
    emission_facts.insert("field_storage".into(), e.storage.report());
    emission_facts.insert("instance_storage".into(), serde_json::json!({
        "reserved_slots": e.instances.reserved, "omitted_fields": e.instances.omitted
    }));
    emission_facts.insert("elided_array_triples".into(), triples.into());
    emission_facts.insert("native_cfg".into(), serde_json::to_value(e.native_cfg)
        .map_err(|error| error.to_string())?);
    emission_facts.insert("native_value_only".into(), serde_json::json!({
        "functions": e.native_return_abi.value_only_functions,
        "call_sites": e.native_value_only_calls.len(),
    }));
    emission_facts.insert("control_results".into(), serde_json::to_value(e.control_results)
        .map_err(|error| error.to_string())?);
    emission_facts.insert("direct_values".into(), e.direct_values.into());
    emission_facts.insert("overlapping_frozen_literal_bytes_saved".into(), e.frozen_literals.overlap_bytes.into());
    emission_facts.insert("reused_frozen_string_headers".into(), e.frozen_literals.reused_headers.into());
    emission_facts.insert("shared_frozen_string_bodies".into(), e.frozen_literals.shared.into());
    emission_facts.insert("borrowed_literal_sites".into(), e.borrowed_literal_sites.into());
    if let Some(reason) = e.literal_borrows.skipped {
        emission_facts.insert("literal_borrows_skipped".into(), reason.into());
    }
    emission_facts.insert("direct_scalar_sites".into(), e.direct_scalars.into());
    emission_facts.insert("direct_integer_sites".into(), e.direct_integers.into());
    emission_facts.insert("direct_condition_sites".into(), e.direct_conditions.into());
    if let Some(report) = frame_report {
        emission_facts.insert("frame_files".into(), serde_json::to_value(report)
            .map_err(|error| error.to_string())?);
    }
    // Array tuple rewrites also consult the symbolic plan. Do not
    // identify the rewritten module by the original commands.
    let revision = session.filter(|_| triples == 0).map(|s| edit::Revision { previous: &s.previous, proofs: &s.proofs, inputs });
    Ok(LoweredModule {
        revision,
        placement,
        details: app.plan.analysis_diagnostics.is_some(),
        projected_header_loads: e.scalar_header_loads,
        emission_facts,
        live_expressions: emitted.len(),
        literal_bytes: table,
        host_imports: e.imports.keys().cloned().collect(),
        static_regexp_patterns: e.regexp_inventory.finish(),
        emitted_control_nodes: structured.functions.len(),
        control_layout: layout.report,
        structured_control: structured.report,
        wit_outputs,
        host_frames,
        lower_presence: e.presence_report,
    })
}

impl<'a> LoweredModule<'a> {
    #[cfg(test)]
    pub(crate) fn fields(&self) -> &[wast::core::ModuleField<'a>] {
        let wast::Wat::Module(module) = &self.placement.module else { unreachable!() };
        let wast::core::ModuleKind::Text(fields) = &module.kind else { unreachable!() };
        fields
    }

    pub fn assemble(self, reporter: Option<crate::analysis_log::Reporter>) -> R<Output> {
        self.assemble_with_globals(reporter, false)
    }

    pub fn assemble_with_globals(
        self, reporter: Option<crate::analysis_log::Reporter>, release_global_markers: bool,
    ) -> R<Output> {
        use crate::analysis_log::phase;
        let plan = self.placement;
        let mut emission_optimization = serde_json::json!({
            "backend": "wast-ast", "recorded_functions": plan.records.len(),
        });
        let crate::function_locals::Assembly { wasm, locals: function_locals, compaction: report, release_plan } = phase(reporter, "wasm_assembly", || match self.revision {
            Some(revision) => revision.assemble(plan, self.details, release_global_markers),
            None => crate::function_locals::assemble(plan, self.details, release_global_markers),
        })?;
        emission_optimization["generated_wasm_compaction"] = serde_json::to_value(report).map_err(|e| e.to_string())?;
        emission_optimization["scalar_objects"]["projected_header_loads"] = self.projected_header_loads.into();
        emission_optimization.as_object_mut().expect("assembly optimization report").extend(self.emission_facts);
        Ok(Output {
            release_plan,
            wasm,
            live_expressions: self.live_expressions,
            literal_bytes: self.literal_bytes,
            host_imports: self.host_imports,
            static_regexp_patterns: self.static_regexp_patterns,
            function_locals,
            emission_optimization,
            emitted_control_nodes: self.emitted_control_nodes,
            control_layout: self.control_layout,
            structured_control: self.structured_control,
            wit_outputs: self.wit_outputs,
            host_frames: self.host_frames,
            lower_presence: self.lower_presence,
        })
    }
}
