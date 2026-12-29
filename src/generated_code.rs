//! Code discovered during request analysis. Share instructions and stable
//! record identities across passes. Definitions still run in each RubyState.
use crate::{
    builtins::Failure,
    expr::Encoding,
    flow::Record,
    machine::{Call, Machine, Step},
    value::Value,
};
use serde_json::Value as Json;
use std::{
    collections::HashMap,
    io::Write,
    process::{Command, Stdio},
    rc::Rc,
};

#[derive(Debug)]
struct LinkedRecord {
    body: Rc<Record>,
    // Retain mrbc metadata (e.g. local names for Method#parameters).
    row: Rc<Json>,
}

type Unit = Rc<[LinkedRecord]>;

#[derive(Debug, PartialEq, Eq, Hash)]
pub(crate) enum Synthetic {
    Library(String),
    SymbolProc,
    Accessor(String, String, bool, Option<usize>),
}

#[derive(Debug, Default)]
pub(crate) struct Cache {
    // Distinct lexical scopes must not share record-indexed constant queries.
    units: HashMap<(Vec<String>, Vec<u8>), Unit>,
    synthetic: HashMap<Synthetic, u64>,
    last: Option<u64>,
    pub(crate) staging: crate::staged_call::Staging,
}

fn compile(source: &[u8]) -> Result<Vec<Json>, String> {
    let ruby = std::env::var_os("CHIBURU_GENERATED_RUBY").ok_or("generated Ruby compiler unavailable")?;
    let helper = std::env::var_os("CHIBURU_GENERATED_SOURCE").ok_or("generated Ruby helper unavailable")?;
    let mut child = Command::new(ruby)
        .arg(helper)
        .env_remove("RUBY_BOX")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("starting generated Ruby compiler: {e}"))?;
    let written = child.stdin.take().ok_or("missing Ruby compiler input")?.write_all(source);
    let out = child.wait_with_output().map_err(|e| e.to_string())?;
    if !out.status.success() {
        return Err(format!("compiling generated Ruby: {}", String::from_utf8_lossy(&out.stderr).trim()));
    }
    written.map_err(|e| e.to_string())?;
    serde_json::from_slice(&out.stdout).map_err(|e| format!("generated RITE: {e}"))
}

impl Cache {
    // Flows and liveness are shared by record ID. Two branches can discover
    // different code in the same position, so max(machine.records) alone
    // cannot safely assign identities to either kind of generated code.
    pub(crate) fn reserve(&mut self, m: &Machine, count: usize) -> Result<u64, Failure> {
        if count == 0 {
            return Err("empty generated unit".into());
        }
        let last = self.last.get_or_insert_with(|| {
            m.records.keys().copied().filter(|id| *id != crate::iteration::YIELD_RECORD).max().unwrap_or(0)
        });
        let offset = *last;
        *last = offset
            .checked_add(count as u64)
            .filter(|id| *id < crate::iteration::YIELD_RECORD)
            .ok_or("generated record limit")?;
        Ok(offset + 1)
    }

    pub(crate) fn synthetic(&mut self, m: &Machine, key: Synthetic, count: usize) -> Result<u64, Failure> {
        if let Some(base) = self.synthetic.get(&key) {
            return Ok(*base);
        }
        let base = self.reserve(m, count)?;
        self.synthetic.insert(key, base);
        Ok(base)
    }

    fn link(&mut self, m: &Machine, scope: Vec<String>, source: Vec<u8>) -> Result<Unit, Failure> {
        let key = (scope, source);
        if let Some(unit) = self.units.get(&key) {
            return Ok(unit.clone());
        }
        let rows = compile(&key.1)?;
        self.relocate(m, key, rows)
    }

    fn relocate(
        &mut self,
        m: &Machine,
        key: (Vec<String>, Vec<u8>),
        rows: Vec<Json>,
    ) -> Result<Unit, Failure> {
        let count = rows.len();
        let offset = self.reserve(m, count)? - 1;
        let mut records = Vec::with_capacity(count);
        for (i, mut row) in rows.into_iter().enumerate() {
            let index = i as u64 + 1;
            if row["id"].as_u64() != Some(index) {
                return Err("noncontiguous generated unit".into());
            }
            row["id"] = (index + offset).into();
            for child in row["children"].as_array_mut().ok_or("missing generated children")? {
                let id = child
                    .as_u64()
                    .filter(|n| *n > index && *n <= count as u64)
                    .ok_or("invalid generated child")?;
                *child = (offset + id).into();
            }
            let record = serde_json::from_value(row.clone()).map_err(|e| e.to_string())?;
            crate::core_calls::validate(&record)?;
            records.push(LinkedRecord { body: Rc::new(record), row: Rc::new(row) });
        }
        let unit: Unit = records.into();
        self.units.insert(key, unit.clone());
        Ok(unit)
    }
}

pub(crate) fn definitions(
    m: &mut Machine,
    owner: &str,
    source: &Value,
    destination: usize,
) -> Result<Step, Failure> {
    let source = {
        let arena = m.expressions.borrow();
        let bytes =
            arena.literal_bytes(source).ok_or("string evaluation requires a statically known source")?;
        if !bytes.is_ascii() && arena.encoding(source) != Some(Encoding::Utf8) {
            return Err("generated source requires UTF-8".into());
        }
        bytes
    };
    let parent = m.stack.last().ok_or("evaluation frame missing")?.record.id;
    let (mut scope, _) = m.world.lexical_scope(parent)?;
    scope.insert(0, owner.to_owned());
    let unit = m.generated_code.borrow_mut().link(m, scope.clone(), source)?;
    let root = install(m, unit, scope)?;
    m.flush()?;
    Ok(Step::DefinitionScope(
        Call {
            rid: root,
            receiver: Value::Class(owner.into()),
            args: vec![],
            closure: Value::Nil,
            block: Value::Nil,
            entry: None,
            keywords: vec![],
            destination,
        },
        owner.into(),
        None,
    ))
}

pub(crate) fn residual(m: &mut Machine, scope: Vec<String>, response: &Json) -> Result<u64, Failure> {
    let mut digest = vec![0xff];
    digest.extend_from_slice(response["digest"].as_str().ok_or("missing body digest")?.as_bytes());
    let key = (scope.clone(), digest);
    let unit = {
        let mut cache = m.generated_code.borrow_mut();
        if let Some(unit) = cache.units.get(&key) {
            unit.clone()
        } else {
            let rows = response["records"].as_array().ok_or("missing residual records")?.clone();
            cache.relocate(m, key, rows)?
        }
    };
    install(m, unit, scope)
}

fn install(m: &mut Machine, unit: Unit, scope: Vec<String>) -> Result<u64, Failure> {
    let root = unit[0].body.id;
    for LinkedRecord { body, row } in unit.iter() {
        if let Some(prev) = m.records.get(&body.id) {
            if !Rc::ptr_eq(body, prev) {
                return Err("generated record collision".into());
            }
            continue;
        }
        m.world.link_generated(body, row.clone());
        m.records.insert(body.id, body.clone());
    }
    m.world.request_lexical.insert(root, scope);
    Ok(root)
}

// Link the body without executing the definition. This is used for core
// operations whose callbacks must participate in normal Ruby dispatch.
pub(crate) fn helper(m: &mut Machine, owner: &str, source: &str) -> Result<u64, Failure> {
    let scope = vec![owner.to_owned()];
    let unit = m.generated_code.borrow_mut().link(m, scope.clone(), source.as_bytes().to_vec())?;
    let root = install(m, unit, scope)?;
    let [method] = m.records[&root].children.as_slice() else {
        return Err("expected one core helper".into());
    };
    Ok(*method)
}
