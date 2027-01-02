//! Replace String content while retaining the receiver's Ruby identity.
use crate::{
    builtins::Failure,
    dynamic::verify,
    expr::{self, Types},
    machine::{Call, Machine, Step},
    runtime_hashes::Action,
    value::Value,
};

// Let the canonical Ruby method perform __to_str dispatch when the
// conversion cannot be bypassed under the intrinsic contract.
pub(crate) fn coercion(
    m: &mut Machine,
    target: &Value,
    source: &Value,
    implicit: bool,
    destination: usize,
) -> Result<Option<Call>, Failure> {
    if expr::types(target) != Some(Types::BYTES) {
        return Ok(None);
    }
    let entry = "String#replace";
    let Some(rid) = m.world.snapshot["core_methods"][entry].as_u64() else {
        return Ok(None);
    };
    if expr::types(source) == Some(Types::BYTES)
        && verify(m, "String", "__to_str", false).is_ok()
        && verify(m, "String", "__core_string_replace", true).is_ok()
    {
        return Ok(None);
    }
    verify(m, "String", "replace", implicit)?;
    Ok(Some(Call {
        rid,
        receiver: target.clone(),
        args: vec![source.clone()],
        closure: Value::Nil,
        block: Value::Nil,
        entry: Some(entry.into()),
        keywords: vec![],
        destination,
    }))
}

pub(crate) fn send(
    m: &mut Machine, receiver: &Value, name: &str, args: &[Value], implicit: bool,
    destination: usize,
) -> Result<Option<Step>, Failure> {
    if expr::types(receiver) != Some(Types::BYTES) {
        return Ok(None);
    }
    if matches!(name, "initialize" | "initialize_copy") {
        let empty = Value::text("");
        let source = match args {
            [] if name == "initialize" => &empty,
            [source] if expr::types(source) == Some(Types::BYTES) => source,
            _ => return Ok(None),
        };
        verify(m, "String", name, implicit)?;
        if name == "initialize_copy" {
            verify(m, "String", "replace", false)?;
            verify(m, "String", "__to_str", false)?;
        }
        verify(m, "String", "__core_string_replace", true)?;
        let (value, action) = apply(m, receiver, source)?;
        return finish(m, value, action, destination);
    }
    let [source] = args else { return Ok(None) };
    let append = matches!(name, "<<" | "concat");
    if append && expr::types(source) == Some(Types::OPTIONAL_BYTES) {
        return Ok(Some(Step::Refine { value: source.clone(), nil_test: true }));
    }
    if append && *source == Value::Nil {
        verify(m, "String", name, implicit)?;
        crate::string_mutability::check_for_content_change(m, receiver)?;
        return Err(Failure::Ruby(Value::error_with_message("TypeError",
            Value::text("no implicit conversion of nil into String"))));
    }
    let shared = append && crate::string_mutability::shared(m, receiver);
    if append && !shared && expr::types(source) == Some(Types::BYTES)
        && crate::branch_facts::compatible_strings(m, receiver, source)
    {
        verify(m, "String", name, implicit)?;
        for (owner, selector, implicit) in [
            ("String", "concat", false), ("String", "dup", false),
            ("String", "initialize_dup", true), ("String", "initialize_copy", true),
            ("String", "replace", false), ("Array", "each", false),
            ("String", "__to_str", false),
            ("String", "__core_string_mutable", true), ("String", "__core_string_add", true),
            ("String", "__core_string_replace", true),
        ] {
            if verify(m, owner, selector, implicit).is_err() {
                return Ok(None);
            }
        }
        let Some(concat) = m.world.snapshot["core_methods"]["String#concat"].as_u64() else {
            return Ok(None);
        };
        if m.world.resolve_constant(concat, "Integer", None).ok() != Some(Value::Class("Integer".into())) {
            return Ok(None);
        }
        let value = m.expressions.borrow_mut().apply(
            expr::PureOp::Concat, vec![receiver.clone(), source.clone()], Types::BYTES,
        );
        let (value, action) = apply(m, receiver, &value)?;
        return finish(m, value, action, destination);
    }
    if append && shared {
        verify(m, "String", name, implicit)?;
        for helper in ["__core_string_mutable", "__core_string_add"] {
            verify(m, "String", helper, true)?;
        }
        crate::string_mutability::check_for_content_change(m, receiver)?;
        if expr::types(source) != Some(Types::BYTES) {
            return Err("String append requires a String".into());
        }
        let mode = crate::heap_strings::replacement_mode(m, receiver)?;
        let source_mode = crate::heap_strings::replacement_mode(m, source)?;
        // Ruby retains the left tag for an ASCII suffix. Conditional
        // encoding facts are sufficient even when the exact tag varies.
        let preserves_mode = mode.is_some_and(|tag| source_mode == Some(tag)
            || m.expressions.borrow().non_ascii_encoding(source) == Some(tag))
            || crate::branch_facts::ascii_content(m, source);
        if !preserves_mode {
            // A non-ASCII suffix can change the tag of an ASCII prefix.
            // Only mutate headers whose aliases participate in retag replay.
            if !m.state.escaped_bytes.contains(receiver)
                && !m.expressions.borrow().may_alias_retagged_string(receiver)
            {
                return Err("shared String append requires a tracked encoding".into());
            }
            if !m.expressions.borrow().shared_string_retags {
                if let Some(trace) = &m.trace_log { trace.representation_demand(m, "shared string replacement"); }
                return Err(Failure::NeedSharedStringRetags);
            }
            m.expressions.borrow_mut().note_string_escape(receiver);
            // Establish compatibility before committing either part of the
            // mutation. A rescue must see the original bytes and encoding.
            if !crate::branch_facts::compatible_strings(m, receiver, source) {
                crate::string_join::check_concat(m, receiver, source)?;
            }
        }
        let mut arena = m.expressions.borrow_mut();
        let value = arena.apply(
            expr::PureOp::Concat, vec![receiver.clone(), source.clone()], Types::BYTES,
        );
        drop(arena);
        let action = write_shared(m, receiver, &value, !preserves_mode)?;
        return finish(m, receiver.clone(), Some(action), destination);
    }
    if !(name == "replace" || implicit && matches!(name, "__core_string_replace" | "__string_replace")) {
        return Ok(None);
    }
    verify(m, "String", name, implicit)?;
    if name == "__string_replace" {
        verify(m, "String", "__core_string_replace", true)?;
    }
    let (value, action) = assign(m, receiver, source, true)?;
    finish(m, value, action, destination)
}

pub(crate) fn finish(
    m: &mut Machine, value: Value, action: Option<Action>, destination: usize,
) -> Result<Option<Step>, Failure> {
    let Some(action) = action else {
        return crate::arrays::returning(m, value, destination);
    };
    m.reload()?;
    let caller = m.stack.last_mut().ok_or("String replacement continuation")?;
    caller.registers[destination] = value;
    caller.pc += 1;
    Ok(Some(Step::IteratorHash(action)))
}

pub(crate) fn apply(
    m: &mut Machine, target: &Value, source: &Value,
) -> Result<(Value, Option<Action>), Failure> {
    assign(m, target, source, false)
}

fn assign(
    m: &mut Machine, target: &Value, source: &Value, replace: bool,
) -> Result<(Value, Option<Action>), Failure> {
    crate::string_mutability::check_for_content_change(m, target)?;
    if expr::types(source) != Some(Types::BYTES) {
        return Err(Failure::Ruby(Value::error("TypeError")));
    }
    let shared = crate::string_mutability::shared(m, target);
    if target == source && (!shared || crate::heap_strings::tracked(&m.expressions.borrow(), target)) {
        return Ok((target.clone(), None));
    }
    if !shared {
        let version = m.expressions.borrow_mut().fresh_copy(source.clone());
        m.replace_string_alias(target, version.clone())?;
        // Capture the current payload at the call site when the source is shared.
        if let Some((snapshot, action)) = crate::predicate_values::capture(m, &version)? {
            m.state.aliases.insert(target.clone(), snapshot.clone());
            return Ok((snapshot, Some(action)));
        }
        return Ok((version, None));
    }
    // A request String can have aliases outside the active frame. An
    // optional source, for example nil.to_s, may carry a different tag.
    // Only copy that tag under the same invalidation contract as a
    // shared force_encoding. Content edits must keep the original tag.
    let copy_encoding = replace && {
        let arena = m.expressions.borrow();
        arena.shared_string_retags
            && (m.state.escaped_bytes.contains(target)
                || arena.may_alias_retagged_string(target)
                || crate::branch_facts::field(&arena, target).is_some())
            && !arena.encoding(target).is_some_and(|mode| arena.encoding(source) == Some(mode))
    };
    if copy_encoding {
        m.expressions.borrow_mut().note_string_escape(target);
        let action = write_shared(m, target, source, true)?;
        return Ok((target.clone(), Some(action)));
    }
    let mode = crate::heap_strings::replacement_mode(m, source)?
        .ok_or("shared String replacement needs a proved source encoding")?;
    if m.expressions.borrow().encoding(target) != Some(mode)
        && !crate::heap_strings::require(m, target, mode)?
    {
        return Err("shared String encoding change requires invalidation of aliases".into());
    }
    let action = write_shared_contents(m, target, source)?;
    Ok((target.clone(), Some(action)))
}

/// The caller has checked frozen state and proved the source keeps the
/// target's encoding. The action changes bytes and length at the same header.
pub(crate) fn write_shared_contents(
    m: &mut Machine, target: &Value, source: &Value,
) -> Result<Action, Failure> {
    write_shared(m, target, source, false)
}

fn write_shared(
    m: &mut Machine, target: &Value, source: &Value, copy_encoding: bool,
) -> Result<Action, Failure> {
    if !m.building_graph() || m.pure_array_callback {
        return Err("mutation of escaped String".into());
    }
    if !m.expressions.borrow().shared_string_writes {
        return Err(Failure::NeedSharedStringWrites);
    }
    invalidate_write(m, copy_encoding);
    Ok(Action::ReplaceString { target: target.clone(), source: source.clone(), copy_encoding })
}

pub(crate) fn effect_may_write(action: &Action) -> bool {
    matches!(action, Action::ReplaceString { .. } | Action::RetagString { .. } | Action::NativeCall { .. })
}

pub(crate) fn nodes_may_write(nodes: &[crate::plan::Node]) -> bool {
    nodes_have_effect(nodes, effect_may_write)
}

pub(crate) fn outlined_nodes_may_write(
    nodes: &[crate::plan::Node],
    functions: &[crate::recursive_methods::Function],
) -> bool {
    nodes_have_effect(nodes, |action| match action {
        Action::NativeCall { function, .. } => crate::effect_properties::HeapWrites::native(functions, *function).strings,
        Action::ReplaceString { .. } | Action::RetagString { .. } => true,
        _ => false,
    })
}

pub(crate) fn nodes_retag(nodes: &[crate::plan::Node]) -> bool {
    nodes_have_effect(nodes, |action| matches!(action,
        Action::RetagString { .. } | Action::ReplaceString { copy_encoding: true, .. }))
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum ProjectedWrites {
    Private,
    Environment,
    SharedRows,
}

// A snapshot of a live object field is an ordered load of its String
// header. The shared-write pass invalidates cached content and predicates
// on both sides of the call. Only permit edits preserving the encoding.
fn ordered_row_string(arena: &expr::Expressions, target: &Value, first: usize) -> bool {
    let Value::Dynamic { id, types } = target else { return false };
    if *types != Types::BYTES || !arena.mutable_string_content(target) { return false; }
    // A Hash iterator binds the original value once per yield. A key
    // may be a frozen copy and never authorizes this write.
    if let Some(pair) = arena.hash_pair_origin(target, 1) {
        return pair.0 as usize >= first;
    }
    let Some(expr::Expr::Snapshot { value: Value::Dynamic { id: read, .. }, frozen: false, .. })
        = arena.nodes.get(id.0 as usize) else { return false };
    (read.0 as usize) >= first && matches!(arena.nodes.get(read.0 as usize),
        Some(expr::Expr::LoadField { row, field: expr::FieldKey::Ivar { .. }, .. })
            if crate::arrays::objects::live::shape(arena, row).is_some())
}

// Destructuring saves an ArrayAt result before running the block.
// Preserve a local capture's provenance only if every incoming store
// reads a row of captures allocated in this activation.
fn capture_slots(arena: &expr::Expressions, nodes: &[crate::plan::Node], first: usize)
    -> std::collections::HashSet<(u32, usize)>
{
    use crate::plan::{EachNode, Node};
    let mut parameters = std::collections::HashSet::new();
    let mut observe = |iteration: &crate::plan::ArrayEach| {
        if arena.heap_regions(&iteration.array).and_then(|r| r.capture_floor())
            .is_some_and(|floor| floor.0 != 0 && floor.0 as usize >= first)
        {
            parameters.insert(iteration.parameter);
        }
    };
    for node in nodes {
        if let Node::ArrayEach { iteration, .. } = node {
            observe(iteration);
            iteration.walk_nodes(&mut |inner| {
                if let EachNode::Loop { iteration, .. } = inner { observe(iteration); }
            });
        }
    }
    if parameters.is_empty() { return Default::default(); }
    let mut slots = std::collections::HashMap::new();
    nodes_have_effect(nodes, |action| {
        if let Action::HandlerValues { event, values } = action {
            for (field, value) in values.iter().enumerate() {
                let local = row_source(arena, value).is_some_and(|id| parameters.contains(&id));
                *slots.entry((*event, field)).or_insert(true) &= local;
            }
        }
        false
    });
    slots.into_iter().filter_map(|(slot, local)| local.then_some(slot)).collect()
}

fn row_source(arena: &expr::Expressions, value: &Value) -> Option<crate::ids::ExprId> {
    let Value::Dynamic { id, .. } = value else { return None };
    let expr::Expr::Apply { op: expr::PureOp::ArrayAt, args } = &arena.nodes[id.0 as usize] else { return None };
    let Value::Dynamic { id, .. } = args.first()? else { return None };
    Some(*id)
}

/// Preserve the caller's String facts. The emitted effects still run for
/// fresh Strings owned by this activation or by a callee in the checked group.
pub(crate) fn projected_field_write<'a>(
    plan: &'a crate::plan::Plan,
    first: usize,
    arguments: &'a [Value],
    functions: &'a [crate::recursive_methods::Function],
    policy: ProjectedWrites,
    candidate: impl Fn(usize) -> Option<(&'a crate::plan::Plan, usize)>,
) -> Option<String> {
    use std::collections::BTreeSet;
    let mut seen = BTreeSet::new();
    let mut pending = vec![(plan, first, arguments, None)];
    while let Some((body, first, arguments, entry)) = pending.pop() {
        let arena = body.expressions.borrow();
        let mut callees = Vec::new();
        let mut write = None;
        let captures = std::cell::OnceCell::new();
        nodes_have_effect(&body.nodes, |action| {
            let (operation, target) = match action {
                Action::NativeCall { function, .. } => {
                    callees.push(*function);
                    return false;
                }
                Action::ReplaceString { target, copy_encoding: false, .. }
                    if policy == ProjectedWrites::SharedRows && ordered_row_string(&arena, target, first) => return false,
                Action::ReplaceString { target, .. } => ("replace", target),
                Action::RetagString { target, .. } if policy == ProjectedWrites::Environment
                    && arena.shared_string_retags
                    && crate::heap_strings::collection_value(&arena, target) =>
                {
                    // Heap-slot String alias encodings are already runtime
                    // facts in this pass. Native calls invalidate the same
                    // ordered predicates as the inline retag operation.
                    return false;
                }
                Action::RetagString { target, .. } => ("force_encoding", target),
                Action::FreezeString { value, .. } => ("freeze", value),
                _ => return false,
            };
            if let Value::Dynamic { id, .. } = target {
                if let expr::Expr::HandlerValue { event, field, shared_heap_read: true, .. } = &arena.nodes[id.0 as usize] {
                    if captures.get_or_init(|| capture_slots(&arena, &body.nodes, first)).contains(&(*event, *field as usize)) {
                        return false;
                    }
                }
            }
            if owned_string(&arena, target, first, arguments, 0) {
                return false;
            }
            let origin = match target {
                Value::Dynamic { id, .. } => {
                    let expression = arena.nodes.get(id.0 as usize);
                    let collection = match expression {
                        Some(expr::Expr::Apply { op: expr::PureOp::ArrayAt, args }) =>
                            args.first().and_then(|value| {
                                let Value::Dynamic { id, .. } = value else { return None };
                                arena.nodes.get(id.0 as usize)
                            }),
                        _ => None,
                    };
                    match collection {
                        Some(collection) => format!("{expression:?} from {collection:?}"),
                        None => format!("{expression:?}"),
                    }
                }
                value => format!("{value:?}"),
            };
            write = Some(format!("{operation} in {} targets {origin}", entry.unwrap_or("body")));
            true
        });
        drop(arena);
        if write.is_some() {
            return write;
        }
        for id in callees {
            if !seen.insert(id) {
                continue;
            }
            let Some(function) = functions.get(id) else {
                return Some(format!("unknown callee {id}"));
            };
            let Some((body, first)) = candidate(id)
                .or_else(|| function.body.as_deref().zip(function.body_entry_expression))
            else {
                return Some(format!("unclosed callee {}", function.entry.as_deref().unwrap_or("body")));
            };
            pending.push((body, first, function.arguments.as_slice(), function.entry.as_deref()));
        }
    }
    None
}

pub(crate) fn owned_copy(arena: &expr::Expressions, value: &Value) -> bool {
    owned_string(arena, value, 0, &[], 0)
}

fn owned_string(
    arena: &expr::Expressions, value: &Value, first: usize, arguments: &[Value], depth: usize,
) -> bool {
    use expr::{Expr, PureOp};
    let Value::Dynamic { id, .. } = value else { return false };
    if depth >= 64 || (id.0 as usize) < first || arena.saved_strings.contains(id) || arguments.iter().any(|argument|
        matches!(argument, Value::Dynamic { id: parameter, .. } if parameter == id))
    {
        return false;
    }
    let owned = |value| owned_string(arena, value, first, arguments, depth + 1);
    let fresh_expression = |value: &Value| {
        let Value::Dynamic { id, .. } = value else { return None };
        if (id.0 as usize) < first || arena.heap_regions(value).is_some() {
            return None;
        }
        arena.nodes.get(id.0 as usize)
    };
    match arena.nodes.get(id.0 as usize) {
        Some(Expr::Copy { .. } | Expr::MatchCapture { .. } | Expr::StringRange { .. }
            | Expr::TranslateAscii { .. }
            | Expr::Apply { op: PureOp::Slice | PureOp::Concat | PureOp::Downcase | PureOp::Upcase
                | PureOp::UnicodeCase { .. } | PureOp::Strip | PureOp::LStrip | PureOp::RStrip, .. }
        ) => true,
        Some(Expr::Apply { op: PureOp::ArrayAt, args }) => match fresh_expression(&args[0]) {
            // These constructors allocate the String for each present element.
            Some(Expr::Split { .. } | Expr::CaptureList { .. }) => true,
            Some(Expr::Snapshot { value, .. }) =>
                matches!(fresh_expression(value), Some(Expr::Split { .. })),
            Some(Expr::SplitFields { value, .. }) =>
                matches!(fresh_expression(value), Some(Expr::Split { .. })),
            Some(Expr::ArrayLiteral { items }) => {
                let Ok(index) = args[1].small() else { return false };
                let index = if index < 0 { index + items.len() as i64 } else { index };
                usize::try_from(index).ok().and_then(|i| items.get(i)).is_some_and(owned)
            }
            _ => false,
        },
        Some(Expr::Encoded { value, .. } | Expr::Snapshot { value, .. }) => owned(value),
        Some(Expr::Select { yes, no, .. }) => owned(yes) && owned(no),
        // Transported values and Host results can hide an alias.
        _ => false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{expr::Encoding, ids::NodeId, plan::{Node, Plan}};

    #[test]
    fn projected_capture_slots_require_a_fresh_row_on_every_path() {
        use crate::{expr::{Expr, PureOp}, heap_regions::Regions, ids::ExprId, plan::ArrayEach};
        let mut arena = expr::Expressions::default();
        let array = arena.fresh(Expr::CollectionSlot { event: 1, values: Some(Types::ARRAY) }, Types::ARRAY);
        let row = arena.fresh(Expr::Parameter {
            encoding: None, valid: false, pair: None, private_pair: false,
        }, Types::ARRAY);
        let Value::Dynamic { id: parameter, .. } = &row else { unreachable!() };
        let field = arena.fresh(Expr::Apply {
            op: PureOp::ArrayAt, args: vec![row.clone(), Value::Integer(0.into())],
        }, Types::BYTES);
        let assign = |value| Node::IteratorHash {
            action: Action::HandlerValues { event: 2, values: vec![value] }.into(), next: NodeId(0),
        };
        let mut nodes = vec![Node::ArrayEach {
            iteration: ArrayEach {
                array: array.clone(), hash_input: false, shared_array_input: false, reverse: false,
                in_place: None, indexed: false, input_start: None, hash: None, collect: false,
                shared_output: false, parameter: *parameter, root: NodeId(0), nodes: vec![],
            }.into(),
            next: NodeId(0), failures: vec![],
        }, assign(field)];
        arena.set_heap_regions(&array, Regions::string_rows(Some(Encoding::Utf8), ExprId(1)));
        assert!(capture_slots(&arena, &nodes, 1).contains(&(2, 0)));
        assert!(capture_slots(&arena, &nodes, 2).is_empty());
        nodes.push(assign(Value::text("borrowed")));
        assert!(capture_slots(&arena, &nodes, 1).is_empty());
    }

    #[test]
    fn only_ordered_same_encoding_row_writes_can_cross_the_borrow_check() {
        use crate::{arrays::objects::live, expr::{Expr, FieldKey}, ids::ExprId};
        let mut plan = Plan::default();
        let (argument, target) = {
            let mut arena = plan.expressions.borrow_mut();
            let argument = arena.fresh(Expr::Parameter {
                encoding: Some(Encoding::Utf8), valid: false, pair: None, private_pair: false,
            }, Types::BYTES);
            let row = arena.fresh(Expr::Parameter {
                encoding: None, valid: false, pair: None, private_pair: false,
            }, Types::INSTANCE);
            live::bind(&mut arena, &row, live::Shape { rows: ExprId(1), member: 0 });
            let field = arena.fresh(Expr::LoadField {
                row, field: FieldKey::ivar("Node", "@text"), modes: None,
            }, Types::BYTES);
            let snapshot = arena.fresh(Expr::Snapshot {
                event: 3, value: field, frozen: false, ascii: false,
            }, Types::BYTES);
            (argument, snapshot)
        };
        for (policy, shared, copy_encoding, value, allowed) in [
            (ProjectedWrites::Private, true, false, &target, false),
            (ProjectedWrites::SharedRows, false, false, &target, false),
            (ProjectedWrites::SharedRows, true, true, &target, false),
            (ProjectedWrites::SharedRows, true, false, &argument, false),
            (ProjectedWrites::SharedRows, true, false, &target, true),
        ] {
            plan.expressions.borrow_mut().shared_string_writes = shared;
            plan.nodes = vec![Node::IteratorHash {
                action: Action::ReplaceString {
                    target: value.clone(), source: Value::text("new"), copy_encoding,
                }.into(), next: NodeId(0),
            }];
            let refusal = projected_field_write(&plan, 2, std::slice::from_ref(&argument), &[], policy, |_| None);
            assert_eq!(refusal.is_none(), allowed);
        }
    }

    #[test]
    fn a_recursive_hash_iteration_can_append_to_its_value_but_not_its_key() {
        let mut arena = expr::Expressions::default();
        let pair = arena.fresh(expr::Expr::HashPairParameter {
            values: Types::OPTIONAL_BYTES, keys: Types::BYTES, ascii_keys: None,
        }, Types::ARRAY);
        let key = arena.apply(expr::PureOp::ArrayAt, vec![pair.clone(), Value::int(0)], Types::BYTES);
        let value = arena.apply(expr::PureOp::ArrayAt, vec![pair, Value::int(1)], Types::BYTES);
        assert!(!ordered_row_string(&arena, &value, 0));
        arena.shared_string_writes = true;
        assert!(!ordered_row_string(&arena, &key, 0));
        assert!(ordered_row_string(&arena, &value, 0));
        assert!(!ordered_row_string(&arena, &value, 1));
    }

    #[test]
    fn borrowed_heap_retags_are_allowed_only_with_runtime_encoding() {
        let mut plan = Plan::default();
        let target = {
            let mut arena = plan.expressions.borrow_mut();
            let hash_pair = arena.fresh(expr::Expr::HashPairParameter { values: Types::BYTES, keys: Types::OPTIONAL_BYTES, ascii_keys: None }, Types::ARRAY);
            crate::heap_strings::annotate(&mut arena, &hash_pair, crate::heap_strings::Slot::Hash);
            arena.apply(expr::PureOp::ArrayAt, vec![hash_pair, Value::int(1)], Types::BYTES)
        };
        plan.nodes = vec![Node::IteratorHash {
            action: (Action::RetagString { target, encoding: Encoding::Binary }).into(),
            next: NodeId(0),
        }];
        assert!(projected_field_write(&plan, 0, &[], &[], ProjectedWrites::Environment, |_| None).is_some());
        plan.expressions.borrow_mut().shared_string_retags = true;
        assert!(projected_field_write(&plan, 0, &[], &[], ProjectedWrites::Private, |_| None).is_some());
        assert!(projected_field_write(&plan, 0, &[], &[], ProjectedWrites::Environment, |_| None).is_none());
    }

    #[test]
    fn projected_string_writes_require_a_local_allocation() {
        let mut plan = Plan::default();
        let input = plan.expressions.borrow_mut().fresh(expr::Expr::Parameter {
            encoding: Some(Encoding::Utf8), valid: false, pair: None, private_pair: false,
        }, Types::BYTES);
        let outer = plan.expressions.borrow_mut().fresh_copy(input.clone());
        let first = plan.expressions.borrow().nodes.len();
        let copy = plan.expressions.borrow_mut().fresh_copy(input.clone());
        let field = plan.expressions.borrow_mut().fresh(expr::Expr::Field(b"X".to_vec()), Types::BYTES);
        let saved = {
            let mut arena = plan.expressions.borrow_mut();
            let value = arena.fresh_copy(Value::text("snapshot"));
            let Value::Dynamic { id, .. } = &value else { unreachable!() };
            arena.saved_strings.insert(*id);
            value
        };
        for (value, is_borrowed) in [(input.clone(), true), (outer, true), (field, true), (saved, true), (copy, false)] {
            plan.nodes = vec![Node::IteratorHash {
                action: (Action::FreezeString { event: None, value }).into(), next: NodeId(0),
            }];
            assert_eq!(projected_field_write(&plan, first, std::slice::from_ref(&input), &[], ProjectedWrites::Private, |_| None).is_some(), is_borrowed);
        }
    }
}

fn nodes_have_effect(nodes: &[crate::plan::Node], mut check: impl FnMut(&Action) -> bool) -> bool {
    use crate::plan::{EachNode, Node};
    nodes.iter().any(|node| match node {
        Node::IteratorHash { action, .. } => check(action),
        Node::ArrayEach { iteration, .. } => {
            let mut writes = false;
            iteration.walk_nodes(&mut |node| {
                if let EachNode::Hash { action, .. } = node {
                    writes |= check(action);
                }
            });
            writes
        }
        _ => false,
    })
}

// A destructured parameter is a saved read, not an independent String.
// Check every incoming assignment to the slot before attributing the
// mutation to a fresh capture. Unknown calls may touch arbitrary aliases.
pub(crate) fn capture_writes(
    arena: &expr::Expressions, array: &Value, parameter: crate::ids::ExprId, nodes: &[crate::plan::Node],
) -> Option<crate::ids::ExprId> {
    use expr::Expr;
    let first = arena.heap_regions(array)?.capture_floor()?;
    if first.0 == 0 { return None; }
    let from_row = |v: &Value| row_source(arena, v) == Some(parameter);
    let unknown = nodes_have_effect(nodes, |action| {
        let target = match action {
            Action::ReplaceString { target, .. } | Action::RetagString { target, .. } => target,
            _ => return effect_may_write(action),
        };
        if from_row(target) { return false; }
        let Value::Dynamic { id, .. } = target else { return true };
        let Expr::HandlerValue { event, field, shared_heap_read: true, .. } = &arena.nodes[id.0 as usize]
            else { return true };
        let mut assigned = false;
        let other = nodes_have_effect(nodes, |assignment| {
            let Action::HandlerValues { event: source, values } = assignment else { return false };
            if source != event { return false; }
            assigned = true;
            !values.get(*field as usize).is_some_and(from_row)
        });
        other || !assigned
    });
    (!unknown).then_some(first)
}

pub(crate) fn invalidate(m: &mut Machine) {
    invalidate_except_fresh(m, None);
}

pub(crate) fn invalidate_except_fresh(m: &mut Machine, fresh_from: Option<crate::ids::ExprId>) {
    invalidate_observations(m, fresh_from, true);
}

// A saved header is a stable identity. Re-evaluating a lookup or a
// conversion after a write can produce a different String, so observations
// of those expressions cannot use this rule.
pub(crate) fn header_test(arena: &expr::Expressions, test: &Value) -> bool {
    use expr::Expr;
    let Value::Dynamic { id, .. } = test else { return false };
    let Expr::EncodingIs { value: Value::Dynamic { id, .. }, .. } = &arena.nodes[id.0 as usize] else { return false };
    matches!(arena.nodes[id.0 as usize], Expr::Snapshot { .. } | Expr::Parameter { .. }
        | Expr::HashReadSlot { .. } | Expr::HandlerValue { .. } | Expr::NativeValue { .. })
}

pub(crate) fn invalidate_write(m: &mut Machine, retags: bool) {
    invalidate_observations(m, None, retags);
}

fn invalidate_observations(m: &mut Machine, fresh_from: Option<crate::ids::ExprId>, retags: bool) {
    if !m.expressions.borrow().mutates_strings() {
        return;
    }
    for frame in &mut m.stack {
        if let crate::machine::ReturnTo::RegexpSubstitution(sub) = &mut frame.return_to {
            sub.invalidate(fresh_from);
        }
    }
    if m.at_entry() {
        m.state.string_write_end = m.state.string_write_end.max(m.expressions.borrow().nodes.len());
    }
    let sensitive = |value: &Value| {
        let arena = m.expressions.borrow();
        crate::predicate_values::reads_mutable_text(&arena, value)
    };
    // Earlier scalar results occupy their own slots. A fresh predicate or a
    // lookup using a mutable String as key must be checked against new bytes.
    // A retag cannot change known bytes, even across a loop back edge.
    // A shared content write requests a replay with this fact disabled
    // at effect boundaries before it can enter the residual program.
    let writes = m.expressions.borrow().shared_string_writes;
    m.state.assumptions.retain(|test, _| {
        if crate::request_environment::is_text_fact(test) { return !writes; }
        if !retags && header_test(&m.expressions.borrow(), test) { return true; }
        !matches!(test, Value::Record(name, _) if matches!(name.as_ref(), "observed-ascii" | "observed-string-tag" | crate::branch_facts::MEMBERSHIP | crate::regexp::NORMALIZED | crate::arrays::VALID_FIELDS))
            && !sensitive(test)
    });
    m.state.aliases.retain(|test, _| !sensitive(test));
    m.iterator_hash_reads.forget_string_reads();
}

// Read-only modules can use their original direct/borrowed layouts.
#[chiburu_wasm_templates::lower]
pub(crate) fn inline_data_wat() -> crate::wasm_commands::Code { r#"
(func $string_data (param $p i32) (result i32)
 (i32.add (local.get $p) (i32.const 8)))
"# }

#[chiburu_wasm_templates::lower]
pub(crate) fn replace_wat() -> crate::wasm_commands::Code { include_str!("string_replace.wat") }
#[chiburu_wasm_templates::lower]
pub(crate) fn storage_wat() -> crate::wasm_commands::Code { include_str!("string_replace_storage.wat") }
