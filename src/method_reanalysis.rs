//! Count completed frame entries, including speculative entries on cloned machines.
//! A fork of an already active frame deliberately does not count as another entry.
use crate::flow::Record;
use crate::{
    machine::{Activation, ReturnTo},
    value::Value,
};
use serde_json::{json, Value as Json};
use sha2::{Digest, Sha256};
use std::{collections::BTreeMap, rc::Rc};

#[derive(Debug, Default)]
pub(crate) struct Census {
    // Keep the source alive while indexing its pointer. Speculative machines can
    // synthesize different records with the same numeric IREP.
    records: BTreeMap<usize, (Rc<Record>, usize)>,
    indices: BTreeMap<(u64, [u8; 32]), usize>,
    bodies: Vec<Body>,
}

#[derive(Debug, Default)]
struct Body {
    name: Option<String>,
    first: Option<&'static str>,
    reasons: BTreeMap<&'static str, u64>,
    callers: BTreeMap<(u64, usize), u64>,
    decisions: BTreeMap<&'static str, u64>,
    shortcuts: BTreeMap<&'static str, u64>,
}

impl Census {
    fn body(&mut self, record: &Rc<Record>) -> &mut Body {
        let ptr = Rc::as_ptr(record) as usize;
        let index = self
            .records
            .entry(ptr)
            .or_insert_with(|| {
                let mut hash = Sha256::new();
                serde_json::to_writer(&mut hash, record).expect("serializable method record");
                let index = self
                    .indices
                    .entry((record.id, hash.finalize().into()))
                    .or_insert_with(|| {
                        self.bodies.push(Body::default());
                        self.bodies.len() - 1
                    });
                (record.clone(), *index)
            })
            .1;
        &mut self.bodies[index]
    }

    pub(crate) fn enter(
        &mut self,
        frame: &Activation,
        caller: Option<&Activation>,
        reason: Option<&'static str>,
    ) {
        let body = self.body(&frame.record);
        if body.name.is_none() {
            body.name.clone_from(&frame.entry);
        }
        let reason = reason.unwrap_or_else(|| match &frame.return_to {
            ReturnTo::RackResponse => "request entry",
            ReturnTo::Constructor(_) => "constructor continuation",
            ReturnTo::Caller if frame.closure != Value::Nil => "direct closure entry",
            ReturnTo::Caller => "direct source entry (no recorded lookup)",
            ReturnTo::HashEach(_) => "Hash iterator continuation",
            ReturnTo::Catch(_) => "catch continuation",
            ReturnTo::RespondTo => "respond_to? continuation",
            ReturnTo::DefinedMethod(_) => "defined? continuation",
            ReturnTo::DefinitionScope { .. } => "definition scope",
            ReturnTo::ArrayInitialize(_) => "Array initializer continuation",
            ReturnTo::StringSubstitution(_) => "String substitution continuation",
            ReturnTo::Interpolate(_) => "interpolation continuation",
            ReturnTo::RegexpSubstitution(_) => "Regexp substitution continuation",
            ReturnTo::RegexpIndex => "Regexp index continuation",
            ReturnTo::Negate => "negation continuation",
        });
        body.first.get_or_insert(reason);
        *body.reasons.entry(reason).or_default() += 1;
        if let Some(caller) = caller {
            *body
                .callers
                .entry((caller.record.id, caller.pc))
                .or_default() += 1;
        }
    }

    pub(crate) fn shortcut(&mut self, record: &Rc<Record>, kind: &'static str) {
        *self.body(record).shortcuts.entry(kind).or_default() += 1;
    }

    pub(crate) fn decision(&mut self, record: &Rc<Record>, reason: &'static str) {
        *self.body(record).decisions.entry(reason).or_default() += 1;
    }

    pub(crate) fn report(&self, names: &BTreeMap<u64, String>) -> Vec<Json> {
        self.indices.iter().map(|((rid, digest), index)| {
            let body = &self.bodies[*index];
            json!({
            "irep":rid, "record_sha256":crate::value::hex(digest), "lookups":body.decisions, "method":body.name.as_ref().or_else(|| names.get(rid)),
            "entries":body.reasons.values().sum::<u64>(), "first":body.first,
            "reasons":body.reasons, "shortcuts":body.shortcuts,
            "callers":body.callers.iter().map(|((rid, index), count)| json!([rid,index,count])).collect::<Vec<_>>(),
        })}).collect()
    }
}
