//! Treat the live environment of a conditional as block arguments. Prove
//! compatibility on private copies before publishing an edge assignment.
//! Argument binding, code generation and the reference rules are shared with
//! ordinary forward joins.
use super::{Pending, Test, forwards, normalize_stack, project_results, resume_pc, same_frames, transparent};
use crate::{
    analysis_profile::Profile, expr::{self, Expr, Types}, handler_flow, ids::NodeId,
    join_diagnostics::Status, machine::{Machine, ReturnTo}, plan::{Node, Plan},
    reference_scan::Scan, runtime_hashes::Action, state::State, value::Value, value_join,
};
use std::rc::Rc;

pub(super) struct Joined {
    machine: Machine,
    actions: Vec<Action>,
    forwarded: usize,
    operand: usize,
}

impl Joined {
    pub fn publish(self, first: &mut Pending, slot: NodeId, edges: &[NodeId], plan: &mut Plan,
                   profile: &mut Option<Profile>) {
        let Self { machine, actions, forwarded, operand } = self;
        let target = plan.push(Node::Response);
        let arity = match actions.first() {
            Some(Action::HandlerValues { values, .. }) => values.len(),
            _ => 0,
        };
        let mut bind = |slot: NodeId, i: usize| {
            plan.nodes[slot.0 as usize] = match actions.get(i) {
                Some(action) => Node::IteratorHash { action: action.clone().into(), next: target },
                None => Node::Jump(target),
            };
        };
        first.bound += first.edges.len() + edges.len() + 1;
        for id in first.edges.drain(..).chain([first.job.0]) { bind(id, 0); }
        for id in edges.iter().copied().chain([slot]) { bind(id, 1); }
        first.cuts.clear();
        let test = &mut first.test;
        test.value = machine.stack.last().unwrap().registers[operand].clone();
        test.test = crate::symbolic::condition(&machine, &test.value, test.nil);
        first.job = (target, machine);
        plan.merged_forward_regions += 1;
        plan.continuation_boundary_diagnostics.record(test.site, Status::Joined,
            "joined_parameterized_decision", &[test.site.1]);
        if let Some(p) = profile {
            p.join(test.site, "joined_parameterized_decision", 0);
            p.scheduling.parameterized += 1;
            p.scheduling.parameters += arity;
            p.scheduling.forwarded_frames += forwarded;
        }
    }
}

// A wrapper can be erased only when the entire remaining callee is
// transparent and all omitted frames simply return its value. A caller
// with its own continuation stays, including its result destination.
pub(super) fn can_align(a: &Machine, b: &Machine) -> bool {
    let Some((x, y)) = a.stack.last().zip(b.stack.last()) else { return false };
    Rc::ptr_eq(&x.record, &y.record) && x.pc == y.pc && transparent(x)
        && a.stack.first().zip(b.stack.first()).is_some_and(|(a,b)| Rc::ptr_eq(&a.identity, &b.identity))
}

fn bypass(m: &mut Machine, depth: usize, removed: &mut Vec<u64>) -> Option<()> {
    while m.stack.len() > depth {
        let top = m.stack.len() - 1;
        let caller = &m.stack[top - 1];
        if top < 2 || !forwards(caller, m.stack[top].destination?) { return None; }
        removed.push(caller.frame.local().ok()?);
        m.stack[top].destination = caller.destination;
        m.stack.remove(top - 1);
    }
    Some(())
}

// Renumber only an isolated Ruby frame. Leave the original object in the
// heap until projection proves that no surviving root can name it.
fn private_frame(m: &mut Machine, id: u64, removed: &mut Vec<u64>) -> Option<()> {
    let frame = m.stack.last_mut()?;
    if !frame.record.children.is_empty() || frame.closure != Value::Nil || frame.block != Value::Nil
        || frame.return_to != ReturnTo::Caller || frame.fresh_split.is_some() { return None; }
    let old = frame.frame.local().ok()?;
    let mut object = m.state.object(&frame.frame).ok()?.clone();
    if object.kind != "Frame" { return None; }
    for name in ["return_home", "backref_owner"] {
        let home = object.ivars.get_mut(name)?;
        if *home != frame.frame { return None; }
        *home = Value::Local(id);
    }
    // ENTER also records the keyword binding Hash on the frame for
    // KARG and KEY_P. Neither can occur in the proven return suffix.
    // Keep any independently reachable Hash through the ordinary roots.
    object.ivars.shift_remove("keywords");
    removed.push(old);
    frame.frame = Value::Local(id);
    m.state.heap.insert(id, Rc::new(object));
    m.state.next_id = id.checked_add(1)?;
    Some(())
}

#[derive(Clone, Copy)]
enum Location {
    Register(usize, usize),
    Argument(usize, usize),
    Keyword(usize, usize),
}

impl Location {
    fn write(self, m: &mut Machine, value: Value) {
        match self {
            Self::Argument(depth, i) => m.stack[depth].args[i] = value,
            Self::Keyword(depth, i) => m.stack[depth].keywords[i].1 = value,
            Self::Register(depth, i) => {
                let frame = &mut m.stack[depth];
                frame.registers[i] = value.clone();
                m.state.write_frame_slot(&frame.frame, i, value).expect("checked frame slot");
            }
        }
    }
}

// Edge assignments may carry a stored reference or a scalar whose value is
// already available. In particular, never replay a mutable lookup at a join.
fn portable(m: &Machine, value: &Value) -> bool {
    let Value::Dynamic { id, types } = value else {
        return matches!(value, Value::Integer(_) | Value::Bool(_) | Value::Nil);
    };
    let arena = m.expressions.borrow();
    if value_join::stored_reference(&arena, value) { return true; }
    if !types.subset(Types::INT.union(Types::BOOL).union(Types::NIL))
        || crate::predicate_values::reads_mutable_text(&arena, value) { return false; }
    let mut todo = vec![*id];
    let mut seen = std::collections::HashSet::new();
    while let Some(id) = todo.pop() {
        if !seen.insert(id) { continue; }
        match &arena.nodes[id.0 as usize] {
            Expr::Apply { args, .. } => {
                for input in args {
                    if expr::types(input).is_some_and(|t| t.contains(Types::ARRAY.union(Types::HASH))) {
                        return false;
                    }
                    if let Value::Dynamic { id, .. } = input { todo.push(*id); }
                }
            }
            Expr::Parameter { .. } | Expr::HandlerValue { .. } | Expr::Snapshot { .. }
            | Expr::NativeValue { .. } | Expr::HostSlot { .. } | Expr::HashReadSlot { .. }
            | Expr::Field(_) | Expr::Encoded { request_input: true, .. } => {}
            _ => return false,
        }
    }
    true
}

// Collect only differing columns. The same value used by the predicate,
// an argument and a caller local must use the same slot on every edge.
fn columns(a: &Machine, b: &Machine) -> Option<Vec<(Location, Value, Value)>> {
    let mut cols = Vec::new();
    let top = a.stack.len() - 1;
    for (d, (x,y)) in a.stack.iter().zip(&b.stack).enumerate() {
        if x.args.len() != y.args.len() || x.keywords.len() != y.keywords.len()
            || x.registers.len() != y.registers.len() { return None; }
        for (i,(l,r)) in x.args.iter().zip(&y.args).enumerate() {
            if l != r { cols.push((Location::Argument(d,i), l.clone(), r.clone())); }
        }
        for (i,((lk,l),(rk,r))) in x.keywords.iter().zip(&y.keywords).enumerate() {
            if lk != rk { return None; }
            if l != r { cols.push((Location::Keyword(d,i), l.clone(), r.clone())); }
        }
        for (i,(l,r)) in x.registers.iter().zip(&y.registers).enumerate() {
            if l == r { continue; }
            for (m,frame,v) in [(a,x,l),(b,y,r)] {
                if (d < top && (!frame.record.children.is_empty() || resume_pc(frame).is_none()))
                    || m.state.capture_slots.contains_key(&(frame.frame.local().ok()?, i))
                    || m.state.object_ref(&frame.frame).ok()?.data.get(i)? != v { return None; }
            }
            cols.push((Location::Register(d,i), l.clone(), r.clone()));
        }
    }
    for (_,l,r) in &cols {
        if !portable(a,l) || !portable(b,r) || a.resolve(l) != *l || b.resolve(r) != *r { return None; }
    }
    Some(cols)
}

fn project(m: &mut Machine, entry: &State, retired: &[u64], scan: &mut Scan) -> Option<()> {
    let roots = handler_flow::continuation_roots(m);
    m.state = m.state.project_with(&roots, entry, false, scan);
    for id in retired {
        if m.state.heap.contains_key(id) || m.state.capture_slots.keys().any(|(f,_)| f == id)
            || m.state.captures.contains_key(id) { return None; }
    }
    Some(())
}

pub(super) fn join(first: &Pending, right: &Machine, test: &Test, entry: &State, scan: &mut Scan)
    -> Option<Joined>
{
    let left = &first.job.1;
    if !Rc::ptr_eq(&left.expressions, &right.expressions)
        || left.active_enumerators != right.active_enumerators || left.state.code != right.state.code
        || left.state.env != right.state.env || left.state.env_presence != right.state.env_presence
        || left.native_admission.borrow().dirty || std::env::var_os("CHIBURU_CONTINUATION_PARAMETERS").as_deref() == Some("0".as_ref())
    { return None; }
    let extended = left.native_admission.borrow().extended_continuation_joins.clone()?;
    let align = !same_frames(left, right);
    if align && !can_align(left, right) { return None; }
    let top = left.stack.last()?;
    let operand = *top.record.instructions.get(top.pc)?.args.first()? as usize;
    if top.registers.get(operand)? != &first.test.value || right.stack.last()?.registers.get(operand)? != &test.value {
        return None;
    }
    let (mut a, mut b) = (left.clone(), right.clone());
    let (mut gone_a, mut gone_b) = (Vec::new(), Vec::new());
    let depth = a.stack.len().min(b.stack.len());
    let forwarded = a.stack.len().abs_diff(b.stack.len());
    if align {
        bypass(&mut a, depth, &mut gone_a)?;
        bypass(&mut b, depth, &mut gone_b)?;
        if a.stack.last()?.frame != b.stack.last()?.frame {
            let id = a.state.next_id.max(b.state.next_id);
            private_frame(&mut a, id, &mut gone_a)?;
            private_frame(&mut b, id, &mut gone_b)?;
        }
        if !same_frames(&a,&b) { return None; }
    }
    project_results(&mut a)?;
    project_results(&mut b)?;
    normalize_stack(&a, &mut b)?;
    let live = a.register_liveness(a.stack.last()?)?;
    let mask = live.at_join.get(top.pc)?;
    for m in [&mut a, &mut b] {
        crate::frame_liveness::clear_dead(&mut m.stack.last_mut()?.registers, mask);
        m.flush().ok()?;
    }
    let cols = columns(&a, &b)?;
    // Temporarily remove the values from the frames before comparing their
    // stores. The ordinary value join will bind the flattened columns.
    for &(loc,_,_) in &cols {
        loc.write(&mut a, Value::Nil);
        loc.write(&mut b, Value::Nil);
    }
    if !a.same_control(&b) { return None; }
    handler_flow::common_predicates(&mut a.state, &right.state);
    handler_flow::common_predicates(&mut b.state, &left.state);
    crate::symbolic::join::retain_keys(left, &mut a);
    crate::symbolic::join::retain_keys(right, &mut b);
    let high = a.state.next_id.max(b.state.next_id);
    project(&mut a, entry, &gone_a, scan)?;
    project(&mut b, entry, &gone_b, scan)?;
    a.state.next_id = high;
    b.state.next_id = high;
    if a.state != b.state || !a.join_handler_facts(&b) { return None; }
    for (x,y) in a.stack.iter_mut().zip(&b.stack) {
        x.entry_expression = x.entry_expression.max(y.entry_expression);
    }
    handler_flow::merge_visits(&mut a, &b);
    if cols.is_empty() {
        return Some(Joined { machine: a, actions: Vec::new(), forwarded, operand });
    }
    let left_args = cols.iter().map(|(_,l,_)| l.clone()).collect::<Vec<_>>();
    let right_args = cols.iter().map(|(_,_,r)| r.clone()).collect::<Vec<_>>();
    let (mut machine, actions, arguments) = value_join::merge_arguments(
        [&a, &b], [left, right], [&left_args, &right_args],
    )?;
    for ((loc,_,_), value) in cols.into_iter().zip(arguments) {
        loc.write(&mut machine, value);
    }
    extended.set(extended.get() + 1);
    Some(Joined { machine, actions, forwarded, operand })
}
