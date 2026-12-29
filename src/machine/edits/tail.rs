//! A continuation may be entered without running its Ruby instructions
//! only after both the remaining program and its input have been proved.
use super::{Journal, Machine, NodeId, Point};
use crate::{
    expr::{Expr, Expressions, Types},
    flow::{Instruction, Record},
    handler_flow,
    residual_cfg::Graph,
    state::State,
    value::Value,
};
use std::{
    cell::RefCell,
    collections::{BTreeMap, BTreeSet, HashSet},
    rc::Rc,
};

// Compare decoded operands, since mrbc may renumber symbols and literals
// independently of the instructions. Control offsets are end-relative.
fn same_instruction(a: &Record, b: &Record, x: &Instruction, y: &Instruction) -> bool {
    use crate::opcode::Opcode::*;
    if x.pc >= a.ilen
        || y.pc >= b.ilen
        || x.op != y.op
        || x.core_fixed.is_some()
        || y.core_fixed.is_some()
        || x.core_operation.is_some()
        || y.core_operation.is_some()
        || x.aot_jump_target.is_some()
        || y.aot_jump_target.is_some()
        || a.ilen - x.pc != b.ilen - y.pc
    {
        return false;
    }
    let same_index = |left: usize, right: usize| {
        x.args.len() == y.args.len()
            && x.args.first() == y.args.first()
            && x.args.get(2..) == y.args.get(2..)
            && left < a.symbols.len()
            && a.symbols.get(left) == b.symbols.get(right)
    };
    let indices = || {
        Some((
            usize::try_from(*x.args.get(1)?).ok()?,
            usize::try_from(*y.args.get(1)?).ok()?,
        ))
    };
    match x.op {
        Send | SendZero | SendBlock | SendSelf | SendSelfZero | SendSelfBlock | LoadSymbol | GetGlobal
        | SetGlobal | GetIvar | SetIvar | GetConstant | GetQualifiedConstant | SetConstant
        | SetQualifiedConstant | GetClassVariable | SetClassVariable | KeywordPresent | KeywordArg => {
            indices().is_some_and(|(i, j)| same_index(i, j))
        }
        LoadLiteral | StringLiteral | Symbol => indices().is_some_and(|(i, j)| {
            x.args.len() == 2
                && y.args.len() == 2
                && x.args.first() == y.args.first()
                && i < a.pool.len()
                && a.pool.get(i) == b.pool.get(j)
        }),
        Enter | Unknown(_) | TargetDef | SingletonDef | ClassExec | DeclareClass | DeclareModule | Alias
        | Undef | EditPredicate | TextParameter | DecimalParameter => false,
        _ => x.args == y.args,
    }
}

fn suffix(left: &Machine, right: &Machine) -> Option<usize> {
    let a = left.stack.last()?;
    let b = right.stack.last()?;
    if a.record.nlocals != b.record.nlocals
        || !a.flow.valid
        || !b.flow.valid
        || !a.record.children.is_empty()
        || !b.record.children.is_empty()
        || !a.record.catch_handlers.is_empty()
        || !b.record.catch_handlers.is_empty()
    {
        return None;
    }
    let old = &a.record.instructions;
    let new = &b.record.instructions;
    let mut size = 0;
    let mut required = 0;
    for (offset, (x, y)) in old.iter().rev().zip(new.iter().rev()).enumerate() {
        if !same_instruction(&a.record, &b.record, x, y)
            || crate::backtrace_values::location(left, a.record.id, x.pc).ok()?
                != crate::backtrace_values::location(right, b.record.id, y.pc).ok()?
        {
            break;
        }
        // A loop wholly inside the suffix is fine. A back edge
        // into the edited interval would run obsolete instructions.
        let len = offset + 1;
        for f in [a, b] {
            let n = f.record.instructions.len();
            for &target in &f.flow.normal[n - len] {
                required = required.max(n.checked_sub(target)?);
            }
        }
        if len >= required {
            size = len;
        }
    }
    Some(size)
}

type Arrival = (NodeId, Rc<Machine>);

struct Candidates {
    // Depth alone does not identify an activation. Returning and calling
    // another method at the same depth must never hit a saved point.
    points: BTreeMap<(usize, usize), (Rc<()>, Vec<Arrival>)>,
    trace: bool,
    retired: BTreeSet<u32>,
    assumptions: crate::state::SharedValues,
    first: usize,
}

thread_local! {
    static DEPTH: std::cell::Cell<usize> = const {std::cell::Cell::new(0)};
    static TAILS: RefCell<Option<Candidates>>=const{RefCell::new(None)};
}
pub(super) struct Scope;
impl Drop for Scope {
    fn drop(&mut self) {
        DEPTH.set(0);
        TAILS.replace(None);
    }
}

pub(super) fn prepare(
    j: &Journal,
    graph: &Graph,
    changed: &BTreeSet<u64>,
    slot: u32,
    first: usize,
    start: &Machine,
) -> Option<Scope> {
    let depth = start.stack.len();
    let frame = start.stack.last()?;
    if !changed.contains(&frame.record.id) {
        return None;
    }
    // Only descendants of this particular call. A second call of any
    // edited method invalidates its predecessors. Several sends may share
    // one slot before the first control node is emitted.
    let mut reachable = vec![false; graph.edges.len()];
    reachable[slot as usize] = true;
    let mut latest = vec![0; graph.edges.len()];
    for (i, (at, entry)) in j.cuts.iter().enumerate() {
        if changed.contains(&entry.invocation.as_ref()?.0.rid) {
            latest[at.0 as usize] = i + 1;
        }
    }
    for (i, edge) in graph.edges.iter().enumerate().skip(slot as usize) {
        if reachable[i] {
            for next in edge.ordered() {
                reachable[next] = true;
            }
        }
    }
    let mut after = vec![false; graph.edges.len()];
    for (i, edge) in graph.edges.iter().enumerate().rev() {
        after[i] = edge.ordered().any(|n| latest[n] != 0 || after[n]);
    }
    let mut points = BTreeMap::new();
    for (i, f) in start.stack.iter().enumerate() {
        let active = i + 1 == depth;
        if !active && changed.contains(&f.record.id) {
            break;
        }
        let Some(positions) = j.points.get(&f.record.id) else {
            continue;
        };
        let first = &positions.first_key_value()?.1.first()?.machine;
        let old = first.stack.last()?;
        let prior = old.record.instructions.len();
        let length = if active {
            suffix(first, start).unwrap_or(0)
        } else {
            prior
        };
        for (&pc, saved) in positions.range(prior - length..prior) {
            for Point {
                slot: at,
                machine: m,
                calls: order,
                ..
            } in saved
            {
                let index = at.0 as usize;
                if !reachable[index] || after[index] || latest[index] > *order || m.stack.len() != i + 1 {
                    continue;
                }
                let a = m.stack.last()?;
                if !Rc::ptr_eq(&a.record, &old.record)
                    || a.frame != f.frame
                    || (!active && !Rc::ptr_eq(&f.identity, &a.identity))
                    || (i > 0 && !Rc::ptr_eq(&m.stack[i - 1].identity, &start.stack[i - 1].identity))
                {
                    continue;
                }
                let new_pc = f.record.instructions.len() - (prior - pc);
                points
                    .entry((i + 1, new_pc))
                    .or_insert_with(|| (f.identity.clone(), Vec::new()))
                    .1
                    .push((*at, m.clone()));
            }
        }
    }
    if points.is_empty() {
        return None;
    }
    let trace = std::env::var_os("CHIBURU_EDIT_TRACE").is_some();
    // Each editable comparison has a key unique to its record and PC.
    // Once its instruction is replaced and the last changed call has
    // returned, the old test cannot be synthesized again.
    let mut retired = BTreeSet::new();
    for id in changed {
        if let Some(row) = j
            .points
            .get(id)
            .and_then(|p| p.values().next())
            .and_then(|p| p.first())
            .and_then(|p| p.machine.records.get(id))
        {
            for ins in &row.instructions {
                if ins.op == crate::opcode::Opcode::EditPredicate {
                    let key = *ins.args.get(1)?;
                    if !start
                        .records
                        .get(id)?
                        .instructions
                        .iter()
                        .any(|n| n.op == ins.op && n.args.get(1) == Some(&key))
                    {
                        retired.insert(u32::try_from(key).ok()?);
                    }
                }
            }
        }
    }
    TAILS.replace(Some(Candidates {
        points,
        trace,
        first,
        retired,
        assumptions: start.state.assumptions.clone(),
    }));
    DEPTH.set(depth);
    Some(Scope)
}

pub(crate) fn continuation(m: &Machine, plan: &crate::plan::Plan, at: NodeId) -> Option<NodeId> {
    if DEPTH.get() == 0 || m.stack.len() > DEPTH.get() || m.stack.is_empty() {
        return None;
    }
    let a = m.stack.last()?;
    if m.native_frame.is_some()
        || m.region_materializations.is_some()
        || m.array_callback_depth != 0
        || m.source_loop.is_some()
    {
        return None;
    }
    TAILS.with_borrow(|ctx| {
        let c = ctx.as_ref()?;
        let (frame, points) = c.points.get(&(m.stack.len(), a.pc))?;
        if !Rc::ptr_eq(&a.identity, frame) {
            return None;
        }
        for (slot, old) in points {
            if equivalent(old, m, c, plan, at).is_some() {
                if c.trace {
                    eprintln!("edit rejoin {} pc {} slot {}", a.record.id, a.pc, slot.0);
                }
                return Some(*slot);
            }
        }
        None
    })
}

// A scheduler join can forget facts that were already true on entry
// to the edit. Recover them only along read-only paths. Sibling paths
// (for example a newly emitted error response) need not be read-only.
fn readonly(plan: &crate::plan::Plan, at: NodeId) -> Option<bool> {
    use crate::effect_properties::{join_effects, JoinEffects};
    let root = plan.root?.0 as usize;
    let end = at.0 as usize;
    let nodes = plan.nodes.get(root..end)?;
    if join_effects(nodes) == Some(JoinEffects::Readonly) {
        return Some(true);
    }
    let graph = Graph::new(plan).ok()?;
    let mut reaches = vec![false; end - root + 1];
    reaches[end - root] = true;
    for i in (root..end).rev() {
        let mut incoming = false;
        for next in graph.edges[i].ordered() {
            if next <= i {
                return None;
            }
            if next <= end && reaches[next - root] {
                incoming = true;
            }
        }
        if incoming {
            if join_effects(&plan.nodes[i..=i]) != Some(JoinEffects::Readonly) {
                return Some(false);
            }
            reaches[i - root] = true;
        }
    }
    Some(reaches[0])
}

fn equivalent(old: &Machine, m: &Machine, c: &Candidates, plan: &crate::plan::Plan, at: NodeId) -> Option<()> {
    // Work only on scratch copies. Ordinary register spilling keeps all
    // lexical locals. At a join we need only live and captured registers.
    let mut x = old.clone();
    let mut y = m.clone();
    for z in [&mut x, &mut y] {
        let f = z.stack.last()?;
        let live = z.register_liveness(f)?;
        let f = z.stack.last_mut()?;
        crate::frame_liveness::clear_dead(&mut f.registers, live.at_join.get(f.pc)?);
        z.flush().ok()?;
    }
    let a = y.stack.last()?;
    let b = x.stack.last_mut()?;
    b.record = a.record.clone();
    b.flow = a.flow.clone();
    b.pc = a.pc;
    if b.registers.len() != a.registers.len() {
        b.registers.resize(a.registers.len(), crate::value::Value::Nil);
        x.flush().ok()?;
    }
    let start = x.expressions.borrow().nodes.len();
    // The revision forked these tables from the baseline. The common
    // suffix and the check for later edited calls justify comparing
    // control under the new program. Existing expression IDs are stable.
    x.records = y.records.clone();
    x.expressions = y.expressions.clone();
    x.recursive_methods = y.recursive_methods.clone();
    if !x.same_forward_continuation(&y) || x.active_enumerators != y.active_enumerators {
        return None;
    }
    // A new edge may know more than the reusable continuation assumed.
    // Only forget additional facts, never a requirement of the old edge.
    if x.state
        .assumptions
        .iter()
        .any(|(k, v)| y.state.assumptions.get(k).is_none() && c.assumptions.get(k) == Some(v))
        && readonly(plan, at) == Some(true)
    {
        for (k, v) in x.state.assumptions.iter() {
            if y.state.assumptions.get(k).is_none() && c.assumptions.get(k) == Some(v) {
                y.state.assumptions.insert(k.clone(), v.clone());
                if matches!((k, v), (Value::Dynamic { types: Types::BOOL, .. }, Value::Bool(_)))
                    && x.state.aliases.get(k) == Some(v)
                    && y.state.aliases.get(k).is_none()
                {
                    y.state.aliases.insert(k.clone(), v.clone());
                }
            }
        }
    }
    handler_flow::common_predicates(&mut y.state, &x.state);
    y.state.aliases.retain(|k, v| {
        x.state.aliases.get(k).is_some()
            || !matches!((k,v),(Value::Dynamic{id:a,types:b},Value::Dynamic{id:c,types:d}) if a==c && d.subset(*b))
    });
    let roots = handler_flow::continuation_roots(&y);
    for z in [&mut x, &mut y] {
        z.state = z.state.project(&roots, &Default::default(), false);
    }
    if x.state != y.state {
        let baseline = x.state.clone();
        normalize(&mut x, &y.state, c.first, &roots, &c.retired)?;
        normalize(&mut y, &baseline, start, &roots, &c.retired)?;
    }
    (x.state == y.state).then_some(())
}

// A predicate with a unique input cannot be rebuilt once the input
// is unreachable. Only nominate a candidate here. normalize checks the
// entire projected state, including aliases and expression dependencies.
fn unique_input(arena: &Expressions, value: &Value, retired: &BTreeSet<u32>) -> Option<Value> {
    let mut pending = vec![value.clone()];
    let mut seen = HashSet::new();
    while let Some(v) = pending.pop() {
        let Value::Dynamic { id, .. } = v else { continue };
        if !seen.insert(id) {
            continue;
        }
        let expr = arena.nodes.get(id.0 as usize)?;
        // A copy also has a fresh identity. For example, a test of
        // s.b can become unreachable while s itself is still live.
        if matches!(expr, Expr::Copy { .. } if !arena.saved_strings.contains(&id))
            || matches!(expr, Expr::Apply { op: crate::expr::PureOp::EditPredicate { key }, .. } if retired.contains(key))
            || matches!(
                expr,
                Expr::HostSlot { .. }
                    | Expr::RegionValue { .. }
                    | Expr::HashReadSlot { .. }
                    | Expr::Snapshot { .. }
                    | Expr::HandlerValue { .. }
                    | Expr::NativeValue { .. }
            )
        {
            return Some(v);
        }
        expr.visit_inputs(|input| pending.push(input.clone()));
    }
    None
}

// Returning from a joined call may have discarded a branch test
// even though the corresponding restriction on the value survived.
fn implied_class(arena: &Expressions, other: &State, test: &Value, truth: &Value) -> bool {
    let (Value::Dynamic { id, .. }, Value::Bool(yes)) = (test, truth) else {
        return false;
    };
    let Expr::TypeTest { value, accepted } = &arena.nodes[id.0 as usize] else {
        return false;
    };
    let (Value::Dynamic { id: source, .. }, Value::Dynamic { id: actual, types }) =
        (value, other.resolve_alias(value))
    else {
        return false;
    };
    let allowed = if *yes { *accepted } else { !*accepted };
    let covered = crate::expr::CLASS_DOMAINS
        .iter()
        .filter(|(domain, _, _)| types.contains(*domain))
        .try_fold(Types(0), |all, (domain, tag, _)| {
            (allowed & tag != 0).then_some(all.union(*domain))
        });
    actual == source && *types != Types(0) && covered == Some(*types)
}

fn normalize(
    m: &mut Machine,
    other: &State,
    first: usize,
    roots: &[Value],
    retired: &BTreeSet<u32>,
) -> Option<()> {
    let arena = m.expressions.borrow();
    let mut dead = HashSet::new();
    let mut remove = HashSet::new();
    for (k, v) in m.state.assumptions.iter() {
        if other.assumptions.get(k) != Some(v) && !implied_class(&arena, other, k, v) {
            dead.insert(unique_input(&arena, k, retired)?);
        }
    }
    handler_flow::common_predicates(&mut m.state, other);
    // A temporary string version or an identical materialization of an
    // immutable saved string can have a different ID on each execution.
    // Prove absence from *all* retained roots before ignoring the ID.
    for (k, v) in m.state.aliases.iter() {
        if other.aliases.get(k) == Some(v) {
            continue;
        }
        if matches!(
            k,
            Value::Dynamic {
                types: Types::BYTES,
                ..
            }
        ) && crate::return_region::private_string(&arena, k, first, &[], 0)
        {
            dead.insert(k.clone());
            remove.insert(k.clone());
        }
        if let (Value::Saved(_), Value::Dynamic { id, .. }, Some(Value::Dynamic { id: other_id, .. })) =
            (k, v, other.aliases.get(k))
        {
            if (id.0 as usize) >= first
                && [id, other_id]
                    .iter()
                    .all(|i| arena.saved_strings.contains(*i) && arena.frozen_strings.contains(*i))
                && arena.nodes[id.0 as usize] == arena.nodes[other_id.0 as usize]
            {
                dead.insert(v.clone());
                remove.insert(k.clone());
            }
        }
    }
    m.state.aliases.retain(|k, _| !remove.contains(k));
    drop(arena);
    handler_flow::retire_private_copies(m, other, roots, first);
    if !crate::concrete_exception_phi::unobserved_from(m, &dead, roots) {
        return None;
    }
    Some(())
}
