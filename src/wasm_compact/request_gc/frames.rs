//! Pass a wide tuple of private i32 inputs and their matching return values
//! as a fresh activation-local WasmGC array, never stored on RubyState.
use super::*;
use std::{collections::BTreeMap, ops::Range};

// A frame allocation has a fixed cost. Keep ordinary tuples on the stack.
const MIN_WIDTH: usize = 16;

pub(super) fn fresh(b: &Body<'_>, site: usize) -> bool {
    b.ops[site + 1].code == 0x1a
}

#[derive(Default)]
pub(super) struct Frame {
    slots: Vec<Option<u32>>, // columns from the trailing parameter, in reverse order
    pub(super) width: u32,
    pub(super) transfers: BTreeMap<usize, u32>,
    pub(super) ignored: BTreeSet<usize>,
    pub(super) locals: Vec<u32>,
}

impl Frame {
    pub(super) fn active(&self) -> bool {
        self.width > 0
    }
    pub(super) fn slot(&self, i: usize, len: usize) -> Option<u32> {
        self.slots.get(len - 1 - i).copied().flatten()
    }
    pub(super) fn count(&self) -> u32 {
        self.slots.iter().flatten().count() as u32
    }
}

#[derive(Default)]
struct Column {
    links: Vec<usize>,
    invalid: bool,
    saved_bytes: i64,
    function: usize,
    offset: usize,
}

// Only direct, private functions with a common epilogue are eligible.
// Number columns from the right, so ordinary inputs and results can have
// different arities. Every projected output must be its input local.
fn tail(m: &Module<'_>, id: usize, b: &Body<'_>) -> usize {
    let (params, results) = m.signature(id);
    if params.len().min(results.len()) < MIN_WIDTH {
        return 0;
    }
    let mut depth = 0;
    for op in &b.ops {
        match op.code {
            0x02..=0x04 => depth += 1,
            0x0b if depth != 0 => depth -= 1,
            0x0f => return 0,
            _ if op.branches().contains(&depth) => return 0,
            _ => {}
        }
    }
    b.ops
        .iter()
        .rev()
        .skip(1)
        .zip(params.iter().rev())
        .zip(results.iter().rev())
        .enumerate()
        .take_while(|(j, ((op, p), r))| {
            op.code == 0x20 && op.arg as usize + j + 1 == params.len() && **p == 0x7f && **r == 0x7f
        })
        .count()
}

pub(super) fn plan(m: &Module<'_>) -> Result<Vec<Frame>> {
    let mut frames = Vec::new();
    frames.resize_with(m.ids.len(), Frame::default);
    let Some(pinned) = m.pinned_signatures()? else {
        return Ok(frames);
    };
    let mut columns = vec![];
    let mut tails = vec![0..0; m.ids.len()];
    for (i, b) in m.bodies.iter().enumerate() {
        let id = i + m.imports;
        if pinned[id] {
            continue;
        }
        let n = tail(m, id, b);
        if n < MIN_WIDTH {
            continue;
        }
        tails[id] = columns.len()..columns.len() + n;
        columns.extend((0..n).map(|offset| Column {
            function: id,
            offset,
            ..Column::default()
        }));
    }
    if columns.is_empty() {
        return Ok(frames);
    }
    estimate_accesses(m, &tails, &mut columns);
    connect(m, &tails, &mut columns);
    assign(m, &tails, &columns, &mut frames);
    project(m, &mut frames);
    Ok(frames)
}

// Estimate the byte saving for a whole forwarding component. With
// single-byte indices, a read costs local.get, i32.const, array.get.
// A write also moves its value through a temporary, and a tee reloads it.
// The final decision still compares the encoded modules.
const READ: i64 = 2 + 2 + 3;
const WRITE: i64 = READ + 2 + 2;

fn estimate_accesses(m: &Module<'_>, tails: &[Range<usize>], columns: &mut [Column]) {
    for (i, b) in m.bodies.iter().enumerate() {
        let tail = &tails[m.imports + i];
        if tail.is_empty() {
            continue;
        }
        let end = b.ops.len() - 1;
        for (col, get) in tail.clone().zip(b.ops[..end].iter().rev()) {
            columns[col].saved_bytes = get.range.len() as i64;
        }
        for op in &b.ops[..end - tail.len()] {
            let Some(slot) = op.local() else { continue };
            let Some(offset) = b.arity.checked_sub(slot + 1).filter(|&k| k < tail.len()) else {
                continue;
            };
            let cost = match op.code {
                0x20 => READ,
                0x21 => WRITE,
                _ => WRITE + 2,
            };
            columns[tail.start + offset].saved_bytes += op.range.len() as i64 - cost;
        }
    }
}

// A root call supplies zero and discards all projected results. A nested
// call reads each argument from the very slot that receives its result.
// Require contiguous pure input and output sequences and reject duplicate
// destinations. No caller can observe an update before the callee returns.
fn connect(m: &Module<'_>, tails: &[Range<usize>], columns: &mut [Column]) {
    for (f, b) in m.bodies.iter().enumerate() {
        let src = f + m.imports;
        if !b
            .ops
            .iter()
            .any(|op| op.code == 0x10 && !tails[op.arg as usize].is_empty())
        {
            continue;
        }
        let mut written = vec![false; b.locals.len()];
        for op in &b.ops {
            if matches!(op.code, 0x21 | 0x22) {
                written[op.arg as usize] = true;
            }
        }
        for (i, op) in b.ops.iter().enumerate().filter(|(_, op)| op.code == 0x10) {
            let dst = op.arg as usize;
            if tails[dst].is_empty() {
                continue;
            }
            let fresh = fresh(b, i);
            let mut seen = BTreeSet::new();
            let mut args = b.ops[..i].iter().rev().zip(&b.ops[i + 1..]);
            let mut contiguous = true;
            for col in tails[dst].clone() {
                let Some((get, put)) = args.next() else {
                    columns[col].invalid = true;
                    continue;
                };
                if fresh {
                    columns[col].saved_bytes += (get.range.len() + put.range.len()) as i64;
                    contiguous &= put.code == 0x1a && matches!(get.code, 0x20 | 0x41);
                    if !contiguous
                        || !(get.code == 0x41 && get.arg == 0
                            || get.code == 0x20 && get.arg as usize >= b.arity && !written[get.arg as usize])
                    {
                        columns[col].invalid = true;
                    }
                } else {
                    contiguous &= put.code == 0x21 && get.code == 0x20 && get.arg == put.arg && seen.insert(get.arg);
                    if !contiguous || !(b.arity - tails[src].len()..b.arity).contains(&(get.arg as usize)) {
                        columns[col].invalid = true;
                    } else {
                        let caller = tails[src].start + (b.arity - 1 - get.arg as usize);
                        // Both operations disappear instead of accessing the array.
                        columns[caller].saved_bytes += READ + WRITE;
                        columns[caller].links.push(col);
                        columns[col].links.push(caller);
                    }
                }
            }
        }
    }
}

// A field has the same index at both ends of every forwarding edge, even
// in recursive components. Distinct locals of one function must never
// alias. Reject the entire connected component on a single bad use.
fn assign(m: &Module<'_>, tails: &[Range<usize>], columns: &[Column], frames: &mut [Frame]) {
    let mut seen = vec![false; columns.len()];
    for first in 0..columns.len() {
        if seen[first] {
            continue;
        }
        let mut vars = BTreeMap::new();
        let mut saved_bytes = 0;
        let mut invalid = false;
        let mut todo = vec![first];
        while let Some(i) = todo.pop() {
            if std::mem::replace(&mut seen[i], true) {
                continue;
            }
            let c = &columns[i];
            saved_bytes += c.saved_bytes;
            invalid |= c.invalid || vars.insert(c.function, c.offset).is_some();
            todo.extend(c.links.iter().copied());
        }
        if invalid || saved_bytes <= 0 {
            continue;
        }
        // Each forwarded callee gets a subset of the caller's fields.
        // Unrelated activation trees can reuse field numbers.
        let idx = vars.keys().map(|id| frames[*id].width).max().unwrap();
        for (id, k) in vars {
            let frame = &mut frames[id];
            frame.width = idx + 1;
            frame.slots.resize(tails[id].len(), None);
            frame.slots[k] = Some(idx);
            frame.ignored.insert(m.bodies[id - m.imports].ops.len() - 2 - k);
        }
    }
}

// Leave all other argument expressions and stores in evaluation order.
fn project(m: &Module<'_>, frames: &mut [Frame]) {
    for (i, b) in m.bodies.iter().enumerate() {
        let src = i + m.imports;
        if frames[src].active() {
            let mut next = 0;
            frames[src].locals = (0..b.arity)
                .map(|k| {
                    let n = next;
                    if frames[src].slot(k, b.arity).is_none() {
                        next += 1;
                    }
                    n
                })
                .collect();
        }
        for (k, op) in b.ops.iter().enumerate().filter(|(_, op)| op.code == 0x10) {
            let dst = op.arg as usize;
            for j in 0..frames[dst].slots.len() {
                if frames[dst].slots[j].is_some() {
                    frames[src].ignored.insert(k - 1 - j);
                    frames[src].ignored.insert(k + 1 + j);
                }
            }
        }
    }
}

// Reuse adjacent frame reads and writes with the same slot order.
// The frame is always the last argument. A sequence of local.set takes
// its first value from the top, so its value parameters run in reverse.
pub(super) fn share_transfers(m: &Module<'_>, frames: &mut [Frame], lower: &mut Lower, array: u32) {
    let mut groups = BTreeMap::<(u8, Vec<u32>), Vec<(usize, usize)>>::new();
    for (i, b) in m.bodies.iter().enumerate() {
        let id = i + m.imports;
        let frame = &frames[id];
        if !frame.active() {
            continue;
        }
        let mut pos = 0;
        while pos < b.ops.len() {
            let code = b.ops[pos].code;
            let start = pos;
            let mut slots = vec![];
            if matches!(code, 0x20 | 0x21) {
                for op in b.ops[start..].iter().take(64) {
                    if op.code != code || frame.ignored.contains(&pos) || op.arg as usize >= b.arity {
                        break;
                    }
                    let Some(slot) = frame.slot(op.arg as usize, b.arity) else {
                        break;
                    };
                    slots.push(slot);
                    pos += 1;
                }
            }
            if slots.len() >= 2 {
                groups.entry((code, slots)).or_default().push((id, start));
            }
            pos = pos.max(start + 1);
        }
    }
    for ((code, slots), sites) in groups {
        let n = slots.len();
        let read = code == 0x20;
        // Budget a frame load and a call at each site, plus the new
        // signature and body header. Keep short, rare runs in line.
        let cost = if read { READ } else { WRITE } as usize;
        let savings = (sites.len() - 1) * n * cost;
        if savings <= sites.len() * 6 + n + 12 {
            continue;
        }
        let mut body = Function::new([]);
        let mut values = vec![I32; n];
        let storage = reference(array);
        let helper = if read {
            for slot in slots {
                emit(
                    &mut body,
                    &[I::LocalGet(0), I::I32Const(slot as i32), I::ArrayGet(array)],
                );
            }
            lower.helper(&[storage], &values, body)
        } else {
            for (i, slot) in slots.iter().enumerate() {
                emit(
                    &mut body,
                    &[
                        I::LocalGet(n as u32),
                        I::I32Const(*slot as i32),
                        I::LocalGet((n - 1 - i) as u32),
                        I::ArraySet(array),
                    ],
                );
            }
            values.push(storage);
            lower.helper(&values, &[], body)
        };
        for (id, first) in sites {
            frames[id].transfers.insert(first, helper);
            frames[id].ignored.extend(first + 1..first + n);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    // A recursive private tuple with a scalar depth parameter and a scalar
    // result. Each recursion modifies a column and reads it on return.
    fn example(input: &str, use_result: &str, prefix: &str, pin: &str, permute: bool) -> Vec<u8> {
        let types = " i32".repeat(MIN_WIDTH);
        let read = (1..=MIN_WIDTH).map(|i| format!(" local.get {i}")).collect::<String>();
        let write = (1..=MIN_WIDTH)
            .rev()
            .map(|i| format!(" local.set {i}"))
            .collect::<String>();
        let mut forward = read.clone();
        let mut receive = write;
        if permute {
            forward = forward.replacen("local.get 1 local.get 2", "local.get 2 local.get 1", 1);
            receive = receive.replacen("local.set 2 local.set 1", "local.set 1 local.set 2", 1);
        }
        let bytes = wat::parse_str(format!(
            r#"(module
            (memory 1 1024)
            (func {pin} (param i32 {types}) (result i32 {types}) (local i32)
              {prefix}
              local.get 1 i32.const 7 i32.add local.tee 1 local.set {tmp}
              local.get 0 if
                local.get 0 i32.const 1 i32.sub {forward} call 0 {receive} drop
              end
              local.get 1 local.get {tmp} i32.add {read})
            (func (export "wit_call") (param i32 i32) (result i32 i32 i32) (local i32)
              local.get 0 {input} call 0 {use_result} local.get 1 local.get 2))"#,
            tmp = MIN_WIDTH + 1,
            input = input.repeat(MIN_WIDTH),
            use_result = use_result.repeat(MIN_WIDTH)
        ))
        .unwrap();
        wasmparser::Validator::new().validate_all(&bytes).unwrap();
        bytes
    }

    #[test]
    fn private_recursive_columns_share_a_fresh_frame() {
        for input in [" i32.const 0", " local.get 2"] {
            let bytes = example(input, " drop", "", "", false);
            let m = Module::parse(&bytes).unwrap();
            let frames = plan(&m).unwrap();
            // The first field is read and updated in every activation.
            // The remaining fields are only passed through.
            assert_eq!(frames[0].count() as usize, MIN_WIDTH - 1);
            assert!(frames[0].slot(1, MIN_WIDTH + 1).is_none());
            assert!(!frames[1].active());
            let gc = lower(&m, None).unwrap();
            assert_eq!(gc.frame_report.unwrap()["accepted"], true);
            wasmparser::Validator::new().validate_all(&gc.wasm).unwrap();
        }
    }

    #[test]
    fn observable_or_escaping_columns_stay_scalar() {
        for (source, sink, prefix, pin) in [
            (" i32.const 1", " drop", "", ""),
            (" local.get 0", " drop", "", ""),
            (" i32.const 0", " local.set 2", "", ""),
            (" i32.const 0", " drop", "", r#"(export "other")"#),
            (" i32.const 0", " drop", "unreachable return", ""),
            (" i32.const 0", " drop", "unreachable br 0", ""),
        ] {
            let bytes = example(source, sink, prefix, pin, false);
            assert!(!plan(&Module::parse(&bytes).unwrap()).unwrap()[0].active());
        }
    }

    #[test]
    fn conflicting_recursive_aliases_are_not_projected() {
        let bytes = example(" i32.const 0", " drop", "", "", true);
        let m = Module::parse(&bytes).unwrap();
        let frames = plan(&m).unwrap();
        assert_eq!(frames[0].count() as usize, MIN_WIDTH - 2);
        assert!(frames[0].slot(1, MIN_WIDTH + 1).is_none());
        assert!(frames[0].slot(2, MIN_WIDTH + 1).is_none());
        wasmparser::Validator::new()
            .validate_all(&lower(&m, None).unwrap().wasm)
            .unwrap();
    }
}
