//! Extract repeated instruction regions without changing their evaluation order.
use super::binary::{leb_size, type_entry, Body, Module, Op, Result, Rewrite, Signature};
use super::outline_globals::Accessors;
use super::sequence::{indexed, signed_constant, Sequence};
use indexmap::IndexMap;
use serde_json::{json, Value};
use std::{collections::HashMap, ops::Range};

const WINDOWS: &[usize] = &[6, 8, 10, 13, 16, 20, 25, 32, 42, 52, 60, 77, 90, 100];
const MAX_LITERALS: usize = 16;

#[derive(Clone, Copy, PartialEq, Eq, Hash)]
enum ReferenceKind {
    Global(u8, u8),
    Function(usize),
}

#[derive(PartialEq, Eq, Hash)]
struct Fragment {
    code: Sequence,
    local_types: Vec<u8>,
    inputs: Vec<u8>,
    results: Vec<u8>,
    reads: Vec<usize>,
    writes: Vec<usize>,
    exits: usize,
    references: Vec<ReferenceKind>,
}

struct Site {
    function: usize,
    range: Range<usize>,
    locals: Vec<usize>,
    literals: Vec<i64>,
    exits: Vec<usize>,
    exit_sites: Vec<usize>,
    references: Vec<usize>,
}

pub(super) fn effect<'a>(
    m: &'a Module<'_>,
    body: &'a Body<'_>,
    op: &Op,
    parameterized: bool,
) -> Option<(usize, &'a [u8])> {
    const I32: &[u8] = &[0x7f];
    const I64: &[u8] = &[0x7e];
    let local = || &body.locals[op.arg as usize..op.arg as usize + 1];
    Some(match op.code {
        0x21 | 0x24 | 0x1a => (1, &[]),
        0x22 => (1, local()),
        0x20 => (0, local()),
        0x41 | 0x3f => (0, I32),
        0x42 => (0, I64),
        0x23 => (0, &m.globals[op.arg as usize..op.arg as usize + 1]),
        0x10 => {
            let (args, results) = m.signature(op.arg as usize);
            (args.len(), results)
        }
        0x11 if parameterized => {
            let (args, results) = &m.types[op.arg as usize];
            (args.len() + 1, results)
        }
        0x28..=0x35 => {
            const LOADS: [u8; 14] = [
                0x7f, 0x7e, 0x7d, 0x7c, 0x7f, 0x7f, 0x7f, 0x7f, 0x7e, 0x7e, 0x7e, 0x7e, 0x7e, 0x7e,
            ];
            let index = usize::from(op.code - 0x28);
            (1, &LOADS[index..index + 1])
        }
        0x36..=0x3e => (2, &[]),
        0xfc if matches!(op.arg, 10 | 11) => (3, &[]),
        0x45 | 0x50 | 0x40 | 0xa7 => (1, I32),
        0xac | 0xad => (1, I64),
        0x46..=0x5a | 0x6a..=0x78 => (2, I32),
        0x7c..=0x8a => (2, I64),
        _ => return None,
    })
}

fn record_operation(body: &Body<'_>, op: &Op, parameterized: bool, code: &mut Sequence, literals: &mut Vec<i64>) {
    if parameterized && matches!(op.code, 0x41 | 0x42) {
        // Zero is a compact placeholder of the correct Wasm type.
        signed_constant(code, op.code, 0);
        literals.push(op.arg);
    } else {
        code.copy(op, body.bytes_for(op));
    }
}

fn record_reference(
    m: &Module<'_>,
    op: &Op,
    kinds: &mut Vec<ReferenceKind>,
    operands: &mut Vec<usize>,
    code: &mut Sequence,
) -> bool {
    let index = op.arg as usize;
    let kind = match op.code {
        0x23 | 0x24 => ReferenceKind::Global(op.code, m.globals[index]),
        0x10 => ReferenceKind::Function(m.ids[index]),
        _ => return false,
    };
    kinds.push(kind);
    operands.push(index);
    indexed(code, op.code, 0);
    true
}

pub(super) fn operand_type(m: &Module<'_>, body: &Body<'_>, op: &Op, index: usize) -> Option<u8> {
    let arg = op.arg as usize;
    Some(match op.code {
        0x21 | 0x22 => body.locals[arg],
        0x24 => m.globals[arg],
        0x10 => m.signature(arg).0[index],
        0x11 => m.types[arg].0.get(index).copied().unwrap_or(0x7f),
        0x36..=0x3e if index == 1 => match op.code {
            0x37 | 0x3c..=0x3e => 0x7e,
            0x38 => 0x7d,
            0x39 => 0x7c,
            _ => 0x7f,
        },
        0x50..=0x5a | 0x7c..=0x8a | 0xa7 => 0x7e,
        0x28..=0x3e | 0x40 | 0x45..=0x4f | 0x6a..=0x78 | 0xac..=0xad | 0xfc => 0x7f,
        _ => return None,
    })
}

fn straight_fragments(
    m: &Module<'_>,
    parameterized: bool,
    use_inputs: bool,
    references: bool,
) -> IndexMap<Fragment, Vec<Site>> {
    let mut groups = IndexMap::<_, Vec<_>>::new();
    for (function, body) in m.bodies.iter().enumerate() {
        let effects: Vec<_> = body.ops.iter().map(|op| effect(m, body, op, parameterized)).collect();
        for (start, first) in body.ops.iter().enumerate() {
            if effects[start].is_none_or(|(pops, _)| (pops != 0) != use_inputs) {
                continue;
            }
            let mut stack = Vec::new();
            let mut inputs = Vec::new();
            let mut code = Sequence::default();
            let mut locals = Vec::new();
            let mut local_types = Vec::new();
            let mut reads = Vec::new();
            let mut writes = Vec::new();
            let mut literals = Vec::new();
            let mut kinds = Vec::new();
            let mut operands = Vec::new();
            for (n, op) in body.ops[start..].iter().take(100).enumerate() {
                let Some((pops, pushes)) = effects[start + n] else {
                    break;
                };
                if pops > stack.len() {
                    let missing = pops - stack.len();
                    if !use_inputs || inputs.len() + missing > 4 {
                        break;
                    }
                    let Some(needed) = (0..missing)
                        .map(|i| operand_type(m, body, op, i))
                        .collect::<Option<Vec<_>>>()
                    else {
                        break;
                    };
                    // These caller operands were below the inputs already consumed.
                    inputs.splice(..0, needed);
                    stack.clear();
                } else {
                    stack.truncate(stack.len() - pops);
                }
                stack.extend_from_slice(pushes);
                if let Some(local) = op.local() {
                    let index = locals
                        .iter()
                        .position(|&candidate| candidate == local)
                        .unwrap_or(locals.len());
                    if index == locals.len() {
                        if index == 16 {
                            break;
                        }
                        locals.push(local);
                        local_types.push(body.locals[local]);
                    }
                    if op.code == 0x20 && !reads.contains(&index) && !writes.contains(&index) {
                        reads.push(index);
                    }
                    if op.code != 0x20 && !writes.contains(&index) {
                        writes.push(index);
                    }
                    indexed(&mut code, op.code, index);
                } else if !references || !record_reference(m, op, &mut kinds, &mut operands, &mut code) {
                    record_operation(body, op, parameterized, &mut code, &mut literals);
                }
                if literals.len() > MAX_LITERALS {
                    break;
                }
                let result_limit = if parameterized { 4 } else { 1 };
                if (code.len() >= 16 || parameterized && op.range.end - first.range.start >= 16)
                    && stack.len() <= result_limit
                    && WINDOWS.contains(&(n + 1))
                    && (!references || (1..=24).contains(&kinds.len()))
                {
                    let key = Fragment {
                        // Nearby windows overlap. Store the key once and refer
                        // to the original instruction range via the site.
                        code: Sequence {
                            bytes: code.bytes.clone(),
                            ..Sequence::default()
                        },
                        local_types: local_types.clone(),
                        inputs: inputs.clone(),
                        results: stack.clone(),
                        reads: reads.clone(),
                        writes: writes.clone(),
                        exits: 0,
                        references: kinds.clone(),
                    };
                    groups.entry(key).or_default().push(Site {
                        function,
                        range: first.range.start..op.range.end,
                        locals: locals.clone(),
                        literals: literals.clone(),
                        exits: vec![],
                        exit_sites: vec![],
                        references: operands.clone(),
                    });
                }
            }
        }
    }
    groups
}

fn empty_label(m: &Module<'_>, label: &Op) -> bool {
    match label.arg {
        -64 => true,
        -4..=-1 => label.code == 0x03,
        t if t >= 0 => {
            let (params, results) = &m.types[t as usize];
            if label.code == 0x03 {
                params.is_empty()
            } else {
                results.is_empty()
            }
        }
        _ => false,
    }
}

fn encode_branch(out: &mut Sequence, opcode: u8, targets: &[usize]) {
    out.branch(opcode, targets);
}

fn label_ends(body: &Body<'_>) -> Vec<usize> {
    let mut ends = vec![0; body.ops.len()];
    let mut open = vec![];
    for (index, op) in body.ops.iter().enumerate() {
        match op.code {
            0x02..=0x04 => open.push(index),
            0x0b => {
                if let Some(start) = open.pop() {
                    ends[start] = index;
                }
            }
            _ => (),
        }
    }
    ends
}

// Canonicalize each external label by first use. The caller translates
// the helper's tag back to its own branch depth.
fn exit_slot(m: &Module<'_>, body: &Body<'_>, frames: &[usize], exits: &mut Vec<usize>, outer: usize) -> Option<usize> {
    let label = *frames.get(frames.len().checked_sub(outer + 1)?)?;
    if !empty_label(m, &body.ops[label]) {
        return None;
    }
    Some(exits.iter().position(|&existing| existing == outer).unwrap_or_else(|| {
        exits.push(outer);
        exits.len() - 1
    }))
}

fn destinations(body: &Body<'_>, frames: &[usize], ends: &[usize], exits: &[usize]) -> Vec<usize> {
    exits
        .iter()
        .map(|&exit| {
            let label = frames[frames.len() - 1 - exit];
            if body.ops[label].code == 0x03 {
                label + 1
            } else {
                ends[label] + 1
            }
        })
        .collect()
}

fn block_fragments(
    m: &Module<'_>,
    parameterized: bool,
    outward: bool,
    references: bool,
) -> IndexMap<Fragment, Vec<Site>> {
    let mut groups = IndexMap::<_, Vec<_>>::new();
    for (function, body) in m.bodies.iter().enumerate() {
        let ends = if outward { label_ends(body) } else { vec![] };
        let mut frames = vec![];
        for (b, end) in body.ops.iter().enumerate() {
            if matches!(end.code, 0x02..=0x04) {
                frames.push(b);
            }
            if end.code != 0x0b {
                continue;
            }
            let Some(a) = frames.pop() else { continue };
            let head = &body.ops[a];
            let range = head.range.start..end.range.end;
            if (!parameterized && head.code == 0x04) || !(64..=6000).contains(&range.len()) {
                continue;
            }
            let (mut inputs, results) = match head.arg {
                -64 => (vec![], vec![]),
                -4..=-1 => (vec![], vec![(128 + head.arg) as u8]),
                index if index >= 0 && (parameterized || m.types[index as usize].0.is_empty()) => {
                    m.types[index as usize].clone()
                }
                _ => continue,
            };
            if outward && (!results.is_empty() || head.code == 0x03) {
                continue;
            }
            if head.code == 0x04 {
                inputs.push(0x7f);
            }
            let mut locals = vec![];
            let mut code = Sequence::default();
            let mut writes = vec![];
            let mut literals = Vec::new();
            let mut depth = 0;
            let mut closed = true;
            let mut exits = Vec::new();
            let mut kinds = Vec::new();
            let mut operands = Vec::new();
            for op in &body.ops[a..=b] {
                if matches!(op.code, 0x0f | 0xd2) || op.uses_data() || (!parameterized && op.code == 0x11) {
                    closed = false;
                    break;
                }
                if op.branches().iter().any(|&target| target >= depth) {
                    if !outward {
                        closed = false;
                        break;
                    }
                    let targets = op
                        .branches()
                        .iter()
                        .map(|&target| {
                            let Some(outer) = target.checked_sub(depth) else {
                                return Some(target);
                            };
                            let id = exit_slot(m, body, &frames, &mut exits, outer)?;
                            Some(depth + id)
                        })
                        .collect::<Option<Vec<_>>>();
                    let Some(targets) = targets.filter(|_| exits.len() <= 8) else {
                        closed = false;
                        break;
                    };
                    encode_branch(&mut code, op.code, &targets);
                    continue;
                }
                match op.code {
                    0x02..=0x04 => depth += 1,
                    0x0b => depth -= 1,
                    _ => (),
                }
                if let Some(local) = op.local() {
                    let index = locals
                        .iter()
                        .position(|&candidate| candidate == local)
                        .unwrap_or(locals.len());
                    if index == locals.len() {
                        locals.push(local);
                    }
                    if op.code != 0x20 && !writes.contains(&index) {
                        writes.push(index);
                    }
                    indexed(&mut code, op.code, index);
                } else if !references || !record_reference(m, op, &mut kinds, &mut operands, &mut code) {
                    record_operation(body, op, parameterized, &mut code, &mut literals);
                }
            }
            let literal_limit = if outward { 256 } else { MAX_LITERALS };
            if closed
                && (!outward || !exits.is_empty())
                && (!references || (1..=512).contains(&kinds.len()))
                && locals.len() <= 32
                && literals.len() <= literal_limit
            {
                let key = Fragment {
                    code,
                    local_types: locals.iter().map(|&i| body.locals[i]).collect(),
                    reads: (0..locals.len()).collect(),
                    inputs,
                    results,
                    writes,
                    exits: exits.len(),
                    references: kinds,
                };
                groups.entry(key).or_default().push(Site {
                    function,
                    range,
                    locals,
                    literals,
                    exit_sites: destinations(body, &frames, &ends, &exits),
                    exits,
                    references: operands,
                });
            }
        }
    }
    groups
}

// Start at a control boundary and stop at another, possibly crossing
// complete nested blocks. Unlike a whole block, a region must supply all
// of its own operands. The validated block signature describes its net
// stack effect, including arguments consumed by an if.
fn region_effect<'a>(m: &'a Module<'_>, body: &'a Body<'_>, op: &Op) -> Option<(usize, &'a [u8])> {
    match op.code {
        0x02..=0x04 => {
            let (inputs, results): (usize, &[u8]) = match op.arg {
                -64 => (0, &[]),
                -1 => (0, &[0x7f]),
                -2 => (0, &[0x7e]),
                -3 => (0, &[0x7d]),
                -4 => (0, &[0x7c]),
                t if t >= 0 => (m.types[t as usize].0.len(), &m.types[t as usize].1),
                _ => return None,
            };
            Some((inputs + usize::from(op.code == 0x04), results))
        }
        0x0d => Some((1, &[])),
        _ => effect(m, body, op, true),
    }
}

fn region_fragments(m: &Module<'_>, references: bool) -> IndexMap<Fragment, Vec<Site>> {
    let mut groups = IndexMap::<_, Vec<_>>::new();
    for (function, body) in m.bodies.iter().enumerate() {
        let ops = &body.ops;
        let ends = label_ends(body);
        let mut frames = vec![];
        for (first, head) in ops.iter().enumerate() {
            if first > 0 {
                match ops[first - 1].code {
                    0x02..=0x04 => frames.push(first - 1),
                    0x0b => {
                        frames.pop();
                    }
                    0x05 | 0x0d => {}
                    _ => continue,
                }
            }
            let mut code = Sequence::default();
            let mut stack = vec![];
            let mut depth = 0;
            let mut locals = vec![];
            let mut writes = vec![];
            let mut exits = vec![];
            let mut literals = vec![];
            let mut kinds = vec![];
            let mut operands = vec![];
            // Bound work and the number of overlapping windows per start.
            let mut windows = 0;
            for (n, op) in ops[first..].iter().take(240).enumerate() {
                if depth == 0 {
                    let Some((take, give)) = region_effect(m, body, op) else {
                        break;
                    };
                    let Some(base) = stack.len().checked_sub(take) else {
                        break;
                    };
                    stack.truncate(base);
                    stack.extend_from_slice(give);
                }
                if matches!(op.code, 0x0f | 0xd2 | 0x0e) || op.uses_data() {
                    break;
                }
                if let Some(d) = op.branches().first().and_then(|t| t.checked_sub(depth)) {
                    let Some(slot) = exit_slot(m, body, &frames, &mut exits, d) else {
                        break;
                    };
                    if exits.len() > 4 {
                        break;
                    }
                    code.branch(op.code, &[depth + slot]);
                } else if let Some(s) = op.local() {
                    let slot = locals.iter().position(|&v| v == s).unwrap_or(locals.len());
                    if slot == locals.len() {
                        locals.push(s);
                    }
                    if locals.len() > 32 {
                        break;
                    }
                    if op.code != 0x20 && !writes.contains(&slot) {
                        writes.push(slot);
                    }
                    indexed(&mut code, op.code, slot);
                } else if !references || !record_reference(m, op, &mut kinds, &mut operands, &mut code) {
                    record_operation(body, op, true, &mut code, &mut literals);
                    if literals.len() > MAX_LITERALS {
                        break;
                    }
                }
                match op.code {
                    0x02..=0x04 => depth += 1,
                    0x0b => depth -= 1,
                    _ => {}
                }
                if depth != 0 || code.len() < 34 || stack.len() > 6 {
                    continue;
                }
                let next = ops[first + n + 1].code;
                if !matches!(op.code, 0x0b | 0x0d) && !matches!(next, 0x02..=0x05 | 0x0b | 0x0c | 0x0f) {
                    continue;
                }
                if windows == 16 {
                    break;
                }
                windows += 1;
                let key = Fragment {
                    code: Sequence {
                        bytes: code.bytes.clone(),
                        ..Sequence::default()
                    },
                    local_types: locals.iter().map(|&s| body.locals[s]).collect(),
                    inputs: vec![],
                    results: stack.clone(),
                    reads: (0..locals.len()).collect(),
                    writes: writes.clone(),
                    exits: exits.len(),
                    references: kinds.clone(),
                };
                groups.entry(key).or_default().push(Site {
                    function,
                    range: head.range.start..op.range.end,
                    locals: locals.clone(),
                    literals: literals.clone(),
                    exits: exits.clone(),
                    exit_sites: destinations(body, &frames, &ends, &exits),
                    references: operands.clone(),
                });
            }
        }
    }
    groups
}

pub(super) fn regions<'a>(m: &Module<'a>) -> Result<(Module<'a>, Value)> {
    extract(m, Shape::Regions, true, true)
}
pub(super) fn referenced_regions<'a>(m: &Module<'a>) -> Result<(Module<'a>, Value)> {
    extract(m, Shape::ReferencedRegions, true, true)
}

fn score(key: &Fragment, sites: &[Site], blocks: bool) -> isize {
    sites
        .iter()
        .map(|site| {
            let transfers = if blocks {
                2 * (site.locals.len() + key.writes.len())
            } else {
                key.reads
                    .iter()
                    .chain(&key.writes)
                    .map(|&i| 1 + leb_size(site.locals[i]))
                    .sum()
            };
            site.range.len() as isize - (3 + transfers) as isize
        })
        .sum::<isize>()
        - (key.code.len() + 2 * key.writes.len() + if blocks { 20 } else { 14 }) as isize
}

enum Literal {
    Fixed(i64),
    Argument(usize),
}

#[derive(Default)]
struct Literals {
    slots: Vec<Literal>,
    arguments: Vec<(u8, usize)>,
}

impl Literals {
    fn collect(key: &Fragment, sites: &[Site]) -> Result<Self> {
        if sites[0].literals.is_empty() {
            return Ok(Self::default());
        }
        let ops = &key.code.ops;
        let mut output = Self::default();
        for (column, op) in ops.iter().filter(|op| matches!(op.code, 0x41 | 0x42)).enumerate() {
            let constant = sites[0].literals[column];
            let ty = op.constant_type().unwrap();
            if sites.iter().all(|site| site.literals[column] == constant) {
                output.slots.push(Literal::Fixed(constant));
                continue;
            }
            let index = output
                .arguments
                .iter()
                .position(|&(previous_ty, previous)| {
                    previous_ty == ty
                        && sites
                            .iter()
                            .all(|site| site.literals[previous] == site.literals[column])
                })
                .unwrap_or_else(|| {
                    output.arguments.push((ty, column));
                    output.arguments.len() - 1
                });
            output.slots.push(Literal::Argument(index));
        }
        Ok(output)
    }
}

enum Reference {
    Fixed(usize),
    Selected { argument: usize, accessor: usize },
}

#[derive(Default)]
struct References {
    operations: Vec<Reference>,
    selectors: Vec<Vec<usize>>,
}

impl References {
    fn collect(m: &Module<'_>, key: &Fragment, sites: &[Site], accessors: &mut Accessors, first: usize) -> Self {
        let mut output = Self::default();
        let previous = accessors.len();
        for (column, &kind) in key.references.iter().enumerate() {
            let value = sites[0].references[column];
            if sites.iter().all(|site| site.references[column] == value) {
                output.operations.push(Reference::Fixed(value));
                continue;
            }
            let mut accessor = 0;
            let selectors = sites
                .iter()
                .map(|site| {
                    let value = site.references[column];
                    let next = first + accessors.len() - previous;
                    let (function, selector) = match kind {
                        ReferenceKind::Global(opcode, ty) => accessors.selector(opcode, ty, value, next),
                        ReferenceKind::Function(ty) => accessors.callee(&m.types[ty], value, next),
                    };
                    accessor = function;
                    selector
                })
                .collect::<Vec<_>>();
            let argument = output
                .selectors
                .iter()
                .position(|values| *values == selectors)
                .unwrap_or_else(|| {
                    output.selectors.push(selectors);
                    output.selectors.len() - 1
                });
            output.operations.push(Reference::Selected { argument, accessor });
        }
        output
    }
}

fn helper(
    key: &Fragment,
    literals: &Literals,
    references: &References,
    reads: &[usize],
    writes: &[usize],
) -> Result<(Signature, Sequence)> {
    let mut order = reads.to_vec();
    order.extend((0..key.local_types.len()).filter(|i| !reads.contains(i)));
    let extra_parameters = literals.arguments.len() + references.selectors.len();
    let local = |index: usize| {
        let index = order.iter().position(|&i| i == index).unwrap();
        key.inputs.len() + index + if index < reads.len() { 0 } else { extra_parameters }
    };
    let mut types: Vec<_> = order[reads.len()..].iter().map(|&i| key.local_types[i]).collect();
    // On early exits the fallthrough values do not exist. Zero-initialized
    // locals supply padding below the tag, discarded by the caller's branch.
    // On fallthrough keep the actual results across the tag-producing block.
    let temp = key.inputs.len() + extra_parameters + order.len();
    let stash = key.exits != 0 && !key.results.is_empty();
    if stash {
        types.extend_from_slice(&key.results);
        types.push(0x7f);
    }
    let mut body = Sequence::outlined(types);
    if key.exits != 0 {
        signed_constant(&mut body, 2, -1); // Select an i32 continuation tag.
        for _ in 0..key.exits {
            signed_constant(&mut body, 2, -64);
        }
    }
    for i in 0..key.inputs.len() {
        indexed(&mut body, 0x20, i);
    }
    let mut slots = literals.slots.iter();
    let mut reference_ops = references.operations.iter();
    for op in &key.code.ops {
        if let Some(index) = op.local() {
            indexed(&mut body, op.code, local(index));
        } else if !literals.slots.is_empty() && matches!(op.code, 0x41 | 0x42) {
            match *slots.next().unwrap() {
                Literal::Fixed(value) => signed_constant(&mut body, op.code, value),
                Literal::Argument(index) => indexed(&mut body, 0x20, key.inputs.len() + reads.len() + index),
            }
        } else if !key.references.is_empty() && matches!(op.code, 0x10 | 0x23 | 0x24) {
            match *reference_ops.next().unwrap() {
                Reference::Fixed(value) => indexed(&mut body, op.code, value),
                Reference::Selected { argument, accessor } => {
                    let index = key.inputs.len() + reads.len() + literals.arguments.len() + argument;
                    indexed(&mut body, 0x20, index);
                    indexed(&mut body, 0x10, accessor);
                }
            }
        } else {
            body.copy(op, &key.code.bytes[op.range.clone()]);
        }
    }
    if key.exits != 0 {
        if stash {
            for i in (0..key.results.len()).rev() {
                indexed(&mut body, 0x21, temp + i);
            }
        }
        signed_constant(&mut body, 0x41, 0); // Ordinary fallthrough.
        indexed(&mut body, 0x0c, key.exits);
        for exit in 1..=key.exits {
            body.push(0x0b);
            signed_constant(&mut body, 0x41, exit as i64);
            if exit != key.exits {
                indexed(&mut body, 0x0c, key.exits - exit);
            }
        }
        body.push(0x0b);
        if stash {
            indexed(&mut body, 0x21, temp + key.results.len());
            for i in 0..=key.results.len() {
                indexed(&mut body, 0x20, temp + i);
            }
        }
    }
    for index in writes {
        indexed(&mut body, 0x20, local(*index));
    }
    body.push(0x0b);
    let params = key
        .inputs
        .iter()
        .copied()
        .chain(reads.iter().map(|&i| key.local_types[i]))
        .chain(literals.arguments.iter().map(|&(ty, _)| ty))
        .chain(std::iter::repeat_n(0x7f, references.selectors.len()))
        .collect();
    let results = key
        .results
        .iter()
        .copied()
        .chain((key.exits != 0).then_some(0x7f))
        .chain(writes.iter().map(|&i| key.local_types[i]))
        .collect();
    Ok(((params, results), body))
}

#[derive(Clone, Copy)]
enum Shape {
    Regions,
    ReferencedRegions,
    Linear,
    Stack,
    Block,
    Branching,
    ReferencedBranches,
    ReferencedLinear,
    ReferencedStack,
    ReferencedBlocks,
}

fn extract<'a>(
    m: &Module<'a>,
    shape: Shape,
    parameterized: bool,
    project_writes: bool,
) -> Result<(Module<'a>, Value)> {
    let references = matches!(
        shape,
        Shape::ReferencedRegions
            | Shape::ReferencedBranches
            | Shape::ReferencedLinear
            | Shape::ReferencedStack
            | Shape::ReferencedBlocks
    );
    let region = matches!(shape, Shape::Regions | Shape::ReferencedRegions);
    let outward = region || matches!(shape, Shape::Branching | Shape::ReferencedBranches);
    let blocks = outward || matches!(shape, Shape::Block | Shape::ReferencedBlocks);
    let groups = if region {
        region_fragments(m, references)
    } else if blocks {
        block_fragments(m, parameterized, outward, references)
    } else {
        straight_fragments(
            m,
            parameterized,
            matches!(shape, Shape::Stack | Shape::ReferencedStack),
            references,
        )
    };
    let mut ranked: Vec<_> = groups
        .into_iter()
        .filter_map(|(key, sites)| {
            let gain = score(&key, &sites, blocks);
            (sites.len() > 1 && gain > 2).then_some((gain, key, sites))
        })
        .collect();
    if ranked.is_empty() && region {
        return Ok((m.clone(), json!({"helpers":0,"sites":0})));
    }
    ranked.sort_by_key(|entry| std::cmp::Reverse(entry.0));
    let mut rewrite = Rewrite::new(m);
    let live = project_writes.then(|| {
        m.bodies
            .iter()
            .map(|body| super::locals::live_sets(body).1)
            .collect::<Vec<_>>()
    });
    let live_write = |site: &Site, write: usize| {
        let Some(live) = &live else { return true };
        let next = m.bodies[site.function]
            .ops
            .partition_point(|op| op.range.start < site.range.end);
        std::iter::once(next)
            .chain(site.exit_sites.iter().copied())
            .any(|next| {
                live[site.function]
                    .get(next)
                    .is_some_and(|values| values.bit(site.locals[write] as u64))
            })
    };
    let live_read = |site: &Site, read: usize| {
        let Some(live) = &live else { return true };
        let start = m.bodies[site.function]
            .ops
            .partition_point(|op| op.range.start < site.range.start);
        live[site.function][start].bit(site.locals[read] as u64)
    };
    let mut occupied: Vec<_> = m.bodies.iter().map(|b| vec![false; b.bytes.len()]).collect();
    let mut count = 0;
    let mut variable_operands = 0;
    let mut stack_parameters = 0;
    let mut projected_writes = 0;
    let mut projected_reads = 0;
    let mut exit_count = 0;
    let mut accessors = Accessors::default();
    let mut accessor_cost = 0;
    let mut selector_count = 0;
    for (_, mut key, sites) in ranked {
        let mut ends = HashMap::new();
        let viable: Vec<_> = sites
            .into_iter()
            .filter(|site| {
                if site.range.start < *ends.get(&site.function).unwrap_or(&0)
                    || occupied[site.function][site.range.clone()].contains(&true)
                {
                    return false;
                }
                ends.insert(site.function, site.range.end);
                true
            })
            .collect();
        if viable.len() < 2 || score(&key, &viable, blocks) < if blocks { 24 } else { 12 } {
            continue;
        }
        if !blocks || region {
            // Only materialize the normalized instructions for viable groups.
            // The original body is immutable throughout candidate selection.
            let site = &viable[0];
            let source = &m.bodies[site.function];
            let first = source.ops.partition_point(|op| op.range.start < site.range.start);
            let mut sequence = Sequence::default();
            let mut depth = 0;
            for op in source.ops[first..]
                .iter()
                .take_while(|op| op.range.start < site.range.end)
            {
                if let Some(local) = op.local() {
                    let index = site
                        .locals
                        .iter()
                        .position(|&slot| slot == local)
                        .expect("recorded local");
                    indexed(&mut sequence, op.code, index);
                } else if region && op.branches().first().is_some_and(|&v| v >= depth) {
                    let slot = site.exits.iter().position(|&d| d + depth == op.branches()[0]).unwrap();
                    sequence.branch(op.code, &[depth + slot]);
                } else if references && matches!(op.code, 0x10 | 0x23 | 0x24) {
                    indexed(&mut sequence, op.code, 0);
                } else if parameterized && matches!(op.code, 0x41 | 0x42) {
                    signed_constant(&mut sequence, op.code, 0);
                } else {
                    sequence.copy(op, source.bytes_for(op));
                }
                match op.code {
                    0x02..=0x04 => depth += 1,
                    0x0b => depth -= 1,
                    _ => {}
                }
            }
            debug_assert_eq!(sequence.bytes, key.code.bytes);
            key.code = sequence;
        }
        let literals = Literals::collect(&key, &viable)?;
        if outward && literals.arguments.len() > MAX_LITERALS {
            continue;
        }
        let reads: Vec<_> = key
            .reads
            .iter()
            .copied()
            .filter(|&read| !outward || viable.iter().any(|site| live_read(site, read)))
            .collect();
        let writes: Vec<_> = key
            .writes
            .iter()
            .copied()
            .filter(|&write| viable.iter().any(|site| live_write(site, write)))
            .collect();
        let mut proposed = accessors.clone();
        let first = m.ids.len() + rewrite.helpers.len();
        let bindings = References::collect(m, &key, &viable, &mut proposed, first);
        if references && !(1..=96).contains(&bindings.selectors.len()) {
            continue;
        }
        let (signature, body) = helper(&key, &literals, &bindings, &reads, &writes)?;
        let new_accessors = proposed.len() - accessors.len();
        let function = first + new_accessors;
        let proposed_cost = proposed.cost();
        let dispatch = (vec![0x7f], vec![]);
        let dispatch_id = rewrite
            .types
            .iter()
            .position(|ty| *ty == dispatch)
            .unwrap_or(rewrite.types.len());
        let needs_dispatch_type = key.exits > 1 && dispatch_id == rewrite.types.len();
        let replacements: Vec<_> = viable
            .into_iter()
            .enumerate()
            .map(|(site_index, site)| {
                let mut call = Sequence::default();
                for &i in &reads {
                    indexed(&mut call, 0x20, site.locals[i]);
                }
                for &(ty, column) in &literals.arguments {
                    signed_constant(&mut call, if ty == 0x7f { 0x41 } else { 0x42 }, site.literals[column]);
                }
                for selectors in &bindings.selectors {
                    signed_constant(&mut call, 0x41, selectors[site_index] as i64);
                }
                indexed(&mut call, 0x10, function);
                for &i in writes.iter().rev() {
                    if live_write(&site, i) {
                        indexed(&mut call, 0x21, site.locals[i]);
                    } else {
                        call.push(0x1a);
                    }
                }
                match site.exits.as_slice() {
                    [] => (),
                    &[exit] => indexed(&mut call, 0x0d, exit),
                    exits => {
                        // The dispatch block carries the tag as its operand.
                        // Its own label is the normal continuation.
                        signed_constant(&mut call, 0x02, dispatch_id as i64);
                        let targets: Vec<_> = std::iter::once(0)
                            .chain(exits.iter().map(|&exit| exit + 1))
                            .chain(std::iter::once(0))
                            .collect();
                        encode_branch(&mut call, 0x0e, &targets);
                        call.push(0x0b);
                    }
                }
                (site, call)
            })
            .collect();
        if blocks || parameterized {
            let (id, type_cost) = rewrite.types.iter().position(|ty| *ty == signature).map_or_else(
                || {
                    let mut entry = vec![];
                    type_entry(&mut entry, &signature);
                    (
                        rewrite.types.len() + usize::from(needs_dispatch_type) + new_accessors,
                        entry.len(),
                    )
                },
                |i| (i, 0),
            );
            let gain = replacements
                .iter()
                .map(|(s, c)| s.range.len() as isize - c.len() as isize)
                .sum::<isize>()
                - (body.len() + leb_size(body.len()) + leb_size(id) + type_cost + proposed_cost - accessor_cost
                    + if needs_dispatch_type { 4 } else { 0 }) as isize;
            if gain < if blocks { 24 } else { 12 } {
                continue;
            }
        }
        if needs_dispatch_type {
            rewrite.types.push(dispatch);
        }
        proposed.install_new(accessors.len(), &mut rewrite);
        accessors = proposed;
        accessor_cost = proposed_cost;
        selector_count += bindings.selectors.len();
        rewrite.push_helper(signature, body);
        variable_operands += literals.arguments.len();
        stack_parameters += key.inputs.len();
        projected_writes += key.writes.len() - writes.len();
        projected_reads += key.reads.len() - reads.len();
        exit_count += key.exits;
        for (site, call) in replacements {
            occupied[site.function][site.range.clone()].fill(true);
            rewrite.edits[site.function].push((site.range, call));
            count += 1;
        }
    }
    accessors.finish(m, &mut rewrite);
    let mut report = json!({ "helpers": rewrite.helpers.len() - accessors.len(), "sites": count });
    if parameterized {
        report["literal_parameters"] = variable_operands.into();
        report["stack_parameters"] = stack_parameters.into();
    }
    if project_writes {
        report["projected_writes"] = projected_writes.into();
    }
    if outward {
        report["external_exits"] = exit_count.into();
        report["projected_reads"] = projected_reads.into();
    }
    if references {
        report["reference_selectors"] = selector_count.into();
        report["reference_dispatchers"] = accessors.len().into();
        report["reference_dispatcher_bytes"] = accessor_cost.into();
    }
    Ok((rewrite.apply(m)?, report))
}

pub(super) fn straight<'a>(m: &Module<'a>) -> Result<(Module<'a>, Value)> {
    extract(m, Shape::Linear, false, false)
}
pub(super) fn blocks<'a>(m: &Module<'a>) -> Result<(Module<'a>, Value)> {
    extract(m, Shape::Block, false, false)
}

pub(super) fn parameterized<'a>(m: &Module<'a>) -> Result<(Module<'a>, Value)> {
    extract(m, Shape::Linear, true, false)
}

pub(super) fn projected<'a>(m: &Module<'a>) -> Result<(Module<'a>, Value)> {
    extract(m, Shape::Linear, true, true)
}

pub(super) fn stack_inputs<'a>(m: &Module<'a>) -> Result<(Module<'a>, Value)> {
    extract(m, Shape::Stack, true, true)
}

pub(super) fn parameterized_blocks<'a>(m: &Module<'a>) -> Result<(Module<'a>, Value)> {
    extract(m, Shape::Block, true, false)
}

pub(super) fn branching_blocks<'a>(m: &Module<'a>) -> Result<(Module<'a>, Value)> {
    extract(m, Shape::Branching, true, true)
}

pub(super) fn referenced_branches<'a>(m: &Module<'a>) -> Result<(Module<'a>, Value)> {
    extract(m, Shape::ReferencedBranches, true, true)
}

pub(super) fn referenced_linear<'a>(m: &Module<'a>) -> Result<(Module<'a>, Value)> {
    extract(m, Shape::ReferencedLinear, true, true)
}

pub(super) fn referenced_stack<'a>(m: &Module<'a>) -> Result<(Module<'a>, Value)> {
    extract(m, Shape::ReferencedStack, true, true)
}

pub(super) fn referenced_blocks<'a>(m: &Module<'a>) -> Result<(Module<'a>, Value)> {
    extract(m, Shape::ReferencedBlocks, true, true)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn shares_external_branches_and_preserves_live_writes() {
        let mut source = String::from(
            r#"(module
            (import "host" "tick" (func $tick (param i32)))"#,
        );
        for index in 0..4 {
            let arithmetic = "(local.get $value) (i32.const 3) (i32.add) (local.set $value)".repeat(16);
            let (open, close) = if index % 2 == 0 { ("", "") } else { ("(block", ")") };
            source.push_str(&format!(
                r#"(func (export "variant{index}")
                (param $choice i32) (result i32) (local $value i32)
                (local.set $value (i32.const 10))
                (block $outer
                  (block $inner
                    {open}
                    (block $region
                      (call $tick (i32.const 100))
                      {arithmetic}
                      (block $inside
                        (br_table $inside $inner $inside (local.get $choice)))
                      (local.set $value (i32.add (local.get $value) (i32.const 20)))
                      (call $tick (i32.const 200))
                      (br_if $outer (i32.eq (local.get $choice) (i32.const 2)))
                      (local.set $value (i32.add (local.get $value) (i32.const 30))))
                    {close}
                    (call $tick (i32.const 300))
                    (return (local.get $value)))
                  (call $tick (i32.const 400))
                  (return (local.get $value)))
                (call $tick (i32.const 500))
                (local.get $value))"#
            ));
        }
        source.push(')');
        let input = wat::parse_str(source).unwrap();
        let module = Module::parse(&input).unwrap();
        let (output, report) = branching_blocks(&module).unwrap();
        let output = output.encode();
        super::super::validate(&output).unwrap();
        assert_eq!(report["helpers"], 1, "{report}");
        assert_eq!(report["sites"], 4, "{report}");
        assert!(report["external_exits"].as_u64().unwrap() >= 2, "{report}");
        assert!(output.len() < input.len());
        if let Some(directory) = std::env::var_os("CHIBURU_SCALAR_SHARING_TEST_OUTPUT") {
            let directory = std::path::PathBuf::from(directory);
            std::fs::write(directory.join("branch-sharing-input.wasm"), input).unwrap();
            std::fs::write(directory.join("branch-sharing-output.wasm"), output).unwrap();
        }
    }

    #[test]
    fn shares_typed_branches_with_different_literals_and_indirect_calls() {
        let mut source = String::from(
            r#"(module
            (type $step (func (param i32) (result i32)))
            (table 2 funcref)
            (elem (i32.const 0) $first $second)
            (func $first (type $step) (local.get 0) (i32.const 7) (i32.add))
            (func $second (type $step) (local.get 0) (i32.const 5) (i32.sub))"#,
        );
        for index in 0..4 {
            let literal = 1000 + 60 * index;
            let sum = "(local.get 0) (i32.add)".repeat(16);
            let xor = "(local.get 0) (i32.xor)".repeat(16);
            source.push_str(&format!(
                r#"(func (export "variant{index}")
                (param i32 i32 i32) (result i32)
                (local.get 0) (local.get 1)
                (if (param i32) (result i32)
                  (then (local.get 2) (call_indirect (type $step))
                        (i32.const {literal}) (i32.add) {sum})
                  (else (i32.const {literal}) (i32.sub) {xor})))"#
            ));
        }
        source.push(')');
        let input = wat::parse_str(source).unwrap();
        let module = Module::parse(&input).unwrap();
        let (output, report) = parameterized_blocks(&module).unwrap();
        let output = output.encode();
        super::super::validate(&output).unwrap();
        assert_eq!(report["helpers"], 1);
        assert_eq!(report["literal_parameters"], 1);
        assert_eq!(report["stack_parameters"], 2);
        assert!(output.len() < input.len());
        if let Some(directory) = std::env::var_os("CHIBURU_SCALAR_SHARING_TEST_OUTPUT") {
            let directory = std::path::PathBuf::from(directory);
            std::fs::write(directory.join("outlined-branches-input.wasm"), input).unwrap();
            std::fs::write(directory.join("outlined-branches-output.wasm"), output).unwrap();
        }
    }
    #[test]
    fn shares_referenced_branches_and_preserves_host_observation() {
        let mut source = String::from(
            r#"(module
            (import "host" "tick" (func $tick (param i32)))"#,
        );
        for index in 0..16 {
            source.push_str(&format!(
                r#"(global $g{index} (export "g{index}") (mut i64) (i64.const 0))
                (func $step{index} (param i64) (result i64)
                  (i64.add (local.get 0) (i64.const {})))"#,
                index + 1
            ));
        }
        for index in 0..16 {
            let increment =
                format!("(global.set $g{index} (i64.add (global.get $g{index}) (i64.const 1)))").repeat(16);
            source.push_str(&format!(
                r#"(func (export "variant{index}") (param $choice i32) (result i64)
                (block $outer
                  (block $region
                    {increment}
                    (global.set $g{index} (call $step{index} (global.get $g{index})))
                    (call $tick (i32.const {index}))
                    (br_if $outer (i32.eq (local.get $choice) (i32.const 1)))
                    (if (i32.eq (local.get $choice) (i32.const 2)) (then unreachable))))
                (global.get $g{index}))"#
            ));
        }
        source.push(')');
        let input = wat::parse_str(source).unwrap();
        let module = Module::parse(&input).unwrap();
        let (output, report) = referenced_branches(&module).unwrap();
        let output = output.encode();
        super::super::validate(&output).unwrap();
        assert!(report["helpers"].as_u64().unwrap() > 0, "{report}");
        assert!(report["reference_dispatchers"].as_u64().unwrap() >= 3, "{report}");
        assert!(report["external_exits"].as_u64().unwrap() > 0, "{report}");
        assert!(
            output.len() < input.len(),
            "{} >= {}; {report}",
            output.len(),
            input.len()
        );
        if let Some(directory) = std::env::var_os("CHIBURU_SCALAR_SHARING_TEST_OUTPUT") {
            let directory = std::path::PathBuf::from(directory);
            std::fs::write(directory.join("reference-sharing-input.wasm"), input).unwrap();
            std::fs::write(directory.join("reference-sharing-output.wasm"), output).unwrap();
        }
    }
}
