#[path = "../src/block_flow.rs"]
mod block_flow;
#[path = "../src/flow.rs"]
mod flow;
#[path = "../src/opcode.rs"]
mod opcode;

use std::io::{self, Read};

fn main() {
    let mut input = String::new();
    io::stdin().read_to_string(&mut input).unwrap();
    let records: Vec<flow::Record> = serde_json::from_str(&input).unwrap();
    let regions: Vec<Vec<_>> = records.iter().map(|record| {
        let flow = flow::Flow::decode(record);
        (0..record.instructions.len()).map(|origin| {
            block_flow::join(record, &flow, origin, record.instructions.len() - 1, 64, |_| true)
        }).collect()
    }).collect();
    println!("{}", serde_json::to_string(&regions).unwrap());
}
