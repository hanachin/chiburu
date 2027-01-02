//! Ordered collection loops with an optional Array or Hash collector.
//! Callbacks can access represented collections and perform Host calls.
use crate::{
    arrays::{
        captured_array, iteration_formal, objects::live, project_caller,
        returning,
    },
    builtins::Failure,
    dynamic::verify,
    expr::{self, Encoding, Expr, PairShape, PureOp, Types},
    heap_strings::{self, Slot},
    machine::{Call, Completion, Machine, Step},
    opcode::Opcode,
    plan::{ArrayEach, EachNode, HashInitializer, Node},
    return_region::{discard_materializations, private_string},
    runtime_hashes::Action,
    state::{Instance, State},
    value::Value,
};
use std::rc::Rc;

mod carry;
pub(crate) mod in_place;
pub(crate) use crate::symbolic::join::{Changes, CollectionHint, Location};

type R<T> = Result<T, Failure>;

#[derive(Clone, Debug)]
pub struct EachStep {
    pub(crate) versions: Option<in_place::Versions>,
    pub before: Vec<Action>,
    pub iteration: ArrayEach,
    pub exits: Vec<EachExit>,
    pub receiver: Value,
    pub destination: usize,
    pub(crate) after: Option<AfterEach>,
}

#[derive(Clone, Debug)]
pub(crate) struct AfterEach {
    pub test: Value,
    pub error: Value,
}

#[derive(Clone, Debug)]
pub enum EachExit {
    Resume { pc: usize, registers: Vec<(usize, Value)>, writes: Vec<(Location, Value)> },
    Raise(Value, Vec<(Location, Value)>),
    Break(Value),
    Return { home: Value, value: Value, writes: Vec<(Location, Value)> },
}

pub(crate) fn target(m: &Machine, block: &Value) -> R<Option<u64>> {
    let Value::Block {
        rid,
        frame,
        receiver,
        ..
    } = block
    else {
        return Ok(None);
    };
    let record = m.records.get(rid).ok_or("iterator block missing")?;
    if !record.symbols.iter().any(|name| name == "<<") {
        let mut target = None;
        for ins in &record.instructions {
            if ins.op != Opcode::BlockPush || ins.args[1] & 15 == 0 {
                continue;
            }
            let Ok(block @ Value::Block { rid, .. }) =
                Machine::outer_block(&m.state, *frame, ins.args[1])
            else {
                continue;
            };
            if m.records[&rid].symbols.iter().any(|name| name == "<<") {
                if let Some(id) = captured_array(m, &block)? {
                    if target.is_some_and(|previous| previous != id) {
                        return Ok(None);
                    }
                    target = Some(id);
                }
            }
        }
        return Ok(target);
    }
    let mut target = None;
    for ins in &record.instructions {
        if ins.op != Opcode::GetIvar {
            continue;
        }
        let field = record
            .symbols
            .get(ins.args[1] as usize)
            .ok_or("iterator ivar symbol")?;
        let value = m.read_ivar(receiver, field)?;
        let Value::Local(id) = m.resolve(&value) else {
            continue;
        };
        let object = m.state.heap.get(&id).ok_or("iterator ivar Array")?;
        if object.kind != "Array" || object.class != "Array" {
            continue;
        }
        if !object.data.is_empty()
            || m.state.runtime_arrays.contains_key(&id)
            || m.state.frozen.contains(&id)
            || m.state.escaped_arrays.contains(&id)
            || target.is_some_and(|previous| previous != id)
        {
            return Ok(None);
        }
        target = Some(id);
    }
    Ok(target)
}

fn fresh_pair(m: &mut Machine, item: &Value, destination: usize) -> R<Option<Value>> {
    let Value::Local(id) = item else {
        return Ok(None);
    };
    let caller = m.stack.last().ok_or("iterator append activation")?;
    let Some(before) = caller.pc.checked_sub(1) else {
        return Ok(None);
    };
    let Some([make, append, finish]) = caller.record.instructions.get(before..) else {
        return Ok(None);
    };
    // The fresh pair is only passed to the collector. The block then
    // returns the collector and keeps no handle to the pair itself.
    if make.op != Opcode::Array
        || make.args.as_ref() != [destination as i64 + 1, 2]
        || append.op != Opcode::Send
        || finish.op != Opcode::Return
        || finish.args.as_ref() != [destination as i64]
        || !caller.record.children.is_empty()
        || !caller.record.catch_handlers.is_empty()
        || !caller.flow.valid
        || caller
            .flow
            .normal
            .iter()
            .enumerate()
            .any(|(pc, successors)| pc != before && successors.contains(&caller.pc))
        || m.state.runtime_arrays.contains_key(id)
    {
        return Ok(None);
    }
    let pair = m.state.object(item)?;
    if pair.kind != "Array"
        || pair.class != "Array"
        || pair.data.len() != 2
        || !pair.data.iter().all(|value| {
            expr::types(value).is_some_and(|types| types.subset(Types::OPTIONAL_BYTES))
        })
    {
        return Ok(None);
    }
    Ok(Some(m.expressions.borrow_mut().fresh(
        Expr::ArrayLiteral {
            items: pair.data.clone(),
        },
        Types::ARRAY,
    )))
}

fn excludes_materialized_strings(
    arena: &expr::Expressions,
    value: &Value,
    first: usize,
    public: &[Value],
) -> bool {
    if public.is_empty() {
        return true;
    }
    let Value::Dynamic { id, types } = value else {
        return true;
    };
    if (id.0 as usize) < first || !types.contains(Types::BYTES.union(Types::ARRAY)) {
        return true;
    }
    if let Expr::ArrayLiteral { items } = &arena.nodes[id.0 as usize] {
        return items
            .iter()
            .all(|item| excludes_materialized_strings(arena, item, first, public));
    }
    private_string(arena, value, first, public, 0)
}

// A Ruby loop snapshots the values on each exit into distinct slots.
// Follow a single producer for ownership and literal proofs only. The
// emitted value must still use the slot after the loop has finished.
fn exit_sources(nodes: &[Node]) -> std::collections::HashMap<u32, Option<Rc<Action>>> {
    let mut sources = std::collections::HashMap::new();
    for node in nodes {
        let Node::ArrayEach { iteration, .. } = node else { continue };
        if iteration.source_loop_initial().is_none() { continue; }
        for part in &iteration.nodes {
            let EachNode::Hash { action, next } = part else { continue };
            let Action::HandlerValues { event, .. } = action.as_ref() else { continue };
            if *event == iteration.parameter.0 { continue; }
            let source = matches!(iteration.nodes.get(next.0 as usize), Some(EachNode::Stop { .. }))
                .then(|| action.clone());
            sources.entry(*event).and_modify(|entry| *entry = None).or_insert(source);
        }
    }
    sources
}

fn exit_source<'a>(
    arena: &expr::Expressions, sources: &'a std::collections::HashMap<u32, Option<Rc<Action>>>,
    value: &'a Value,
) -> &'a Value {
    let Value::Dynamic { id, .. } = value else { return value };
    let Expr::HandlerValue { event, field, shared_heap_read: false, .. } = &arena.nodes[id.0 as usize]
        else { return value };
    let Some(Some(action)) = sources.get(event) else { return value };
    let Action::HandlerValues { values, .. } = action.as_ref() else { return value };
    values.get(*field as usize).unwrap_or(value)
}

// A diagnostic can read a saved string in its predicate without returning
// that string. Both alternatives must be literal bytes. Snapshot the chosen
// text at the throw site, while the predicate's operands are still in scope.
fn literal_message_choice(arena: &expr::Expressions, value: &Value, public: &[Value]) -> bool {
    let Value::Dynamic { id, .. } = value else { return false };
    matches!(&arena.nodes[id.0 as usize], Expr::Select {
        yes: Value::Bytes(_), no: Value::Bytes(_), ..
    }) && !arena.saved_strings.contains(id)
        && !public.iter().any(|v| matches!(v, Value::Dynamic { id: other, .. } if other == id))
}

// Only the message and identity of the same native exception result may
// use the callee's ownership proof. A re-raised argument or a replaced
// message must still pass the ordinary iterator escape check.
fn has_private_native_message(arena: &expr::Expressions, message: &Value, identity: &Value) -> bool {
    let Some((Value::Dynamic { id: pointer, .. }, true)) = crate::exceptions::native_parts(identity)
    else { return false };
    let Value::Dynamic { id: message, .. } = message else { return false };
    matches!(
        (&arena.nodes[pointer.0 as usize], &arena.nodes[message.0 as usize]),
        (Expr::NativeValue { event: left, field: 4, .. },
         Expr::NativeValue { event: right, field: 2, .. }) if left == right
    )
}

fn iterator_exception_fields(
    m: &mut Machine, entry: &State, source: &State, exception: &Instance, exports: &mut Vec<Action>,
) -> R<indexmap::IndexMap<String, Value>> {
    if exception.ivars.is_empty() {
        return Ok(Default::default());
    }
    // NameError metadata is stored separately from the message and trace.
    // Export argument values on the same edge that leaves the callback.
    let mut fields = exception.ivars.clone();
    if !matches!(fields.get("name"), Some(Value::Symbol(_) | Value::Nil))
        || fields.keys().any(|name| !matches!(name.as_str(), "name" | "args"))
    {
        return Err("iterator exception fields need lowering".into());
    }
    let Some(arguments) = fields.get_mut("args") else { return Ok(fields) };
    let id = arguments.local()?;
    let array = source.object(arguments)?;
    if entry.heap.contains_key(&id) || array.class != "Array" || array.kind != "Array"
        || !array.ivars.is_empty() || source.runtime_arrays.contains_key(&id)
        || source.escaped_arrays.contains(&id)
    {
        return Err("iterator exception arguments need focused export".into());
    }
    let mut arena = m.expressions.borrow_mut();
    let event = arena.nodes.len() as u32;
    let mut captured = Vec::new();
    let mut data = Vec::with_capacity(array.data.len());
    let mut objects = std::collections::BTreeMap::new();
    let mut scalar = |state: &mut State, item: &Value| -> R<Value> {
        match item {
            Value::Dynamic { types, .. } if types.subset(Types::OPTIONAL_BYTES.union(Types::INT).union(Types::BOOL)) => {
                let field = u8::try_from(captured.len()).map_err(|_| "iterator exception has too many arguments")?;
                let encoding = arena.encoding(item);
                let slot = arena.fresh(Expr::HandlerValue {
                    event, field, encoding, modes: None, element: None, non_ascii: None, joined_string: false, shared_heap_read: false,
                }, *types);
                // This fresh operand is assigned only on the exporting
                // exception edge. Its frozen fact follows the operand
                // and need not be carried by an enclosing iterator.
                if source.frozen_bytes.contains(item) {
                    if let Value::Dynamic { id, .. } = &slot { arena.frozen_strings.insert(*id); }
                    state.frozen_bytes.insert(slot.clone());
                }
                if source.escaped_bytes.contains(item) { state.escaped_bytes.insert(slot.clone()); }
                captured.push(item.clone());
                Ok(slot)
            }
            Value::Nil | Value::Bool(_) | Value::Integer(_) | Value::Symbol(_) | Value::Class(_) | Value::Bytes(_) =>
                Ok(item.clone()),
            _ => Err("iterator exception argument needs a represented scalar".into()),
        }
    };
    for item in &array.data {
        // The caller projection has already rejected unrepresented writes.
        // A record created in this iteration can leave through the exception
        // with its actual mutability. Preserve repeated references, and do
        // not recreate an older object or one with a published identity.
        if let Value::Local(id) = item {
            if let Some(prior) = objects.get(id) {
                data.push(Value::clone(prior));
                continue;
            }
            let object = source.object(item)?;
            if object.kind != "Instance" || !object.site.is_empty() || source.aliases.contains_key(item)
                || !object.data.is_empty() || !object.pairs.is_empty() || object.default != Value::Nil
            { return Err("iterator exception argument requires a plain record".into()); }
            if entry.heap.contains_key(id) {
                if !entry.frozen.contains(id) || entry.object(item)? != object {
                    return Err("iterator exception argument changed".into());
                }
                data.push(item.clone());
                continue;
            }
            if *id < entry.next_id {
                return Err("iterator exception argument has an unknown prior identity".into());
            }
            let mut fields = object.ivars.clone();
            for value in fields.values_mut() { *value = scalar(&mut m.state, value)?; }
            let (record, state) = m.state.allocate(&object.class, "Instance", fields, vec![]);
            m.state = if source.frozen.contains(id) { state.freeze(&record)? } else { state };
            objects.insert(*id, record.clone());
            data.push(record);
        } else {
            data.push(scalar(&mut m.state, item)?);
        }
    }
    drop(arena);
    if !captured.is_empty() {
        exports.push(Action::HandlerValues { event, values: captured });
    }
    let (value, state) = m.state.allocate("Array", "Array", Default::default(), data);
    m.state = state;
    if source.frozen.contains(&id) {
        m.state.frozen.insert(value.local()?);
    }
    *arguments = value;
    Ok(fields)
}

pub(crate) fn append(
    m: &mut Machine,
    id: u64,
    name: &str,
    args: &[Value],
    block: &Value,
    keywords: &[(Value, Value)],
    implicit: bool,
    destination: usize,
) -> R<Step> {
    let ("<<", [item], Value::Nil, []) = (name, args, block, keywords) else {
        return Err("iterator collector only admits Array#<<".into());
    };
    let item = fresh_pair(m, item, destination)?.unwrap_or_else(|| item.clone());
    if m.state.frozen.contains(&id)
        || m.state.runtime_arrays[&id] != Value::Nil
        || !expr::types(&item).is_some_and(|types| {
            types.subset(
                Types::OPTIONAL_BYTES
                    .union(Types::BOOL)
                    .union(Types::INT)
                    .union(Types::ARRAY),
            )
        })
        || item == Value::Nil
    {
        return Err("iterator collector needs at most one represented append per element".into());
    }
    verify(m, "Array", name, implicit)?;
    m.state.runtime_arrays.insert(id, item);
    returning(m, Value::Local(id), destination)?.ok_or("iterator append continuation".into())
}

pub(crate) fn analyze(
    m: &mut Machine,
    array: Value,
    block: &Value,
    target: Option<u64>,
    input_type: Types,
    encoding: Option<Encoding>,
    valid: bool,
    destination: usize,
) -> R<Step> {
    analyze_loop(m, array.clone(), block, target, input_type, encoding, valid,
        array, "Array#each", destination)
}

pub(crate) fn analyze_string_parts(
    m: &mut Machine,
    method: &str,
    array: Value,
    block: &Value,
    receiver: Value,
    destination: usize,
) -> R<Step> {
    let (types, encoding, valid) = {
        let arena = m.expressions.borrow();
        let (types, encoding) = arena.element(&array).ok_or("split block element type")?;
        (types, encoding, arena.element_valid(&array))
    };
    let target = match target(m, block)? {
        Some(id) => Some(id),
        None => captured_array(m, block)?,
    };
    analyze_loop(m, array, block, target, types, encoding, valid,
        receiver, method, destination)
}

pub(crate) fn analyze_input(
    m: &mut Machine, bytes: Value, start: Value, block: &Value, receiver: &Value,
    destination: usize,
) -> R<Step> {
    let encoding = m.expressions.borrow().encoding(&bytes);
    let target = match target(m, block)? {
        Some(id) => Some(id),
        None => captured_array(m, block)?,
    };
    let mut step = analyze_loop(m, bytes, block, target, Types::BYTES, encoding, false,
        receiver.clone(), "Host::Rack::Input#each", destination)?;
    let Step::ArrayEach(each) = &mut step else {
        return Err("Rack input iteration needs a loop".into());
    };
    each.iteration.input_start = Some(start);
    let position = m.expressions.borrow_mut().fresh(
        Expr::EachCursor { event: each.iteration.parameter, indexed: false }, Types::INT,
    );
    m.state = crate::rack_input::set_position(&m.state, receiver, position)?;
    Ok(step)
}

pub(crate) fn analyze_method_map(
    m: &mut Machine, array: Value, method: &Value, name: &str, destination: usize,
) -> R<Step> {
    verify(m, "Method", "to_proc", false)?;
    let types = crate::runtime_hashes::array_domain(m, &array);
    let encoding = m.expressions.borrow().element(&array).and_then(|(_, encoding)| encoding);
    let method_name = if name == "map" { "Array#map" } else { "Array#collect" };
    for (name, implicit) in [("block_given?", true), ("length", false), ("[]", false), ("<<", false)] {
        verify(m, "Array", name, implicit)?;
    }
    analyze_loop(m, array, method, None, types, encoding, false, Value::Nil, method_name, destination)
}

pub(crate) fn analyze_block_map(
    m: &mut Machine, array: Value, block: &Value, name: &str,
    element: (Types, Option<Encoding>), destination: usize,
) -> R<Step> {
    for (selector, implicit) in [("block_given?", true), ("length", false), ("[]", false), ("<<", false)] {
        verify(m, "Array", selector, implicit)?;
    }
    let valid = m.expressions.borrow().element_valid(&array);
    let method = if name == "map" { "Array#map" } else { "Array#collect" };
    analyze_loop(m, array, block, None, element.0, element.1, valid, Value::Nil, method, destination)
}

pub(crate) fn analyze_hash(
    m: &mut Machine,
    hash: Value,
    block: &Value,
    receiver: &Value,
    method: &str,
    destination: usize,
) -> R<Step> {
    if !matches!(block, Value::Block { strict: false, .. }) {
        return Err("runtime Hash iterator requires a local block".into());
    }
    let analyze = |m: &mut Machine, target| analyze_loop_with_storage(
        m, hash.clone(), block, target, Types::ARRAY, None, false,
        receiver.clone(), method, destination, Input::Local, Default::default(),
    );
    if method == "Hash#each" {
        let shape = m.expressions.borrow().heap_regions(&hash)
            .filter(|r| r.keyed_domain(Types::SYMBOL).is_some()).cloned();
        if let Some(shape) = shape.filter(|r| *r == crate::heap_regions::Regions::partitioned_collector()) {
            if let Some(id) = crate::arrays::captured_pair_target(m, block).ok().flatten().filter(|id|
                crate::runtime_hashes::empty_collector(&m.state, *id)
                    && m.iterator_local_start.is_none_or(|start| *id >= start)
                    && m.source_loop.as_ref().is_none_or(|outer| *id >= outer.first_local))
            {
                return with_hash_collector(m, receiver, &hash, Some((id, Some(Box::new(shape)))), analyze);
            }
        }
    }
    with_hash_collector(m, receiver, &hash, None, analyze)
}

type Target = (u64, Option<Box<crate::heap_regions::Regions>>);

fn with_hash_collector(
    m: &mut Machine, receiver: &Value, source: &Value,
    seed: Option<Target>, analyze: impl Fn(&mut Machine, Option<Target>) -> R<Step>,
) -> R<Step> {
    let first = m.expressions.borrow().nodes.len();
    let functions = m.recursive_methods.borrow().functions.len();
    let string_facts = m.heap_strings.borrow().clone();
    let entry = m.state.clone();
    let fixed = seed.as_ref().map(|(id, _)| *id);
    let mut requests = crate::symbolic::join::Collectors::from_iter(seed);
    loop {
        // One specialized result port is available. Additional destinations
        // are ordinary captured references initialized before the loop.
        let root = fixed.or_else(|| requests.keys().next().copied());
        let primary = root.map(|id| (id, requests[&id].clone()));
        let mut before = Vec::new();
        for (&id, contract) in &requests {
            if Some(id) == root { continue; }
            if let Some(contract) = contract {
                before.push(crate::runtime_hashes::collector(m, id, (**contract).clone())?);
            } else {
                before.extend(Changes::empty_hash(id).prepare_collections(m)?);
            }
        }
        let pending = match analyze(m, primary) {
            Err(Failure::NeedHashCopyDomain(site))
                if crate::symbolic::join::owns_copy(m, first, site) => vec![],
            Err(Failure::NeedHashPromotion(id, contract)) => vec![(id, contract)],
            Err(Failure::NeedHashBatch(owners)) =>
                owners.into_iter().map(|(id, contract)| (id, Some(contract))).collect(),
            Ok(Step::ArrayEach(mut each)) => {
                each.before.splice(0..0, before);
                return Ok(Step::ArrayEach(each));
            }
            Ok(_) if !before.is_empty() => return Err("missing iterator allocation boundary".into()),
            result => return result,
        };
        // No partial output from suspended arms is part of the fixed point.
        m.recursive_methods.borrow_mut().functions.truncate(functions);
        m.expressions.borrow_mut().truncate(first);
        m.state = entry.clone();
        *m.heap_strings.borrow_mut() = string_facts.clone();
        crate::load_hints::inputs::heap_rollback();
        for (id, contract) in pending {
            if contract.is_some() && m.source_loop.as_ref().is_some_and(|outer| id < outer.first_local)
                || m.iterator_local_start.is_some_and(|start| id < start)
            {
                return Err(Failure::NeedHashPromotion(id, contract));
            }
            let existing = entry.runtime_hashes.get(&id);
            if receiver.local().ok() == Some(id)
                || existing == Some(source)
                || (receiver.local().is_err() && existing.is_some()) {
                return Err("runtime Hash iteration may modify its source".into());
            }
            if !requests.is_empty() && !requests.contains_key(&id)
                && (!crate::runtime_hashes::empty_collector(&entry, id)
                    || requests.keys().any(|&k| !crate::runtime_hashes::empty_collector(&entry, k)))
            {
                return Err("multiple Hash destinations require independent fresh roots".into());
            }
            crate::symbolic::join::require_collector(&mut requests, id, contract)?;
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Input {
    Local,
    Shared,
    YieldPairs,
    Indexed,
    IndexedLocal,
}

// Host producers return the successfully decoded prefix and a possible
// error. Ruby observes the error only after every yield completed normally.
// Breaking, returning or raising from the block bypasses the suffix.
pub(crate) enum PairStep {
    Collected(AfterEach),
    Iterate(Box<EachStep>),
}

pub(crate) fn yield_pairs(
    m: &mut Machine, pairs: Value, block: &Value, invalid: Value, invalid_class: Rc<str>,
    destination: usize,
) -> R<PairStep> {
    let nil = m.expressions.borrow_mut().apply(PureOp::IsNil, vec![invalid.clone()], Types::BOOL);
    let test = m.expressions.borrow_mut().apply(PureOp::Not, vec![nil], Types::BOOL);
    let message = match invalid {
        Value::Dynamic { id, .. } => Value::Dynamic { id, types: Types::BYTES },
        value => value,
    };
    let after = AfterEach { test, error: Value::error_with_message(&invalid_class, message) };
    let target = crate::arrays::pair_collector(m, block)?;
    let analyze = |m: &mut Machine, target| analyze_loop_with_storage(
        m, pairs.clone(), block, target, Types::ARRAY, None, false, Value::Nil,
        "Array#each", destination, Input::YieldPairs, Default::default(),
    );
    let step = if target.is_some() {
        analyze(m, target.map(|id| (id, None)))?
    } else {
        with_hash_collector(m, &pairs, &pairs, None, analyze)?
    };
    match step {
        Step::Continue => Ok(PairStep::Collected(after)),
        Step::ArrayEach(mut each) => {
            for exit in &mut each.exits {
                if let EachExit::Raise(Value::Error { class, .. }, _) = exit {
                    if m.world.ancestors(class)?.iter().any(|ancestor| ancestor == "ArgumentError") {
                        *class = invalid_class.clone();
                    }
                }
            }
            each.after = Some(after);
            Ok(PairStep::Iterate(each))
        }
        _ => Err("unexpected pair iteration result".into()),
    }
}

// Elide a second array of pairs only if the analyzed block has one
// effect-free path and appends the two yielded values unchanged, in order.
// No Ruby value outside the collector refers to the private wire tuples.
fn collects_pairs(arena: &expr::Expressions, plan: &[EachNode], root: crate::ids::NodeId, args: &[Value]) -> bool {
    let mut pc = root;
    for _ in 0..plan.len() {
        match plan.get(pc.0 as usize) {
            Some(EachNode::Jump(next)) => pc = *next,
            Some(EachNode::Advance { append: Some(Value::Dynamic { id, .. }), cursor: None }) =>
                return matches!(&arena.nodes[id.0 as usize], Expr::ArrayLiteral { items }
                    if items.as_slice() == args),
            _ => return false,
        }
    }
    false
}

// A fresh collector may combine arbitrary String keys with one Symbol.
// Inspect every write, including alternative paths, before relying on the
// spelling. A call with unknown insertions leaves the key unconstrained.
fn only_symbol(arena: &expr::Expressions, nodes: &[EachNode]) -> Option<Value> {
    use crate::effect_properties::{writes, Writes};
    let mut found = None;
    let mut record = |node: &EachNode| {
        let EachNode::Hash { action, .. } = node else { return Some(()) };
        if !matches!(writes(action), Some(Writes::Hash)) { return Some(()); }
        let Action::Write { pair: Value::Dynamic { id, .. }, .. } = action.as_ref() else { return None; };
        let Expr::ArrayLiteral { items } = &arena.nodes[id.0 as usize] else { return None; };
        let key = items.first()?;
        if expr::types(key).is_some_and(|t| t.subset(Types::OPTIONAL_BYTES)) { return Some(()); }
        if !matches!(key, Value::Symbol(_)) || found.as_ref().is_some_and(|v| v != key) {
            return None;
        }
        found = Some(key.clone());
        Some(())
    };
    for node in nodes {
        record(node)?;
        if let EachNode::Loop { iteration, .. } = node {
            let mut complete = Some(());
            iteration.walk_nodes(&mut |node| {
                if complete.is_some() { complete = record(node); }
            });
            complete?;
        }
    }
    found
}

// Induction over an initially empty Hash. A non-array read of this
// collector is a scalar if all writes store scalars or fresh arrays of
// scalars. Unknown effects or arrays with another origin end the proof.
fn scalar_array_collector(
    arena: &expr::Expressions, output: &Value, nodes: &[EachNode],
) -> Option<crate::heap_regions::Regions> {
    use crate::runtime_hashes::Allocation;
    let mut arrays = false;
    let mut reads = std::collections::HashSet::new();
    for node in nodes {
        if let EachNode::Hash { action, .. } = node {
            if let Action::Read { hash, event, contains: false, .. } = action.as_ref() {
                if hash == output { reads.insert(*event); }
            }
        }
    }
    let scalar = |item: &Value| {
        expr::types(item).is_some_and(|t| t.subset(Types::OPTIONAL_BYTES))
            || matches!(item, Value::Dynamic { id, types } if !types.contains(Types::ARRAY) && reads.contains(&id.0))
    };
    for node in nodes {
        match node {
            EachNode::Jump(_) | EachNode::Advance { .. } | EachNode::Branch { .. } | EachNode::Invalid => {}
            EachNode::Hash { action, .. } => match action.as_ref() {
                Action::Read { .. } | Action::HandlerValues { .. } => {}
                Action::Write { hash, pair: Value::Dynamic { id, .. }, allocations, .. } if hash == output => {
                    let Expr::ArrayLiteral { items } = &arena.nodes[id.0 as usize] else { return None };
                    let [_, value] = items.as_slice() else { return None };
                    if scalar(value) { continue; }
                    let Value::Dynamic { id, types: Types::ARRAY } = value else { return None };
                    let [Allocation::Array { event, items, .. }] = allocations.as_slice() else { return None };
                    if *event != id.0 || !items.iter().all(scalar) { return None; }
                    arrays = true;
                }
                Action::PushArray { items, allocations, .. }
                    if allocations.is_empty() && items.iter().all(scalar) => {}
                _ => return None,
            },
            _ => return None,
        }
    }
    arrays.then(crate::heap_regions::Regions::scalar_array_hash)
}

// Fuse a bound each_with_index producer with its consumer. An Array
// enumerator observes the live length and yields two arguments, never a
// materialized Array of pairs.
pub(crate) fn indexed(
    m: &mut Machine, array: Value, result: Value, block: &Value, mapping: bool, destination: usize,
) -> R<Step> {
    verify(m, "Array", "each_with_index", false)?;
    verify(m, "Array", "each", false)?;
    if mapping { verify(m, "Array", "<<", false)?; }
    let types = crate::runtime_hashes::array_domain(m, &array);
    let method = if mapping { "Array#map" } else { "Array#each" };
    analyze_loop_with_storage(m, array, block, None, types, None, false, result,
        method, destination, Input::Indexed, Default::default())
}

// A private scalar sequence uses a fixed length and packed elements.
// Yield its index directly, keeping the same element facts as Array#each.
pub(crate) fn indexed_local(
    m: &mut Machine, array: Value, block: &Value, element: Types, encoding: Option<Encoding>,
    valid: bool, destination: usize,
) -> R<Step> {
    verify(m, "Array", "each", false)?;
    analyze_loop_with_storage(m, array.clone(), block, None, element, encoding, valid, array,
        "Array#each", destination, Input::IndexedLocal, Default::default())
}

pub(crate) fn analyze_shared_array(
    m: &mut Machine, array: Value, block: &Value, receiver: &Value,
    method: &str, destination: usize,
) -> R<Step> {
    let types = crate::runtime_hashes::array_domain(m, &array);
    let method = match method {
        "each" => "Array#each",
        "reverse_each" => "Array#reverse_each",
        "map" => "Array#map",
        "collect" => "Array#collect",
        "map!" => "Array#map!",
        "collect!" => "Array#collect!",
        "reject" => "Array#reject",
        "select" => "Array#select",
        "filter" => "Array#filter",
        "delete_if" => "Array#delete_if",
        "keep_if" => "Array#keep_if",
        _ => return Err("unexpected shared Array iterator".into()),
    };
    let analyze = |m: &mut Machine, target| analyze_loop_with_storage(
        m, array.clone(), block, target, types, None, false,
        receiver.clone(), method, destination, Input::Shared, Default::default(),
    );
    with_hash_collector(m, receiver, &array, None, analyze)
}

fn analyze_loop(
    m: &mut Machine,
    array: Value,
    block: &Value,
    target: Option<u64>,
    input_type: Types,
    encoding: Option<Encoding>,
    valid: bool,
    result: Value,
    method: &str,
    destination: usize,
) -> R<Step> {
    analyze_loop_with_storage(m, array, block, target.map(|id| (id, None)), input_type, encoding, valid,
        result, method, destination, Input::Local, Default::default())
}

pub(crate) fn ordered(
    m: &mut Machine, array: Value, block: &Value, name: &str, element: Types,
    encoding: Option<Encoding>, valid: bool, destination: usize, changes: Changes,
) -> R<Step> {
    let (result, method) = match name {
        "map" => (Value::Nil, "Array#map"),
        "collect" => (Value::Nil, "Array#collect"),
        "each" => (array.clone(), "Array#each"),
        _ => return Err("unsupported ordered Array operation".into()),
    };
    if name != "each" {
        verify(m, "Array", "block_given?", true)?;
        verify(m, "Array", "<<", false)?;
    }
    let carry = changes.prepare(m)?;
    analyze_loop_with_storage(m, array, block, None, element, encoding, valid,
        result, method, destination, Input::Local, carry)
}

// A local object assigned in a callback may be dead on the back edge
// and on every exit. Re-analyze with an unreadable field, including the
// zero-trip path. A caller must overwrite it before observing its value.
// Keep other aliases to the old object intact.
pub(crate) const UNREADABLE_FIELD: &str = "unrepresented iterator field";

// A terminal exception cannot reach a later write through an alias, or
// a read of a cursor awaiting restoration by an enclosing iterator. Only
// drop these analysis facts in the projection. Export the actual exception
// from the unmodified exit state and keep checking all other heap changes.
pub(crate) fn discard_terminal_scratch(
    m: &Machine, completion: &Completion, baseline: &State, state: &mut State,
) -> R<()> {
    if !matches!(completion, Completion::Raise(_)) || !crate::native_transfers::raises_terminate(m) {
        return Ok(());
    }
    if let Some((formal, projection)) = m.native_frame.as_ref().and_then(|f| f.projection.as_ref()) {
        if let Some(saved) = &projection.graph.saved {
            saved.discard_terminal_frame(formal, baseline, state)?;
        }
    }
    state.escaped_bytes = baseline.escaped_bytes.clone();
    // Likewise, alias substitutions describe how subsequent reads would
    // resolve. Never reset these on a normal, rescued or ensured exit.
    state.aliases = baseline.aliases.clone();
    state.array_contents = baseline.array_contents.clone();
    for (id, object) in &baseline.heap {
        let Some(after) = state.heap.get(id) else { continue };
        if Rc::ptr_eq(object, after) { continue; }
        let fields = after.ivars.iter().filter(|(_, v)| matches!(v, Value::Record(tag, _)
            if tag.as_ref() == UNREADABLE_FIELD))
            .filter_map(|(key, _)| Some((key.clone(), object.ivars.get(key)?.clone()))).collect::<Vec<_>>();
        for (key, old) in fields {
            *state = state.write(&Value::Local(*id), &key, old)?;
        }
    }
    Ok(())
}

fn local_cursor(state: &State, value: &Value, first: u64) -> bool {
    matches!(value, Value::Local(id) if *id >= first &&
        state.heap.get(id).is_some_and(|o| o.kind == "StringScanner"))
}

// Converting both kinds to Symbol erases the key tag. Keep the split
// only when another field of the same pair depends on that tag.
pub(crate) fn partitioned_key(m: &Machine, key: &Value) -> bool {
    let Some((hash, parameter)) = &m.iterator_hash_source else { return false; };
    let arena = m.expressions.borrow();
    arena.hash_pair_origin(key, 0) == Some(*parameter)
        && arena.heap_regions(hash).is_some_and(|r| r.keyed_domain(Types::SYMBOL).is_some())
}

// Both fields are snapshots of one yielded pair. Intersect in both
// directions. A value test may exclude an entire key kind, but a tag
// shared by both partitions (notably nil) cannot distinguish them.
pub(crate) fn refine_pair(m: &mut Machine, refined: Value) -> Value {
    let Some((hash, parameter)) = &m.iterator_hash_source else { return refined };
    let Value::Dynamic { types, .. } = &refined else { return refined };
    let mut arena = m.expressions.borrow_mut();
    let Some(region) = arena.heap_regions(hash) else { return refined };
    let Expr::HashPairParameter { values, keys, .. } = arena.nodes[parameter.0 as usize] else { return refined };
    let pair = Value::Dynamic { id: *parameter, types: Types::ARRAY };
    let only_symbol = || m.iterator_hash_reads.get(&pair, &crate::hash_read_facts::Key::OnlySymbol, false).cloned();
    let (index, original, allowed) = if arena.hash_pair_origin(&refined, 0) == Some(*parameter) {
        let Some(domain) = region.keyed_domain(*types) else { return refined };
        (1, values, domain)
    } else if arena.hash_pair_origin(&refined, 1) == Some(*parameter) {
        let Some(symbols) = region.keyed_domain(Types::SYMBOL) else { return refined };
        let Some(strings) = region.keyed_domain(Types::OPTIONAL_BYTES) else { return refined };
        let mut domain = Types(0);
        if symbols.contains(*types) { domain = domain.union(Types::SYMBOL); }
        if strings.contains(*types) { domain = domain.union(Types::OPTIONAL_BYTES); }
        (0, keys, domain)
    } else {
        return refined;
    };
    let peer = arena.apply(expr::PureOp::ArrayAt, vec![pair.clone(), Value::int(index)], original);
    let current = m.resolve(&peer);
    if let Value::Dynamic { id, types } = current {
        let restricted = Types(types.0 & allowed.0);
        if restricted.0 != 0 && restricted != types {
            let mut next = Value::Dynamic { id, types: restricted };
            if index == 0 && restricted == Types::SYMBOL {
                if let Some(name) = only_symbol() { next = name; }
            }
            m.state.aliases.insert(current, next);
        }
    }
    if index == 1 && *types == Types::SYMBOL {
        if let Some(symbol) = only_symbol() { return symbol; }
    }
    refined
}

// Propose a domain from the operands of a store, including the write
// branch of ||=. This is only a candidate. Actual key and value checks
// in store_entry apply to every path, including nested calls and aliases.
fn writes_symbol_array(record: &crate::flow::Record) -> bool {
    record.instructions.iter().enumerate().any(|(pc, send)| {
        if send.op != Opcode::Send || send.args[2] != 2
            || record.symbols[send.args[1] as usize] != "[]=" { return false; }
        let definition = |slot: i64| record.instructions[..pc].iter().rev().find(|row|
            crate::frame_liveness::operands(row, record.nregs).1.bit(slot as u64));
        let base = send.args[0];
        definition(base + 1).is_some_and(|row| row.op == Opcode::LoadSymbol)
            && definition(base + 2).is_some_and(|row| row.op == Opcode::Array && row.args[1] == 0)
    })
}

fn analyze_loop_with_storage(
    m: &mut Machine, array: Value, block: &Value, collector: Option<Target>, input_type: Types,
    encoding: Option<Encoding>, valid: bool, result: Value, method: &str, destination: usize,
    input: Input, mut carry: carry::Carry,
) -> R<Step> {
    let target = collector.as_ref().map(|(id, _)| *id);
    let shared_array_input = !matches!(input, Input::Local | Input::IndexedLocal);
    let indexed = matches!(input, Input::Indexed | Input::IndexedLocal);
    let hash_input = matches!(method, "Hash#each" | "Hash#each_key" | "Hash#each_value");
    let reverse = shared_array_input && method == "Array#reverse_each";
    let map_in_place = matches!(method, "Array#map!" | "Array#collect!");
    let filter = match method {
        "Array#delete_if" | "Array#reject" => Some(false),
        "Array#keep_if" | "Array#select" | "Array#filter" => Some(true),
        _ => None,
    };
    let filtered_copy = matches!(method, "Array#select" | "Array#filter" | "Array#reject");
    let in_place = if map_in_place { Some(crate::plan::InPlace::Map) }
        else if filtered_copy { None }
        else { filter.map(|_| crate::plan::InPlace::Filter) };
    if filter.is_some() && collector.is_some() {
        return Err("Array filter needs an independent destination".into());
    }
    let input_lines = method == "Host::Rack::Input#each";
    let string_parts = matches!(method, "String#split" | "String#lines" | "String#each_line");
    let mapping = matches!(method, "Array#map" | "Array#collect");
    let block_map = mapping && matches!(block, Value::Block { .. });
    // A local sequence can have a fresh collector owned by this
    // invocation of the enclosing callback. Discover and verify its
    // loop-carried state separately just as for String block producers.
    let local_each = !shared_array_input && method == "Array#each" && target.is_none();
    let discover_collections = string_parts || local_each
        || input == Input::Shared && method == "Array#each" && input_type == Types::INSTANCE;
    let first_native_loop = m.array_callback_depth == 1
        && m.native_frame.as_ref().is_some_and(|frame| frame.environment || frame.value_producer);
    if m.array_callback_depth != 0 && !first_native_loop && !hash_input && !shared_array_input && !input_lines
        && !(mapping && (!block_map || crate::array_edits::private_scalar(m, &array))) && !discover_collections
    {
        return Err("nested effectful Array iterator is not lowered".into());
    }
    if method == "Array#each" {
        verify(m, "Array", "block_given?", true)?;
    }
    for (owner, name, implicit) in [
        ("Integer", "<", false),
        ("Integer", "+", false),
    ] {
        verify(m, owner, name, implicit)?;
    }
    let forwarded_input_block = input_lines && !matches!(block, Value::Block { .. });
    let (rid, receiver) = if mapping && !indexed {
        let rid = m.world.snapshot["core_methods"][method].as_u64()
            .ok_or("canonical Method map iterator missing")?;
        (rid, array.clone())
    } else if let Value::Block { rid, receiver, .. } = block {
        (*rid, receiver.as_ref().clone())
    } else if forwarded_input_block {
        let rid = m.world.snapshot["methods"][method].as_u64()
            .ok_or("canonical Rack input iterator missing")?;
        (rid, result.clone())
    } else {
        return Err("iterator requires a source block".into());
    };
    let backref = if let Value::Block { frame, .. } = block {
        Some(m.state.object(&Value::Local(*frame))?.ivars.get("backref_owner")
            .ok_or("iterator lexical backreference owner")?.local()?)
    } else {
        None
    };
    // The child runs with an empty stack. Keep the lexical return target
    // alive even for a private Array whose block now needs ordered effects.
    let return_home = match block {
        Value::Block { frame, strict: false, .. }
            if hash_input || shared_array_input || input_type == Types::INSTANCE || method == "Array#each" => {
            m.state.object(&Value::Local(*frame))?.ivars.get("return_home")
                .filter(|home| m.outer_homes.contains(home) || m.stack.iter().any(|frame| &frame.frame == *home))
                .cloned()
        }
        _ => None,
    };
    // Nested map blocks share the core yield wrapper. Recursion is a
    // property of the user's block, not the wrapper's instruction sequence.
    let body_id = crate::machine::iterator_body(block, rid);
    if m.iterator_blocks.contains(&body_id) && (!mapping || block_map) {
        return Err(format!("recursive {method} block {rid} needs a native call boundary").into());
    }
    let initializer = target.filter(|id| m.state.heap[id].kind == "Hash")
        .map(|id| crate::runtime_hashes::initializer(m, id)).transpose()?;
    let hash = initializer.is_some();
    // A shared Array callback can pass an enclosing native String parameter
    // to another method on any iteration. Give the loop and its continuation
    // the same conservative alias information, including on the zero-trip path.
    if shared_array_input {
        if let Value::Block { frame, .. } = block {
            for ins in &m.records[&rid].instructions {
                let [_, index, depth] = ins.args.as_ref() else { continue };
                if ins.op != Opcode::GetUpvar { continue; }
                let Ok(value) = crate::capture::read(&m.state, *frame, *depth as usize, *index as usize) else { continue };
                let value = m.resolve(&value);
                if matches!(&value, Value::Dynamic { id, types: Types::BYTES }
                    if matches!(m.expressions.borrow().nodes[id.0 as usize], Expr::Parameter { .. })) {
                    m.expressions.borrow_mut().note_string_escape(&value);
                    m.state.escaped_bytes.insert(value);
                }
            }
        }
    }
    let mut child = m.clone();
    crate::string_scanner::forget_matches(&mut child);
    // The callback can run again after a preceding iteration changes a
    // String. Do not assume that a live encoding or content test still holds.
    crate::string_replace::invalidate(&mut child);
    child.suspended_unwind = m.may_resume_on_raise();
    for frame in &m.stack {
        if frame.entry.is_some() {
            child.suspended_methods.push((frame.record.id, m.world.owner(&frame.receiver, &m.state)?));
        } else if matches!(frame.closure, Value::Block { .. }) {
            // A Proc can also be the caller of a recursive traversal.
            // Keep the existing inline path for unrepresented receivers.
            if let Ok(owner) = m.world.owner(&frame.receiver, &m.state) {
                child.suspended_methods.push((frame.record.id, owner));
            }
        }
    }
    child.stack.clear();
    // The stack indices of the suspended source loop are not part of
    // the callback's stack. Its own Ruby loops get independent latches.
    if let Some(stop) = child.source_loop.take() {
        child.suspended_loop = Some(stop.first_local);
    }
    if let Some(home) = &return_home {
        child.outer_homes.push(home.clone());
    }
    child.effects.clear();
    child.counts = Default::default();
    // A scheduled iterator suspends its enclosing source loop. Its
    // callback has its own queue and latches, just like the loop body.
    child.node_budget = if child.suspended_loop.is_some() {
        m.node_budget.min(crate::source_while::BODY_LIMIT)
    } else {
        4096
    };
    child.nested_analysis_visits = 0;
    child.array_callback_depth = child.array_callback_depth.checked_add(1)
        .ok_or("iterator analysis depth exceeds representation")?;
    child.iterator_blocks.push(body_id);
    child.iterator_return = None;
    child.capture_iterator_backtrace = true;
    child.iterator_append_target = target;
    let mut empty_tables = child.iterator_hash_reads.enter_iteration();
    child.forget_array_reads();
    child.iterator_local_start = Some(child.state.next_id);
    child.hash_callback = hash_input;
    child.array_hash_collector = input == Input::Shared && method == "Array#each";
    child.region_materializations = Some(Default::default());
    let first_expression = m.expressions.borrow().nodes.len();
    child.iterator_expression_start = Some(first_expression);
    // Nil represents no write in this iteration, independently of the prefix.
    if let Some(id) = target.filter(|_| !hash) {
        child.state.runtime_arrays.insert(id, Value::Nil);
    }
    // Later iterations may enter with the previous iteration's MatchData.
    // Distinguish the unreadable incoming value from a new opaque write.
    let incoming_backref = Value::Record(
        crate::regexp::BACKREF.into(),
        vec![Value::Bool(true)].into(),
    );
    if let Some(backref) = backref {
        child.state = child.state.write(&Value::Local(backref), "backref", incoming_backref)?;
    }
    let input_values = hash_input.then(|| crate::runtime_hashes::value_domain(&m.expressions.borrow(), &array));
    let (parameter, argument) = if let Some(values) = input_values {
        let mut arena = m.expressions.borrow_mut();
        let parameter = crate::ids::ExprId(arena.nodes.len() as u32);
        // Ruby freezes stored String keys and disallows adding a new key
        // during traversal. Keep their byte domain on the actual iterator
        // parameter without changing the key's identity or encoding.
        let ascii_keys = m.iterator_hash_reads.bound(&array).and_then(|keys| {
            let mut bytes = keys.iter().map(|key| match key {
                crate::native_postconditions::Key::Bytes(bytes) => Some(bytes.clone()),
                _ => None,
            }).collect::<Option<Vec<_>>>()?;
            bytes.sort();
            Some(Rc::new(bytes))
        });
        let keys = crate::runtime_hashes::key_domain(&arena, &array);
        let pair = arena.fresh(Expr::HashPairParameter { values, ascii_keys, keys }, Types::ARRAY);
        if let Some(symbol) = m.iterator_hash_reads.get(&array, &crate::hash_read_facts::Key::OnlySymbol, false) {
            child.iterator_hash_reads.observe(pair.clone(), crate::hash_read_facts::Key::OnlySymbol, false, symbol.clone());
        }
        let slot = heap_strings::hash_slot(&arena, &array);
        heap_strings::annotate(&mut arena, &pair, slot);
        for types in [Types::OPTIONAL_BYTES, Types::BYTES] {
            let key = arena.apply(expr::PureOp::ArrayAt, vec![pair.clone(), Value::int(0)], types);
            child.state.frozen_bytes.insert(key);
        }
        // Block argument destructuring interns this same positional
        // read. Both forms must retain a nested value's write contract.
        let item = arena.apply(expr::PureOp::ArrayAt, vec![pair.clone(), Value::int(1)], values);
        arena.inherit_heap_regions(&array, &item);
        let argument = match method {
            "Hash#each_key" => arena.apply(expr::PureOp::ArrayAt, vec![pair, Value::int(0)], keys),
            "Hash#each_value" => item,
            _ => pair,
        };
        (parameter, argument)
    } else {
        iteration_formal(m, &array, input_type, encoding, valid)
    };
    if shared_array_input {
        let mut arena = m.expressions.borrow_mut();
        arena.inherit_heap_regions(&array, &argument);
        heap_strings::annotate_element(&mut arena, &array, &argument);
    }
    child.iterator_hash_source = hash_input.then(|| (array.clone(), parameter));
    let contract = collector.as_ref().and_then(|(_, hint)| hint.as_deref());
    if contract.is_some() && !matches!(&initializer, Some(HashInitializer::New(pairs)) if pairs.is_empty()) {
        return Err("typed iterator target requires a fresh empty Hash".into());
    }
    let hash_value = initializer.as_ref().map(|initializer| {
        let mut arena = m.expressions.borrow_mut();
        let values = match initializer {
            HashInitializer::Existing(hash) => crate::runtime_hashes::value_domain(&arena, hash),
            HashInitializer::NewParams(_) => crate::runtime_hashes::PARAMS_VALUE,
            HashInitializer::NewIndifferent(_) => input_values
                .filter(|types| types.subset(Types::OPTIONAL_BYTES))
                .unwrap_or(crate::runtime_hashes::INDIFFERENT_VALUE),
            HashInitializer::New(_) => contract.and_then(|r| r.whole.values(Types::HASH))
                .or(input_values).unwrap_or(Types::OPTIONAL_BYTES),
        };
        let types = match initializer {
            HashInitializer::NewIndifferent(_) => Types::INDIFFERENT_HASH,
            HashInitializer::NewParams(_) => Types::QUERY_PARAMS,
            HashInitializer::Existing(hash) => expr::types(hash).expect("represented Hash initializer"),
            HashInitializer::New(_) => Types::HASH,
        };
        let fresh = !matches!(initializer, HashInitializer::Existing(_));
        let value = arena.fresh(Expr::EachHash { event: parameter, values: Some(values), fresh }, types);
        if let Some(regions) = contract {
            arena.set_heap_regions(&value, regions.clone());
        } else if !hash_input && matches!(initializer, HashInitializer::New(pairs) if pairs.is_empty())
            && writes_symbol_array(&m.records[&rid])
        {
            // Try a split domain for an empty collector. All writes, even
            // through other names and callbacks, must prove the partition.
            arena.set_heap_regions(&value, crate::heap_regions::Regions::partitioned_collector());
        }
        if let HashInitializer::Existing(source) = initializer {
            if let Some(regions) = arena.heap_regions(source).cloned() {
                arena.set_heap_regions(&value, regions);
            }
        }
        let slot = heap_strings::hash_class(&m.world, &m.state.heap[&target.expect("Hash target")].class);
        heap_strings::annotate(&mut arena, &value, slot);
        value
    });
    if let (Some(target), Some(hash)) = (target, &hash_value) {
        child.state.runtime_hashes.insert(target, hash.clone());
    }
    if mapping && !block_map {
        if let Value::Dynamic { id, types } = &argument {
            if types.contains(Types::BYTES) {
                heap_strings::annotate_element(&mut m.expressions.borrow_mut(), &array, &argument);
                m.expressions.borrow_mut().note_string_escape(&argument);
                child.state.escaped_bytes.insert(argument.clone());
                child.state.escaped_bytes.insert(Value::Dynamic { id: *id, types: Types::BYTES });
            }
        }
    }
    let mut pair_binding = None;
    let mut analyze = |m: &mut Machine, mut child: Machine, argument: Value, receiver: Value, carry: &carry::Carry| {
        // The line has a distinct String identity in each callback.
        let (mut argument, input_position) = if input_lines {
            let mut arena = m.expressions.borrow_mut();
            let line = arena.fresh_copy(argument);
            let position = arena.fresh(Expr::EachCursor { event: parameter, indexed: false }, Types::INT);
            drop(arena);
            child.state = crate::rack_input::set_position(&child.state, &result, position.clone())?;
            (line, Some(position))
        } else {
            (argument, None)
        };
        if shared_array_input {
            if expr::types(&argument).is_some_and(|types| types.contains(Types::BYTES)) {
                child.state.escaped_bytes.insert(argument.clone());
                child.state.escaped_bytes.insert(Value::Dynamic { id: parameter, types: Types::BYTES });
            }
        }
        let snapshot = carry.enter(&mut child, &mut argument)?;
        let wrapper = (mapping && !indexed) || forwarded_input_block;
        // A producer yielding k, v supplies two arguments even to a
        // single-argument block. Bind both reads at the start of the
        // iteration, as for destructuring a shared pair in Array#each.
        let args = if indexed {
            let index = m.expressions.borrow_mut().fresh(Expr::EachCursor { event: parameter, indexed: true }, Types::INT);
            vec![argument.clone(), index]
        } else if input == Input::YieldPairs {
            let (values, reads) = crate::runtime_hashes::destructure(&mut child, argument.clone(), 2);
            pair_binding = Some((values.clone(), reads));
            values
        } else if wrapper { vec![] } else { vec![argument.clone()] };
        // A previous trip can freeze an alias. Enter the callback and
        // compare its backedges without the caller's frozen? observations,
        // just as for a source-level while loop. Object aliases survive.
        crate::string_mutability::forget_runtime_frozen(&mut child);
        crate::runtime_hashes::forget_frozen_checks(&mut child);
        let entry = child.state.clone();
        child.enter(Call {
            rid,
            receiver,
            args,
            closure: if wrapper { Value::Nil } else { block.clone() },
            block: if wrapper { block.clone() } else { Value::Nil },
            entry: wrapper.then(|| method.to_owned()),
            keywords: vec![],
            destination: 0,
        })?;
        let activation = child.stack.last_mut().ok_or("iterator activation missing")?;
        crate::native_ambient::bind(activation, &m.stack);
        if wrapper {
            let mut sites = activation.record.instructions.iter().enumerate()
                .filter(|(_, ins)| ins.op == Opcode::BlockCall);
            let (index, instruction) = sites.next().filter(|_| sites.next().is_none())
                .ok_or("iterator needs one yield site")?;
            let [register, 1] = &instruction.args[..] else {
                return Err("iterator needs one yield argument".into());
            };
            let register = *register as usize;
            activation.pc = index;
            activation.registers[register] = block.clone();
            activation.registers[register + 1] = argument;
            child.iterator_return = Some((activation.frame.local()?, index + 1, register));
            child.flush()?;
        }
        // Charge the attempt once, including paths that suspend to request
        // new storage. Their plan is discarded, but the work already ran.
        let mut visits = 0;
        let plan = crate::symbolic::analyze_with_log(child, &mut None, &mut visits);
        m.nested_analysis_visits += visits;
        Ok::<_, Failure>((plan?, entry, input_position, snapshot))
    };
    // Object and String iterators enter the ordered path directly. The
    // first analysis discovers locals that carry state between yields.
    let block_self = receiver.clone();
    if input_type == Types::INSTANCE && (method == "Array#each" || mapping || filtered_copy || in_place.is_some()) {
        child.array_facts.fields = m.array_facts.fields.for_element(&m.expressions.borrow(), &array, &argument);
    }
    let retained = filter.map(|keep| (keep, argument.clone()));
    let mut inputs = (child, argument, receiver);
    let (mut plan, entry, input_position, snapshot) = loop {
        // A shared array of scalars can still carry block-local writes.
        // In particular a nested iterator may publish its collector before
        // the first pass that discovers assignments to captured locals.
        let replay_carry = carry.has_fields() || matches!(input_type, Types::INSTANCE | Types::ARRAY)
            || discover_collections || input == Input::Shared && method == "Array#each";
        let retry = (replay_carry || empty_tables).then(|| inputs.clone());
        let outer_scope = m.expressions.borrow_mut().scope.replace(parameter);
        let analysis = analyze(m, inputs.0, inputs.1, inputs.2, &carry);
        m.expressions.borrow_mut().scope = outer_scope;
        let mut attempt = match analysis {
            Err(Failure::NeedTreePromotion(root @ Value::Dynamic { id: owner, .. }, schema))
                if !schema.linked() && carry.arrays.contains(&root)
                    && m.state.runtime_arrays.iter().any(|(id, rows)|
                        rows == &root && m.state.heap.get(id).is_some_and(|o| o.data.is_empty())) =>
            {
                // Only this callback owns the fresh, empty prefix. No
                // earlier row was packed under its provisional contract.
                // Retry the body from the same input, including every read
                // before the later assignment that exposed the mismatch.
                let previous = m.expressions.borrow().object_rows.get(&owner).cloned();
                schema.install(m, &root)?;
                if previous.as_ref() == m.expressions.borrow().object_rows.get(&owner) {
                    return Err("iterator object constraints did not converge".into());
                }
                inputs = retry.ok_or("collector widening requires replayable inputs")?;
                continue;
            }
            Err(Failure::NeedArrayPromotion(id, items))
                if m.state.heap.get(&id).is_some_and(|object| object.kind == "Array"
                    && object.class == "Array" && object.ivars.is_empty() && object.site.is_empty())
                    && !m.state.runtime_arrays.contains_key(&id) && !m.state.frozen.contains(&id)
                    && !m.state.escaped_arrays.contains(&id)
                    && m.iterator_local_start.is_none_or(|start| id >= start)
                    && m.source_loop.as_ref().is_none_or(|outer| id >= outer.first_local) =>
            {
                // A nested callback can discover the need for a header
                // after some pushes. Lift the entry prefix at its owner,
                // then replay all writes, including those before concat.
                let mut changes = Changes::default();
                changes.collections.insert(id, items);
                carry.add_storage(changes.prepare(m)?);
                return analyze_loop_with_storage(m, array, block, collector, input_type, encoding,
                    valid, result, method, destination, input, carry);
            }
            Err(Failure::NeedTreePromotion(Value::Local(id), schema))
                if schema.linked() && m.state.heap.contains_key(&id)
                    && !m.state.runtime_arrays.contains_key(&id)
                    && m.iterator_local_start.is_none_or(|start| id >= start)
                    && m.source_loop.as_ref().is_none_or(|outer| id >= outer.first_local) =>
            {
                // The recursive callee appends to an Array owned outside
                // this block. Publish its empty prefix even on zero trips.
                let prepared = Changes::tree(id, *schema).prepare(m)?;
                carry.add_storage(prepared);
                return analyze_loop_with_storage(m, array, block, collector, input_type, encoding,
                    valid, result, method, destination, input, carry);
            }
            result => result?,
        };
        if empty_tables && !crate::symbolic::join::preserves_empty_tables(m, &attempt.0, first_expression) {
            inputs = retry.ok_or("entry key bounds require replayable inputs")?;
            inputs.0.iterator_hash_reads.forget_keys();
            empty_tables = false;
            continue;
        }
        let retry = retry.filter(|_| replay_carry);
        let freeze = crate::symbolic::join::freeze_inputs(&attempt.0, first_expression);
        if !freeze.is_empty() {
            carry.add_inputs(crate::symbolic::join::bind_freeze_inputs(m, freeze)?);
            return analyze_loop_with_storage(m, array, block, collector, input_type, encoding,
                valid, result, method, destination, input, carry);
        }
        carry.publish_arrays(m, &attempt.1, &mut attempt.0, first_expression)?;
        // A lookup can succeed only after an earlier iteration inserts
        // the key. Recheck for additional collectors after installing
        // the primary Hash, even if the first trip could not reach them.
        let discover = (discover_collections && target.is_none()) || method == "Array#each" && hash
            || hash_input;
        let mut changes = Changes::default();
        if discover || retry.is_some() {
            let scope = (discover || local_each || matches!(input_type, Types::ARRAY | Types::INSTANCE))
                .then_some(parameter);
            changes.observe(m, &attempt.1, &attempt.0, scope);
        }
        if discover && changes.has_collections() {
            if carry.before.is_empty() && discover_collections {
                carry = changes.prepare(m)?;
            } else if !changes.extend_collections(m, &mut carry)? {
                return Err("callback collector has no stable caller storage".into());
            }
            return analyze_loop_with_storage(m, array, block, collector, input_type, encoding,
                valid, result, method, destination, input, carry);
        }
        let result = attempt;
        let Some(mut original) = retry else { break result };
        if shared_array_input {
            let mut widened = false;
            for value in Changes::escaping(&result.1, &result.0, first_expression) {
                if original.0.state.escaped_bytes.insert(value.clone()).is_none() {
                    m.expressions.borrow_mut().note_string_escape(&value);
                    m.state.escaped_bytes.insert(value);
                    widened = true;
                }
            }
            if widened {
                inputs = original;
                continue;
            }
        }
        if !original.0.array_facts.fields.is_empty()
            && !crate::arrays::objects::field_versions::preserves_unvisited(
                &m.expressions.borrow(), parameter, first_expression, &result.0.nodes,
                &m.recursive_methods.borrow().functions,
            )
        {
            original.0.array_facts.fields = Default::default();
            inputs = original;
            continue;
        }
        if !carry.widen(m, changes, &result.0)? { break result; }
        inputs = original;
    };
    // An iterator implemented in Ruby can yield again to a block with
    // another lexical home. Discover those writes in the completed body.
    // Prove that a later yield cannot read an earlier match by analyzing
    // again with the incoming match unknown, also covering zero trips.
    let mut forwarded_matches = Vec::new();
    let mut retry_matches = false;
    for (&id, frame) in &entry.heap {
        if Some(id) == backref || frame.kind != "Frame"
            || frame.ivars.get("backref_owner") != Some(&Value::Local(id)) { continue; }
        let old = frame.ivars.get("backref");
        if !plan.nodes.iter().any(|node| matches!(node, Node::Exit(exit)
            if exit.state.heap.get(&id).is_some_and(|after| after.ivars.get("backref") != old)))
        { continue; }
        let unknown = crate::loop_backref::unknown();
        if old != Some(&unknown) {
            m.state = m.state.write(&Value::Local(id), "backref", unknown)?;
            retry_matches = true;
        }
        forwarded_matches.push(id);
    }
    if retry_matches {
        return analyze_loop_with_storage(m, array, block, collector, input_type, encoding,
            valid, result, method, destination, input, carry);
    }
    if let Ok(object) = entry.object(&block_self) {
        for (name, value) in &object.ivars {
            if !local_cursor(&entry, value, 0) { continue; }
            let replaced = plan.nodes.iter().any(|node| {
                let Node::Exit(exit) = node else { return false };
                exit.state.object(&block_self).ok().and_then(|o| o.ivars.get(name))
                    .is_some_and(|v| local_cursor(&exit.state, v, entry.next_id))
            });
            if replaced {
                m.state = m.state.write(&block_self, name, Value::Record(UNREADABLE_FIELD.into(), Rc::default()))?;
                return analyze_loop_with_storage(m, array, block, collector, input_type, encoding,
                    valid, result, method, destination, input, carry);
            }
        }
    }
    carry.check_integers(m, &entry, &plan)?;
    carry.project_headers(m, &entry, &plan)?;
    let (hash_effects, array_effects) = crate::effect_properties::callback_writes(&plan.nodes);
    if (in_place.is_some() || filtered_copy || reverse) && array_effects {
        crate::effect_properties::check_array_writes(
            &m.expressions.borrow(), &array, first_expression, &plan.nodes, &m.recursive_methods.borrow().functions,
            m.native_frame.is_some(),
        ).map_err(|reason| format!("shared Array callback may modify its source Array ({reason})"))?;
    }
    if hash_effects {
        // Every trip, including nested iterators and native calls, can only
        // add keys from this summary. Zero trips preserve the entry bounds.
        m.iterator_hash_reads.after_callback_write(&plan, first_expression, &m.recursive_methods.borrow().functions);
    }
    if array_effects {
        let members = crate::arrays::objects::field_versions::Versions::appended_members(m, &plan.nodes);
        // Reordering a collector invalidates element lookups, but not
        // field definitions on references that have already been read.
        if m.array_facts.fields.is_empty() || crate::effect_properties::HeapWrites::stores_fields(
            &plan.nodes, &m.recursive_methods.borrow().functions,
        ) {
            m.forget_array_reads();
        } else {
            m.array_facts.forget_elements();
        }
        m.array_facts.fields.install(&members);
    }
    let impossible_ranges: std::collections::HashSet<_> = plan
        .nodes
        .iter()
        .filter_map(|node| {
            if let Node::Host { call, range, .. } = node {
                if crate::host::request_fits(&m.expressions.borrow(), call) {
                    return Some(*range);
                }
            }
            None
        })
        .collect();
    let mut exits = Vec::new();
    let mut scan = crate::reference_scan::Scan::default();
    let sources = exit_sources(&plan.nodes);
    let original_nodes = plan.nodes.len();
    let mut stores = in_place::Stores::new(first_expression);
    let mut nodes = Vec::with_capacity(original_nodes);
    let mut captured_stops = Vec::new();
    // A filter copies references into a new vector. Its block supplies
    // only the predicate, so all retained rows keep the input layout.
    let mut element = if filtered_copy { input_type } else { Types(0) };
    let mut reference = filtered_copy.then(|| live::root_shape(&m.expressions.borrow(), &array));
    let mut item_encoding = None;
    let mut item_pair: Option<PairShape> = None;
    let mut private_pairs = true;
    let mut private_strings = true;
    let mut backref_changed = false;
    let writes_strings = m.expressions.borrow().mutates_strings()
        && crate::string_replace::nodes_may_write(&plan.nodes);
    let fresh_writes = if writes_strings {
        crate::string_replace::capture_writes(&m.expressions.borrow(), &array, parameter, &plan.nodes)
    } else { None };
    let mut append_seen = false;
    for (index, node) in plan.nodes.into_iter().enumerate() {
        let mut transfer = None;
        let body = match node {
            Node::RegionExit(usize::MAX) => EachNode::Invalid,
            Node::Jump(next) => EachNode::Jump(next),
            Node::Branch { test, yes, no } => EachNode::Branch { test, yes, no },
            Node::ArrayEach { iteration, next, failures } => {
                EachNode::Loop { iteration, next, failures }
            }
            Node::IteratorHash { action, next } => {
                use crate::runtime_hashes::Action;
                if mapping && match action.as_ref() {
                    Action::PushArray { array, .. } => !carry.arrays.contains(array),
                    Action::ClearArray { .. } | Action::ConcatArray { .. } | Action::PopArray { .. } | Action::ShiftArray { .. }
                    | Action::EditArray { .. } => true,
                    Action::NativeCall { receiver: None, args, .. } => args.iter().any(|arg|
                        expr::types(arg).is_some_and(|types| types.contains(Types::ARRAY.union(Types::QUERY_PARAMS)))),
                    _ => false,
                } {
                    return Err("Method map callback may modify its source Array".into());
                }
                append_seen |= crate::effect_properties::writes(&action)
                    == Some(crate::effect_properties::Writes::Hash);
                EachNode::Hash { action, next }
            }
            Node::Host {
                call,
                success,
                error,
                range,
            } => EachNode::Host {
                call,
                success,
                error,
                range,
            },
            Node::Exit(_) if impossible_ranges.contains(&crate::ids::NodeId(index as u32)) => {
                EachNode::Invalid
            }
            Node::Exit(exit) if exit.effects.is_empty() => {
                let mut exit = Rc::unwrap_or_clone(exit);
                let item = if mapping {
                    if let Completion::Return(value) = &exit.completion {
                        Some(value.clone())
                    } else { None }
                } else if let Some(id) = target.filter(|_| !hash) {
                    let item = exit.state.runtime_arrays.insert(id, Value::Nil)
                        .ok_or("iterator collector disappeared")?;
                    (item != Value::Nil).then_some(item)
                } else { None };
                for &id in &forwarded_matches {
                    exit.state = exit.state.write(&Value::Local(id), "backref", crate::loop_backref::unknown())?;
                }
                if let Some(backref) = backref {
                    let old = entry.heap[&backref].ivars.get("backref");
                    let new = exit.state.heap[&backref].ivars.get("backref");
                    // The callback was proved with an opaque incoming $~.
                    // Every read must therefore follow a dominating write.
                    // A changed binding becomes opaque again on exit, whether
                    // it holds nil, a MatchData or a deferred match. Returned
                    // values and all other aliases are still projected below.
                    if old != new && matches!(old, Some(Value::Record(tag, _))
                        if tag.as_ref() == crate::regexp::BACKREF)
                    {
                        let old = old.cloned().unwrap_or(Value::Nil);
                        exit.state = exit.state.write(&Value::Local(backref), "backref", old)?;
                        backref_changed = true;
                    }
                }
                let item_value = item.as_ref().unwrap_or(&Value::Nil);
                if mapping && !block_map {
                    heap_strings::store_with(m, &exit.state, Slot::Array, item_value);
                }
                let saved = plan
                    .iterator_materializations
                    .remove(&index)
                    .unwrap_or_default();
                let public = discard_materializations(&entry, &mut exit.state, &saved)
                    .ok_or("effectful iterator changes a saved object")?;
                let returned_buffer = carry.returned_buffer(m, &exit)?;
                transfer = carry.leave(m, &entry, &mut exit.state, first_expression)?;
                let arena = m.expressions.borrow();
                let exposes_message = match &exit.completion {
                    Completion::Raise(Value::Error { message, identity, .. })
                        if !public.is_empty() && !has_private_native_message(&arena, message, identity) =>
                    {
                        let source = exit_source(&arena, &sources, message);
                        !literal_message_choice(&arena, source, &public)
                            && !excludes_materialized_strings(&arena, source, first_expression, &public)
                    }
                    _ => false,
                };
                if exposes_message
                    || !excludes_materialized_strings(&arena, item_value, first_expression, &public)
                {
                    return Err("effectful iterator exposes a saved String identity".into());
                }
                exit.state.aliases.retain(|key, value| {
                    entry.aliases.contains_key(key)
                        || !(private_string(&arena, key, first_expression, &public, 0)
                            || matches!(value, Value::Symbol(_)) && arena.hash_pair_origin(key, 0) == Some(parameter)
                            // The caller cannot name a private Array allocated by
                            // this iteration. Its users already see the new version.
                            || matches!(key, Value::Dynamic { id, .. } if id.0 as usize >= first_expression
                                && crate::array_edits::local_mapping(&arena, parameter, key, value))
                            || (matches!(key, Value::Dynamic { id, .. }
                                if arena.scopes.get(id) == Some(&parameter))
                                && crate::string_mutability::freeze_snapshot(&arena, key, value)))
                });
                if hash || hash_effects || array_effects {
                    if matches!(&exit.completion, Completion::Raise(Value::Error { message, .. })
                        if exit.state.escaped_bytes.contains(message.as_ref())
                            && !entry.escaped_bytes.contains(message.as_ref()))
                    {
                        return Err(
                            "iterator exception message shares a stored collection value".into(),
                        );
                    }
                    exit.state.escaped_bytes.retain(|value| {
                        entry.escaped_bytes.contains(value)
                            || !(private_string(&arena, value, first_expression, &public, 0)
                                || arena.shared_string(value, 64))
                    });
                }
                let frozen_break = matches!(&exit.completion,
                    Completion::Control(Value::Transfer { kind, value, .. })
                        if kind.as_ref() == "break"
                            && crate::return_region::frozen_result(&arena, value, &exit.state));
                let identity_result = match &exit.completion {
                    Completion::Raise(Value::Error { message, .. }) if block_map => message.as_ref(),
                    _ => item_value,
                };
                // Only the callback can name these reads. Returned pointers
                // retain their provenance in the expression arena.
                if block_map || method == "Array#each" || string_parts {
                    exit.state.escaped_bytes.retain(|value| entry.escaped_bytes.contains(value)
                        || !matches!(value, Value::Dynamic { id, types } if *id == parameter && *types == Types::BYTES)
                            && !matches!(value, Value::Dynamic { id, .. }
                                if arena.scopes.get(id) == Some(&parameter)
                                && (matches!(arena.nodes[id.0 as usize], Expr::HashLookup { .. } | Expr::HashReadSlot { .. })
                                    || input_type == Types::ARRAY && matches!(arena.nodes[id.0 as usize],
                                        Expr::HandlerValue { shared_heap_read: true, .. }))));
                }
                drop(arena);
                crate::capture::discard_restored(&m.world, &entry, &mut exit.state)?;
                let cursor = if let Some(position) = &input_position {
                    let object = exit.state.object(&result)?;
                    if object.site.get("bounded_input_cursor") != Some(&Value::Bool(true)) {
                        return Err("Rack input callback cursor is outside its proven bounds".into());
                    }
                    let next = object.ivars.get("@position").ok_or("Rack input callback cursor")?;
                    if next != position {
                        let next = next.clone();
                        exit.state = crate::rack_input::set_position(&exit.state, &result, position.clone())?;
                        Some(next)
                    } else {
                        None
                    }
                } else {
                    None
                };
                if let Ok(before) = entry.object(&block_self) {
                    for (name, value) in &before.ivars {
                        if matches!(value, Value::Record(kind, _) if kind.as_ref() == UNREADABLE_FIELD)
                            && exit.state.object(&block_self)?.ivars.get(name)
                                .is_some_and(|v| local_cursor(&exit.state, v, entry.next_id))
                        {
                            exit.state = exit.state.write(&block_self, name, value.clone())?;
                        }
                    }
                }
                // A callback-local name that has been replaced by a row
                // reference must not keep its old heap graph alive. The
                // projection still follows every independent caller root.
                exit.state.aliases.retain(|key, value| !matches!(key, Value::Local(id)
                    if *id >= entry.next_id && crate::runtime_hashes::snapshot::promoted_row(value)));
                let mut projected = project_caller(&entry, &exit.state, &mut scan);
                discard_terminal_scratch(m, &exit.completion, &entry, &mut projected)?;
                if projected.heap != entry.heap {
                    discard_scratch(m, block, &entry, &mut projected)?;
                }
                // Keep the full exit for error arguments and returned references.
                // Only compare what the caller can still observe.
                crate::symbolic::join::project_callback_freezes(
                    &entry, &mut projected, &m.expressions.borrow(), Some(parameter), identity_result,
                );
                let delta = crate::symbolic::join::Transition::new(&entry, &projected);
                if !delta.unchanged() {
                    // A missing field and an existing field containing nil
                    // have different zero-iteration behavior.
                    let local = entry.heap.iter().filter(|(_, obj)| obj.kind == "Instance")
                        .filter_map(|(id, before)| {
                            let after = projected.heap.get(id)?;
                            let field = after.ivars.keys().find(|key| !before.ivars.contains_key(*key))?;
                            Some((before.class.as_str(), field))
                        });
                    let saved = projected.world_ivars.iter().filter_map(|(owner, fields)| {
                        let Value::Saved(id) = owner else { return None };
                        let object = m.world.objects.get(id)?;
                        if object["kind"] != "Instance" { return None; }
                        let field = fields.keys().find(|key| object["ivars"].get(key.as_str()).is_none()
                            && !entry.world_ivars.get(owner).is_some_and(|old| old.contains_key(*key)))?;
                        Some((object["class"].as_str()?, field))
                    });
                    if let Some((class, field)) = local.chain(saved).min() {
                        return Err(format!(
                            "effectful iterator changes unrepresented caller state: {method} introduces {field} on {class} (absent on zero iterations)"
                        ).into());
                    }
                    let changed = delta.differences();
                    let detail = delta.mutations().map(|(_, before, after)| {
                        let field = before.ivars.iter().find(|(k, v)| after.ivars.get(*k) != Some(*v))
                            .map(|(name, _)| name.clone()).or_else(||
                                before.data.iter().zip(&after.data).position(|(a, b)| a != b)
                                    .map(|i| format!("slot {i}"))).unwrap_or_else(|| "contents".into());
                        if before.pairs != after.pairs {
                            let changed = before.pairs.iter().zip(&after.pairs)
                                .filter(|(a, b)| a != b).count();
                            format!(" ({} entries {} -> {}, {changed} changed)", before.class,
                                before.pairs.len(), after.pairs.len())
                        } else {
                            format!(" ({} {field})", before.class)
                        }
                    }).min().unwrap_or_default();
                    return Err(format!(
                        "effectful iterator changes unrepresented caller state: {}{detail}",
                        changed.join(", ")
                    )
                    .into());
                }
                let append = if let Some(item) = item {
                    let types = crate::runtime_hashes::type_with_symbol(&item).ok_or("effectful iterator item has no native representation")?;
                    let arena = m.expressions.borrow();
                    let encoding = arena.encoding(&item);
                    let pair = arena.pair(&item);
                    if types.contains(Types::BYTES) {
                        private_strings &= private_string(&arena, &item, first_expression, &public, 0)
                            && !crate::return_region::frozen_result(&arena, &item, &exit.state);
                    }
                    private_pairs &= matches!(&item, Value::Dynamic { id, .. }
                        if matches!(&arena.nodes[id.0 as usize], Expr::ArrayLiteral { items }
                            if items.len() == 2 && items.iter().all(|item|
                                private_string(&arena, item, first_expression, &public, 0))));
                    item_pair = if append_seen {
                        item_pair.zip(pair).map(|(left, right)| {
                            std::array::from_fn(|i| {
                                expr::join_element_types(left[i], right[i])
                            })
                        })
                    } else {
                        pair
                    };
                    if !element.contains(Types::BYTES) {
                        item_encoding = encoding;
                    } else if types.contains(Types::BYTES) && item_encoding != encoding {
                        item_encoding = None;
                    }
                    element = element.union(types);
                    if element.contains(Types::INSTANCE) {
                        let shape = live::shape(&arena, &item).ok_or("iterator item lost its instance layout")?;
                        if !mapping || element != Types::INSTANCE || reference.is_some_and(|prior| prior != shape) {
                            return Err("iterator items require a common instance layout".into());
                        }
                        reference = Some(shape);
                    }
                    append_seen = true;
                    Some(item)
                } else {
                    None
                };
                let completion = match exit.completion {
                    Completion::Raise(error) => Completion::Raise(crate::recursive_methods::export_error(m, &error)?),
                    other => other,
                };
                match (completion, returned_buffer) {
                    (Completion::Return(value), _) if retained.is_some() => {
                        let (keep, item) = retained.as_ref().unwrap();
                        let advance = |truth| EachNode::Advance {
                            append: (*keep == truth).then(|| item.clone()), cursor: None,
                        };
                        if let Some(truth) = value.truth_known() {
                            advance(truth)
                        } else {
                            let first = (original_nodes + captured_stops.len()) as u32;
                            captured_stops.extend([advance(true), advance(false)]);
                            EachNode::Branch { test: value, yes: crate::ids::NodeId(first), no: crate::ids::NodeId(first + 1) }
                        }
                    }
                    (Completion::Return(value), _) if map_in_place => {
                        // A literal returned from the block allocates on every trip.
                        let outer = m.expressions.borrow_mut().scope.replace(parameter);
                        let value = stores.commit(m, &entry, &exit.state, &array, input_type, value, &mut transfer);
                        m.expressions.borrow_mut().scope = outer;
                        EachNode::Advance { append: Some(value?), cursor }
                    }
                    (Completion::Return(_), _) => EachNode::Advance { append, cursor },
                    (Completion::Raise(Value::Error {
                        class,
                        message,
                        identity,
                        backtrace,
                        cause,
                        cause_explicit,
                    }), _) if append.is_none() => {
                        let mut exports = Vec::new();
                        let cause = Box::new(crate::source_while::export_cause(m, &entry, &exit.state, &cause, &mut exports)?);
                        let identity = match identity.as_ref() {
                            Value::Nil => identity,
                            Value::Record(tag, _) if matches!(tag.as_ref(), "host-error" | "native-error") => identity,
                            Value::Local(id) if !entry.heap.contains_key(id) => {
                                let object = exit.state.object(&identity)?;
                                if object.kind != "ExceptionIdentity" || object.class != class.as_ref()
                                    || !object.data.is_empty() {
                                    return Err("iterator exception identity is not represented".into());
                                }
                                let fields = iterator_exception_fields(m, &entry, &exit.state, object, &mut exports)?;
                                let exported_fields = !fields.is_empty();
                                let (value, state) = m.state.allocate(
                                    &class,
                                    "ExceptionIdentity",
                                    fields,
                                    Vec::new(),
                                );
                                m.state = state;
                                if exported_fields {
                                    m.state = m.state.update(&value, |object| {
                                        object.site.insert(crate::exceptions::ITERATOR_FIELDS.into(), Value::Bool(true));
                                    })?;
                                }
                                if exit.state.frozen.contains(id) {
                                    m.state.frozen.insert(value.local()?);
                                }
                                Box::new(value)
                            }
                            _ => {
                                return Err("iterator exception identity is not represented".into())
                            }
                        };
                        let dynamic_trace = (expr::types(&backtrace) == Some(Types::ARRAY)).then(|| backtrace.as_ref().clone());
                        let mut frames = if dynamic_trace.is_some() { Vec::new() } else { exit.state.object(&backtrace)?.data
                            .iter()
                            .map(|frame| {
                                let arena = m.expressions.borrow();
                                let bytes = arena.literal_bytes(exit_source(&arena, &sources, frame))
                                    .ok_or("iterator backtrace must be static")?;
                                String::from_utf8(bytes)
                                    .map_err(|_| "iterator backtrace must be UTF-8")
                            })
                            .collect::<Result<Vec<_>, _>>()? };
                        // Hash#each is an intrinsic. Its Ruby wrapper remains on
                        // the caller stack when reached through each_pair.
                        if !hash_input && !mapping && !forwarded_input_block && !shared_array_input {
                            let rid = m.world.snapshot["core_methods"][method]
                                .as_u64().or_else(|| m.world.snapshot["methods"][method].as_u64())
                                .ok_or("canonical iterator method missing")?;
                            let mut sites = m.records[&rid]
                                .instructions
                                .iter()
                                .filter(|ins| ins.op == Opcode::BlockCall);
                            // The line iterator has several yield sites
                            // (and lines forwards through a nested block).
                            // Its native loop represents one method call.
                            let pc = if matches!(method, "String#lines" | "String#each_line") {
                                0
                            } else {
                                sites.next().filter(|_| sites.next().is_none())
                                    .ok_or("iterator yield site")?.pc
                            };
                            frames.push(crate::backtrace_values::frame_text(
                                m, rid, pc, Some(method),
                            )?);
                        }
                        frames.extend(crate::backtrace_values::frames(m)?);
                        let backtrace = if let Some(trace) = dynamic_trace {
                            let mut arena = m.expressions.borrow_mut();
                            // Read the dynamic prefix while the callback's
                            // arguments are still in scope. The outer rescue
                            // reads the exported pointer before adding its frames.
                            let event = arena.nodes.len() as u32;
                            let saved = arena.fresh(Expr::HandlerValue {
                                event, field: 0, non_ascii: None, joined_string: false, shared_heap_read: false,
                                encoding: None, modes: None, element: Some((Types::BYTES, None)),
                            }, Types::ARRAY);
                            exports.push(Action::HandlerValues {
                                event, values: vec![trace],
                            });
                            let suffix = arena.fresh(Expr::BacktracePrefix {
                                sites: None,
                                items: frames.into_iter().map(|s| Value::text(&s)).collect(),
                                tail: Value::Nil,
                            }, Types::ARRAY);
                            arena.fresh(Expr::BacktraceConcat { left: saved, right: suffix }, Types::ARRAY)
                        } else if m.iterator_local_start.is_some() {
                            // The enclosing iterator will append its own call
                            // sites. Retain the prefix without exposing mutable
                            // Ruby frame strings in the intervening callback.
                            crate::backtrace_values::prepend(m, frames, None)
                        } else if let Some(frame) = m.native_frame.as_ref().filter(|frame| frame.environment) {
                            let caller = frame.trace.clone();
                            crate::backtrace_values::prepend(m, frames, Some(caller))
                        } else { crate::backtrace_values::allocate(m, frames)? };
                        let fresh_message = {
                            let arena = m.expressions.borrow();
                            let source = exit_source(&arena, &sources, &message);
                            (literal_message_choice(&arena, source, &public)
                                || private_string(&arena, source, first_expression, &public, 0))
                                && !crate::return_region::frozen_result(
                                    &arena,
                                    &message,
                                    &exit.state,
                                )
                        };
                        let (saved, runtime) = match *message {
                            text @ Value::Dynamic { id, .. } if matches!(m.expressions.borrow().nodes[id.0 as usize], Expr::NativeValue { field: 2, .. }) => (text, None),
                            text @ (Value::Nil | Value::Bytes(_)) => (text, None),
                            text if fresh_message => {
                                let mut arena = m.expressions.borrow_mut();
                                let encoding = arena.encoding(&text);
                                let saved = arena.fresh(
                                    Expr::EachValue {
                                        event: parameter,
                                        encoding,
                                        shared: false,
                                        pair: None,
                                    },
                                    Types::BYTES,
                                );
                                (saved, Some(text))
                            }
                            _ => return Err("iterator exception message is not represented".into()),
                        };
                        let index = exits.len();
                        exits.push(EachExit::Raise(Value::Error {
                            class,
                            message: Box::new(saved),
                            identity,
                            backtrace: Box::new(backtrace),
                            cause,
                            cause_explicit,
                        }, vec![]));
                        let mut stop = EachNode::Stop { index, value: runtime, append: None, cursor };
                        for action in exports.into_iter().rev() {
                            let next = crate::ids::NodeId((original_nodes + captured_stops.len()) as u32);
                            captured_stops.push(stop);
                            stop = EachNode::Hash { action: action.into(), next };
                        }
                        stop
                    }
                    (Completion::Control(Value::Transfer { kind, target, .. }), Some(buffer))
                        if kind.as_ref() == "nonlocal_return" && return_home.as_ref() == Some(target.as_ref()) =>
                    {
                        let index = exits.len();
                        exits.push(EachExit::Return { home: *target, value: buffer, writes: vec![] });
                        EachNode::Stop { index, value: None, append, cursor }
                    }
                    (Completion::Control(Value::Transfer { kind, target, value }), None)
                        if kind.as_ref() == "nonlocal_return" && return_home.as_ref() == Some(target.as_ref()) =>
                    {
                        // The element was supplied by the caller before this callback
                        // materialized any saved strings. Keep its shared identity.
                        let input_string = matches!(value.as_ref(), Value::Dynamic { id, types }
                            if *id == parameter && *types == Types::BYTES && !public.contains(value.as_ref()));
                        if !input_string
                            && !excludes_materialized_strings(&m.expressions.borrow(), &value, first_expression, &public)
                        {
                            return Err("iterator return exposes a saved String identity".into());
                        }
                        let mut arena = m.expressions.borrow_mut();
                        let pair = arena.pair(&value);
                        let types = expr::types(&value).filter(|types|
                            types.subset(Types::OPTIONAL_BYTES.union(Types::INT).union(Types::BOOL))
                                || *types == Types::ARRAY && pair.is_some()
                                || live::shape(&arena, &value).is_some()
                        ).ok_or("iterator nonlocal return needs a represented value")?;
                        let encoding = arena.encoding(&value);
                        let saved = arena.fresh(Expr::EachValue {
                            event: parameter, encoding, shared: true, pair,
                        }, types);
                        if let Some(shape) = live::shape(&arena, &value) {
                            live::bind(&mut arena, &saved, shape);
                        }
                        heap_strings::copy_slot(&mut arena, &value, &saved);
                        let index = exits.len();
                        exits.push(EachExit::Return { home: *target, value: saved, writes: vec![] });
                        EachNode::Stop { index, value: Some(*value), append, cursor }
                    }
                    (Completion::Control(Value::Transfer { kind, target, value }), buffer)
                        if kind.as_ref() == "break" && target.as_ref() == block
                            && (string_parts || hash_input || shared_array_input || input_lines
                                || m.stack.last().is_some_and(|caller|
                                    crate::proc_support::break_target(&caller.frame, block, &target))) =>
                    {
                        let (saved, runtime) = match (buffer, *value) {
                            (Some(buffer), _) => (buffer, None),
                            (_, value @ (Value::Nil | Value::Bool(_) | Value::Integer(_) | Value::Bytes(_))) =>
                                (value, None),
                            (_, value @ Value::Dynamic { id, .. }) if (id.0 as usize) < first_expression =>
                                (value, None),
                            (_, value) if excludes_materialized_strings(
                                &m.expressions.borrow(), &value, first_expression, &public
                            ) => {
                                let mut arena = m.expressions.borrow_mut();
                                let types = expr::types(&value).filter(|t| t.subset(
                                    Types::OPTIONAL_BYTES.union(Types::INT).union(Types::BOOL)
                                ) || live::shape(&arena, &value).is_some()).ok_or("iterator break result is not represented")?;
                                let encoding = arena.encoding(&value);
                                let saved = arena.fresh(Expr::EachValue {
                                    event: parameter, encoding, shared: true, pair: None,
                                }, types);
                                if let Some(shape) = live::shape(&arena, &value) {
                                    live::bind(&mut arena, &saved, shape);
                                }
                                (saved, Some(value))
                            }
                            _ => return Err("iterator break result is not represented".into()),
                        };
                        let index = exits.len();
                        if frozen_break {
                            m.state.frozen_bytes.insert(saved.clone());
                        }
                        exits.push(EachExit::Break(saved));
                        EachNode::Stop { index, value: runtime, append, cursor }
                    }
                    _ => {
                        return Err(
                            "effectful iterator has a transfer or a raise after append".into()
                        )
                    }
                }
            }
            _ => return Err("effectful iterator has an unsupported effect".into()),
        };
        if let Some(action) = transfer {
            let next = crate::ids::NodeId((original_nodes + captured_stops.len()) as u32);
            captured_stops.push(body);
            nodes.push(EachNode::Hash { action: action.into(), next });
        } else {
            nodes.push(body);
        }
    }
    nodes.extend(captured_stops);
    if target.is_some() && !hash && !append_seen && !string_parts {
        return Err("effectful iterator collector never appends".into());
    }
    if let Some(backref) = backref.filter(|_| backref_changed) {
        // A zero-trip loop can retain the old value. Both possibilities must
        // block subsequent reads until a dominating write replaces the slot.
        m.state = m.state.write(
            &Value::Local(backref),
            "backref",
            Value::Record(crate::regexp::BACKREF.into(), Default::default()),
        )?;
    }
    if let (Some(target), Some(output)) = (target, hash_value) {
        let output = match &initializer {
            Some(HashInitializer::Existing(value)) => value.clone(),
            _ => output,
        };
        if matches!(&initializer, Some(HashInitializer::New(pairs) | HashInitializer::NewParams(pairs)
            | HashInitializer::NewIndifferent(pairs)) if pairs.is_empty())
        {
            let mut arena = m.expressions.borrow_mut();
            if arena.heap_regions(&output).is_some_and(|r| r.keyed_domain(Types::SYMBOL).is_some()) {
                if let Some(key) = only_symbol(&arena, &nodes) {
                    m.iterator_hash_reads.observe(output.clone(), crate::hash_read_facts::Key::OnlySymbol, false, key);
                }
            }
            if let Some(regions) = scalar_array_collector(&arena, &output, &nodes).filter(|_| exits.is_empty() && arena.heap_regions(&output).is_none()) {
                arena.set_heap_regions(&output, regions);
            }
        }
        m.state.runtime_hashes.insert(target, output);
    }
    if writes_strings {
        crate::string_replace::invalidate_except_fresh(m, fresh_writes);
    }
    if in_place.is_some() {
        m.array_facts.write(&m.expressions.borrow(), &array);
    }
    let mut root = plan.root.ok_or("iterator root")?;
    if let Some(action) = snapshot {
        nodes.push(EachNode::Hash { action: action.into(), next: root });
        root = crate::ids::NodeId((nodes.len() - 1) as u32);
    }
    if let Some((yielded, reads)) = pair_binding {
        if let Some(target) = target.filter(|_| !hash && !writes_strings && exits.is_empty()) {
            if collects_pairs(&m.expressions.borrow(), &nodes, root, &yielded) {
                m.state.runtime_arrays.insert(target, array);
                return Ok(Step::Continue);
            }
        }
        nodes.push(EachNode::Hash { action: Rc::new(reads), next: root });
        root = crate::ids::NodeId((nodes.len() - 1) as u32);
    }
    let mut result = result;
    // A mapped array that can be stored into an outer cell needs one
    // stable header, even when it is produced by an inline Ruby block.
    let share_map = block_map && element.subset(Types(15).union(Types::SYMBOL))
        && m.native_frame.as_ref().is_some_and(|frame|
            m.recursive_methods.borrow().functions[frame.function].stores_captured_arrays());
    let shared_output = filtered_copy || mapping && (!block_map || share_map);
    if mapping || filtered_copy || (target.is_some() && append_seen && !hash) {
        let mut arena = m.expressions.borrow_mut();
        let output = arena.fresh(
            Expr::EachArray {
                event: parameter,
                shared: shared_output,
                element,
                encoding: item_encoding,
                pair: item_pair,
                private_pairs,
                private_strings,
            },
            Types::ARRAY,
        );
        if share_map {
            arena.set_heap_regions(&output, crate::heap_regions::Regions::writable_array(element));
        }
        if let Some([(first, _), (second, _)]) = item_pair {
            let fields = first.union(second);
            if element == Types::ARRAY && !fields.contains(crate::heap_regions::COLLECTIONS) {
                arena.set_heap_regions(&output, crate::heap_regions::Regions::collected_pairs(fields));
            }
        }
        drop(arena);
        if let Some(shape) = reference {
            if filtered_copy {
                // The filter owns its header from the first push. The
                // element layout, and only that layout, is shared with
                // the source. A later field store uses the same address.
                let mut arena = m.expressions.borrow_mut();
                live::bind(&mut arena, &output, shape);
                arena.set_heap_regions(&output, crate::heap_regions::Regions::writable_array(element));
                result = output;
            } else {
                result = live::collection(m, output, shape)?;
            }
        } else if mapping {
            result = output;
        } else if let Some(target) = target {
            m.state.runtime_arrays.insert(target, output);
        }
    }
    Ok(Step::ArrayEach(Box::new(EachStep {
        versions: stores.finish(m, &result, &array, input_type, !exits.is_empty(), &nodes)?,
        before: carry.before,
        iteration: ArrayEach {
            array,
            hash_input,
            shared_array_input,
            reverse,
            in_place,
            indexed,
            input_start: None,
            hash: initializer,
            collect: mapping || filtered_copy || hash || (target.is_some() && append_seen),
            shared_output,
            parameter,
            root,
            nodes,
        },
        exits,
        receiver: result,
        destination,
        after: None,
    })))
}

/// An inline block can use a captured local as scratch space. The incoming
/// value must be dead at both the block entry and the caller continuation,
/// including rescue/ensure edges. Never discard writes to shared cells.
fn discard_scratch(m: &Machine, block: &Value, entry: &State, projected: &mut State) -> R<()> {
    // Only follow the original literal through the canonical forwarding
    // body. A user-defined iterator may save its block for later.
    let mut literal = block;
    for caller in m.stack.iter().rev() {
        let Value::Block { rid, frame: home, .. } = literal else { break };
        if caller.frame != Value::Local(*home) { break; }
        if caller.entry.as_deref() == Some("Enumerable#each_with_object")
            && m.world.snapshot["core_methods"]["Enumerable#each_with_object"].as_u64() == Some(caller.record.id)
        {
            literal = &caller.block;
            continue;
        }
        if caller.record.children.as_slice() != [*rid] { break; }
        let frame = &caller.frame;
        let Value::Local(id) = frame else { continue };
        let Some(before) = entry.heap.get(id) else { continue };
        let Some(after) = projected.heap.get(id) else { continue };
        if before == after || before.kind != "Frame" || !caller.flow.valid || !caller.flow.context_known {
            continue;
        }
        let Some(body) = m.records.get(rid) else { continue };
        if !body.children.is_empty() || caller.pc == 0
            || caller.record.instructions[caller.pc - 1].op != Opcode::Block
            || !matches!(caller.record.instructions[caller.pc].op, Opcode::SendBlock | Opcode::SendSelfBlock)
        {
            continue;
        }
        let flow = crate::flow::Flow::decode(body);
        if !flow.valid || !flow.context_known { continue; }
        let changed: Vec<_> = before.data.iter().zip(&after.data).enumerate()
            .filter_map(|(slot, (a, b))| (a != b).then_some(slot)).collect();
        'slot: for slot in changed {
            if slot == 0 || slot >= caller.record.nlocals || entry.capture_slots.contains_key(&(*id, slot)) {
                continue;
            }
            // The only closure accessing the slot is the inline block.
            let mut pending = vec![0];
            let mut visited = std::collections::HashSet::new();
            while let Some(pc) = pending.pop() {
                if !visited.insert(pc) { continue; }
                let row = &body.instructions[pc];
                if matches!(row.op, Opcode::ArgumentArray | Opcode::BlockPush | Opcode::Unknown(_)) {
                    continue 'slot;
                }
                if matches!(row.args.as_ref(), [_, n, 0] if *n == slot as i64) {
                    if row.op == Opcode::GetUpvar { continue 'slot; }
                    if row.op == Opcode::SetUpvar { continue; }
                }
                pending.extend(flow.unwind[pc].iter().chain(&flow.exceptional[pc]).copied());
            }
            visited.clear();
            pending.extend(caller.flow.unwind[caller.pc].iter().chain(&caller.flow.exceptional[caller.pc]).copied());
            while let Some(pc) = pending.pop() {
                if !visited.insert(pc) { continue; }
                let row = &caller.record.instructions[pc];
                if crate::frame_liveness::operands(row, caller.record.nregs).0.bit(slot as u64) {
                    continue 'slot;
                }
                pending.extend(caller.flow.unwind[pc].iter().chain(&caller.flow.exceptional[pc]).copied());
            }
            projected.write_frame_slot(frame, slot, before.data[slot].clone())?;
        }
        break;
    }
    Ok(())
}

pub(crate) fn before_host(m: &Machine) -> R<()> {
    if m.iterator_append_target
        .and_then(|id| m.state.runtime_arrays.get(&id))
        .is_some_and(|value| *value != Value::Nil)
    {
        return Err("iterator append before Host effect needs ordered write lowering".into());
    }
    Ok(())
}

pub(crate) fn result(m: &mut Machine, receiver: Value, destination: usize) -> R<()> {
    returning(m, receiver, destination)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{ids::NodeId, runtime_hashes::Allocation};

    #[test]
    fn a_diagnostic_can_test_a_saved_string_but_must_not_return_it() {
        let mut arena = expr::Expressions::default();
        let saved = arena.fresh_copy(Value::text("a"));
        let test = arena.fresh(Expr::EncodingIs {
            value: saved.clone(), encoding: Encoding::Ascii,
        }, Types::BOOL);
        let public = std::slice::from_ref(&saved);
        let choice = arena.select(test.clone(), Value::text("a"), Value::text("b")).unwrap();
        assert!(literal_message_choice(&arena, &choice, public));
        assert!(!literal_message_choice(&arena, &choice, std::slice::from_ref(&choice)));
        for (yes, no) in [(saved.clone(), Value::text("b")), (Value::text("a"), saved.clone())] {
            let alias = arena.select(test.clone(), yes, no).unwrap();
            assert!(!literal_message_choice(&arena, &alias, public));
            assert!(!excludes_materialized_strings(&arena, &alias, 0, public));
        }
    }

    #[test]
    fn collector_requires_fresh_arrays_and_checks_every_write() {
        let mut arena = expr::Expressions::default();
        let hash = arena.fresh(Expr::EachHash { event: crate::ids::ExprId(0), values: None, fresh: false }, Types::HASH);
        let array = arena.fresh(Expr::CollectionSlot { event: 1, values: None }, Types::ARRAY);
        let pair = arena.fresh(Expr::ArrayLiteral {
            items: vec![Value::text("key"), array.clone()],
        }, Types::ARRAY);
        let node = |action: Action| EachNode::Hash { action: action.into(), next: NodeId(0) };
        let store = |allocations| node(Action::Write {
            hash: hash.clone(), pair: pair.clone(), current_key: None, allocations,
        });
        let fresh = |item| store(vec![Allocation::Array {
            event: 1, items: vec![item, Value::Nil], frozen: false,
        }]);
        let proof = |nodes: &[EachNode]| scalar_array_collector(&arena, &hash, nodes);
        let valid = fresh(Value::text("field"));
        let shape = proof(std::slice::from_ref(&valid)).unwrap();
        assert_eq!(shape.tail().whole.values(Types::ARRAY), Some(Types::OPTIONAL_BYTES));
        assert!(proof(&[store(vec![])]).is_none());
        assert!(proof(&[valid.clone(), fresh(hash.clone())]).is_none());
        assert!(proof(&[valid, node(Action::PushArray {
            array, items: vec![hash.clone()], allocations: vec![],
        })]).is_none());
    }
}
