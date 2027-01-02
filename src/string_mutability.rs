//! Check frozen state and ownership before updating an analyzed String alias.
use crate::{
    builtins::Failure,
    expr::{self, Encoding, Expr, Expressions, PureOp, Types},
    machine::{Machine, Step},
    runtime_hashes::Action,
    value::Value,
};

pub(crate) fn check_frozen(m: &Machine, receiver: &Value) -> Result<(), Failure> {
    check(m.resolve(&observe_frozen(m, receiver)))
}

pub(crate) fn check_for_content_change(m: &Machine, receiver: &Value) -> Result<(), Failure> {
    if crate::heap_strings::proves_frozen(m, receiver) {
        return check(Value::Bool(true));
    }
    check_frozen(m, receiver)
}

fn check(frozen: Value) -> Result<(), Failure> {
    match frozen {
        Value::Bool(false) => Ok(()),
        Value::Bool(true) => Err(Failure::Ruby(Value::error_with_message(
            "FrozenError", Value::text("can't modify frozen String"),
        ))),
        test => Err(Failure::Refine(test)),
    }
}

pub(crate) fn frozen(m: &Machine, receiver: &Value) -> bool {
    definitely_frozen(&m.expressions.borrow(), receiver, &m.state, 64)
}

pub(crate) fn definitely_frozen(
    arena: &Expressions, value: &Value, state: &crate::state::State, depth: u8,
) -> bool {
    if state.frozen_bytes.contains(value) {
        return true;
    }
    if depth == 0 {
        return false;
    }
    let Value::Dynamic { id, .. } = value else { return false };
    let frozen = |value| definitely_frozen(arena, value, state, depth - 1);
    match &arena.nodes[id.0 as usize] {
        Expr::Snapshot { frozen, .. } | Expr::NativeErrorField { frozen, .. } => *frozen,
        Expr::KnownBytes { value, .. } => frozen(value),
        Expr::Select { yes, no, .. } => frozen(yes) && frozen(no),
        Expr::ClassName { .. } | Expr::FiniteStringLookup { .. } | Expr::HashSearch { kind: expr::HashLookupKind::Key, .. } => true,
        Expr::Apply { op: PureOp::ArrayAt, args } if arena.hash_api_pair(&args[0]).is_some() =>
            matches!(args[1].small(), Ok(0 | -2)),
        Expr::Apply { op: PureOp::ToString, args } => expr::types(&args[0])
            .is_some_and(|types| types.subset(Types::NIL.union(Types::BOOL))),
        _ => false,
    }
}

pub(crate) fn intrinsically_frozen(m: &mut Machine, value: &Value) {
    if let Value::Dynamic { id, .. } = value {
        m.expressions.borrow_mut().frozen_strings.insert(*id);
    }
    m.state.frozen_bytes.insert(value.clone());
}

pub(crate) fn observe_frozen(m: &Machine, receiver: &Value) -> Value {
    if frozen(m, receiver) {
        return Value::Bool(true);
    }
    let mut arena = m.expressions.borrow_mut();
    if !may_be_frozen(m, &arena, receiver, 64) {
        return Value::Bool(false);
    }
    arena.intern(Expr::StringFrozen { value: receiver.clone() }, Types::BOOL)
}

fn may_be_frozen(m: &Machine, arena: &Expressions, value: &Value, depth: u8) -> bool {
    if depth == 0 || definitely_frozen(arena, value, &m.state, depth)
        || is_shared(m, value, arena)
    {
        return true;
    }
    let Value::Dynamic { id, .. } = value else { return false };
    match &arena.nodes[id.0 as usize] {
        Expr::Apply { op: PureOp::ToString, args } =>
            expr::types(&args[0]).is_some_and(|types| types.contains(Types::NIL) || types.contains(Types::BOOL)),
        Expr::KnownBytes { value, .. } | Expr::Snapshot { value, .. } =>
            may_be_frozen(m, arena, value, depth - 1),
        Expr::Select { yes, no, .. } =>
            may_be_frozen(m, arena, yes, depth - 1) || may_be_frozen(m, arena, no, depth - 1),
        _ => false,
    }
}

pub(crate) fn send(
    m: &mut Machine, receiver: &Value, name: &str, args: &[Value], implicit: bool, destination: usize,
) -> Result<Option<Step>, Failure> {
    let singleton = || m.state.world_ivars.get(receiver).is_some_and(|fields|
        fields.contains_key(crate::class_objects::SINGLETON_SLOT));
    if matches!(name, "clone" | "freeze") && args.is_empty() && singleton() {
        return Err("String singleton operation needs a preserved object identity".into());
    }
    if name == "clone" && args.is_empty() && expr::types(receiver) == Some(Types::BYTES) {
        crate::dynamic::verify(m, "String", name, implicit)?;
        crate::dynamic::verify(m, "String", "__core_frozen", true)?;
        let frozen = if crate::heap_strings::proves_frozen(m, receiver) {
            Value::Bool(true)
        } else {
            observe_frozen(m, receiver)
        };
        let Some(frozen) = crate::branch_facts::known(m, &frozen) else {
            return Ok(Some(Step::Refine { value: frozen, nil_test: false }));
        };
        let copy = crate::dynamic::send(m, receiver, "dup", &[], true)?
            .ok_or("String clone needs the canonical dup")?;
        return if frozen {
            send(m, &copy, "freeze", &[], false, destination)
        } else {
            crate::arrays::returning(m, copy, destination)
        };
    }
    if !matches!(name, "freeze" | "frozen?") || !args.is_empty() {
        return Ok(None);
    }
    if *receiver == Value::Nil {
        crate::dynamic::verify(m, "NilClass", name, implicit)?;
        let value = if name == "freeze" { Value::Nil } else { Value::Bool(true) };
        return crate::arrays::returning(m, value, destination);
    }
    if expr::types(receiver) != Some(Types::BYTES) {
        return Ok(None);
    }
    crate::dynamic::verify(m, "String", name, implicit)?;
    if name == "frozen?" {
        let value = m.resolve(&observe_frozen(m, receiver));
        if matches!(value, Value::Bool(_)) {
            return crate::arrays::returning(m, value, destination);
        }
        let (result, action) = crate::predicate_values::snapshot(m, value)?;
        crate::arrays::returning(m, result, destination)?;
        return Ok(Some(Step::IteratorHash(action)));
    }

    let (value, action) = freeze(m, receiver);
    let result = crate::arrays::returning(m, value, destination)?;
    Ok(action.map(Step::IteratorHash).or(result))
}

pub(crate) fn freeze(m: &mut Machine, receiver: &Value) -> (Value, Option<Action>) {
    if !frozen(m, receiver) {
        forget_runtime_frozen(m);
        let shared = shared(m, receiver);
        let dynamic = may_be_frozen(m, &m.expressions.borrow(), receiver, 64);
        if m.building_graph() || dynamic {
            let event = if shared {
                None
            } else {
                // A parameter-dependent expression may allocate again on its
                // next use. Keep the exact pointer frozen by this evaluation.
                let ascii = crate::branch_facts::ascii_content(m, receiver);
                let mut arena = m.expressions.borrow_mut();
                let event = arena.nodes.len() as u32;
                let captured = arena.fresh(
                    Expr::Snapshot { event, value: receiver.clone(), frozen: !dynamic, ascii },
                    Types::BYTES,
                );
                drop(arena);
                m.state.aliases.insert(receiver.clone(), captured);
                Some(event)
            };
            let action = Action::FreezeString { event, value: receiver.clone() };
            return (m.resolve(receiver), Some(action));
        }
        m.state.frozen_bytes.insert(receiver.clone());
    }

    (receiver.clone(), None)
}

pub(crate) fn shared(m: &Machine, receiver: &Value) -> bool {
    is_shared(m, receiver, &m.expressions.borrow())
}

fn is_shared(m: &Machine, receiver: &Value, arena: &Expressions) -> bool {
    arena.shared_string(receiver, 64) || crate::heap_strings::tracked(arena, receiver)
        || m.state.escaped_bytes.contains(receiver)
        || matches!(receiver, Value::Dynamic { id, .. }
            if matches!(&arena.nodes[id.0 as usize],
                Expr::Parameter { .. } | Expr::NativeErrorField { field: 2, .. } | Expr::NativeValue { field: 2, .. }
                | Expr::HandlerValue { .. } | Expr::RegionValue { .. }))
}

pub(crate) fn forget_runtime_frozen(m: &mut Machine) {
    let arena = m.expressions.borrow();
    m.state.assumptions.retain(|test, _| !runtime_test(&arena, test));
    m.state.aliases.retain(|test, _| !runtime_test(&arena, test));
}

fn runtime_test(arena: &Expressions, value: &Value) -> bool {
    matches!(value, Value::Dynamic { id, .. } if matches!(arena.nodes[id.0 as usize], Expr::StringFrozen { .. }))
}

fn deferred_copy(arena: &Expressions, value: &Value) -> bool {
    let mut pending = vec![value];
    let mut seen = std::collections::BTreeSet::new();
    while let Some(value) = pending.pop() {
        let Value::Dynamic { id, .. } = value else { continue };
        if !seen.insert(*id) { continue; }
        match &arena.nodes[id.0 as usize] {
            Expr::Copy { value: Value::Dynamic { .. } } => return true,
            Expr::KnownBytes { value, .. } => pending.push(value),
            Expr::Select { yes, no, .. } => pending.extend([yes, no]),
            _ => {}
        }
    }
    false
}

pub(crate) fn change(m: &mut Machine, receiver: &Value, mode: Encoding) -> Result<(Value, Option<Action>), Failure> {
    check_frozen(m, receiver)?;
    if crate::branch_facts::known(m, &crate::string_encoding::is_encoding(m, receiver, mode)) == Some(true) {
        return Ok((receiver.clone(), None));
    }
    if shared(m, receiver) {
        if !m.building_graph() || m.pure_array_callback
            || (!m.state.escaped_bytes.contains(receiver)
                && !m.expressions.borrow().may_alias_retagged_string(receiver))
        {
            return crate::heap_strings::require(m, receiver, mode)?.then(|| (receiver.clone(), None))
                .ok_or("mutation of escaped String".into());
        }
        if !m.expressions.borrow().shared_string_retags {
            if crate::heap_strings::unchanged_retag(m, receiver, mode)? {
                return Ok((receiver.clone(), None));
            }
            if let Some(trace) = &m.trace_log { trace.representation_demand(m, "shared string retag"); }
            return Err(Failure::NeedSharedStringRetags);
        }
        // A stored field or parameter already names a single header.
        // A deferred copy can instead allocate a new header at every
        // use. Require a stable value only if the write can target one.
        if !m.expressions.borrow().pin_string_copies
            && deferred_copy(&m.expressions.borrow(), receiver)
        {
            return Err(Failure::NeedSharedStringRetags);
        }
        m.expressions.borrow_mut().note_string_escape(receiver);
        crate::string_replace::invalidate(m);
        crate::string_encoding::assume_retag(m, receiver, mode);
        return Ok((receiver.clone(), Some(Action::RetagString { target: receiver.clone(), encoding: mode })));
    }
    if !matches!(receiver, Value::Dynamic { .. }) {
        return Err("encoding change requires represented String identity".into());
    }
    let value = m.expressions.borrow_mut().encoded(receiver.clone(), mode, crate::expr::Types::BYTES);
    m.replace_string_alias(receiver, value.clone())?;
    Ok((value, None))
}

pub(crate) fn freeze_snapshot(arena: &Expressions, before: &Value, after: &Value) -> bool {
    matches!(after, Value::Dynamic { id, .. }
        if matches!(&arena.nodes[id.0 as usize], Expr::Snapshot { value, frozen: true, .. } if value == before))
}

pub(crate) fn visit_freezes(node: &crate::plan::Node, mut visit: impl FnMut(&Value, Option<u32>)) {
    use crate::plan::{EachNode, Node};
    let mut action = |a: &Action| {
        if let Action::FreezeString { value, event } = a { visit(value, *event); }
    };
    match node {
        Node::IteratorHash { action: a, .. } => action(a),
        Node::ArrayEach { iteration, .. } => iteration.walk_nodes(&mut |node| {
            if let EachNode::Hash { action: a, .. } = node { action(a); }
        }),
        _ => {}
    }
}

pub(crate) fn node_freezes(node: &crate::plan::Node) -> bool {
    let mut found = false;
    visit_freezes(node, |_, _| found = true);
    found
}

// The first two bytes of a String header hold its kind and encoding.
// Byte 2 records a UTF-8 proof independent of Ruby's encoding label.
// Zero means unknown. Byte 3 remains the frozen flag.
pub(crate) fn literal_tag(bytes: &[u8]) -> u32 {
    3 | (u32::from(std::str::from_utf8(bytes).is_ok()) << 16)
}

pub(crate) const FROZEN_TAG: u32 = 1 << 24;

#[chiburu_wasm_templates::lower]
pub(crate) fn freeze_wat() -> crate::wasm_commands::Code { r#"
(func $string_frozen (param $p i32) (result i32)
 (i32.or (i32.le_u (local.get $p) (i32.const 64)) (i32.load8_u offset=3 (local.get $p))))
(func $freeze_string (param $p i32) (result i32)
 (if (i32.gt_u (local.get $p) (i32.const 64))
  (then (i32.store8 offset=3 (local.get $p) (i32.const 1))))
 (local.get $p))
"# }
