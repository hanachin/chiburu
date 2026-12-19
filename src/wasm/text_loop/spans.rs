//! Scalar replacement of private strings. Moves give two registers a common
//! identity. A branch join can preserve that identity, rule it out, or make
//! it uncertain. Only live aliases matter for a write or an escape.
use crate::text_loop::{Op, Program};
use std::collections::VecDeque;

fn bit(r: usize) -> u128 { 1 << r }

fn members(mut bits: u128) -> impl Iterator<Item = usize> {
    std::iter::from_fn(move || {
        if bits == 0 { return None; }
        let i = bits.trailing_zeros() as usize;
        bits &= bits - 1;
        Some(i)
    })
}

#[derive(Clone)]
struct Aliases {
    may: Vec<u128>,
    must: Vec<u128>,
}

impl Aliases {
    fn assign(&mut self, dest: usize, src: Option<usize>) {
        if src == Some(dest) { return; }
        for edges in [&mut self.may, &mut self.must] {
            for r in members(edges[dest]) { edges[r] &= !bit(dest); }
            edges[dest] = bit(dest) | src.map_or(0, |s| edges[s]);
            for r in members(edges[dest]) { edges[r] |= bit(dest); }
        }
    }

    fn merge(&mut self, other: &Self) -> bool {
        let mut changed = false;
        for i in 0..self.may.len() {
            let may = self.may[i] | other.may[i];
            let must = self.must[i] & other.must[i];
            changed |= self.may[i] != may || self.must[i] != must;
            self.may[i] = may;
            self.must[i] = must;
        }
        changed
    }
}

fn successors(pc: usize, op: &Op) -> impl Iterator<Item = usize> {
    use Op::*;
    let next = match op {
        Jump(to) => [Some(*to), None],
        Branch(to, ..) => [Some(*to), Some(pc + 1)],
        ReturnArray | ReturnMap | ReturnNil => [None, None],
        _ => [Some(pc + 1), None],
    };
    next.into_iter().flatten()
}

fn reads(a: usize, op: &Op) -> u128 {
    use Op::*;
    match op {
        Copy(src) => bit(*src),
        Skip | Jump(_) | Const(_) | NewString | EmptyLiteral | ReturnNil | Capture
        | NewArray | NewMap => 0,
        Store => bit(a) | bit(a + 1) | bit(a + 2),
        Intern(..) => bit(a + 1),
        Push | Append | Add | Greater | Lookup => bit(a) | bit(a + 1),
        Consume | TakeBytes => bit(a) | bit(a + 2),
        _ => bit(a),
    }
}

fn writes(op: &Op) -> bool {
    !matches!(op, Op::Skip | Op::Jump(_) | Op::Branch(..) | Op::ReturnNil |
        Op::ReturnMap | Op::ReturnArray | Op::Append | Op::Push)
}

// Recognize an array initialized exactly once on a missing lookup. Each
// map slot then owns one list. Verify both arms at the join, including all
// live temporaries, and require a push before anyone can observe the slot.
// This makes a zero head an unambiguous absent value.
fn inline_lists(program: &Program, live: &[u128]) -> Option<Vec<bool>> {
    use Op::*;
    let code = &program.code;
    let mut skip = vec![false; code.len()];
    let mut incoming = vec![0; code.len()];
    for (pc, (_, op)) in code.iter().enumerate() {
        for to in successors(pc, op) { incoming[to] += 1; }
    }
    for (pc, &(a, ref op)) in code.iter().enumerate() {
        if skip[pc] { continue; }
        match op {
            NewArray | Store => return None,
            Lookup => {}
            _ => continue,
        }
        let &(test, Branch(join, true, false)) = code.get(pc + 1)? else { return None; };
        if test != a || join <= pc + 2 || incoming[pc + 1..join].iter().any(|&n| n != 1)
            || incoming[join] != 2 { return None; }
        // Find the map and key operands in the copy chain reaching the read.
        let mut start = pc;
        while start > 0 && incoming[start] == 1 && matches!(code[start - 1].1, Copy(_)) {
            start -= 1;
        }
        let mut names: Vec<usize> = (0..program.registers).collect();
        for (dst, op) in &code[start..pc] {
            if let Copy(src) = op { names[*dst] = names[*src]; }
        }
        let (map, key) = (names[a], names[a + 1]);
        let array = program.registers;
        names[a] = array + 1;
        let original = names.clone();
        let mut allocated = false;
        let mut stored = false;
        for &(r, ref op) in &code[pc + 2..join] {
            names[r] = match op {
                Copy(src) => names[*src],
                NewArray if !allocated => { allocated = true; array }
                Store if !stored && names[r] == map && names[r + 1] == key && names[r + 2] == array => {
                    stored = true;
                    array
                }
                _ => return None,
            };
        }
        if !stored || names[a] != array || members(live[join - 1] & !bit(a)).any(|r| names[r] != original[r]) {
            return None;
        }
        let mut push = join;
        while let Some((dst, Copy(_))) = code.get(push) {
            if *dst == a { return None; }
            push += 1;
        }
        if !matches!(code.get(push), Some((dst, Push)) if *dst == a) { return None; }
        skip[pc + 1..join].fill(true);
    }
    Some(skip)
}

pub(super) struct Plan {
    pub(super) slots: Option<Vec<bool>>,
    binary: bool,
    map_size: usize,
    live: Vec<u128>,
    update: Vec<u128>,
}

// All text producers in this IR preserve emptiness. No search for an
// ASCII byte can succeed on an empty input. If that rules out every
// store, projecting a key from the result necessarily yields nil.
pub(super) fn empty_misses(program: &Program) -> bool {
    if !program.projected { return false; }
    let mut seen = vec![false; program.code.len()];
    let mut pending = vec![0];
    while let Some(pc) = pending.pop() {
        if seen[pc] { continue; }
        seen[pc] = true;
        match &program.code[pc].1 {
            Op::Branch(to, truth, true) => pending.push(if *truth { pc + 1 } else { *to }),
            Op::Store => return false,
            op => pending.extend(successors(pc, op)),
        }
    }
    true
}

impl Plan {
    pub(super) fn derive(program: &Program) -> Option<Self> {
        let code = &program.code;
        if code.iter().any(|(_, op)| matches!(op, Op::Index(..))) { return None; }
        let mut before = vec![0; code.len()];
        let mut live = before.clone();
        loop {
            let mut changed = false;
            for (pc, &(a, ref op)) in code.iter().enumerate().rev() {
                live[pc] = successors(pc, op).fold(0, |set, i| set | before[i]);
                let keep = if writes(op) { live[pc] & !bit(a) } else { live[pc] };
                let need = keep | reads(a, op);
                changed |= before[pc] != need;
                before[pc] = need;
            }
            if !changed { break; }
        }
        let mut states = vec![None; code.len()];
        let identity: Vec<_> = (0..program.registers).map(bit).collect();
        states[0] = Some(Aliases { may: identity.clone(), must: identity });
        let mut pending = VecDeque::from([0]);
        let mut update = vec![0; code.len()];
        while let Some(pc) = pending.pop_front() {
            let (a, ref op) = code[pc];
            let mut state = states[pc].clone()?;
            match op {
                // A stored span must never be observed as a mutable object
                // again, or stored twice with observable shared identity.
                Op::Push if state.may[a + 1] & live[pc] != 0 => return None,
                Op::Consume | Op::TakeBytes | Op::Chomp(_) | Op::DropLast | Op::Trim(..) | Op::Append => {
                    let aliases = live[pc] & !bit(a) & state.may[a];
                    if aliases & !state.must[a] != 0 { return None; }
                    update[pc] = aliases;
                }
                _ => {}
            }
            if writes(op) {
                state.assign(a, match op { Op::Copy(src) => Some(*src), _ => None });
            }
            for to in successors(pc, op) {
                if let Some(old) = &mut states[to] {
                    if !old.merge(&state) { continue; }
                } else { states[to] = Some(state.clone()); }
                pending.push_back(to);
            }
        }
        let slots = program.projected.then(|| inline_lists(program, &live)).flatten();
        Some(Self { slots, binary: program.binary, map_size: 8 * (program.symbols.len() + 1), live, update })
    }
}

use super::{Code, Emitter, R};

#[chiburu_wasm_templates::lower]
impl Emitter<'_> {
    fn span_copy(&self, dst: usize, src: usize) -> Code {
        format!("(local.set $r{dst} (local.get $r{src}))(local.set $e{dst} (local.get $e{src}))
                 (local.set $t{dst} (local.get $t{src}))(local.set $l{dst} (local.get $l{src}))")
    }

    pub(super) fn span_op(&mut self, plan: &Plan, a: usize, op: &Op, pc: usize) -> R<Option<Code>> {
        let b = a + 1;
        let c = a + 2;
        let mut code = Code::new();
        if let Some(skip) = &plan.slots {
            if skip[pc] { return Ok(Some(code)); }
            if matches!(op, Op::NewMap) {
                let size = plan.map_size;
                return Ok(Some(format!("(local.set $r{a} (call $tl_map (i32.const {size})))")));
            }
            if matches!(op, Op::Lookup) {
                return Ok(Some(format!("(local.set $r{a} (i32.add (local.get $r{a})(i32.shl (local.get $r{b})(i32.const 3))))")));
            }
        }
        match op {
            Op::Copy(src) => {
                if plan.live[pc] & bit(a) != 0 { code = self.span_copy(a, *src); }
            }
            Op::NewString | Op::EmptyLiteral => {
                let tag = if matches!(op, Op::EmptyLiteral) { 3 } else { 1027 };
                code = format!("(local.set $r{a} (i32.const 0))(local.set $e{a} (i32.const 0))
                    (local.set $t{a} (i32.const {tag}))(local.set $l{a} (i32.const 0))");
            }
            Op::Translate(from, to) => {
                code = format!("(local.set $tmp (i32.sub (local.get $e{a})(local.get $r{a})))
                    (local.set $r{a} (call $sp_translate (local.get $r{a})(local.get $e{a})
                        (i32.const {from})(i32.const {to})))
                    (local.set $e{a} (i32.add (local.get $r{a})(local.get $tmp)))
                    (local.set $l{a} (i32.const 0))");
            }
            Op::ByteIndex(x, y, regex, capture) => {
                code = format!("(local.set $tmp (call $find_either_byte (local.get $r{a})(local.get $e{a})
                    (i32.const {x})(i32.const {y})))");
                if *capture {
                    code.push_str(&format!("(local.set $capture (if (result i32)
                        (i32.ne (local.get $tmp)(local.get $e{a}))
                        (then (i32.load8_u (local.get $tmp)))(else (i32.const 256))))"));
                } else if *regex {
                    code.push_str("(local.set $capture (i32.const 256))");
                }
                code.push_str(&format!("(local.set $r{a} (select (i32.const -1)
                    (i32.sub (local.get $tmp)(local.get $r{a}))(i32.eq (local.get $tmp)(local.get $e{a}))))"));
            }
            Op::Consume | Op::TakeBytes => {
                let end = if plan.binary && matches!(op, Op::Consume) {
                    format!("(select (local.get $e{a})(i32.add (local.get $r{a})(local.get $r{c}))
                         (i32.lt_u (i32.sub (local.get $e{a})(local.get $r{a}))(local.get $r{c})))")
                } else if matches!(op, Op::TakeBytes) {
                    format!("(i32.add (local.get $r{a})(local.get $r{c}))")
                } else {
                    format!("(call $sp_cut (local.get $r{a})(local.get $e{a})(local.get $t{a})(local.get $r{c}))")
                };
                code = format!("(local.set $tmp {end})");
                // The receiver aliases now denote the suffix. The result in
                // register a is the prefix and has no writable tail.
                for alias in members(plan.update[pc]) {
                    code.push_str(&format!("(local.set $r{alias} (local.get $tmp))"));
                }
                code.push_str(&format!("(local.set $e{a} (local.get $tmp))(local.set $l{a} (i32.const 0))"));
                return Ok(Some(code));
            }
            Op::First => {
                code = format!("(local.set $r{a} (if (result i32)(i32.ne (local.get $r{a})(local.get $e{a}))
                    (then (i32.load8_u (local.get $r{a})))(else (i32.const 256))))");
            }
            Op::Empty => code = format!("(local.set $r{a} (i32.eq (local.get $r{a})(local.get $e{a})))"),
            Op::DropLast => code = format!("(local.set $e{a} (i32.sub (local.get $e{a})(i32.const 1)))"),
            Op::Chomp(ch) => {
                code = format!("(if (i32.ne (local.get $r{a})(local.get $e{a}))(then
                    (local.set $tmp (i32.sub (local.get $e{a})(i32.const 1)))
                    (if (i32.eq (i32.load8_u (local.get $tmp))(i32.const {ch}))
                       (then (local.set $e{a} (local.get $tmp))))))
                    (local.set $l{a} (i32.const 0))");
            }
            Op::Trim(mask, left, right, regex) => {
                let (start, end, data) = if mask[8..].iter().all(|&b| b == 0) {
                    let bits = i64::from_le_bytes(mask[..8].try_into().unwrap());
                    ("$sp_left_low", "$sp_right_low", format!("(i64.const {bits})"))
                } else {
                    ("$sp_left", "$sp_right", self.raw_bytes(mask.to_vec())?)
                };
                if *regex { code.push_str("(local.set $capture (i32.const 256))"); }
                if *left {
                    code.push_str(&format!("(local.set $r{a} (call {start} (local.get $r{a})(local.get $e{a}){data}))"));
                }
                if *right {
                    code.push_str(&format!("(local.set $e{a} (call {end} (local.get $r{a})(local.get $e{a}){data}))"));
                }
                code.push_str(&format!("(local.set $l{a} (i32.const 0))"));
            }
            Op::Append if plan.binary => code = format!("(call $sp_append
                   (local.get $r{a})(local.get $e{a})(i32.const 1027)(local.get $l{a})
                   (local.get $r{b})(local.get $e{b})(i32.const 1027))
                (local.set $l{a})(drop)(local.set $e{a})(local.set $r{a})"),
            Op::Append => code = format!("(call $sp_append (local.get $r{a})(local.get $e{a})(local.get $t{a})(local.get $l{a})
                    (local.get $r{b})(local.get $e{b})(local.get $t{b}))
                (local.set $l{a})(local.set $t{a})(local.set $e{a})(local.set $r{a})"),
            Op::NewArray => code = format!("(local.set $r{a} (call $tl_map (i32.const 8)))"),
            Op::Push if plan.binary => code = format!("(call $sp_push (local.get $r{a})(local.get $r{b})(local.get $e{b})(i32.const 1027))"),
            Op::Push => code = format!("(call $sp_push (local.get $r{a})(local.get $r{b})(local.get $e{b})(local.get $t{b}))"),
            Op::Intern(entries, folded) => {
                let mut lookup = format!("(block $lookup (result i32)
                    (local.set $tmp (i32.sub (local.get $e{b})(local.get $r{b})))");
                // An OR of bit 5 folds ASCII letters exactly when every
                // candidate is lowercase alphabetic. The high bytes are
                // masked away. All backing allocations include a word of padding.
                if *folded && entries.iter().all(|(k, _)| (1..8).contains(&k.len()) &&
                        k.iter().all(u8::is_ascii_lowercase)) {
                    lookup.push_str(&format!("(if (i32.lt_u (local.get $tmp)(i32.const 8))(then
                       (local.set $word (i64.and
                        (i64.or (i64.load align=1 (local.get $r{b}))(i64.const 0x2020202020202020))
                        (i64.sub (i64.shl (i64.const 1)(i64.shl (i64.extend_i32_u (local.get $tmp))(i64.const 3)))(i64.const 1))))"));
                    for (bytes, index) in entries {
                        let mut word = [0; 8];
                        word[..bytes.len()].copy_from_slice(bytes);
                        let n = u64::from_le_bytes(word);
                        lookup.push_str(&format!("(drop (br_if $lookup (i32.const {index})
                             (i64.eq (local.get $word)(i64.const {n}))))"));
                    }
                    lookup.push_str("))");
                } else {
                    let compare = if *folded { "$tl_lower_equal" } else { "$equal_bytes" };
                    for (bytes, index) in entries {
                        let data = self.raw_bytes(bytes.clone())?;
                        let length = bytes.len();
                        lookup.push_str(&format!("(if (i32.eq (local.get $tmp)(i32.const {length}))
                            (then (drop (br_if $lookup (i32.const {index})(call {compare}
                              (local.get $r{b}){data}(i32.const {length}))))))"));
                    }
                }
                lookup.push_str("(i32.const 0))");
                code = format!("(local.set $r{a} {lookup})");
            }
            _ => return Ok(None),
        }
        for alias in members(plan.update[pc]) {
            code.push_str(&self.span_copy(alias, a));
        }
        Ok(Some(code))
    }
}
