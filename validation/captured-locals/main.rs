//! Opt-in typed method-entry experiment: AOT caller, full-VM Ruby lambdas.
use chiburu_analysis::{
    flow::{Instruction, Record},
    opcode::Opcode::*, world::World,
};
use serde::Serialize;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::{collections::BTreeSet, env, fs, path::Path};

type Result<T> = std::result::Result<T, String>;

fn record(world: &World, id: u64) -> Result<Record> {
    let row = world.records.get(&id).ok_or("missing IREP")?;
    let r: Record =
        serde_json::from_value((**row).clone()).map_err(|e| e.to_string())?;
    if r.nregs > 256 || r.nlocals > r.nregs || r.instructions.len() > 1024 ||
            !r.catch_handlers.is_empty() {
        return Err("unsupported frame size or exception handler".into());
    }
    if r.instructions.iter().any(|i|
                i.core_fixed.is_some() || i.core_operation.is_some() ||
                    i.aot_jump_target.is_some()) {
        return Err("unexpected instruction metadata".into());
    }
    Ok(r)
}

fn operand(ins: &Instruction, n: usize) -> Result<usize> {
    usize::try_from(*ins.args.get(n).ok_or("missing operand")?).map_err(|_|
            "negative index".into())
}

fn imm(ins: &Instruction) -> Option<i64> {
    Some(match ins.op {
            LoadIM1 => -1,
            LoadI0 => 0,
            LoadI1 => 1,
            LoadI2 => 2,
            LoadI3 => 3,
            LoadI4 => 4,
            LoadI5 => 5,
            LoadI6 => 6,
            LoadI7 => 7,
            _ => return None,
        })
}

#[derive(Serialize)]
struct Closure {
    irep: u64,
    #[serde(skip)]
    arithmetic_ops: usize,
    // Only reads before the first definite write need an incoming value.
    inputs: BTreeSet<usize>,
    writes: BTreeSet<usize>,
}

fn inspect_closure(r: Record, owner: &Record) -> Result<Closure> {
    if !r.children.is_empty() ||
            r.instructions.first().is_none_or(|i|
                    i.op != Enter || *i.args != [0]) {
        return Err("only direct, zero-argument lambdas are supported".into());
    }
    let mut closure =
        Closure {
            irep: r.id,
            arithmetic_ops: 0,
            inputs: BTreeSet::new(),
            writes: BTreeSet::new(),
        };
    let mut ints = vec![false;r.nregs];
    for (i, ins) in r.instructions.iter().enumerate().skip(1) {
        let a = operand(ins, 0)?;
        if a >= r.nregs {
            return Err("lambda register out of bounds".into());
        }
        match ins.op {
            GetUpvar | SetUpvar => {
                let slot = operand(ins, 1)?;
                if slot == 0 || slot >= owner.nlocals || operand(ins, 2)? != 0
                    {
                    return Err("non-local environment or invalid capture slot".into());
                }
                if ins.op == GetUpvar {
                    if !closure.writes.contains(&slot) {
                        closure.inputs.insert(slot);
                    }
                    ints[a] = true;
                } else {
                    if !ints[a] {
                        return Err("non-integer capture write".into());
                    }
                    closure.writes.insert(slot);
                }
            }
            Move =>
                ints[a] =
                    *ints.get(operand(ins, 1)?).ok_or("bad lambda move")?,
            Add | Subtract if ints[a] && ints.get(a + 1) == Some(&true) => {
                closure.arithmetic_ops += 1;
            }
            Return if ints[a] && i + 1 == r.instructions.len() =>
                return Ok(closure),
            _ if imm(ins).is_some() => ints[a] = true,
            _ =>
                return Err(format!("unproven lambda instruction: {}",
                            ins.op.as_str())),
        }
    }
    Err("lambda has no integer return".into())
}

#[derive(Clone)]
enum Slot { Unknown, Int, Proc(usize), Results(Vec<usize>), }
#[derive(Clone,Copy,PartialEq)]
enum Location { Caller, Both, Provider, }

struct Caller {
    slots: Vec<Slot>,
    locations: Vec<Location>,
    code: Vec<String>,
    transfers: Vec<Value>,
}
impl Caller {
    fn read(&mut self, slot: usize) -> Result<String> {
        if !matches!(self.slots.get(slot),Some(Slot::Int)) {
            return Err(format!("r{slot} is not a proven integer"));
        }
        if self.locations[slot] == Location::Provider {
            self.code.push(format!("(local.set $r{slot} (call $get (i32.const {slot})))"));
            self.transfers.push(json!(["get",slot]));
            self.locations[slot] = Location::Both;
        }
        Ok(format!("(local.get $r{slot})"))
    }
    fn assign(&mut self, slot: usize, expr: String) {
        self.slots[slot] = Slot::Int;
        self.locations[slot] = Location::Caller;
        self.code.push(format!("(local.set $r{slot} {expr})"));
    }
}

fn lower(world: &mut World, name: &str, method_id: usize)
    -> Result<(String, Value)> {
    let (owner, selector) =
        name.split_once('#').ok_or("specify Class#method")?;
    let (rid, closure, entry) =
        world.lookup(owner, selector, false, false, false,
                        None)?.ok_or("method missing")?;
    if !closure.is_null() || entry != name {
        return Err("indirect entry unsupported".into());
    }
    let root = record(world, rid)?;
    let enter = root.instructions.first().ok_or("empty body")?;
    let spec = operand(enter, 0)?;
    let argc = spec >> 18;
    if enter.op != Enter || spec != (argc << 18) || argc > 16 ||
            root.nlocals <= argc {
        return Err("unsupported argument shape".into());
    }
    let children: Vec<_> =
        root.children.iter().map(|id|
                        inspect_closure(record(world, *id)?,
                            &root)).collect::<Result<_>>()?;
    let mut c =
        Caller {
            slots: vec![Slot::Unknown;root.nregs],
            locations: vec![Location::Caller;root.nregs],
            code: vec![],
            transfers: vec![],
        };
    for slot in 1..=argc {
        c.assign(slot,
            format!("(i64.extend_i32_s (i32.load offset={} (local.get $in)))",(slot-1)*4));
    }
    // Each addition/subtraction can at most double the largest absolute value.
    // With signed i32 inputs, this limit keeps every guest intermediate inside int61.
    let mut arithmetic_ops = 0;
    let mut opened = false;
    let mut outputs = None;
    for (index, ins) in root.instructions.iter().enumerate().skip(1) {
        let a = operand(ins, 0)?;
        if a >= root.nregs {
            return Err("outer register out of bounds".into());
        }
        match ins.op {
            Lambda => {
                let id = operand(ins, 1)?;
                if id >= children.len() {
                    return Err("bad lambda index".into());
                }
                c.slots[a] = Slot::Proc(id);
            }
            Move => {
                let b = operand(ins, 1)?;
                match c.slots.get(b).cloned().ok_or("invalid move")? {
                    Slot::Int => { let value = c.read(b)?; c.assign(a, value); }
                    Slot::Proc(id) => c.slots[a] = Slot::Proc(id),
                    _ =>
                        return Err("unsupported move (including use of Proc#call's return value)".into()),
                }
            }
            Add | Subtract => {
                arithmetic_ops += 1;
                let left = c.read(a)?;
                let right = c.read(a + 1)?;
                let op = if ins.op == Add { "add" } else { "sub" };
                c.assign(a,
                    format!("(call $checked (i64.{op} {left} {right}))"));
            }
            SendZero if
                root.symbols.get(operand(ins, 1)?).map(String::as_str) ==
                    Some("call") => {
                let Slot::Proc(id) =
                    c.slots[a] else {
                        return Err("indirect Proc#call unsupported".into());
                    };
                arithmetic_ops += children[id].arithmetic_ops;
                if !opened {
                    c.code.push(format!("(call $open (i32.const {method_id}))"));
                    opened = true;
                }
                for &slot in &children[id].inputs {
                    if !matches!(c.slots[slot],Slot::Int) {
                        return Err("capture not initialized as integer".into());
                    }
                    if c.locations[slot] == Location::Caller {
                        c.code.push(format!("(call $put (i32.const {slot}) (local.get $r{slot}))"));
                        c.transfers.push(json!(["put",slot]));
                        c.locations[slot] = Location::Both;
                    }
                }
                c.code.push(format!("(call $invoke (i32.const {id}))"));
                for &slot in &children[id].writes {
                    c.slots[slot] = Slot::Int;
                    c.locations[slot] = Location::Provider;
                }
                c.slots[a] = Slot::Unknown;
            }
            Array | Array2 => {
                // Only the terminal result tuple is unboxed; its entries are read at ARRAY.
                if index + 2 != root.instructions.len() {
                    return Err("only a terminal result tuple is supported".into());
                }
                let (first, count) =
                    if ins.op == Array {
                        (a, operand(ins, 1)?)
                    } else { (operand(ins, 1)?, operand(ins, 2)?) };
                let end =
                    first.checked_add(count).filter(|e|
                                    *e <= root.nregs).ok_or("invalid tuple")?;
                let items: Vec<_> = (first..end).collect();
                for (n, &slot) in items.iter().enumerate() {
                    let value = c.read(slot)?;
                    c.code.push(format!("(i64.store offset={} (local.get $out) {value})",8*n));
                }
                c.slots[a] = Slot::Results(items);
            }
            Return if index + 1 == root.instructions.len() => {
                let Slot::Results(items) =
                    &c.slots[a] else {
                        return Err("expected result tuple".into());
                    };
                outputs = Some(items.len());
            }
            _ if imm(ins).is_some() =>
                c.assign(a, format!("(i64.const {})",imm(ins).unwrap())),
            _ =>
                return Err(format!("unproven caller instruction: {}",ins.op.as_str())),
        }
    }
    if arithmetic_ops > 28 {
        return Err("integer range cannot be proven".into());
    }
    let results = outputs.ok_or("missing return")?;
    let locals =
        (0..root.nregs).map(|a|
                        format!("(local $r{a} i64)")).collect::<Vec<_>>().join(" ");
    let wat =
        format!("(func (export \"run_{method_id}\") (param $in i32) (param $out i32)\n{locals}\n{})",c.code.join("\n"));
    let captures: BTreeSet<_> =
        children.iter().flat_map(|c|
                    c.inputs.union(&c.writes).copied()).collect();
    let names = &world.records[&rid]["local_names"];
    Ok((wat,
            json!({"entry":name,"irep":rid,"arity":argc,"results":results,"locals":names,"slots":captures,
                    "closures":children,"transfers":c.transfers})))
}

fn main() -> Result<()> {
    let args: Vec<_> = env::args().skip(1).collect();
    if args.len() < 3 {
        return Err("usage: captured_locals prepared.json out Class#method ...".into());
    }
    let input = fs::read(&args[0]).map_err(|e| e.to_string())?;
    let mut json: Value =
        serde_json::from_slice(&input).map_err(|e| e.to_string())?;
    let mut world = World::new(json["snapshot"].take())?;
    for (klass, method) in
        [("Integer", "+"), ("Integer", "-"), ("Proc", "call")] {
        if world.lookup(klass, method, false, true, false, None)?.is_some() {
            return Err(format!("custom {klass}#{method} is not supported"));
        }
        for parent in world.ancestors(klass)? {
            let key = format!("{parent}#{method}");
            if world.snapshot["method_visibility"].get(&key).is_some() ||
                    world.snapshot["method_native_aliases"].get(&key).is_some()
                {
                return Err(format!("modified dispatch: {key}"));
            }
        }
    }
    let mut wat = String::from("(module\n");
    for (name, sig) in
        [("open", "(param i32)"), ("put", "(param i32 i64)"),
                ("invoke", "(param i32)"),
                ("get", "(param i32) (result i64)")] {
        wat.push_str(&format!("(import \"vm\" \"{name}\" (func ${name} {sig}))\n"));
    }
    wat.push_str("(memory (export \"memory\") 1 1)\n");
    // Guard widened arithmetic against results outside the VM's signed int61 domain.
    wat.push_str("(func $checked (param $v i64) (result i64) (if (i64.ne (local.get $v) (i64.shr_s (i64.shl (local.get $v) (i64.const 3)) (i64.const 3))) (then unreachable)) (local.get $v))\n");
    let mut methods = Vec::new();
    for (idx, entry) in args[2..].iter().enumerate() {
        let (body, method) = lower(&mut world, entry, idx)?;
        wat.push_str(&body);
        wat.push('\n');
        methods.push(method);
    }
    wat.push(')');
    let wasm = wat::parse_str(&wat).map_err(|e| e.to_string())?;
    let hash = |b: &[u8]| format!("{:x}",Sha256::digest(b));
    let manifest =
        json!({"schema":"captured-integer-locals-trial-v1","prepared_sha256":hash(&input),"aot_sha256":hash(&wasm),"methods":methods});
    let dir = Path::new(&args[1]);
    fs::create_dir_all(dir).map_err(|e| e.to_string())?;
    for (file, bytes) in
        [("caller.wasm", wasm), ("caller.wat", wat.into_bytes()),
                ("plan.json",
                    serde_json::to_vec_pretty(&manifest).map_err(|e|
                                e.to_string())?)] {
        fs::write(dir.join(file), bytes).map_err(|e| e.to_string())?;
    }
    Ok(())
}
