//! Structured Wasm for the typed register program. Forward branches leave
//! blocks and backedges branch to loop labels. No runtime opcode dispatch.
mod spans;
use super::{Code, Emitter, R};
use crate::text_loop::{Op, Program};
use std::{collections::{BTreeMap, BTreeSet}, rc::Rc};

#[chiburu_wasm_templates::lower]
impl Emitter<'_> {
    pub(super) fn text_loop(&mut self, program: Rc<Program>, stable: bool) -> R<usize> {
        if let Some(id) = self.text_loops.get(&(program.clone(), stable)) { return Ok(*id); }
        let id = self.text_loops.len();
        if id == 0 {
            self.needs_arrays = true;
            self.needs_string_boundaries = true;
            self.host_functions.push_str(include_str!("text_loop.wat"));
            self.host_functions.push_str(include_str!("text_loop/spans.wat"));
        }
        let mut targets = BTreeSet::new();
        let mut blocks = BTreeMap::<usize, Vec<usize>>::new();
        for (pc, (_, op)) in program.code.iter().enumerate() {
            let target = match op {
                Op::Branch(to, ..) | Op::Jump(to) if *to > pc => *to,
                _ => continue,
            };
            if targets.insert(target) {
                let scope = program.loops.range(..target).rev().find(|(_, end)| target <= **end)
                    .map_or(0, |(&head, _)| head);
                blocks.entry(scope).or_default().push(target);
            }
        }
        // Cache only private results. Every call projects and materializes
        // a fresh Ruby array, even when several keys share one computation.
        let spans = spans::Plan::derive(&program);
        let finish = if spans.is_some() { "$sp_finish" } else { "$tl_finish" };
        let snapshot = if stable { "$tl_stable" } else { "$tl_snapshot" };
        let offset = id * 8;
        let mut body = format!("(func $text_loop{id} (param $input i32)(param $key i32)(result i32)
            (local $cache i32)(local $result i32)");
        if spans::empty_misses(&program) {
            body.push_str("(if (i32.eqz (local.get $input))(then (return (i32.const 0))))
                (if (i32.eqz (i32.load offset=4 (local.get $input)))(then (return (i32.const 0))))");
        }
        body.push_str(&format!("(if (local.get $input)(then
                (local.set $cache (call {snapshot} (local.get $input)
                    (i32.add (global.get $text_cache)(i32.const {offset}))))
                (local.set $result (i32.load (local.get $cache)))
                (if (i32.eq (local.get $result)(i32.const -1))(then
                    (local.set $result (call $text_run{id} (local.get $cache)))
                    (i32.store (local.get $cache)(local.get $result)))))
              (else (local.set $result (call $text_run{id} (i32.const 0)))))"));
        if spans.as_ref().is_some_and(|p| p.slots.is_some()) {
            body.push_str("(if (local.get $result)(then
                (local.set $result (i32.add (local.get $result)(i32.shl (local.get $key)(i32.const 3))))
                (if (i32.eqz (i32.load (local.get $result)))(then (return (i32.const 0))))))");
        } else if program.projected {
            body.push_str("(if (local.get $result)(then
                (local.set $result (i32.load (i32.add (local.get $result)(i32.shl (local.get $key)(i32.const 2)))))))");
        }
        body.push_str(&format!("(call {finish} (local.get $result)))
            (func $text_run{id} (param $input i32)(result i32)(local $capture i32)"));
        for i in 0..program.registers { body.push_str(&format!("(local $r{i} i32)")); }
        if spans.is_some() {
            body.push_str("(local $tmp i32)(local $word i64)");
            for i in 0..program.registers {
                body.push_str(&format!("(local $e{i} i32)(local $t{i} i32)(local $l{i} i32)"));
            }
            body.push_str("(local.set $capture (i32.const 256))
                (if (local.get $input)(then (local.set $r1 (i32.add (local.get $input)(i32.const 12)))
                   (local.set $e1 (i32.add (local.get $r1)(i32.load offset=4 (local.get $input))))
                   (local.set $t1 (i32.load offset=8 (local.get $input)))))");
        } else {
            body.push_str("(local.set $capture (i32.const 256))
                (if (local.get $input)(then (local.set $r1 (call $tl_span (i32.add (local.get $input)(i32.const 12))
                  (i32.load offset=4 (local.get $input))(i32.load offset=8 (local.get $input))))))");
        }
        for (pc, (a, op)) in program.code.iter().enumerate() {
            if targets.contains(&pc) { body.push_str(")"); }
            if program.loops.contains_key(&pc) { body.push_str(&format!("(loop $back{pc} ")); }
            if let Some(destinations) = blocks.get_mut(&pc) {
                destinations.sort_unstable();
                for to in destinations.iter().rev() { body.push_str(&format!("(block $exit{to} ")); }
            }
            if let Some(plan) = &spans {
                if let Some(code) = self.span_op(plan, *a, op, pc)? {
                    body.push_str(&code);
                    continue;
                }
            }
            let b = a + 1;
            let c = a + 2;
            let operation = match op {
                Op::Skip => Code::new(),
                Op::Jump(to) if *to < pc => format!("(br $back{to}))"),
                Op::Jump(to) => format!("(br $exit{to})"),
                Op::Branch(to, truth, position) => {
                    let mut test = format!("(local.get $r{a})");
                    if *position { test = format!("(i32.ge_s {test}(i32.const 0))"); }
                    if !truth { test = format!("(i32.eqz {test})"); }
                    format!("(br_if $exit{to} {test})")
                }
                Op::ReturnNil => format!("(return (i32.const 0))"),
                Op::ReturnMap | Op::ReturnArray => format!("(return (local.get $r{a}))"),
                Op::Store => format!("(i32.store (i32.add (local.get $r{a})(i32.shl (local.get $r{b})(i32.const 2)))
                    (local.get $r{c}))(local.set $r{a} (local.get $r{c}))"),
                Op::Index(_, regex, capture) | Op::ByteIndex(_, _, regex, capture) => {
                    let search = match op {
                        Op::ByteIndex(first, second, ..) =>
                            format!("(call $tl_find (local.get $r{a})(i32.const {first})(i32.const {second}))"),
                        Op::Index(mask, ..) => {
                            let mask = self.raw_bytes(mask.to_vec())?;
                            format!("(call $tl_index (local.get $r{a}){mask})")
                        }
                        _ => unreachable!(),
                    };
                    let save = if *capture { format!("(local.set $capture)") }
                        else if *regex { format!("(drop)(local.set $capture (i32.const 256))") }
                        else { format!("(drop)") };
                    format!("{search}{save}(local.set $r{a})")
                }
                Op::Trim(mask, left, right, regexp) => {
                    if *regexp { body.push_str("(local.set $capture (i32.const 256))"); }
                    let mask = self.raw_bytes(mask.to_vec())?;
                    format!("(call $tl_trim (local.get $r{a}){mask}(i32.const {})(i32.const {}))",
                        *left as u32, *right as u32)
                }
                Op::DropLast => format!("(i32.store offset=4 (local.get $r{a})
                    (i32.sub (i32.load offset=4 (local.get $r{a}))(i32.const 1)))"),
                Op::Chomp(ch) => format!("(call $tl_chomp (local.get $r{a})(i32.const {ch}))"),
                Op::Lower => Code::new(),
                Op::Append => format!("(call $tl_append (local.get $r{a})(local.get $r{b}))"),
                Op::Push => format!("(i32.store (call $tl_extend (local.get $r{a})(i32.const 4))(local.get $r{b}))"),
                _ => {
                    let value = match op {
                        Op::Copy(from) => format!("(local.get $r{from})"),
                        Op::Const(n) => format!("(i32.const {n})"),
                        Op::EmptyLiteral => format!("(call $tl_span (i32.const 0)(i32.const 0)(i32.const 3))"),
                        Op::NewString | Op::NewArray => format!("(call $tl_span (i32.const 0)(i32.const 0)(i32.const 1027))"),
                        Op::NewMap => {
                            let size = 4 * (1 + program.symbols.len());
                            format!("(call $tl_map (i32.const {size}))")
                        }
                        Op::Translate(from, to) => format!("(call $tl_translate (local.get $r{a})(i32.const {from})(i32.const {to}))"),
                        Op::TakeBytes => format!("(call $tl_take_bytes (local.get $r{a})(local.get $r{c}))"),
                        Op::Consume => format!("(call $tl_take (local.get $r{a})(local.get $r{c}))"),
                        Op::First => format!("(call $tl_first (local.get $r{a}))"),
                        Op::Capture => format!("(local.get $capture)"),
                        Op::CompareByte(ch) => format!("(i32.eq (local.get $r{a})(i32.const {ch}))"),
                        Op::Empty => format!("(i32.eqz (i32.load offset=4 (local.get $r{a})))"),
                        Op::NextByte => format!("(i32.add (local.get $r{a})(i32.const 1))"),
                        Op::Add => format!("(call $tl_add (local.get $r{a})(local.get $r{b}))"),
                        Op::Greater => format!("(i32.gt_u (local.get $r{a})(local.get $r{b}))"),
                        Op::Lookup => format!("(i32.load (i32.add (local.get $r{a})(i32.shl (local.get $r{b})(i32.const 2))))"),
                        Op::Intern(entries, folded) => {
                            let compare = if *folded { "$tl_lower_equal" } else { "$equal_bytes" };
                            let mut lookup = format!("(block $lookup (result i32)");
                            for (bytes, index) in entries {
                                let data = self.raw_bytes(bytes.clone())?;
                                let length = bytes.len();
                                lookup.push_str(&format!("(if (i32.eq (i32.load offset=4 (local.get $r{a}))(i32.const {length}))
                                   (then (drop (br_if $lookup (i32.const {index})(call {compare}
                                     (i32.load offset=8 (local.get $r{a})){data}(i32.const {length}))))))"));
                            }
                            lookup.push_str("(i32.const 0))");
                            lookup
                        }
                        _ => unreachable!(),
                    };
                    format!("(local.set $r{a} {value})")
                }
            };
            body.push_str(&operation);
        }
        body.push_str("(unreachable))");
        self.host_functions.push_str(&body);
        self.text_loops.insert((program, stable), id);
        Ok(id)
    }
}
