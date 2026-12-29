use super::{I, Index};
use wast::token::Id;

/// Instruction successors share one allocation, including the usual fallthrough.
#[derive(PartialEq, Eq)]
pub(super) struct Control {
    offsets: Vec<u32>,
    targets: Vec<u32>,
}

impl Control {
    pub(super) fn len(&self) -> usize {
        self.offsets.len() - 1
    }

    pub(super) fn targets(&self, pos: usize) -> impl DoubleEndedIterator<Item = usize> + ExactSizeIterator + '_ {
        self.targets[self.offsets[pos] as usize..self.offsets[pos + 1] as usize]
            .iter().map(|&target| target as usize)
    }

    // Delete only transparent fallthrough instructions. Incoming
    // branches to a deleted instruction land on its first live successor.
    // A backedge, trap or early return is always retained.
    pub(super) fn project<T: Copy>(&self, events: &mut Vec<T>, keep: impl Fn(T) -> bool) -> Self {
        let mut map = Vec::with_capacity(self.len() + 1);
        let mut offsets = Vec::new();
        let mut targets = Vec::new();
        for i in 0..self.len() {
            map.push(offsets.len() as u32);
            let next = &self.targets[self.offsets[i] as usize..self.offsets[i + 1] as usize];
            if !keep(events[i]) && next == [(i + 1) as u32] {
                continue;
            }
            events[offsets.len()] = events[i];
            offsets.push(targets.len() as u32);
            targets.extend_from_slice(next);
        }
        events.truncate(offsets.len());
        map.push(offsets.len() as u32);
        offsets.push(targets.len() as u32);
        for target in &mut targets { *target = map[*target as usize]; }
        Self { offsets, targets }
    }

    pub(super) fn predecessors(&self) -> Self {
        // The synthetic exit is also a node in the reverse graph.
        let mut offsets = vec![0; self.len() + 2];
        for &target in &self.targets {
            offsets[target as usize + 1] += 1;
        }
        for node in 1..offsets.len() {
            offsets[node] += offsets[node - 1];
        }
        let mut targets = vec![0; self.targets.len()];
        // Fill from the end so the prefix sums double as write cursors.
        for source in (0..self.len()).rev() {
            for target in self.targets(source).rev() {
                offsets[target + 1] -= 1;
                targets[offsets[target + 1] as usize] = source as u32;
            }
        }
        offsets.rotate_left(1);
        *offsets.last_mut().expect("synthetic exit offset") = targets.len() as u32;
        Self { offsets, targets }
    }
}

struct Scope<'a> {
    label: Option<Id<'a>>,
    start: usize,
    end: usize,
    alternative: Option<usize>,
    loop_header: bool,
}

pub(super) fn control(ops: &[I<'_>]) -> Option<Control> {
    successors(ops, false, None)
}

pub(super) fn successors<'a>(ops: &[I<'a>], normal_exits: bool, sites: Option<&[u32]>) -> Option<Control> {
    let end = ops.len();
    u32::try_from(end).ok()?;
    let mut scopes = vec![Scope {
        label: None, start: 0, end, alternative: None, loop_header: false,
    }];
    let mut stack = vec![0];
    let mut edge_count = end;
    // Direct emission records the control instructions in execution order.
    // Between them every edge falls through to the next instruction.
    let positions = || (0..sites.map_or(end, <[u32]>::len)).map(|i| sites.map_or(i, |p| p[i] as usize));
    for pos in positions() {
        let op = &ops[pos];
        match op {
            I::block(block) | I::loop_(block) | I::if_(block) => {
                edge_count += usize::from(matches!(op, I::if_(_)));
                stack.push(scopes.len());
                scopes.push(Scope {
                    label: block.label, start: pos, end, alternative: None,
                    loop_header: matches!(op, I::loop_(_)),
                });
            }
            I::else_(_) => scopes[*stack.last()?].alternative = Some(pos),
            I::end(_) => {
                if stack.len() == 1 {
                    return None;
                }
                scopes[stack.pop()?].end = pos;
            }
            I::br_if(_) => edge_count += 1,
            I::br_table(table) => edge_count += table.labels.len(),
            I::unreachable => edge_count -= 1,
            I::return_ | I::return_call(_) if !normal_exits => edge_count -= 1,
            _ => (),
        }
    }
    if stack.len() != 1 {
        return None;
    }
    u32::try_from(edge_count).ok()?;

    let mut offsets = Vec::with_capacity(end + 1);
    let mut targets = Vec::with_capacity(edge_count);
    let mut next_scope = 1;
    let mut cursor = 0;
    for pos in positions() {
        for next in cursor..pos {
            offsets.push(targets.len() as u32);
            targets.push((next + 1) as u32);
        }
        cursor = pos + 1;
        let op = &ops[pos];
        offsets.push(targets.len() as u32);
        let next = pos + 1;
        let branch = |label| {
            let index = match label {
                Index::Num(depth, _) => stack.iter().rev().nth(depth as usize).copied()?,
                Index::Id(id) => stack.iter().rev().copied()
                    .find(|&scope| scopes[scope].label.is_some_and(|name| name.name() == id.name()))?,
            };
            let scope = &scopes[index];
            Some(if index == 0 { end } else if scope.loop_header { scope.start + 1 } else { scope.end + 1 })
        };
        match op {
            I::return_ | I::return_call(_) => {
                if normal_exits { targets.push(end as u32); }
            }
            I::unreachable => (),
            I::br(label) => targets.push(branch(*label)? as u32),
            I::br_if(label) => targets.extend([branch(*label)? as u32, next as u32]),
            I::br_table(table) => {
                for label in table.labels.iter().chain(std::iter::once(&table.default)) {
                    targets.push(branch(*label)? as u32);
                }
            }
            I::block(_) | I::loop_(_) | I::if_(_) => {
                targets.push(next as u32);
                let scope = &scopes[next_scope];
                if matches!(op, I::if_(_)) {
                    targets.push((scope.alternative.unwrap_or(scope.end) + 1) as u32);
                }
                stack.push(next_scope);
                next_scope += 1;
            }
            I::else_(_) => {
                let target = scopes[*stack.last()?].end + 1;
                if target <= end { targets.push(target as u32); }
            }
            I::end(_) => { stack.pop(); targets.push(next as u32); }
            _ => targets.push(next as u32),
        }
    }
    for next in cursor..end {
        offsets.push(targets.len() as u32);
        targets.push((next + 1) as u32);
    }
    offsets.push(targets.len() as u32);
    Some(Control { offsets, targets })
}
