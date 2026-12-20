//! One update loop, independent of which projections its continuations read.
use super::*;

#[derive(Default)]
pub(super) struct Demand {
    column: bool,
    last: bool,
    capture: bool,
    positions: BTreeMap<i32, u32>,
}

impl Demand {
    pub(super) fn observe(&mut self, part: expr::ScanPart) -> u32 {
        match part {
            expr::ScanPart::Column { .. } => { self.column = true; 0 }
            expr::ScanPart::Last => { self.last = true; 1 }
            expr::ScanPart::Capture => { self.capture = true; 2 }
            expr::ScanPart::At(index) => {
                let slot = self.positions.len() as u32 + 3;
                *self.positions.entry(index).or_insert(slot)
            }
        }
    }
}

// Follow only the live bodies. An unused read or an update discarded
// by the continuation must not allocate a history buffer.
fn history_width(arena: &Expressions, history: ExprId, bodies: impl Iterator<Item = Value>) -> u32 {
    let mut pending = bodies.collect::<Vec<_>>();
    let mut seen = HashSet::new();
    let mut width = 0;
    while let Some(value) = pending.pop() {
        let Value::Dynamic { id, .. } = value else { continue };
        if id.0 <= history.0 || !seen.insert(id) { continue; }
        let node = &arena.nodes[id.0 as usize];
        if let Expr::ScanRead { history: Value::Dynamic { id, .. }, distance, .. } = node {
            if *id == history { width = width.max(*distance); }
        }
        node.visit_inputs(|v| pending.push(v.clone()));
    }
    width
}

// Positions here are already normalized and known to be in the
// committed prefix. The loop commits only after all reads have finished.
#[chiburu_wasm_templates::lower]
pub(super) fn read(buffer: &Code, position: &Code, packed: bool) -> Code {
    let slot = format!("(i32.rem_u (i32.wrap_i64 {position})(i32.load offset=4 {buffer}))");
    if packed {
        format!("(i64.load offset=8 (i32.add {buffer}(i32.shl {slot}(i32.const 3))))")
    } else {
        format!("(call $array_item {buffer} {slot})")
    }
}

#[chiburu_wasm_templates::lower]
impl Emitter<'_> {
    // The unboxed update can consume byte lengths directly. A split
    // already materialized for another consumer must remain shared.
    fn split_widths(&self, array: &Value) -> Option<(Value, u8, i32)> {
        let Value::Dynamic { id, .. } = array else { return None };
        if self.live.contains(&id.0) { return None; }
        let arena = self.expressions();
        let Expr::Split { value, separator, limit, delimiter } = &arena.nodes[id.0 as usize]
            else { return None };
        Some((value.clone(), split_byte(separator, *delimiter)?, *limit))
    }

    pub(super) fn scan(&mut self, id: u32, array: &Value, parameter: ExprId, previous: ExprId, history: ExprId,
        seed: Option<&Value>, update: &Value, capture: Option<&(ExprId, Value, Value)>) -> R<Code>
    {
        let demand = self.scan_demands.remove(&id).ok_or("missing scan operation")?;
        // A length-only consumer refers to the input directly.
        if !demand.column && !demand.last && !demand.capture && demand.positions.is_empty() {
            return Ok(self.expression_function(id, Code::new(), &format!("(i32.const 0)")));
        }
        self.needs_arrays = true;
        let (p, a) = (parameter.0, previous.0);
        self.active_parameters.extend([p, a]);
        // Close the continuation's demands over the two loop-carried
        // values. A write can be dead at exit and still feed the next step.
        let reads = |value: &Value, formal: ExprId| matches!(value, Value::Dynamic { id, .. }
            if self.parameters[id.0 as usize].contains(&formal.0));
        let full = demand.column;
        let need_update = full || demand.last || !demand.positions.is_empty() || demand.capture
            && capture.is_some_and(|(_, _, body)| reads(body, previous) || reads(body, history));
        let capture = capture.filter(|(slot, _, _)| demand.capture || need_update && reads(update, *slot));
        let bodies = need_update.then_some(update).into_iter().chain(capture.map(|(_, _, body)| body));
        let needs_seed = bodies.clone().any(|body| reads(body, previous));
        let width = if bodies.clone().any(|body| reads(body, history)) {
            history_width(&self.expressions(), history, bodies.clone().cloned())
        } else { 0 };
        let h = history.0;
        if width != 0 { self.active_parameters.insert(h); }
        let (index, bind) = self.bind_index(parameter, bodies);
        let mut locals = format!("{index}(local $array i32)(local $n i32)(local $i i32)
            (local $p{p} i32)(local $last i32)(local $out i32)(local $result i32)");
        let mut init = Code::new();
        let can_unbox = need_update && capture.is_none();
        let mut split = if can_unbox && seed.is_some() { self.split_widths(array) } else { None };
        let mode = |widths| Some(index_fold::Scan { history, packed: !full, widths });
        // A wrapped predecessor uses the same projection as an ordinary
        // item. Both must lower without exposing a raw width to Ruby.
        let mut unboxed_seed = None;
        if let (true, Some(value), Some(_)) = (needs_seed, seed, &split) {
            unboxed_seed = self.indexed_update(array, parameter, previous, mode(true), value, &mut locals, &mut init)?;
            if unboxed_seed.is_none() { split = None; }
        }
        let unboxed = if can_unbox {
            self.indexed_update(array, parameter, previous, mode(split.is_some()), update, &mut locals, &mut init)?
        } else { None };
        let source = if let (Some((text, byte, limit)), Some(_)) = (split, &unboxed) {
            let text = self.value(&text)?;
            format!("(call $split_literal_byte {text} (i32.const {byte})(i32.const {limit})(i32.const 1))")
        } else {
            let source = self.value(array)?;
            format!("(call $array_dense {source})")
        };
        init = format!("(local.set $array {source})
            (local.set $n (i32.load offset=4 (local.get $array))){init}");
        let mut carry = format!("(i32.const 0)");
        let mut advance = Code::new();
        let mut commit = Code::new();
        if let Some((slot, seed, body)) = capture {
            let c = slot.0;
            self.active_parameters.insert(c);
            let scalar = if !need_update {
                self.indexed_update(array, parameter, *slot, None, body, &mut locals, &mut init)?
            } else { None };
            if let Some(step) = scalar {
                locals.push_str(&format!("(local $p{c} i64)"));
                init.push_str(&format!("(local.set $p{c} {})", self.integer_operand(seed)?));
                advance = format!("(local.set $p{c} {step})");
                carry = format!("(call $integer (local.get $p{c}))");
            } else {
                locals.push_str(&format!("(local $p{c} i32)(local $next_capture i32)"));
                init.push_str(&format!("(local.set $p{c} {})", self.value(seed)?));
                advance = format!("(local.set $next_capture {})", self.value(body)?);
                commit = format!("(local.set $p{c} (local.get $next_capture))");
                carry = format!("(local.get $p{c})");
            }
        }
        let mut store = Code::new();
        if full {
            init.push_str("(local.set $out (call $array_new (local.get $n)))
                (i32.store offset=4 (local.get $out)(local.get $n))");
            store = format!("(call $array_put (local.get $out)(local.get $i)(local.get $last))");
        }
        if width != 0 {
            locals.push_str(&format!("(local $p{h} i32)"));
            if full {
                // The output column itself contains the whole prefix.
                init.push_str(&format!("(local.set $p{h} (local.get $out))"));
            } else {
                let packed = unboxed.is_some();
                locals.push_str("(local $width i32)");
                let capacity = if packed {
                    format!("(i32.shl (local.get $width)(i32.const 1))")
                } else { format!("(local.get $width)") };
                init.push_str(&format!("(local.set $width
                    (select (local.get $n)(i32.const {width})(i32.lt_u (local.get $n)(i32.const {width}))))
                    (local.set $p{h} (call $array_new {capacity}))
                    (i32.store offset=4 (local.get $p{h})(local.get $width))"));
                let index = format!("(i32.rem_u (local.get $i)(local.get $width))");
                store = if packed {
                    format!("(i64.store offset=8 (i32.add (local.get $p{h})(i32.shl {index}(i32.const 3)))
                        (local.get $p{a}))")
                } else {
                    format!("(call $array_put (local.get $p{h}) {index}(local.get $last))")
                };
            }
        }
        // A constant index read after the loop needs just that value.
        // Compare negative indices against n + index, once per position.
        // A missed position stays nil. If another consumer needs the entire
        // column, read its slots after the walk instead.
        let size = 3 + demand.positions.len() as u32;
        let mut project = Code::new();
        for (index, slot) in demand.positions {
            let value = if full {
                format!("(call $array_at (local.get $out)(i64.const {index}))")
            } else {
                locals.push_str(&format!("(local $saved{slot} i32)"));
                let at = if index < 0 {
                    format!("(i32.add (local.get $n)(i32.const {index}))")
                } else { format!("(i32.const {index})") };
                let current = if unboxed.is_some() {
                    format!("(call $integer (local.get $p{a}))")
                } else { format!("(local.get $last)") };
                store.push_str(&format!("(if (i32.eq (local.get $i){at})
                    (then (local.set $saved{slot} {current})))"));
                format!("(local.get $saved{slot})")
            };
            project.push_str(&format!("(call $array_put (local.get $result)(i32.const {slot}){value})"));
        }
        let mut initial = Code::new();
        if needs_seed {
            let last = format!("(call $array_at (local.get $array)(i64.const -1))");
            if seed.is_some() { init.push_str(&format!("(local.set $p{p} {last})")); }
            initial = if let (Some(_), Some(value)) = (&unboxed, unboxed_seed) {
                value
            } else {
                let value = if let Some(seed) = seed { self.value(seed)? } else { last };
                if unboxed.is_some() { format!("(i64.load offset=8 {value})") } else { value }
            };
        }
        let mut finish = Code::new();
        let next = if !need_update {
            Code::new()
        } else if let Some(step) = unboxed {
            locals.push_str(&format!("(local $p{a} i64)"));
            if needs_seed {
                init.push_str(&format!("(if (local.get $n)(then (local.set $p{a} {initial})))"));
            }
            let mut code = format!("(local.set $p{a} {step})");
            let save = format!("(local.set $last (call $integer (local.get $p{a})))");
            if full { code.push_str(&save); }
            else if demand.last { finish = format!("(if (local.get $n)(then {save}))"); }
            code
        } else {
            locals.push_str(&format!("(local $p{a} i32)"));
            if needs_seed {
                init.push_str(&format!("(if (local.get $n)(then (local.set $p{a} {initial})))"));
            }
            format!("(local.set $last {})(local.set $p{a} (local.get $last))", self.value(update)?)
        };
        let code = format!("{init}
            (block $done (loop $next
              (br_if $done (i32.eq (local.get $i)(local.get $n)))
              {bind}(local.set $p{p} (call $array_item (local.get $array)(local.get $i)))
              {advance}{next}{commit}{store}
              (local.set $i (i32.add (local.get $i)(i32.const 1)))
              (br $next)))
            {finish}
            (local.set $result (call $array_new (i32.const {size})))
            (i32.store offset=4 (local.get $result)(i32.const {size}))
            (call $array_put (local.get $result)(i32.const 0)(local.get $out))
            (call $array_put (local.get $result)(i32.const 1)(local.get $last))
            (call $array_put (local.get $result)(i32.const 2){carry})
            {project}(local.get $result)");
        Ok(self.expression_function(id, locals, &code))
    }
}
