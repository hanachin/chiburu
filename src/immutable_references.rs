//! Read-only projection scope for transitive local-reference summaries.
//! A memo owns every Rc it keys, so copy-on-write and address reuse cannot
//! change a cached value. Mutable heap contents are always read by the caller.
use crate::value::Value;
use std::{collections::{HashMap, HashSet}, rc::Rc};

struct Entry { _owner: Rc<Vec<Value>>, roots: Rc<[u64]> }

pub(crate) struct Pool {
    memo: HashMap<usize, Entry>,
    limit: usize,
    pub(crate) visits: usize,
    pub(crate) hits: usize,
}

impl Default for Pool {
    fn default() -> Self { Self::new(65_536) }
}

impl Pool {
    pub(crate) fn new(limit: usize) -> Self {
        Self { memo: HashMap::new(), limit, visits: 0, hits: 0 }
    }

    pub(crate) fn extend(&mut self, value: &Value, output: &mut Vec<u64>) {
        match value {
            Value::Local(id) => { self.visits += 1; output.push(*id); return; }
            Value::Sequence(items) | Value::Record(_, items) => {
                if let Some(entry) = self.memo.get(&(Rc::as_ptr(items) as usize)) {
                    self.visits += 1;
                    self.hits += 1;
                    output.extend_from_slice(&entry.roots);
                    return;
                }
            }
            Value::Block { .. } | Value::Pointer { .. }
                | Value::Error { .. } | Value::Transfer { .. } => (),
            _ => { self.visits += 1; return; }
        }
        enum Work<'a> { Visit(&'a Value), Finish(&'a Rc<Vec<Value>>, usize) }
        let mut work = vec![Work::Visit(value)];
        let mut roots = Vec::<u64>::new();
        let mut uncached = HashSet::new();
        while let Some(item) = work.pop() {
            match item {
                Work::Finish(values, start) => {
                    let mut unique: Vec<_> = roots.drain(start..).collect();
                    unique.sort_unstable();
                    unique.dedup();
                    roots.extend_from_slice(&unique);
                    if self.memo.len() < self.limit {
                        let refs = unique.into();
                        self.memo.insert(Rc::as_ptr(values) as usize, Entry { _owner: values.clone(), roots: refs });
                    }
                }
                Work::Visit(value) => {
                    self.visits += 1;
                    match value {
                        Value::Local(id) => roots.push(*id),
                        Value::Sequence(values) | Value::Record(_, values) => {
                            let key = Rc::as_ptr(values) as usize;
                            if let Some(entry) = self.memo.get(&key) {
                                self.hits += 1;
                                roots.extend_from_slice(&entry.roots);
                            } else if self.memo.len() >= self.limit {
                                if uncached.insert(key) {
                                    work.extend(values.iter().map(Work::Visit));
                                }
                            } else {
                                work.push(Work::Finish(values, roots.len()));
                                work.extend(values.iter().map(Work::Visit));
                            }
                        }
                        Value::Block { receiver, incoming, frame, copy, .. } => {
                            roots.push(*frame);
                            roots.extend(copy);
                            work.push(Work::Visit(receiver));
                            work.push(Work::Visit(incoming));
                        }
                        Value::Pointer { id, .. } => work.push(Work::Visit(id)),
                        Value::Error { message, identity, backtrace, cause, .. } => {
                            work.extend([message, identity, backtrace, cause].into_iter().map(|v| Work::Visit(v)));
                        }
                        Value::Transfer { value, target, .. } => {
                            work.push(Work::Visit(value)); work.push(Work::Visit(target));
                        }
                        _ => (),
                    }
                }
            }
        }
        roots.sort_unstable();
        roots.dedup();
        output.extend(roots);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::BTreeSet;

    fn oracle(value: &Value) -> BTreeSet<u64> {
        let mut out=vec![]; value.references(&mut out); out.into_iter().collect()
    }
    fn roots(pool: &mut Pool, value: &Value) -> BTreeSet<u64> {
        let mut out=vec![]; pool.extend(value,&mut out); out.into_iter().collect()
    }

    #[test]
    fn all_reference_bearing_variants_keep_local_identity() {
        let mut pool=Pool::default();
        for id in 0..64 {
            let leaf=Value::Sequence(Rc::new(vec![Value::Local(id),Value::Saved(id+1),Value::int(id as i64)]));
            let values=vec![leaf.clone(),Value::Record("tag".into(),Rc::new(vec![leaf.clone(),Value::Local(id+2)])),
                Value::Pointer{id:Box::new(leaf.clone()),domain:None},
                Value::Block{rid:99,receiver:Box::new(leaf.clone()),frame:id+3,incoming:Box::new(leaf.clone()),strict:false,copy:None},
                Value::Error{class:"Error".into(),message:Box::new(leaf.clone()),identity:Box::new(Value::Local(id+4)),
                    backtrace:Box::new(leaf.clone()),cause:Box::new(Value::Local(id+5)),cause_explicit:true},
                Value::Transfer{kind:"return".into(),value:Box::new(leaf.clone()),target:Box::new(Value::Local(id+6))}];
            for value in values { assert_eq!(roots(&mut pool,&value),oracle(&value)); }
        }
        assert!(pool.hits>64);
    }

    #[test]
    fn copied_containers_and_mutable_heap_are_observed_again() {
        let mut pool=Pool::default();
        let mut values=Rc::new(vec![Value::Local(1)]);
        assert_eq!(roots(&mut pool,&Value::Sequence(values.clone())),[1].into());
        Rc::make_mut(&mut values).push(Value::Local(2));
        assert_eq!(roots(&mut pool,&Value::Sequence(values)),[1,2].into());
        let mut state=crate::state::State::default();
        let (a,next)=state.allocate("Array","Array",Default::default(),vec![]);state=next;
        let (b,next)=state.allocate("Array","Array",Default::default(),vec![]);state=next;
        let root=Value::Sequence(Rc::new(vec![a.clone()]));
        assert_eq!(state.project(&[root.clone()],&Default::default(),false).heap.len(),1);
        state=state.replace_data(&a,vec![b]).unwrap();
        assert_eq!(state.project(&[root],&Default::default(),false).heap.len(),2);
    }

    #[test]
    fn bounded_memo_and_shared_dag_preserve_all_roots() {
        let mut value=Value::Sequence(Rc::new(vec![Value::Local(1),Value::Local(2)]));
        for _ in 0..24 { value=Value::Sequence(Rc::new(vec![value.clone(),value])); }
        for limit in [0,1,4,8,32,65536] {
            let mut pool=Pool::new(limit);
            assert_eq!(roots(&mut pool,&value),[1,2].into());
            assert!(pool.memo.len()<=limit);
            assert!(pool.visits<150);
        }
    }
}
