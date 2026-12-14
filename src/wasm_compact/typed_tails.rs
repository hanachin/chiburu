//! Move matching fall-through suffixes past their common if/end, keeping the
//! suffix operands on the stack as typed results of the conditional.
use super::binary::{Body, Module, Op, Result, Rewrite, Signature};
use super::outline::{effect, operand_type};
use super::sequence::{signed_constant, Sequence};
use serde_json::{json, Value};
use std::collections::HashMap;

fn rewind(m: &Module<'_>, body: &Body<'_>, op: &Op, stack: &mut Vec<u8>) -> Option<()> {
    if op.code == 0x1b {
        let ty = stack.pop()?;
        stack.extend([ty, ty, 0x7f]);
        return Some(());
    }
    let (pops, results) = effect(m, body, op, true)?;
    stack.truncate(stack.strip_suffix(results)?.len());
    for i in 0..pops {
        stack.push(operand_type(m, body, op, i)?);
    }
    Some(())
}

fn block_signature<'a>(module: &'a Module<'_>, ty: i64) -> Option<(&'a [u8], &'a [u8])> {
    Some(match ty {
        -64 => (&[], &[]),
        -4..=-1 => {
            const NUMERIC: [u8; 4] = [0x7f, 0x7e, 0x7d, 0x7c];
            let pos = (-1 - ty) as usize;
            (&[], &NUMERIC[pos..pos + 1])
        }
        _ => {
            let (params, results) = module.types.get(usize::try_from(ty).ok()?)?;
            (params, results)
        }
    })
}

type BlockTypes<'a> = HashMap<(&'a [u8], &'a [u8]), i64>;

fn available_types(types: &[Signature]) -> BlockTypes<'_> {
    let mut ids = HashMap::new();
    for (i, (params, results)) in types.iter().enumerate().rev() {
        ids.insert((params.as_slice(), results.as_slice()), i as i64);
    }
    for (i, value) in [0x7f, 0x7e, 0x7d, 0x7c].iter().enumerate() {
        ids.insert((&[], std::slice::from_ref(value)), -1 - i as i64);
    }
    ids.insert((&[], &[]), -64);
    ids
}

#[derive(Default)]
struct Frame {
    start: usize,
    alternative: Option<usize>,
    targeted: bool,
}

fn share(
    m: &Module<'_>,
    types: &BlockTypes<'_>,
    body: &Body<'_>,
    start: usize,
    mid: usize,
    end: usize,
) -> Option<(usize, Sequence)> {
    let header = &body.ops[start];
    let (params, results) = block_signature(m, header.arg)?;
    let mut stack = results.to_vec();
    let mut best = None;
    let mut best_gain = 0;
    let mut length = 0;
    for (i, (left, right)) in body.ops[start + 1..mid]
        .iter()
        .rev()
        .zip(body.ops[mid + 1..end].iter().rev())
        .enumerate()
    {
        if body.bytes_for(left) != body.bytes_for(right) || rewind(m, body, left, &mut stack).is_none() {
            break;
        }
        length += left.range.len();
        if let Some(&id) = types.get(&(params, stack.as_slice())) {
            let mut new_header = Sequence::default();
            signed_constant(&mut new_header, 0x04, id);
            let gain = (length + header.range.len()).saturating_sub(new_header.len());
            if gain > best_gain {
                best_gain = gain;
                best = Some((i + 1, new_header));
            }
        }
    }
    best
}

pub(super) fn compact<'a>(m: &Module<'a>) -> Result<(Option<Module<'a>>, Value)> {
    let types = available_types(&m.types);
    let mut rewrite = Rewrite::new(m);
    let mut joins = 0;
    let mut moved = 0;
    for (f, body) in m.bodies.iter().enumerate() {
        let mut frames = vec![Frame::default()]; // implicit function label
        for (pos, op) in body.ops.iter().enumerate() {
            match op.code {
                0x02..=0x04 => frames.push(Frame {
                    start: pos,
                    ..Frame::default()
                }),
                0x05 => frames.last_mut().unwrap().alternative = Some(pos),
                0x0c..=0x0e => {
                    let depth = frames.len();
                    for &target in op.branches() {
                        frames[depth - 1 - target].targeted = true;
                    }
                }
                0x0b => {
                    let frame = frames.pop().unwrap();
                    let Some(mid) = frame.alternative else { continue };
                    // An explicit exit would newly execute the shared suffix.
                    if frame.targeted {
                        continue;
                    }
                    let Some((count, header)) = share(m, &types, body, frame.start, mid, pos) else {
                        continue;
                    };
                    let left = body.ops[mid - count].range.start..body.ops[mid].range.start;
                    let right = body.ops[pos - count].range.start..op.range.start;
                    let mut after = Sequence::default();
                    after.push(0x0b);
                    for source in &body.ops[mid - count..mid] {
                        after.copy(source, body.bytes_for(source));
                    }
                    let edits = &mut rewrite.edits[f];
                    edits.push((body.ops[frame.start].range.clone(), header));
                    edits.push((left, Sequence::default()));
                    edits.push((right.start..op.range.end, after));
                    joins += 1;
                    moved += count;
                }
                _ => (),
            }
        }
    }
    let result = if joins == 0 { None } else { Some(rewrite.apply(m)?) };
    Ok((result, json!({"joins": joins, "moved_instructions": moved})))
}
