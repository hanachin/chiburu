//! Lossless step-sequence sharing for review JSON.
use serde_json::{json, Value};
use std::collections::HashMap;

const ENCODING: &str = "chiburu-review-step-sequences-v1";

#[derive(Default)]
struct Steps {
    instructions: Vec<Value>,
    instruction_ids: HashMap<Vec<u8>, usize>,
    sequences: Vec<(i64, usize)>,
    edges: HashMap<(i64, usize), i64>,
}

impl Steps {
    fn encode(&mut self, steps: Value) -> Result<Value, String> {
        let Value::Array(steps) = steps else {
            return Err("review steps must be an array".into());
        };
        let mut parent = -1;
        for step in steps {
            let key = serde_json::to_vec(&step).map_err(|error| error.to_string())?;
            let instruction = *self.instruction_ids.entry(key).or_insert_with(|| {
                let id = self.instructions.len();
                self.instructions.push(step);
                id
            });
            let edge = (parent, instruction);
            parent = *self.edges.entry(edge).or_insert_with(|| {
                let id = self.sequences.len() as i64;
                self.sequences.push(edge);
                id
            });
        }
        Ok(json!({"sequence": parent}))
    }
}

fn transform(
    plan: &mut serde_json::Map<String, Value>,
    mut steps: impl FnMut(Value) -> Result<Value, String>,
) -> Result<(), String> {
    if let Some(root) = plan.get_mut("steps") {
        *root = steps(root.take())?;
    }
    let blocks = plan.get_mut("blocks").and_then(Value::as_array_mut)
        .ok_or("review blocks must be an array")?;
    for block in blocks {
        let block = block.as_object_mut().ok_or("review block must be an object")?;
        if let Some(root) = block.get_mut("steps") {
            *root = steps(root.take())?;
        }
    }
    Ok(())
}

pub fn pack(mut input: Value) -> Result<Value, String> {
    let plan = input.as_object_mut().ok_or("review plan must be an object")?;
    if ["review_encoding", "review_instructions", "review_sequences"]
        .iter().any(|field| plan.contains_key(*field))
    {
        return Err("review plan already contains encoding metadata".into());
    }
    if !plan.contains_key("blocks") && plan.get("tree").is_some_and(Value::is_object) {
        return Ok(input);
    }
    let mut steps = Steps::default();
    transform(plan, |value| steps.encode(value))?;
    plan.insert("review_encoding".into(), ENCODING.into());
    plan.insert("review_instructions".into(), steps.instructions.into());
    plan.insert("review_sequences".into(), json!(steps.sequences));
    Ok(input)
}

pub fn expand(mut input: Value) -> Result<Value, String> {
    let plan = input.as_object_mut().ok_or("review plan must be an object")?;
    match plan.get("review_encoding") {
        None | Some(Value::Null) => return Ok(input),
        Some(value) if value == ENCODING => {}
        _ => return Err("unknown review plan encoding".into()),
    }
    plan.remove("review_encoding");
    let Some(Value::Array(instructions)) = plan.remove("review_instructions") else {
        return Err("review instructions must be an array".into());
    };
    let Some(Value::Array(sequences)) = plan.remove("review_sequences") else {
        return Err("review sequences must be an array".into());
    };
    let mut edges = Vec::with_capacity(sequences.len());
    for (index, edge) in sequences.iter().enumerate() {
        let [parent, step] = edge.as_array().map(Vec::as_slice)
            .ok_or("invalid review sequence edge")? else {
            return Err("invalid review sequence edge".into());
        };
        let parent = parent.as_i64().filter(|&id| id >= -1 && id < index as i64)
            .ok_or("invalid review sequence parent")?;
        let step = step.as_u64().and_then(|id| usize::try_from(id).ok())
            .filter(|&id| id < instructions.len()).ok_or("invalid review instruction index")?;
        edges.push((parent, step));
    }
    transform(plan, |value| {
        let root = value.as_object().filter(|map| map.len() == 1)
            .ok_or("invalid review sequence root")?;
        let mut index = root.get("sequence").and_then(Value::as_i64)
            .filter(|&id| id >= -1 && id < edges.len() as i64)
            .ok_or("invalid review sequence index")?;
        let mut steps = Vec::new();
        while index != -1 {
            let (parent, instruction) = edges[index as usize];
            steps.push(instructions[instruction].clone());
            index = parent;
        }
        steps.reverse();
        Ok(steps.into())
    })?;
    Ok(input)
}
