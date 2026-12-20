//! A closed CGI name contract gives each accepted key a stable slot. Store
//! the address of its wire value, not a Ruby string: materialization remains
//! lazy and encoding-specific. Zero denotes absence, even for empty values.
use super::{Code, Emitter, R};
use crate::expr::Expressions;
use std::collections::BTreeMap;

#[derive(Clone)]
pub(super) struct Index {
    slots: BTreeMap<Vec<u8>, usize>,
    required: usize,
}

impl Index {
    pub(super) fn new(arena: &Expressions) -> Option<Self> {
        let names = arena.request_field_names.as_ref()?;
        let required = &arena.required_request_fields;
        let slots = required.iter().chain(names.difference(required)).cloned()
            .enumerate().map(|(i, name)| (name, i)).collect();
        Some(Self { slots, required: required.len() })
    }

    pub(super) fn slot(&self, name: &[u8]) -> Option<usize> {
        self.slots.get(name).copied()
    }

    // A text-enabled instance keeps the validated byte count beside
    // the value address. Slots are zeroed by instantiation, not a loop.
    pub(super) fn offset(&self, slot: usize, text: bool) -> usize {
        slot * if text { 8 } else { 4 }
    }

    pub(super) fn bytes(&self, text: bool) -> usize {
        self.offset(self.slots.len(), text).next_multiple_of(8)
    }
}

#[chiburu_wasm_templates::lower]
impl Index {
    pub(super) fn validation(&self, emitter: &mut Emitter<'_>) -> R<Code> {
        // request_next has checked the bounds. Matching an entire allowed
        // name also proves UTF-8 validity and excludes reserved rack.* names.
        let mut groups = BTreeMap::<usize, Code>::new();
        for (name, &slot) in &self.slots {
            let len = name.len();
            let key = emitter.raw_bytes(name.clone())?;
            groups.entry(len).or_default().push_str(&format!(
                "(if (call $equal_bytes (local.get $name){key}(i32.const {len}))
                   (then (br $matched (i32.const {slot}))))"
            ));
        }
        let mut choices = Code::new();
        for (len, checks) in groups {
            choices.push_str(&format!(
                "(if (i32.eq (local.get $len)(i32.const {len}))(then {checks} (return (i32.const 0))))"
            ));
        }
        let required = if self.required == 0 { Code::new() } else {
            format!("(local.set $required_seen (i32.add (local.get $required_seen)
                     (i32.lt_u (local.get $slot)(i32.const {}))))", self.required)
        };
        let shift = if emitter.js_strings { 3 } else { 2 };
        Ok(format!(
            "(local.set $slot (block $matched (result i32) {choices} (return (i32.const 0))))
             (local.set $cell (i32.add (global.get $table)(i32.shl (local.get $slot)(i32.const {shift}))))
             (if (i32.load (local.get $cell))(then (return (i32.const 0))))
             (i32.store (local.get $cell)(local.get $at))
             {required}"
        ))
    }
}

#[chiburu_wasm_templates::lower]
pub(super) fn install(runtime: &Code, validation: Code) -> Code {
    let (before, rest) = runtime.split_once(";; BEGIN_REQUEST_INDEX").expect("request index");
    let before = before.replace("(call $init_request_slots (local.get $count))", Code::new());
    let (_, rest) = rest.split_once(";; END_REQUEST_INDEX").expect("request index end");
    let (after, rest) = rest.split_once(";; BEGIN_REQUEST_LOOKUP").expect("request lookup");
    let (_, tail) = rest.split_once(";; END_REQUEST_LOOKUP").expect("request lookup end");
    format!("{before}{validation}{after}
        (func $lookup (param $cell i32)(param $encoding i32)(result i32)(local $record i32)
         (local.set $record (i32.load (local.get $cell)))
         (if (i32.eqz (local.get $record))(then (return (i32.const 0))))
         ;; JS_REQUEST_VALUE
         (call $string_from_span (i32.add (local.get $record)(i32.const 4))
          (i32.load (local.get $record))(i32.or (i32.const 3)(i32.shl (local.get $encoding)(i32.const 8)))))
        {tail}")
}
