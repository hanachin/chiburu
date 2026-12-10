//! Test-only profiling of current-input source transfers and reference scans.
mod value { pub use chiburu_analysis::value::*; }
#[path = "../src/immutable_references.rs"] mod immutable_references;
use chiburu_analysis::{flow::{Instruction,Record},machine::{Call,Machine},value::Value,world::World};
use std::{hint::black_box,rc::Rc,time::Instant};
use serde_json::json;
fn bench(enabled:bool)->(u128,u64) {
    let world=World::new(json!({"objects":[],"classes":{},"methods":{},"ireps":[]})).unwrap();
    let mut m=Machine::new(world).unwrap();m.source_transfers_enabled=enabled;
    let mut instructions:Vec<_>=(0..192).map(|pc|Instruction{pc,op:if pc%3==0{"STRING"}else{"MOVE"}.into(),
        args:if pc%3==0{vec![1,0]}else{vec![2,1]}.into(),aot_jump_target:None}).collect();
    instructions.push(Instruction{pc:192,op:"RETURN".into(),args:vec![1].into(),aot_jump_target:None});
    m.insert(Record{id:1,nregs:4,nlocals:3,ilen:193,instructions,catch_handlers:vec![],symbols:vec![],children:vec![],
        pool:vec![json!({"type":0,"bytes":"6162636465666768696a6b6c6d6e6f707172737475767778797a"})]});
    let start=Instant::now();let mut visits=0;
    for _ in 0..500 {
        m.state=Default::default();m.counts=Default::default();m.stack.clear();
        m.enter(Call{rid:1,receiver:Value::Nil,args:vec![],closure:Value::Nil,block:Value::Nil,entry:None,keywords:vec![],destination:0}).unwrap();
        black_box(m.run().unwrap());visits+=m.counts.instructions;
    }
    (start.elapsed().as_micros(),visits)
}
fn main(){
    let mut timings=vec![];
    for _ in 0..8 {timings.push(json!({"ordinary":bench(false),"reuse":bench(true)}));}
    let mut dag=Value::Sequence(Rc::new(vec![Value::Local(1),Value::Local(2)]));
    for _ in 0..16 {dag=Value::Sequence(Rc::new(vec![dag.clone(),dag]));}
    let mut naive=vec![];dag.references(&mut naive);
    let mut pool=immutable_references::Pool::default();let mut refs=vec![];pool.extend(&dag,&mut refs);
    let unique:std::collections::BTreeSet<_>=naive.iter().copied().collect();
    assert_eq!(unique,refs.iter().copied().collect());
    println!("{}",json!({"timings_us":timings,"naive_reference_occurrences":naive.len(),"memo_value_visits":pool.visits,
        "memo_hits":pool.hits,"local_roots":refs}));
}
