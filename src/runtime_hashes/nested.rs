//! Two-index Hash storage with a verified auto-vivifying outer default.
//! The inner table stays a logical path. Only indexed operations can use
//! it: iteration, replacing a subtable or exposing its identity would need
//! an actual nested table. Keys must have stable value semantics.
use super::*;
use crate::arrays::objects::live;
use crate::state::State;

const PATH: &str = "nested hash path";

// Prove that a missing key has no effect except installing and returning
// a new empty Hash. No call into a closure is elided on a partial match.
pub(crate) fn candidate(m: &Machine, state: &State, id: u64) -> bool {
    use crate::opcode::Opcode::*;
    let Some(h) = state.heap.get(&id) else { return false };
    if h.class != "Hash" || h.kind != "Hash" || !h.pairs.is_empty() || !h.data.is_empty()
        || !h.ivars.is_empty() || !h.site.is_empty() || state.frozen.contains(&id)
        || state.runtime_hashes.contains_key(&id)
    { return false; }
    let Some(Value::Block { rid, strict: false, .. }) = crate::hash_defaults::callback(&h.default)
        else { return false };
    let Some(body) = m.records.get(rid) else { return false };
    let [enter, recv, key, new, save, store, ret] = body.instructions.as_slice() else { return false };
    let base = body.nlocals as i64;
    body.catch_handlers.is_empty() && base == 4 && enter.op == Enter && enter.args.as_ref() == [2 << 18]
        && recv.op == Move && recv.args.as_ref() == [base + 1, 1]
        && key.op == Move && key.args.as_ref() == [base + 2, 2]
        && new.op == Hash && new.args.as_ref() == [base + 3, 0]
        && save.op == Move && save.args.as_ref() == [base, base + 3]
        && store.op == Send && matches!(store.args.as_ref(), [r, s, 2] if *r == base + 1 && body.symbols[*s as usize] == "[]=")
        && ret.op == Return && ret.args.as_ref() == [base]
}

pub(crate) fn allocate(m: &mut Machine, id: u64) -> Result<Action, Failure> {
    for name in ["[]", "default", "[]="] {
        if m.world.lookup("Hash", name, false, true, false, None)?.is_some() {
            return Err("nested Hash requires the original accessors".into());
        }
        verify(m, "Hash", name, false)?;
    }
    let (event, hash) = collection_slot(m, Types::HASH, Some(Types::INSTANCE));
    m.state.runtime_hashes.insert(id, hash);
    Ok(Action::Materialize { allocations: vec![Allocation::Hash {
        event, pairs: vec![], types: Types::HASH, frozen: false,
    }] })
}

fn pattern(m: &mut Machine, v: &Value) -> Result<(Value, Value), Failure> {
    let fields = match v {
        Value::Saved(_) if m.world.owner(v, &m.state)? == "Regexp" => {
            let (source, flags) = crate::regexp::substitution_regexp(m, v)?
                .ok_or("nested Hash needs an exact saved Regexp")?;
            (Value::Bytes(source.into()), Value::int(flags))
        }
        Value::Local(_) if m.world.owner(v, &m.state)? == "Regexp"
            && m.state.object(v).is_ok_and(|o| o.kind == "Instance" && o.site.is_empty()) => {
            (m.read_ivar(v, "@source")?, m.read_ivar(v, "@options")?)
        }
        Value::Dynamic { types: Types::INSTANCE, .. } if live::class(m, v)? == "Regexp" =>
            (live::borrowed_field(m, v, "@source")?, live::borrowed_field(m, v, "@options")?),
        _ => return Err("nested Hash needs represented regular expressions".into()),
    };
    if expr::types(&fields.0) != Some(Types::BYTES) || expr::types(&fields.1) != Some(Types::INT) {
        return Err("nested Hash needs Regexp source and options".into());
    }
    Ok(fields)
}

// Byte lengths disambiguate separators and embedded zeroes. This token
// is private to the table and is never returned as a Ruby key.
fn token(m: &mut Machine, value: &Value) -> Result<Value, Failure> {
    for name in ["hash", "eql?"] {
        if m.world.lookup("Regexp", name, false, true, false, None)?.is_some() {
            return Err("nested Hash cannot bypass custom key equality".into());
        }
        verify(m, "Regexp", name, false)?;
    }
    let (source, flags) = pattern(m, value)?;
    let mut arena = m.expressions.borrow_mut();
    // FIXEDENCODING and NOENCODING can make raw option words unequal
    // for equal patterns. Restrict this representation to ordinary
    // syntax flags until the key also carries an encoding contract.
    if !arena.integer_interval(&flags, 64).is_some_and(|(lo, hi)| lo >= 0 && hi < 8) {
        return Err("nested Hash keys require plain Regexp syntax flags".into());
    }
    let size = arena.apply(PureOp::ByteSize, vec![source.clone()], Types::INT);
    let flags = arena.apply(PureOp::ToString, vec![flags], Types::BYTES);
    let size = arena.apply(PureOp::ToString, vec![size], Types::BYTES);
    Ok([Value::text(":"), size, Value::text(":"), source].into_iter()
        .fold(flags, |prev, next| arena.apply(PureOp::Concat, vec![prev, next], Types::BYTES)))
}

pub(crate) fn table(m: &Machine, value: &Value) -> bool {
    let Value::Dynamic { id, types: Types::HASH } = value else { return false };
    let arena = m.expressions.borrow();
    matches!(arena.nodes[id.0 as usize], Expr::CollectionSlot { values: Some(Types::INSTANCE), .. }
        | Expr::HeapParameter { values: Types::INSTANCE })
}

pub(crate) fn send(m: &mut Machine, receiver: &Value, name: &str, args: &[Value], plain: bool,
    destination: usize) -> Result<Option<Step>, Failure>
{
    let table = match receiver {
        Value::Local(id) => m.state.runtime_hashes.get(id),
        Value::Dynamic { types: Types::HASH, .. } => Some(receiver),
        _ => None,
    };
    if let Some(table) = table.filter(|h| self::table(m, h)) {
        let table = table.clone();
        let ("[]", [key], true) = (name, args, plain) else {
            return Err("nested Hash requires an indexed access".into());
        };
        let key = token(m, key)?;
        return returning(m, Value::Record(PATH.into(), vec![table, key].into()), destination);
    }
    // The first access can use a constant Regexp. Discover the table
    // at the same enclosing loop as a later computed key, so both go
    // through the same hash/equality checks and refer to one allocation.
    if let (Value::Local(id), "[]", [key @ (Value::Local(_) | Value::Saved(_))]) = (receiver, name, args) {
        if plain && candidate(m, &m.state, *id) && m.world.owner(key, &m.state)? == "Regexp" {
            if m.source_loop.as_ref().is_some_and(|stop| *id < stop.first_local) {
                return Err(Failure::NeedHashPromotion(*id, None));
            }
            // A loop may be discovered at its first backedge. When the
            // first lookup has already run, keep that prefix on the same
            // header instead of reconstructing a second table on replay.
            if matches!(key, Value::Local(_)) && !m.state.object(key)?.ivars.get("@source")
                .is_some_and(|v| matches!(v, Value::Dynamic { .. })) { return Ok(None); }
            let prefix = token(m, key)?;
            let allocation = allocate(m, *id)?;
            let table = m.state.runtime_hashes[id].clone();
            returning(m, Value::Record(PATH.into(), vec![table, prefix].into()), destination)?;
            return Ok(Some(Step::IteratorHash(allocation)));
        }
    }
    let Value::Record(tag, path) = receiver else { return Ok(None) };
    if tag.as_ref() != PATH { return Ok(None); }
    let [table, prefix] = path.as_slice() else { return Err("invalid nested Hash path".into()) };
    if !plain { return Err("nested table access needs plain arguments".into()); }
    let key = match (name, args) {
        ("[]", [key]) | ("[]=", [key, _]) => token(m, key)?,
        _ => return Err("nested Hash path escaped indexed access".into()),
    };
    let key = m.expressions.borrow_mut().apply(PureOp::Concat, vec![prefix.clone(), key], Types::BYTES);
    if let [_, value] = args {
        if m.pure_array_callback { return Err("nested Hash write in a pure callback".into()); }
        native_write_target(m, table)?;
        let value = m.resolve(value);
        let mut allocations = vec![];
        let row = if let Value::Local(id) = &value {
            let data = m.state.object(&value)?;
            if data.ivars.len() != 2 || !data.site.is_empty() || m.state.frozen.contains(id) {
                return Err("nested table needs a plain newly constructed Regexp".into());
            }
            let (source, options) = pattern(m, &value)?;
            let (event, row) = collection_slot(m, Types::INSTANCE, None);
            let fields = live::pattern_row(m, table, &row);
            allocations.push(Allocation::Instance { event, fields, items: vec![source, options] });
            m.state = m.state.put_alias(value, row.clone())?;
            row
        } else {
            if !matches!(value, Value::Dynamic { types: Types::INSTANCE, .. })
                || live::shape(&m.expressions.borrow(), &value).map(|r| r.rows)
                    != table_id(table)
            { return Err("incompatible nested table value".into()); }
            value
        };
        let pair = pair(m, key, row.clone());
        returning(m, row, destination)?;
        Ok(Some(Step::IteratorHash(Action::Write { hash: table.clone(), pair, current_key: None, allocations })))
    } else {
        let types = Types::INSTANCE.union(Types::NIL);
        let mut arena = m.expressions.borrow_mut();
        let event = arena.nodes.len() as u32;
        let row = arena.fresh(Expr::HashReadSlot { event, types, encoding: None,
            environment_string: false, owned_string: false }, types);
        drop(arena);
        live::pattern_row(m, table, &row);
        returning(m, row, destination)?;
        Ok(Some(Step::IteratorHash(Action::Read { event, hash: table.clone(), key, contains: false })))
    }
}

fn table_id(table: &Value) -> Option<crate::ids::ExprId> {
    match table { Value::Dynamic { id, .. } => Some(*id), _ => None }
}
