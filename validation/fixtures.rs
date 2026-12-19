use chiburu_analysis::{
    builtins::{self, Failure},
    flow::{Handler, Instruction, Record},
    machine::{Call, Completion, Machine, Step},
    state::State,
    value::Value,
    world::World,
};
use indexmap::IndexMap;
use serde_json::{json, Value as J};
use std::{collections::HashMap, rc::Rc};
type R<T> = Result<T, Failure>;
fn val(v: &J) -> R<Value> {
    Ok(Value::from_json(v)?)
}
fn vals(v: &J) -> R<Vec<Value>> {
    v.as_array()
        .ok_or("expected array")?
        .iter()
        .map(val)
        .collect()
}
fn obs(v: &Value) -> R<J> {
    Ok(v.observable(&IndexMap::new())?)
}
fn observe(v: &Value, names: &IndexMap<u64, String>) -> R<J> {
    Ok(v.observable(names)?)
}
fn observations(v: &[Value]) -> R<J> {
    Ok(J::Array(v.iter().map(obs).collect::<R<_>>()?))
}
fn n(x: &J, key: &str) -> i64 {
    x[key].as_i64().unwrap()
}
fn s<'a>(x: &'a J, key: &str) -> &'a str {
    x[key].as_str().unwrap()
}
fn b(x: &J, key: &str) -> bool {
    x[key].as_bool().unwrap()
}
fn simple(
    m: &mut Machine,
    rows: Vec<(&str, Vec<i64>)>,
    symbols: Vec<String>,
    children: Vec<u64>,
    pool: Vec<J>,
) -> u64 {
    let id = m.records.keys().max().copied().unwrap_or(0) + 1;
    let instructions = rows
        .into_iter()
        .enumerate()
        .map(|(i, (op, args))| Instruction {
            pc: i as u32,
            op: op.into(),
            args: args.into(),
            aot_jump_target: None,
            core_fixed: None,
            core_operation: None,
        })
        .collect::<Vec<_>>();
    m.insert(Record {
        id,
        nregs: 20,
        nlocals: 20,
        ilen: instructions.len() as u32,
        instructions,
        catch_handlers: vec![],
        symbols,
        children,
        pool,
    });
    id
}
fn invoke(
    m: &mut Machine,
    rid: u64,
    receiver: Value,
    args: Vec<Value>,
    closure: Value,
    block: Value,
    entry: Option<String>,
    keywords: Vec<(Value, Value)>,
) -> R<Completion> {
    m.enter(Call {
        rid,
        receiver,
        args,
        closure,
        block,
        entry,
        keywords,
        destination: 0,
    })?;
    m.run()
}
fn run(
    m: &mut Machine,
    rid: u64,
    receiver: Value,
    args: Vec<Value>,
    closure: Value,
) -> R<Completion> {
    invoke(m, rid, receiver, args, closure, Value::Nil, None, vec![])
}
fn returned(c: Completion) -> R<Value> {
    match c {
        Completion::Return(v) => Ok(v),
        x => Err(format!("expected return, got {x:?}").into()),
    }
}
fn allocate(m: &mut Machine, kind: &str, data: Vec<Value>) -> Value {
    let (v, st) = m.state.allocate(kind, kind, IndexMap::new(), data);
    m.state = st;
    v
}
fn pairs(m: &mut Machine, data: Vec<(Value, Value)>) -> R<Value> {
    let v = allocate(m, "Hash", vec![]);
    m.state = m.state.update(&v, |o| o.pairs = data)?;
    Ok(v)
}
pub fn execute(base: &Machine, row: &J) -> R<J> {
    let x = &row["input"];
    match s(row, "family") {
        "reuse" | "map" | "closure" => reuse(s(row, "family"), x),
        "join" => joined(x),
        "raiseif" => raiseif(base.clone(), x),
        "residual_loop" => residual_loop(base, x),
        "state" => persistent(x),
        "projection" => projection(x),
        "dispatch" => dispatch(x),
        "bytecode" => bytecode(base.clone(), x),
        "arguments" => arguments(base.clone(), x),
        "builtin" => builtin(base.clone(), x),
        "aggregate" => aggregate(base.clone(), x),
        "capture" => capture(base.clone(), x),
        "block_completion" => completion(base.clone(), x),
        "iteration" => iteration(base.clone(), x),
        "boundary" => boundary(base.clone(), x),
        f => Err(format!("family not migrated: {f}").into()),
    }
}
fn persistent(x: &J) -> R<J> {
    let (v, st) = State::default().allocate(
        "Box",
        "Instance",
        IndexMap::from([("value".into(), val(&x["first"])?)]),
        vec![],
    );
    let (w, st) = if b(x, "alias") {
        (v.clone(), st)
    } else {
        st.allocate(
            "Box",
            "Instance",
            IndexMap::from([("value".into(), val(&x["first"])?)]),
            vec![],
        )
    };
    let before = observations(&[
        st.object(&v)?.ivars["value"].clone(),
        st.object(&w)?.ivars["value"].clone(),
    ])?;
    let end = st.write(&v, "value", val(&x["second"])?)?;
    Ok(
        json!({"before":before,"after":observations(&[end.object(&v)?.ivars["value"].clone(),end.object(&w)?.ivars["value"].clone()])?,"same_identity":v==w,"allocations":end.next_id}),
    )
}
fn projection(x: &J) -> R<J> {
    let mut st = State::default();
    let mut refs = vec![];
    for _ in 0..3 {
        let (v, end) = st.allocate("Box", "Instance", IndexMap::new(), vec![]);
        st = end;
        refs.push(v)
    }
    let entry = if s(x, "root") == "entry" {
        let mut e = st.clone();
        e.heap.retain(|id, _| *id == 0);
        e.next_id = 1;
        e
    } else {
        State::default()
    };
    for (i, edges) in x["graph"].as_array().unwrap().iter().enumerate() {
        st = st.write(
            &refs[i],
            "edges",
            Value::Sequence(Rc::new(
                edges
                    .as_array()
                    .unwrap()
                    .iter()
                    .map(|v| refs[v.as_u64().unwrap() as usize].clone())
                    .collect(),
            )),
        )?
    }
    let mut roots = vec![];
    match s(x, "root") {
        "value" => roots.push(refs[0].clone()),
        "env" => {
            st.bind_env(Value::text("capture"), refs[0].clone(), true);
        }
        "alias" => st = st.put_alias(refs[0].clone(), refs[0].clone())?,
        "effect" => st.emit(Value::Record(
            "fixture_effect".into(),
            Rc::new(vec![refs[0].clone()]),
        )),
        "frozen_bytes" => {
            st.frozen_bytes.insert(refs[0].clone());
        }
        "assumption" => {
            st.assume(refs[0].clone(), true);
        }
        "entry" => {}
        _ => return Err("unknown projection root".into()),
    };
    st.frozen = refs.iter().map(|v| v.local().unwrap()).collect();
    let before = st.clone();
    let out = st.project(&roots, &entry, s(x, "mode") == "handler");
    let mut live: Vec<_> = out.heap.keys().copied().collect();
    live.sort();
    let mut edges = serde_json::Map::new();
    for id in &live {
        let Value::Sequence(values) = &out.heap[id].ivars["edges"] else {
            return Err("edge fixture".into());
        };
        edges.insert(
            id.to_string(),
            json!(values
                .iter()
                .map(|v| v.local().unwrap())
                .collect::<Vec<_>>()),
        );
    }
    let mut frozen: Vec<_> = out.frozen.iter().copied().collect();
    frozen.sort();
    let mut assumptions: Vec<_> = out.assumptions.keys().map(|v| v.local().unwrap()).collect();
    assumptions.sort();
    Ok(
        json!({"live":live,"edges":edges,"next_id":out.next_id,"frozen":frozen,"assumptions":assumptions,"roots_preserved":out.env==st.env&&out.aliases==st.aliases&&out.code==st.code&&out.frozen_bytes==st.frozen_bytes,"input_unchanged":st==before}),
    )
}
fn dispatch(x: &J) -> R<J> {
    let chain: Vec<String> = ["Singleton", "Prepend", "Child", "Include", "Parent"]
        .iter()
        .map(|s| s.to_string())
        .collect();
    let mut classes = serde_json::Map::new();
    let mut methods = serde_json::Map::new();
    for (i, c) in chain.iter().enumerate() {
        classes.insert(c.clone(),json!({"id":i+1,"undefined_methods":if x["barriers"].as_array().unwrap().contains(&json!(c)){vec!["f"]}else{vec![]}}));
        if x["entries"].as_array().unwrap().contains(&json!(c)) {
            methods.insert(format!("{c}#f"), json!(i + 1));
        }
    }
    let mut world = World::new(
        json!({"objects":[],"ireps":(1..=5).map(|i|json!({"id":i})).collect::<Vec<_>>(),"classes":classes,"methods":methods,"method_visibility":{"Child#f":x["visibility"]}}),
    )?;
    let found = world.lookup(
        "Singleton",
        "f",
        b(x, "implicit"),
        b(x, "optional"),
        b(x, "internal"),
        Some(&chain),
    );
    let refused = found.is_err();
    let selected = found
        .ok()
        .flatten()
        .map(|(_, _, k)| k.split('#').next().unwrap().to_owned())
        .unwrap_or_default();
    Ok(
        json!({"refused":refused,"selected":selected,"facts":world.facts.iter().map(|v|v["entry"].as_str().unwrap().split('#').next().unwrap()).collect::<Vec<_>>()}),
    )
}
fn bytecode(mut m: Machine, x: &J) -> R<J> {
    let id = simple(
        &mut m,
        vec![
            (
                s(x, "op"),
                x["args"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .map(|v| v.as_i64().unwrap())
                    .collect(),
            ),
            ("NOP", vec![]),
            ("RETURN", vec![1]),
        ],
        x["symbols"]
            .as_array()
            .unwrap()
            .iter()
            .map(|s| s.as_str().unwrap().to_owned())
            .collect(),
        vec![],
        x["pool"].as_array().unwrap().clone(),
    );
    let mut r = m.records[&id].as_ref().clone();
    r.nregs = 6;
    r.nlocals = 6;
    r.ilen = 6;
    for (i, s) in r.instructions.iter_mut().enumerate() {
        s.pc = 2 * i as u32
    }
    m.insert(r);
    m.enter(Call {
        rid: id,
        receiver: Value::int(42),
        args: vals(&x["argv"])?,
        closure: Value::Nil,
        block: Value::Nil,
        entry: None,
        keywords: vec![],
        destination: 0,
    })?;
    let step = m.step()?;
    let after = observations(&m.stack.last().unwrap().registers)?;
    match step {
        Step::Continue => Ok(
            json!({"kind":"continue","pc":m.stack.last().unwrap().pc,"after":after,"result":null}),
        ),
        Step::Complete(c) => {
            let c = m.unwind(c)?.ok_or("bytecode expected completion")?;
            Ok(json!({"kind":"return","pc":-1,"after":after,"result":obs(&returned(c)?)?}))
        }
        _ => Err("bytecode probe made call".into()),
    }
}
fn arguments(mut m: Machine, x: &J) -> R<J> {
    let (req, opt, rest, post) = (n(x, "req"), n(x, "opt"), b(x, "rest") as i64, n(x, "post"));
    let spec = (req << 18) | (opt << 13) | (rest << 12) | (post << 7) | 2;
    let id = simple(
        &mut m,
        vec![
            ("ENTER", vec![spec]),
            ("NOP", vec![]),
            ("NOP", vec![]),
            ("NOP", vec![]),
            ("NOP", vec![]),
            ("RETURN", vec![1]),
        ],
        vec![],
        vec![],
        vec![],
    );
    let closure = if b(x, "strict") {
        Value::Nil
    } else {
        let frame = allocate(&mut m, "Frame", vec![Value::Nil; 20]);
        m.state = m.state.update(&frame, |o| {
            o.ivars.insert("return_home".into(), frame.clone());
            o.ivars.insert("backref_owner".into(), frame.clone());
            o.ivars.insert("parent".into(), Value::Nil);
        })?;
        Value::Block {
            rid: id,
            receiver: Box::new(Value::int(42)),
            frame: frame.local()?,
            incoming: Box::new(Value::Nil),
            strict: false,
            copy: None,
        }
    };
    m.enter(Call {
        rid: id,
        receiver: Value::int(42),
        args: (11..11 + n(x, "n")).map(Value::int).collect(),
        closure,
        block: Value::Nil,
        entry: None,
        keywords: vec![
            (Value::Symbol("x".into()), Value::int(1)),
            (Value::Symbol("x".into()), Value::int(2)),
            (Value::Symbol("y".into()), Value::int(3)),
        ],
        destination: 0,
    })?;
    match m.step() {
        Err(Failure::Ruby(Value::Error { class, message, .. }))
            if class.as_ref() == "ArgumentError" && matches!(message.as_ref(), Value::Bytes(b) if b.starts_with(b"wrong number of arguments")) => {
            return Ok(json!({"refused":true,"bound":[],"restValues":[],"supplied":0,"keys":[]}))
        }
        Err(Failure::Refusal(e)) if e == "positional argument count" => {
            return Ok(json!({"refused":true,"bound":[],"restValues":[],"supplied":0,"keys":[]}))
        }
        Err(e) => return Err(e),
        _ => {}
    }
    let a = m.stack.last().unwrap();
    let mut bound = a.registers[1..(req + opt + 1) as usize].to_vec();
    bound.extend_from_slice(
        &a.registers[(req + opt + rest + 1) as usize..(req + opt + rest + post + 1) as usize],
    );
    let keys = &m
        .state
        .object(&m.state.object(&a.frame)?.ivars["keywords"])?
        .pairs;
    Ok(
        json!({"refused":false,"bound":observations(&bound)?,"restValues":if rest!=0{observations(&m.state.object(&a.registers[(req+opt+1)as usize])?.data)?}else{json!([])},"supplied":a.pc-1,"keys":keys.iter().map(|(k,v)|{let Value::Symbol(k)=k else{panic!()};Ok(json!({"key":k,"value":obs(v)?}))}).collect::<R<Vec<_>>>()?}),
    )
}
fn object_data(m: &Machine, v: &Value) -> R<J> {
    if let Value::Local(_) = v {
        let o = m.state.object(v)?;
        if o.kind == "Hash" {
            Ok(J::Array(
                o.pairs
                    .iter()
                    .map(|(k, v)| Ok(json!([obs(k)?, obs(v)?])))
                    .collect::<R<_>>()?,
            ))
        } else {
            observations(&o.data)
        }
    } else {
        Ok(J::Null)
    }
}
fn builtin(mut m: Machine, x: &J) -> R<J> {
    let receiver = match s(x, "klass") {
        "Array" => allocate(&mut m, "Array", vals(&x["data"])?),
        "Hash" => pairs(
            &mut m,
            x["data"]
                .as_array()
                .unwrap()
                .iter()
                .map(|p| Ok((val(&p[0])?, val(&p[1])?)))
                .collect::<R<_>>()?,
        )?,
        _ => val(&x["receiver"])?,
    };
    if x["frozen"] == true {
        m.state = m.state.freeze(&receiver)?
    }
    let before = object_data(&m, &receiver)?;
    let args = vals(&x["args"])?;
    let c = if let Some(op) = x["opcode"].as_str() {
        let mut operands = vec![1];
        // Immediate operands are input values, never expected outputs.
        if matches!(op, "ADDI" | "SUBI") {
            operands = vec![1, x["args"][0].as_i64().unwrap()]
        } else if matches!(op, "ADDILV" | "SUBILV") {
            operands = vec![1, 4, x["args"][0].as_i64().unwrap()]
        } else if matches!(op, "SEND" | "SENDB" | "SSEND" | "SSENDB") {
            operands.extend([0, 0])
        } else if matches!(op, "SEND0" | "SSEND0") {
            operands.push(0)
        } else if op == "GETIDX0" {
            operands.push(1)
        }
        let rid = simple(
            &mut m,
            vec![(op, operands), ("RETURN", vec![1])],
            vec![s(x, "selector").into()],
            vec![],
            vec![],
        );
        let mut argv = vec![receiver.clone()];
        argv.extend(args);
        run(&mut m, rid, receiver.clone(), argv, Value::Nil)?
    } else {
        match builtins::send(&receiver, s(x, "selector"), &args, &m.state) {
            Ok((v, st)) => {
                m.state = st;
                Completion::Return(v)
            }
            Err(Failure::Ruby(v)) => Completion::Raise(v),
            Err(e) => return Err(e),
        }
    };
    let (mode, v) = match c {
        Completion::Return(v) => ("return", v),
        Completion::Raise(v) => ("raise", v),
        c => return Err(format!("unexpected builtin completion {c:?}").into()),
    };
    let names = if let Value::Local(id) = receiver {
        IndexMap::from([(id, "receiver".into())])
    } else {
        IndexMap::new()
    };
    Ok(
        json!({"mode":mode,"result":observe(&v,&names)?,"before":before,"after":object_data(&m,&receiver)?,"alias_preserved":!matches!(receiver,Value::Local(id) if !m.state.heap.contains_key(&id))}),
    )
}
fn aggregate(mut m: Machine, x: &J) -> R<J> {
    let op = s(x, "op");
    let i = n(x, "variant");
    let v = val(&json!([null,false,0,{"bytes":"78"}])[i as usize])?;
    let items = vec![v.clone(), Value::int(11)];
    let mut prior = None;
    let (args, argv) = match op {
        "ARRAY" => (vec![1, 2], items.clone()),
        "ARRAY2" => (vec![1, 2, 2], vec![Value::Nil, v.clone(), Value::int(11)]),
        "ARYCAT" | "ARYPUSH" => {
            let r = allocate(&mut m, "Array", vec![Value::int(7)]);
            prior = Some((r.clone(), m.state.object(&r)?.clone()));
            if op == "ARYCAT" {
                let other = allocate(&mut m, "Array", items.clone());
                (vec![1], vec![r, other])
            } else {
                (vec![1, 2], vec![r, v.clone(), Value::int(11)])
            }
        }
        "AREF" => {
            let r = allocate(&mut m, "Array", items);
            prior = Some((r.clone(), m.state.object(&r)?.clone()));
            (vec![1, 2, i], vec![Value::Nil, r])
        }
        "HASH" => (
            vec![1, 3],
            vec![
                Value::Bool(false),
                Value::int(10),
                Value::int(0),
                Value::int(20),
                Value::int(0),
                v.clone(),
            ],
        ),
        "HASHCAT" => {
            let r = pairs(
                &mut m,
                vec![
                    (Value::Bool(false), Value::int(10)),
                    (Value::int(0), Value::int(20)),
                ],
            )?;
            prior = Some((r.clone(), m.state.object(&r)?.clone()));
            let other = pairs(
                &mut m,
                vec![(Value::int(0), v), (Value::Bool(true), Value::int(30))],
            )?;
            (vec![1], vec![r, other])
        }
        _ => (vec![1], vec![Value::int(i), Value::int(i + 2)]),
    };
    let before = m.state.clone();
    let rid = simple(
        &mut m,
        vec![(op, args), ("RETURN", vec![1])],
        vec![],
        vec![],
        vec![],
    );
    let v = returned(run(&mut m, rid, Value::Nil, argv, Value::Nil)?)?;
    let (kind, result, frozen) = if let Value::Local(id) = &v {
        (
            m.state.object(&v)?.kind.clone(),
            object_data(&m, &v)?,
            m.state.frozen.contains(id),
        )
    } else {
        ("scalar".into(), obs(&v)?, false)
    };
    Ok(
        json!({"kind":kind,"result":result,"frozen":frozen,"prior_preserved":prior.is_none_or(|(r,o)|before.object(&r).unwrap()==&o)}),
    )
}
fn capture_pair(m: &mut Machine, x: &J) -> R<(Value, Value)> {
    let depth = n(x, "depth");
    let writer = simple(
        m,
        vec![
            ("GETUPVAR", vec![2, 6, depth]),
            ("SETUPVAR", vec![1, 6, depth]),
            ("RETURN", vec![2]),
        ],
        vec![],
        vec![],
        vec![],
    );
    let reader = simple(
        m,
        vec![("GETUPVAR", vec![1, 6, depth]), ("RETURN", vec![1])],
        vec![],
        vec![],
        vec![],
    );
    let mut creator = simple(
        m,
        vec![
            ("MOVE", vec![6, 1]),
            (s(x, "creator"), vec![1, 0]),
            (s(x, "creator"), vec![2, 1]),
            ("ARRAY", vec![1, 2]),
            ("RETURN", vec![1]),
        ],
        vec![],
        vec![writer, reader],
        vec![],
    );
    for _ in 0..depth {
        creator = simple(
            m,
            vec![
                ("MOVE", vec![6, 1]),
                ("BLOCK", vec![1, 0]),
                ("RETURN", vec![1]),
            ],
            vec![],
            vec![creator],
            vec![],
        )
    }
    let mut got = returned(run(
        m,
        creator,
        Value::Nil,
        vec![val(&x["initial"])?],
        Value::Nil,
    )?)?;
    for _ in 0..depth {
        let Value::Block { rid, receiver, .. } = &got else {
            return Err("fixture block".into());
        };
        got = returned(run(
            m,
            *rid,
            receiver.as_ref().clone(),
            vec![],
            got.clone(),
        )?)?
    }
    let d = &m.state.object(&got)?.data;
    Ok((d[0].clone(), d[1].clone()))
}
fn capture(mut m: Machine, x: &J) -> R<J> {
    let (writer, mut reader) = capture_pair(&mut m, x)?;
    if !b(x, "shared") {
        reader = capture_pair(&mut m, x)?.1
    }
    let Value::Block {
        frame: writer_frame,
        rid: writer_id,
        ..
    } = writer.clone()
    else {
        return Err("fixture block".into());
    };
    let Value::Block {
        frame: reader_frame,
        rid: reader_id,
        ..
    } = reader.clone()
    else {
        return Err("fixture block".into());
    };
    let mut target = Value::Local(writer_frame);
    for _ in 0..n(x, "depth") {
        target = m.state.object(&target)?.ivars["parent"].clone()
    }
    let before = m.state.clone();
    let old = returned(run(
        &mut m,
        writer_id,
        Value::Nil,
        vec![val(&x["replacement"])?],
        writer,
    )?)?;
    let read = returned(run(&mut m, reader_id, Value::Nil, vec![], reader)?)?;
    let mut names = IndexMap::new();
    let mut path = |id| -> R<Vec<usize>> {
        let mut r = Value::Local(id);
        let mut result = vec![];
        for _ in 0..=n(x, "depth") {
            let next = names.len();
            let label = *names.entry(r.local()?).or_insert(next);
            result.push(label);
            r = m.state.object(&r)?.ivars["parent"].clone()
        }
        Ok(result)
    };
    let writer_path = path(writer_frame)?;
    let reader_path = path(reader_frame)?;
    Ok(
        json!({"old":obs(&old)?,"read":obs(&read)?,"written":obs(&m.state.object(&target)?.data[6])?,"prior":obs(&before.object(&target)?.data[6])?,"same_capture":writer_frame==reader_frame,"writer_path":writer_path,"reader_path":reader_path}),
    )
}
fn completion(mut m: Machine, x: &J) -> R<J> {
    let receiver = allocate(&mut m, "Object", vec![]);
    m.state = m.state.write(&receiver, "@cleaned", Value::int(0))?;
    let mut rows = vec![
        (s(x, "op"), vec![1]),
        ("EXCEPT", vec![2]),
        ("GETIV", vec![3, 0]),
        ("ADDI", vec![3, 1]),
        ("SETIV", vec![3, 0]),
    ];
    if b(x, "override") {
        rows.extend([
            ("LOADI8", vec![4, 77]),
            ("RETURN", vec![4]),
            ("RAISEIF", vec![2]),
            ("RETNIL", vec![]),
        ])
    } else {
        rows.extend([("RAISEIF", vec![2]), ("RETNIL", vec![])])
    }
    let child = simple(&mut m, rows, vec!["@cleaned".into()], vec![], vec![]);
    let mut r = m.records[&child].as_ref().clone();
    r.catch_handlers = vec![Handler {
        kind: 1,
        begin: 0,
        end: 1,
        target: 1,
    }];
    m.insert(r);
    let maker = simple(
        &mut m,
        vec![(s(x, "creator"), vec![1, 0]), ("RETURN", vec![1])],
        vec![],
        vec![child],
        vec![],
    );
    let block = returned(run(&mut m, maker, receiver.clone(), vec![], Value::Nil)?)?;
    let Value::Block { frame, .. } = &block else {
        return Err("fixture block".into());
    };
    let home = m.state.object(&Value::Local(*frame))?.ivars["return_home"].clone();
    if b(x, "alive") {
        m.outer_homes.push(home.clone())
    }
    let c = run(
        &mut m,
        child,
        receiver.clone(),
        vec![val(&x["value"])?],
        block.clone(),
    )?;
    let (mode, target, result) = match c {
        Completion::Return(v) => ("return".to_owned(), "", obs(&v)?),
        Completion::Raise(v) => ("raise".to_owned(), "", obs(&v)?),
        Completion::Control(Value::Transfer {
            kind,
            target,
            value,
        }) => (
            kind.to_string(),
            if *target == home {
                "home"
            } else if *target == block {
                "block"
            } else {
                "wrong"
            },
            obs(&value)?,
        ),
        _ => return Err("fixture completion".into()),
    };
    Ok(
        json!({"mode":mode,"target":target,"result":result,"cleaned":obs(&m.state.object(&receiver)?.ivars["@cleaned"])?}),
    )
}
fn iteration(mut m: Machine, x: &J) -> R<J> {
    let inp = allocate(&mut m, "Array", vals(&x["values"])?);
    let out = allocate(&mut m, "Array", vec![]);
    let receiver = allocate(&mut m, "Object", vec![]);
    m.state = m.state.write(&receiver, "@cleaned", Value::int(0))?;
    let before = m.state.clone();
    let mut rows: Vec<(&str, Vec<J>)> = vec![];
    macro_rules! add{($op:expr,$($q:expr),*)=>{rows.push(($op,vec![$(json!($q)),*]))}}
    add!("LOADI_0", 6);
    add!("head:",);
    add!("MOVE", 8, 6);
    add!("MOVE", 9, 3);
    add!("LT", 8);
    add!("JMPNOT", 8, "end");
    add!("protected:",);
    add!("MOVE", 8, 1);
    add!("MOVE", 9, 6);
    add!("GETIDX", 8);
    add!("MOVE", 7, 8);
    add!("MOVE", 8, 2);
    add!("MOVE", 9, 7);
    add!("SEND", 8, 0, 1);
    add!("MOVE", 8, 6);
    add!("MOVE", 9, 4);
    add!("EQ", 8);
    add!("JMPNOT", 8, "continue");
    match s(x, "exit") {
        "break" => add!("JMPUW", "end"),
        "return" => add!("RETURN", 7),
        "raise" => add!("RAISEIF", 5),
        _ => {}
    }
    add!("continue:",);
    add!("ADDI", 6, 1);
    add!("JMPUW", "head");
    // mruby's normal ensure path starts exactly at the handler end. A break
    // must jump past that boundary to exercise unwind, even in synthetic RITE.
    add!("protected_end:",);
    add!("NOP",);
    add!("end:",);
    add!("RETURN", 2);
    add!("cleanup:",);
    add!("EXCEPT", 10);
    add!("GETIV", 11, 1);
    add!("ADDI", 11, 1);
    add!("SETIV", 11, 1);
    if s(x, "ensure") == "override" {
        add!("LOADI8", 12, 77);
        add!("RETURN", 12);
        add!("RAISEIF", 10);
        add!("RETNIL",)
    } else {
        add!("RAISEIF", 10);
        add!("JMP", "head")
    }
    let mut labels = HashMap::new();
    let mut raw = vec![];
    for (op, args) in rows {
        if let Some(label) = op.strip_suffix(':') {
            labels.insert(label, raw.len());
        } else {
            raw.push((op, args))
        }
    }
    let actual = raw
        .into_iter()
        .enumerate()
        .map(|(i, (op, args))| {
            (
                op,
                args.iter()
                    .map(|v| {
                        if let Some(label) = v.as_str() {
                            (labels[label] as i64 - i as i64 - 1) & 65535
                        } else {
                            v.as_i64().unwrap()
                        }
                    })
                    .collect(),
            )
        })
        .collect();
    let rid = simple(
        &mut m,
        actual,
        vec!["<<".into(), "@cleaned".into()],
        vec![],
        vec![],
    );
    if s(x, "ensure") != "none" {
        let mut r = m.records[&rid].as_ref().clone();
        r.catch_handlers.push(Handler {
            kind: 1,
            begin: labels["protected"] as u32,
            end: labels["protected_end"] as u32,
            target: labels["cleanup"] as u32,
        });
        m.insert(r)
    }
    let mut error = Value::error("RuntimeError");
    if let Value::Error {
        identity, message, ..
    } = &mut error
    {
        *identity = Box::new(Value::Pointer {
            id: Box::new(Value::Record(
                "argument".into(),
                Rc::new(vec![Value::int(99)]),
            )),
            domain: Some("class:RuntimeError".into()),
        });
        *message = Box::new(Value::text("fixture"));
    }
    let c = run(
        &mut m,
        rid,
        receiver.clone(),
        vec![
            inp.clone(),
            out.clone(),
            Value::int(x["values"].as_array().unwrap().len() as i64),
            Value::int(n(x, "stop")),
            error.clone(),
        ],
        Value::Nil,
    )?;
    let (mode, v) = match c {
        Completion::Return(v) => ("return", v),
        Completion::Raise(v) => ("raise", v),
        _ => return Err("iteration completion".into()),
    };
    // Raising through ensure records a backtrace and can give the message
    // its own String storage. Neither operation replaces the exception.
    let same_error = match (&v, &error) {
        (Value::Error { identity, message, backtrace, .. }, Value::Error { identity: original, .. })
            if mode == "raise" =>
        {
            if m.expressions.borrow().literal_bytes(message).as_deref() != Some(b"fixture") {
                return Err("iteration changed the exception message".into());
            }
            if s(x, "ensure") == "cleanup" {
                let trace = m.state.object(backtrace)?;
                if trace.kind != "Array" || trace.data.is_empty() {
                    return Err("iteration lost the exception backtrace".into());
                }
            }
            **identity != Value::Nil && identity == original
        }
        _ => mode != "raise",
    };
    Ok(json!({
        "mode": mode, "result": observe(&v, &IndexMap::from([(out.local()?, "out".into())]))?,
        "seen": object_data(&m, &out)?, "cleaned": obs(&m.state.object(&receiver)?.ivars["@cleaned"])?,
        "input_unchanged": m.state.object(&inp)? == before.object(&inp)?,
        "prior_output": observations(&before.object(&out)?.data)?, "error_identity": same_error,
    }))
}
fn boundary(mut m: Machine, x: &J) -> R<J> {
    let op = s(x, "op");
    let n = n(x, "variant");
    let v = val(&x["value"])?;
    let mut argv = vec![v.clone()];
    let mut receiver = Value::Nil;
    let mut symbols = vec![];
    let mut pool = vec![];
    let mut block = Value::Nil;
    let mut incoming = Value::Nil;
    let mut entry = None;
    let mut keywords = vec![];
    let rows = match op {
        "ENTER" => vec![("ENTER", vec![1 << 18]), ("RETURN", vec![1])],
        "KEY_P" | "KARG" | "KEYEND" => {
            argv.clear();
            if n != 0 {
                keywords.push((Value::Symbol(if n == 3 { "y" } else { "x" }.into()), v))
            }
            symbols.push("x".into());
            let mut rows = vec![("ENTER", vec![2])];
            if op == "KEYEND" {
                if n == 2 {
                    rows.push(("KARG", vec![2, 0]))
                }
                rows.extend([("KEYEND", vec![]), ("RETNIL", vec![])])
            } else {
                rows.extend([(op, vec![2, 0]), ("RETURN", vec![2])])
            }
            rows
        }
        "ARGARY" => {
            entry = Some("Object#forward".into());
            argv = vec![v, Value::int(9), Value::Nil];
            vec![("ARGARY", vec![5, 2 << 11]), ("RETURN", vec![5])]
        }
        "BLKPUSH" | "BLKCALL" => {
            let child = simple(&mut m, vec![("RETURN", vec![1])], vec![], vec![], vec![]);
            let maker = simple(
                &mut m,
                vec![("BLOCK", vec![1, 0]), ("RETURN", vec![1])],
                vec![],
                vec![child],
                vec![],
            );
            incoming = returned(run(&mut m, maker, Value::Nil, vec![], Value::Nil)?)?;
            if op == "BLKPUSH" {
                if n != 0 {
                    block = incoming.clone()
                }
                vec![("BLKPUSH", vec![1, 0]), ("RETURN", vec![1])]
            } else {
                argv = vec![incoming.clone(), v];
                vec![("BLKCALL", vec![1, 1]), ("RETURN", vec![1])]
            }
        }
        "SUPER" => {
            let parent = simple(&mut m, vec![("RETURN", vec![1])], vec![], vec![], vec![]);
            Rc::make_mut(&mut m.world.snapshot)["methods"]["Object#__migration_fixture"] =
                json!(parent);
            receiver = Value::int(7);
            entry = Some("Integer#__migration_fixture".into());
            vec![
                ("MOVE", vec![2, 1]),
                ("SUPER", vec![1, 1]),
                ("RETURN", vec![1]),
            ]
        }
        "OCLASS" => vec![("OCLASS", vec![1]), ("RETURN", vec![1])],
        "STRING" => {
            pool = vec![json!({"type":0,"bytes":(["","78","00ff","e697a5"][n as usize])})];
            vec![("STRING", vec![1, 0]), ("RETURN", vec![1])]
        }
        "GETCONST" | "GETMCNST" => {
            argv = vec![Value::Class("Object".into())];
            symbols = vec!["String".into()];
            vec![(op, vec![1, 0]), ("RETURN", vec![1])]
        }
        "GETGV" => {
            symbols = vec![["$~", "$&", "$1", "$2"][n as usize].into()];
            vec![("GETGV", vec![1, 0]), ("RETURN", vec![1])]
        }
        "RESCUE" => {
            argv = vec![
                Value::error("RuntimeError"),
                Value::Class(
                    [
                        "RuntimeError",
                        "StandardError",
                        "Exception",
                        "ArgumentError",
                    ][n as usize]
                        .into(),
                ),
            ];
            vec![("RESCUE", vec![1, 2]), ("RETURN", vec![2])]
        }
        _ => return Err("boundary opcode".into()),
    };
    let rid = simple(&mut m, rows, symbols, vec![], pool);
    if op == "GETCONST" {
        Rc::make_mut(&mut m.world.snapshot)["irep_owners"][rid.to_string()] = json!("Object");
        Rc::make_mut(&mut m.world.snapshot)["irep_nesting"][rid.to_string()] = json!(["Object"])
    }
    let result = invoke(
        &mut m,
        rid,
        receiver,
        argv,
        Value::Nil,
        block,
        entry,
        keywords,
    );
    let (mode, v) = match result {
        Ok(Completion::Return(v)) => ("return", v),
        Ok(Completion::Raise(v)) => ("raise", v),
        Err(Failure::Refusal(e)) if e == "yield without block" => {
            return Ok(json!({"mode":"refused","result":e}))
        }
        Err(e) => return Err(e),
        _ => return Err("boundary completion".into()),
    };
    let result = if matches!(v, Value::Block { .. }) {
        if v != incoming {
            return Err("incoming block mismatch".into());
        }
        json!({"block":"incoming"})
    } else if matches!(v, Value::Local(_)) {
        object_data(&m, &v)?
    } else {
        obs(&v)?
    };
    Ok(json!({"mode":mode,"result":result}))
}
fn reuse(family: &str, x: &J) -> R<J> {
    use chiburu_analysis::{
        ids::{FunctionId, LoopId, Names},
        plan::{Effect, Exit, Node, Plan},
        reuse::{Cache, Context, Dependencies, Domain, Facts, Function, Installed, Key, Query},
    };
    use std::collections::{BTreeMap, BTreeSet};
    let mut names = Names::default();
    let domain = names.intern(if family == "reuse" {
        "classes"
    } else {
        "schemas"
    });
    let read = names.intern("read");
    let child = names.intern("child");
    let mut intern_set = |a: &J| -> BTreeSet<_> {
        a.as_array()
            .map(|a| {
                a.iter()
                    .map(|s| names.intern(s.as_str().unwrap()))
                    .collect()
            })
            .unwrap_or_default()
    };
    let old = intern_set(&x["old"]);
    let new = intern_set(&x["new"]);
    let mut facts = Facts::default();
    facts.0.insert(
        domain,
        if family == "reuse" {
            Domain::Set(old.clone().into())
        } else {
            Domain::Map(if x["old"].is_null() {
                BTreeMap::new()
            } else {
                BTreeMap::from([(read, old.clone().into())])
            })
        },
    );
    let context = Context {
        scope: 1,
        source: [1; 32],
        options: [0; 32],
    };
    let mut cache = Cache::default();
    let mut deps = Dependencies::default();
    let make = |id, callee: Option<FunctionId>, loop_id: Option<LoopId>| {
        let mut p = Plan::default();
        let terminal = p.push(Node::Exit(std::rc::Rc::new(Exit {
            completion: Completion::Return(Value::Nil),
            state: State::default(),
            effects: callee
                .map(|function| {
                    vec![Effect::Call {
                        function,
                        receiver: Value::Nil,
                        args: vec![],
                    }]
                })
                .unwrap_or_default(),
        })));
        let root = if let Some(id) = loop_id {
            let body = p.push(Node::LoopNext {
                id,
                state: Rc::default(),
                effects: vec![],
            });
            p.push(Node::Loop {
                id,
                array: Value::Pointer {
                    id: Box::new(Value::int(0)),
                    domain: Some("class:Array".into()),
                },
                reverse: false,
                body,
                next: terminal,
            })
        } else {
            terminal
        };
        p.root = Some(root);
        Function { id, plan: p }
    };
    if family == "closure" {
        deps.read(
            &facts,
            Key {
                domain,
                query: Query::Entry(child),
            },
        )?;
        cache.publish(
            make(FunctionId(0), Some(FunctionId(1)), Some(LoopId(1))),
            context.clone(),
            deps.clone(),
            &facts,
        );
        cache.publish(
            make(FunctionId(1), Some(FunctionId(0)), Some(LoopId(0))),
            context.clone(),
            deps,
            &facts,
        );
        let templates = vec![0, 1];
        let mut changed = context.clone();
        match s(x, "edit") {
            "scope" => changed.scope = 2,
            "context" => changed.options = [1; 32],
            "source" => changed.source = [2; 32],
            "child_fact" => {
                let Domain::Map(m) = facts.0.get_mut(&domain).unwrap() else {
                    unreachable!()
                };
                m.insert(child, BTreeSet::from([names.intern("Hash")]).into());
            }
            "missing_child" => {
                cache.entries.remove(&FunctionId(1));
            }
            "none" => {}
            _ => return Err("cache fixture edit".into()),
        }
        let before = facts.clone();
        let mut installed = Installed {
            next_loop: n(x, "next_loop") as u32,
            ..Default::default()
        };
        let restored = cache.restore(FunctionId(0), &changed, &facts, &mut installed);
        let mut loops: Vec<_> = installed
            .functions
            .values()
            .flat_map(|f| f.plan.loop_ids().into_iter().map(|l| l.0))
            .collect();
        loops.sort();
        return Ok(
            json!({"restored":restored,"installed":installed.functions.keys().map(|id|if id.0==0{"f"}else{"g"}).collect::<Vec<_>>(),"loops":loops,"next_loop":installed.next_loop,"templates":templates,"facts_unchanged":facts==before,"visits":0}),
        );
    }
    let query = match (family, s(x, "mode")) {
        ("reuse", "none") => None,
        ("reuse", "member") => Some(Query::Member(names.intern(s(x, "key")))),
        ("reuse", "whole") => Some(Query::Whole),
        ("reuse", "length") => Some(Query::Length),
        ("reuse", "union") => {
            deps.publish_members(&mut facts, domain, old)?;
            None
        }
        ("map", "present") => Some(Query::Present(read)),
        ("map", "keys") => Some(Query::Keys),
        ("map", "exact") => Some(Query::Entry(read)),
        _ => return Err("cache fixture query".into()),
    };
    if let Some(query) = query {
        deps.read(&facts, Key { domain, query })?;
    }
    cache.publish(
        make(FunctionId(0), None, None),
        context.clone(),
        deps,
        &facts,
    );
    facts.0.insert(
        domain,
        if family == "reuse" {
            Domain::Set(new.into())
        } else {
            Domain::Map(if x["new"].is_null() {
                BTreeMap::new()
            } else {
                BTreeMap::from([(read, new.into())])
            })
        },
    );
    let mut installed = Installed::default();
    let restored = cache.restore(FunctionId(0), &context, &facts, &mut installed);
    let observed = match &facts.0[&domain] {
        Domain::Set(v) => json!(
            ({
                let mut out = v.iter().map(|n| names.get(*n)).collect::<Vec<_>>();
                out.sort();
                out
            })
        ),
        Domain::Map(m) => m
            .get(&read)
            .map(|v| {
                json!(
                    ({
                        let mut out = v.iter().map(|n| names.get(*n)).collect::<Vec<_>>();
                        out.sort();
                        out
                    })
                )
            })
            .unwrap_or(J::Null),
    };
    Ok(
        json!({"restored":restored,"installed":installed.functions.keys().map(|_|"f").collect::<Vec<_>>(),"facts":observed,"visits":0}),
    )
}
fn joined(x: &J) -> R<J> {
    use chiburu_analysis::plan::{Effect, Exit, Node, Plan};
    let (box_ref, mut entry) = State::default().allocate(
        "Box",
        "Instance",
        IndexMap::from([("field".into(), Value::int(0))]),
        vec![],
    );
    entry.env.insert(Value::text("left"), box_ref.clone());
    entry.env.insert(Value::text("right"), box_ref.clone());
    let mut leaves = vec![];
    for (i, v) in x["values"].as_array().unwrap().iter().enumerate() {
        let state = entry.write(&box_ref, "field", Value::int(i as i64 + 10))?;
        let v = val(v)?;
        let completion = if s(x, "mode") == "throw" {
            Completion::Control(Value::Transfer {
                kind: "throw".into(),
                value: Box::new(v),
                target: Box::new(Value::text(x["targets"][i].as_str().unwrap())),
            })
        } else {
            Completion::Return(v)
        };
        let effects = if b(x, "effects") {
            vec![Effect::HeapSet {
                target: Value::text("runtime-box"),
                key: Value::text("k"),
                value: Value::text(&format!("arg{}", i + 1)),
            }]
        } else {
            vec![]
        };
        leaves.push(Exit {
            completion,
            state,
            effects,
        });
    }
    let no = leaves.pop().unwrap();
    let yes = leaves.pop().unwrap();
    let plan = Plan::branch(Value::text("fixture-path"), yes, no, &entry);
    let Node::Branch { yes, no, .. } = plan.get(plan.root.unwrap()) else {
        return Err("join plan root".into());
    };
    let mut paths = vec![];
    for arm in [yes, no] {
        let Node::Exit(e) = plan.get(*arm) else {
            return Err("join plan arm".into());
        };
        let (mode, v, target) = match &e.completion {
            Completion::Return(v) => ("return", v, J::Null),
            Completion::Control(Value::Transfer {
                kind,
                value,
                target,
            }) => (kind.as_ref(), value.as_ref(), json!(bytes_text(target)?)),
            _ => return Err("join completion".into()),
        };
        let effects=e.effects.iter().map(|effect|if let Effect::HeapSet{target,key,value}=effect{let Value::Bytes(key)=key else{return Err("join key".into())};Ok(json!({"target":bytes_text(target)?,"key":chiburu_analysis::value::hex(key),"value":bytes_text(value)?}))}else{Err("join effect".into())}).collect::<R<Vec<_>>>()?;
        let names = IndexMap::from([(box_ref.local()?, "box".into())]);
        let aliases = ["left", "right"]
            .iter()
            .map(|k| Ok(observe(&e.state.env[&Value::text(k)], &names)?["ref"].clone()))
            .collect::<R<Vec<_>>>()?;
        paths.push(json!({"value":obs(v)?,"mode":mode,"target":target,"effects":effects,"heap":{"box":{"field":obs(&e.state.object(&box_ref)?.ivars["field"])?}},"alias":aliases}));
    }
    Ok(json!({"paths":paths}))
}
fn bytes_text(v: &Value) -> R<String> {
    let Value::Bytes(b) = v else {
        return Err("expected test text".into());
    };
    String::from_utf8(b.as_ref().clone()).map_err(|e| e.to_string().into())
}
fn raiseif(mut m: Machine, x: &J) -> R<J> {
    use chiburu_analysis::symbolic;
    let mut rows = vec![("RAISEIF", vec![1]), ("RETURN", vec![2])];
    if s(x, "ensure") != "none" {
        rows.extend([
            ("EXCEPT", vec![3]),
            ("LOADI8", vec![4, 1]),
            (
                if s(x, "ensure") == "override" {
                    "RETURN"
                } else {
                    "SETIV"
                },
                if s(x, "ensure") == "override" {
                    vec![4]
                } else {
                    vec![4, 0]
                },
            ),
            ("RAISEIF", vec![3]),
            ("RETURN", vec![2]),
        ])
    }
    let rid = simple(&mut m, rows, vec!["@cleaned".into()], vec![], vec![]);
    if s(x, "ensure") != "none" {
        let mut record = m.records[&rid].as_ref().clone();
        record.catch_handlers.push(Handler {
            kind: 1,
            begin: 0,
            end: 2,
            target: 2,
        });
        m.insert(record)
    }
    let receiver = allocate(&mut m, "Object", vec![]);
    let pending = Value::Pointer {
        id: Box::new(Value::Record(
            "argument".into(),
            Rc::new(vec![Value::int(0)]),
        )),
        domain: None,
    };
    m.types.insert(
        pending.clone(),
        x["classes"]
            .as_array()
            .unwrap()
            .iter()
            .map(|v| v.as_str().unwrap().to_owned())
            .collect(),
    );
    m.enter(Call {
        rid,
        receiver: receiver.clone(),
        args: vec![pending.clone(), Value::int(37)],
        closure: Value::Nil,
        block: Value::Nil,
        entry: None,
        keywords: vec![],
        destination: 0,
    })?;
    let plan = match symbolic::analyze(m) {
        Ok(p) => p,
        Err(Failure::Refusal(reason)) => return Ok(json!({"refused":reason,"outcomes":[]})),
        Err(e) => return Err(e),
    };
    let mut outcomes = vec![];
    for e in symbolic::leaves(&plan) {
        let cleaned = obs(e
            .state
            .object(&receiver)?
            .ivars
            .get("@cleaned")
            .unwrap_or(&Value::Nil))?;
        outcomes.push(match &e.completion{Completion::Return(v)=>json!({"mode":"return","value":obs(v)?,"cleaned":cleaned}),Completion::Raise(Value::Error{class,identity,message,backtrace,cause,..})=>{
 let expected=symbolic::error_from_pointer(class,&pending);let Value::Error{message:em,backtrace:eb,cause:ec,..}=expected else{unreachable!()};json!({"mode":"raise","klass":class,"identity":if **identity==pending{"pending"}else{"wrong"},"message":if message==&em{"pending.message"}else{"wrong"},"backtrace":if backtrace==&eb{"pending.backtrace"}else{"wrong"},"cause":if cause==&ec{"pending.cause"}else{"wrong"},"cleaned":cleaned})},_=>return Err("symbolic raise completion".into())});
    }
    Ok(json!({"refused":null,"outcomes":outcomes}))
}
fn residual_plan(
    base: &Machine,
    mode: &str,
    reverse: bool,
) -> R<(chiburu_analysis::plan::Plan, Value, Value)> {
    use chiburu_analysis::{ids::LoopId, symbolic};
    let mut m = base.clone();
    let rows = match mode {
        "each" => vec![("RETURN", vec![1])],
        "break" => vec![("BREAK", vec![1])],
        "raise" => vec![
            ("GETUPVAR", vec![2, 6, 0]),
            ("RAISEIF", vec![2]),
            ("RETURN", vec![1]),
        ],
        "store" => vec![
            ("GETUPVAR", vec![3, 7, 0]),
            ("GETUPVAR", vec![4, 5, 0]),
            ("MOVE", vec![5, 1]),
            ("SEND", vec![3, 0, 2]),
            ("RETURN", vec![1]),
        ],
        "carry" => vec![("SETUPVAR", vec![1, 6, 0]), ("RETURN", vec![1])],
        _ => return Err("residual fixture mode".into()),
    };
    let child = simple(&mut m, rows, vec!["[]=".into()], vec![], vec![]);
    let maker = simple(
        &mut m,
        vec![
            ("MOVE", vec![6, 1]),
            ("MOVE", vec![7, 2]),
            ("MOVE", vec![5, 3]),
            ("BLOCK", vec![1, 0]),
            ("RETURN", vec![1]),
        ],
        vec![],
        vec![child],
        vec![],
    );
    let argument = |n, class: &str| Value::Pointer {
        id: Box::new(Value::Record(
            "argument".into(),
            Rc::new(vec![Value::int(n)]),
        )),
        domain: Some(format!("class:{class}").into()),
    };
    let mut error = Value::error("RuntimeError");
    if let Value::Error {
        message,
        identity,
        backtrace,
        ..
    } = &mut error
    {
        *message = Box::new(argument(3, "String"));
        *identity = Box::new(argument(2, "RuntimeError"));
        *backtrace = Box::new(Value::Record(
            "backtrace".into(),
            Rc::new(vec![Value::text("trace")]),
        ))
    }
    let block = returned(run(
        &mut m,
        maker,
        Value::Nil,
        vec![error.clone(), argument(1, "Hash"), Value::text("k")],
        Value::Nil,
    )?)?;
    // This is the body of a live each invocation. The synthetic maker only
    // builds its lexical environment; the surrounding caller remains active.
    let Value::Block { frame, .. } = &block else { return Err("iterator block".into()); };
    m.outer_homes.push(m.state.object(&Value::Local(*frame))?.ivars["return_home"].clone());
    let plan = symbolic::each(m, argument(0, "Array"), block.clone(), reverse, LoopId(0))?;
    Ok((plan, block, error))
}
fn residual_loop(base: &Machine, x: &J) -> R<J> {
    use chiburu_analysis::plan::{Effect, Node};
    let (plan, block, error) = match residual_plan(base, s(x, "mode"), b(x, "reverse")) {
        Ok(v) => v,
        Err(Failure::Refusal(e)) if e == "runtime loop needs a carried value for object 0" => {
            return Ok(
                json!({"refused":true,"plan":null,"visits":[],"effects":[],"result":null,"mode":"refused","identity":true}),
            )
        }
        Err(e) => return Err(e),
    };
    let Node::Loop {
        id,
        reverse,
        body,
        next,
        ..
    } = plan.get(plan.root.unwrap())
    else {
        return Err("residual root".into());
    };
    let pointer = |v: &Value| -> R<&'static str> {
        let Value::Pointer { id: val, .. } = v else {
            return Err("residual pointer".into());
        };
        if **val == Value::Record("element".into(), Rc::new(vec![Value::int(id.0 as i64)])) {
            Ok("element")
        } else if **val == Value::Record("argument".into(), Rc::new(vec![Value::int(0)])) {
            Ok("input")
        } else {
            Err("unknown residual pointer".into())
        }
    };
    let body = plan.get(*body);
    let (after, after_effects) = match plan.get(*next) {
        Node::Exit(e) => (e.as_ref(), &e.effects),
        _ => return Err("residual continuation".into()),
    };
    let Completion::Return(after_value) = &after.completion else {
        return Err("residual final completion".into());
    };
    let final_name = pointer(after_value)?;
    let (op, result, effects, completion) = match body {
        Node::LoopNext {
            id: target,
            effects,
            ..
        } => {
            if target != id {
                return Err("residual backedge".into());
            }
            ("next".to_owned(), "".to_owned(), effects, None)
        }
        Node::Exit(e) => match &e.completion {
            Completion::Control(Value::Transfer { kind, value, .. }) => (
                kind.to_string(),
                pointer(value)?.to_owned(),
                &e.effects,
                Some(&e.completion),
            ),
            Completion::Raise(Value::Error { class, .. }) => (
                "raise".into(),
                class.to_string(),
                &e.effects,
                Some(&e.completion),
            ),
            _ => return Err("residual body completion".into()),
        },
        _ => return Err("residual body".into()),
    };
    let kinds = |effects: &[Effect]| -> R<Vec<&'static str>> {
        effects
            .iter()
            .map(|e| match e {
                Effect::Barrier => Ok("heap_barrier"),
                Effect::HeapSet { .. } => Ok("heap_set"),
                _ => Err("unknown loop effect".into()),
            })
            .collect()
    };
    let observed_plan = json!({"reverse":reverse,"body":op,"body_value":result,"after_value":final_name,"body_steps":kinds(effects)?,"after_steps":kinds(after_effects)?});
    // Requests enter only this independent evaluator, after the plan was constructed.
    let mut values = x["values"].as_array().unwrap().clone();
    if *reverse {
        values.reverse()
    }
    let mut visits = vec![];
    let mut writes = vec![];
    let mut mode = "return";
    let mut answer = json!({"ref":"input"});
    let mut identity = true;
    for element in values {
        visits.push(element.clone());
        for effect in effects {
            match effect {
                Effect::Barrier => {}
                Effect::HeapSet { target, key, value } => {
                    let Value::Pointer { id, .. } = target else {
                        return Err("effect target".into());
                    };
                    if **id != Value::Record("argument".into(), Rc::new(vec![Value::int(1)]))
                        || *key != Value::text("k")
                        || pointer(value)? != "element"
                    {
                        return Err("unsupported test effect".into());
                    }
                    writes.push(element.clone())
                }
                _ => return Err("unsupported test effect".into()),
            }
        }
        if op == "break" {
            answer = element;
            if let Some(Completion::Control(Value::Transfer { target, .. })) = completion {
                identity = **target == block
            } else {
                return Err("break target".into());
            }
            break;
        }
        if op == "raise" {
            answer = json!(result);
            mode = "raise";
            identity = matches!(completion,Some(Completion::Raise(v))if *v==error);
            break;
        }
        if op != "next" {
            return Err("unsupported test loop".into());
        }
    }
    Ok(
        json!({"refused":false,"plan":observed_plan,"visits":visits,"effects":writes,"result":answer,"mode":mode,"identity":identity}),
    )
}
