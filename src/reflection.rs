//! Native presence declarations are pinned source metadata, never observed call results.
use crate::world::World;
use serde_json::Value;
use std::sync::OnceLock;
static CATALOG: OnceLock<Value> = OnceLock::new();
static COLLECTION: OnceLock<Value> = OnceLock::new();
pub(crate) fn core_instance_body(m: &mut crate::machine::Machine, owner: &str, name: &str, implicit: bool)
    -> Result<Option<(u64, String)>, crate::builtins::Failure>
{
    let catalog = CATALOG.get_or_init(|| serde_json::from_str(include_str!("contracts/native_methods.json")).unwrap());
    for class in m.world.ancestor_chain(owner)?.iter() {
        let key = format!("{class}#{name}");
        let supported = match class.as_str() {
            "Comparable" => matches!(name, "<" | "<=" | "==" | ">" | ">=" | "between?" | "clamp"),
            "Set" => matches!(name, "==" | "eql?" | "size" | "length" | "to_a" | "empty?"
                | "include?" | "member?" | "===" | "add" | "<<" | "add?" | "delete" | "delete?"
                | "clear" | "merge" | "replace" | "subtract" | "union" | "|" | "+" | "difference"
                | "-" | "intersection" | "&" | "^" | "each" | "superset?" | "proper_superset?"
                | "subset?" | "proper_subset?" | ">=" | ">" | "<=" | "<" | "<=>" | "intersect?"
                | "disjoint?" | "delete_if" | "keep_if" | "collect!" | "map!" | "reject!" | "select!"
                | "filter!" | "classify" | "divide" | "include_all?" | "include_any?" | "add_all" | "delete_all"
                | "sort" | "join" | "reset" | "flatten" | "flatten!" | "__set_flatten_into"
                | "inspect" | "to_s" | "hash" | "__set_check" | "__set_modify"),
            "Hash" => crate::iteration::hash_method(name),
            "Enumerable" => crate::iteration::enumerable(name),
            "Enumerator" => matches!(name, "with_index" | "with_object" | "each_with_index" | "each_with_object" | "inspect" | "size"),
            "Enumerator::Generator" => name == "each",
            "Enumerator::Yielder" => matches!(name, "yield" | "<<"),
            "Numeric" => matches!(name, "nonzero?" | "step" | "ceildiv" | "div"),
            "Integer" => matches!(name, "even?" | "odd?" | "gcd" | "lcm" | "gcdlcm" | "digits" | "pow"),
            "SingletonClass:Integer" => name == "sqrt",
            "Symbol" => matches!(name, "empty?" | "upcase" | "downcase" | "capitalize" | "casecmp" | "casecmp?"),
            "NilClass" => matches!(name, "to_a" | "to_h" | "to_f"),
            "Kernel" => matches!(name, "tap" | "then" | "!~" | "`"),
            _ => false,
        };
        if supported {
            if let Some(rid) = m.world.snapshot["core_methods"][&key].as_u64() {
                crate::dynamic::verify(m, owner, name, implicit)?;
                if matches!(name, "__set_check" | "__set_modify") && !m.stack.last().is_some_and(|frame|
                    frame.entry.as_deref().is_some_and(|entry| entry.starts_with("Set#") &&
                        m.world.snapshot["core_methods"][entry].as_u64() == Some(frame.record.id))) {
                    return Err("Set parity helper needs its owning core method".into());
                }
                let rid = crate::iteration::selected_body(m, owner, &key, rid)?;
                return Ok(Some((rid, key)));
            }
        }
        let defines = |row: &Value| row.as_array().is_some_and(|names| names.iter().any(|n| n == name));
        if m.world.snapshot["core_methods"].get(&key).is_some() || defines(&catalog[class])
            || defines(&m.world.classes[class]["native_methods"]) {
            break;
        }
    }
    Ok(None)
}

/// Continue through the legacy Ruby implementation when a specialized
/// native path cannot handle the encoding, arguments, or block.
pub(crate) fn core_extension_body(
    m: &mut crate::machine::Machine, owner: &str, name: &str, implicit: bool,
) -> Result<Option<(u64, String)>, crate::builtins::Failure> {
    if owner == "SingletonClass:File" && matches!(name, "join" | "__join_paths" | "__join_path_end") {
        let entry = format!("{owner}#{name}");
        let Some(rid) = m.world.snapshot["core_methods"][&entry].as_u64() else {
            return Ok(None);
        };
        if let Some(contracts) = &mut m.contracts {
            contracts.source_variant(&m.world, rid, &entry)?;
        }
        return Ok(Some((rid, entry)));
    }
    let supported = match owner {
        _ if matches!(name, "__sprintf" | "sprintf" | "format" | "__vm_format_field") => true,
        "String" => matches!(name, "scan" | "gsub" | "__string_sub"
            | "partition" | "rpartition" | "hex" | "oct"
            | "lines" | "each_line" | "clear" | "slice!" | "scrub" | "succ" | "succ!" | "next" | "next!"
            | "insert" | "prepend" | "ljust" | "rjust" | "center" | "upto"
            | "+@" | "-@" | "%" | "__string_pad" | "__string_succ_chr"
            | "concat" | "<<" | "start_with?" | "end_with?"),
        _ => false,
    };
    if !supported { return Ok(None); }
    for ancestor in m.world.ancestors(owner)? {
        if !matches!(ancestor.as_str(), "String" | "Kernel" | "Object") { continue; }
        let entry = format!("{ancestor}#{name}");
        if let Some(rid) = m.world.snapshot["core_methods"][&entry].as_u64() {
            crate::dynamic::verify(m, owner, name, implicit)?;
            return Ok(Some((rid, entry)));
        }
    }
    Ok(None)
}

pub(crate) fn presence(world: &World, owner: &str, name: &str) -> Result<(bool, String), String> {
    world.method_presence(owner, name)
}

pub(crate) fn presence_in(world: &World, chain: &[String], name: &str) -> Result<(bool, String), String> {
    let catalog = CATALOG.get_or_init(|| {
        serde_json::from_str(include_str!("contracts/native_methods.json")).unwrap()
    });
    let collection = COLLECTION.get_or_init(|| {
        serde_json::from_str(include_str!("contracts/collection_native_api.json")).unwrap()
    });
    let mut visibility = None;
    let member = |v: &Value| v.as_array().is_some_and(|v| v.iter().any(|x| x == name));
    for ancestor in chain {
        let c = &world.classes[ancestor];
        let key = format!("{ancestor}#{name}");
        if visibility.is_none() {
            visibility = world.snapshot["method_visibility"][&key]
                .as_str()
                .map(str::to_owned)
        }
        if member(&c["undefined_methods"]) {
            return Ok((false, visibility.unwrap_or("public".into())));
        }
        if member(&c["removed_native_methods"]) {
            continue;
        }
        if ["methods", "method_native_aliases", "core_methods"]
            .iter()
            .any(|k| world.snapshot[k].get(&key).is_some())
            || member(&catalog[ancestor])
            // A core image rooted at Object has no separate BasicObject
            // table for these operators. Respect explicit removals above.
            || (ancestor == "Object" && c["super"].is_null()
                && matches!(name, "!" | "!=") && member(&catalog["BasicObject"]))
            || member(&c["native_methods"])
            || ancestor == "StringScanner" && crate::string_scanner::native_method(c, name)
        {
            return Ok((true, visibility.unwrap_or("public".into())));
        }
        if let Some(flag) = crate::class_copy::native_origin(world, ancestor)
            .and_then(|origin| crate::class_copy::native_visibility(origin, name))
        {
            return Ok((true, visibility.unwrap_or_else(|| flag.to_owned())));
        }
    }
    if chain.iter().any(|c| {
        matches!(c.as_str(), "Array" | "Hash")
            && (name.starts_with("__") || member(&collection["possible_instance_methods"][c]))
    }) {
        let owner = chain.first().map_or("Object", String::as_str);
        return Err(format!(
            "collection method presence not established: {owner}#{name}"
        ));
    }
    Ok((false, visibility.unwrap_or("public".into())))
}

use crate::{
    builtins::Failure,
    expr::{PureOp, Types},
    machine::{Call, Machine, Step},
    value::Value as RubyValue,
};

type Hook = (u64, Value, String);

/// An undef entry stops hook lookup even when an ancestor defines the hook.
pub(crate) fn response_hook(world: &mut World, owner: &str) -> Result<Option<Hook>, String> {
    const NAME: &str = "respond_to_missing?";
    let chain = world.ancestor_chain(owner)?;
    let end = chain.iter().position(|ancestor| {
        world.classes[ancestor]["undefined_methods"].as_array()
            .is_some_and(|methods| methods.iter().any(|method| method == NAME))
    }).unwrap_or(chain.len());
    if end == chain.len() {
        world.lookup(owner, NAME, true, true, true, None)
    } else {
        world.lookup(owner, NAME, true, true, true, Some(&chain[..end]))
    }
}

enum Response {
    Immediate(bool),
    Hook(Hook, RubyValue, bool),
}

fn response(m: &mut Machine, receiver: Option<&RubyValue>, owner: &str, args: &[RubyValue]) -> Result<Response, Failure> {
    let (selector, visibility) = match args {
        [selector] => (selector, false),
        [selector, visibility] => (selector, visibility.truth_known()
            .ok_or("respond_to? visibility flag requires a known truth value")?),
        _ => return Err(Failure::Ruby(RubyValue::error("ArgumentError"))),
    };
    let name = crate::class_objects::selector(m, selector)?;
    let native = match receiver {
        Some(value) => crate::struct_values::method_presence(m, value, owner, &name)?,
        None => None,
    };
    let found = match native {
        Some(present) => present,
        None => presence(&m.world, owner, &name)?.0,
    };
    // mruby looks up the method without a visibility filter. The optional
    // flag is passed to respond_to_missing? only if the method is absent.
    if found {
        return Ok(Response::Immediate(true));
    }
    Ok(match response_hook(&mut m.world, owner)? {
        Some(hook) => Response::Hook(hook, selector.clone(), visibility),
        None => Response::Immediate(false),
    })
}

pub(crate) fn static_response(m: &mut Machine, owner: &str, args: &[RubyValue]) -> Result<RubyValue, Failure> {
    match response(m, None, owner, args)? {
        Response::Immediate(value) => Ok(RubyValue::Bool(value)),
        Response::Hook(..) => Err("respond_to_missing? hook needs analyzed continuation".into()),
    }
}

/// Evaluate the built-in query once for a union of represented
/// classes. A source override or a hook must still run on its own path.
pub(crate) fn union_response(m: &mut Machine, receiver: &RubyValue, args: &[RubyValue], implicit: bool)
    -> Option<RubyValue> {
    let RubyValue::Dynamic { types, .. } = receiver else { return None };
    let scalars = Types::OPTIONAL_BYTES.union(Types::INT).union(Types::BOOL);
    if types.0.count_ones() < 2 && *types != Types::BOOL { return None; }
    if types.contains(Types::INDIFFERENT_HASH) && m.world.runtime_classes.hash_subclass().is_none() { return None; }
    if types.contains(Types::QUERY_PARAMS) && m.world.runtime_classes.nested_hash().is_none() { return None; }
    let mut remaining = types.0;
    let mut possible = 0;
    let mut accepted = 0;
    for (domain, tag, owner) in m.world.runtime_classes.clone().iter() {
        if !types.contains(domain) { continue; }
        if !crate::exception_union::intrinsic(m, owner, "respond_to?", implicit).ok()? { return None; }
        crate::dynamic::verify(m, owner, "respond_to?", implicit).ok()?;
        let Response::Immediate(found) = response(m, None, owner, args).ok()? else { return None };
        remaining &= !domain.0;
        possible |= tag;
        if found { accepted |= tag; }
    }
    // For collections we can skip dispatch when all owners agree. Leave
    // heterogeneous answers to the normal split, preserving object identity.
    if remaining != 0 { return None; }
    if accepted == 0 || accepted == possible {
        Some(RubyValue::Bool(accepted != 0))
    } else if types.subset(scalars) {
        Some(m.expressions.borrow_mut().intern(crate::expr::Expr::TypeTest {
            value: receiver.clone(), accepted,
        }, Types::BOOL))
    } else { None }
}

/// Read an adjacent literal-symbol protocol check before returning to the analysis queue.
pub(crate) fn finish_response(
    m: &mut Machine, origin: (u64, usize), depth: usize, stop: Option<usize>,
) -> Result<bool, Failure> {
    use crate::opcode::Opcode::{LoadSymbol, Send};

    let Some(frame) = m.stack.last() else { return Ok(false) };
    let pc = frame.pc;
    let Some([literal, send]) = frame.record.instructions.get(origin.1..=pc) else { return Ok(false) };
    if literal.op != LoadSymbol || send.op != Send
        || send.aot_jump_target.is_some() || send.core_fixed.is_some() || send.core_operation.is_some()
    {
        return Ok(false);
    }
    let ([arg, _], [base, selector, 1]) = (literal.args.as_ref(), send.args.as_ref())
        else { return Ok(false) };
    if base.checked_add(1) != Some(*arg)
        || frame.record.symbols.get(*selector as usize).is_none_or(|name| name != "respond_to?")
        || crate::branch_reuse::adjacent_in_protection(m, origin, depth, stop).is_none()
        || m.native_frame.is_some() || m.projection_capture.is_some() || m.contracts.is_none()
        || !m.world.dispatch_unchanged()
    {
        return Ok(false);
    }
    let destination = *base as usize;
    let (Some(receiver), Some(symbol)) = (
        frame.registers.get(destination), frame.registers.get(*arg as usize),
    ) else { return Ok(false) };
    let receiver = m.resolve(receiver);
    let symbol = m.resolve(symbol);
    let plain_receiver = match &receiver {
        RubyValue::Class(_) | RubyValue::Nil | RubyValue::Bool(_) | RubyValue::Integer(_)
        | RubyValue::Float(_) | RubyValue::Symbol(_) => true,
        RubyValue::Local(id) if m.iterator_append_target != Some(*id) => m.state.heap.get(id)
            .is_some_and(|object| object.kind == "Instance"),
        _ => false,
    };
    if !plain_receiver || !matches!(&symbol, RubyValue::Symbol(_)) {
        return Ok(false);
    }
    let Ok(owner) = m.world.owner(&receiver, &m.state) else { return Ok(false) };
    if crate::exception_union::intrinsic(m, &owner, "respond_to?", false).ok() != Some(true)
        || crate::dynamic::verify(m, &owner, "respond_to?", false).is_err()
    {
        return Ok(false);
    }
    let Ok(Response::Immediate(found)) = response(m, Some(&receiver), &owner, &[symbol])
        else { return Ok(false) };
    m.resolve_registers()?;
    m.prepare_instruction()?;
    m.flush()?;
    m.counts.calls += 1;
    m.resume_value(RubyValue::Bool(found), destination, pc + 1)?;
    Ok(true)
}

pub(crate) fn respond_to(
    m: &mut Machine, receiver: &RubyValue, owner: &str, args: &[RubyValue], destination: usize,
) -> Result<Step, Failure> {
    match response(m, Some(receiver), owner, args)? {
        Response::Immediate(value) => crate::arrays::returning(m, RubyValue::Bool(value), destination)?
            .ok_or_else(|| "respond_to? continuation missing".into()),
        Response::Hook((rid, closure, entry), selector, visibility) => {
            let closure = m.saved_closure(&closure, rid, receiver, true)?;
            Ok(Step::RespondTo(Call {
                rid,
                receiver: receiver.clone(),
                args: vec![selector, RubyValue::Bool(visibility)],
                closure,
                block: RubyValue::Nil,
                entry: Some(entry),
                keywords: Vec::new(),
                destination,
            }))
        }
    }
}

pub(crate) fn truth(m: &Machine, value: RubyValue) -> RubyValue {
    m.expressions.borrow_mut().apply(PureOp::Truth, vec![value], Types::BOOL)
}

// The receiver determines the visibility entry. Access to a protected
// method also depends on self at the call site, outside the lookup cache.
pub(crate) fn protected_access(m: &Machine, owner: &str, name: &str) -> Result<bool, Failure> {
    for scope in m.world.ancestor_chain(owner)?.iter() {
        let key = format!("{scope}#{name}");
        if let Some(visibility) = m.world.snapshot["method_visibility"][&key].as_str() {
            if visibility != "protected" { return Ok(false); }
            let caller = &m.stack.last().ok_or("protected call outside activation")?.receiver;
            let class = m.world.owner(caller, &m.state)?;
            return Ok(m.world.ancestor_chain(&class)?.contains(scope));
        }
        if m.world.snapshot["methods"][&key].is_u64() { break; }
    }
    Ok(false)
}

pub(crate) fn inaccessible(
    m: &mut Machine, receiver: RubyValue, owner: &str, name: &str, args: Vec<RubyValue>,
    block: RubyValue, keywords: Vec<(RubyValue, RubyValue)>, destination: usize,
) -> Result<Step, Failure> {
    if name != "method_missing" && m.world.lookup(owner, "method_missing", true, true, true, None)?.is_some() {
        return invoke_missing(m, receiver, owner, name, args, block, keywords, destination);
    }
    crate::class_objects::inaccessible(m, &receiver, owner, name, args, keywords)
}

pub(crate) fn missing(
    m: &mut Machine, receiver: RubyValue, owner: &str, name: &str, args: Vec<RubyValue>,
    block: RubyValue, keywords: Vec<(RubyValue, RubyValue)>, destination: usize,
) -> Result<Step, Failure> {
    if presence(&m.world, owner, name)?.0 {
        return Err(format!("unsupported existing call: {owner}#{name}").into());
    }
    invoke_missing(m, receiver, owner, name, args, block, keywords, destination)
}

pub(crate) fn invoke_missing(
    m: &mut Machine, receiver: RubyValue, owner: &str, name: &str, args: Vec<RubyValue>,
    block: RubyValue, keywords: Vec<(RubyValue, RubyValue)>, destination: usize,
) -> Result<Step, Failure> {
    if name != "method_missing" {
        if let Some((rid, closure, entry)) = m.world.lookup(owner, "method_missing", true, true, true, None)? {
            let closure = m.saved_closure(&closure, rid, &receiver, true)?;
            let args = std::iter::once(RubyValue::Symbol(name.into())).chain(args).collect();
            return Ok(Step::Call(Call {
                rid, receiver, args, closure, block, entry: Some(entry), keywords, destination,
            }));
        }
    }
    crate::dynamic::verify(m, owner, "method_missing", true)?;
    default_missing(m, receiver, owner, name, args, keywords)
}

pub(crate) fn default_missing(
    m: &mut Machine, receiver: RubyValue, owner: &str, name: &str, args: Vec<RubyValue>,
    keywords: Vec<(RubyValue, RubyValue)>,
) -> Result<Step, Failure> {
    match crate::native_error_messages::missing_default(m, receiver, owner, name) {
        Err(crate::builtins::Failure::Ruby(error)) => {
            let error = crate::exceptions::record_missing(m, error, name, args, keywords)?;
            Err(crate::builtins::Failure::Ruby(error))
        }
        result => result,
    }
}
