use std::collections::{BTreeMap, HashMap};

/// Share suffixes of a prefix-free finite language. For absolute start and
/// end anchors, there is at most one matching word, so priority is immaterial.
pub(crate) fn table(words: &[Vec<u8>]) -> Option<Vec<u8>> {
    #[derive(Default)]
    struct State {
        accepts: bool,
        edges: BTreeMap<u8, usize>,
    }
    let mut states = vec![State::default()];
    for word in words {
        let mut current = 0;
        for &byte in word {
            if states[current].accepts {
                return None;
            }
            current = match states[current].edges.get(&byte) {
                Some(&target) => target,
                None => {
                    let target = states.len();
                    // Each row needs at least one byte. Stop before the
                    // serialized offsets could exceed their width.
                    if target >= u16::MAX as usize {
                        return None;
                    }
                    states[current].edges.insert(byte, target);
                    states.push(State::default());
                    target
                }
            };
        }
        if !states[current].edges.is_empty() {
            return None;
        }
        states[current].accepts = true;
    }

    let mut output = u32::MAX.to_le_bytes().to_vec();
    output.extend([0, 0]); // root address, filled after its descendants
    let mut offsets = vec![0; states.len()];
    let mut interned = HashMap::new();
    for (index, state) in states.into_iter().enumerate().rev() {
        let row: Vec<_> = state.edges.into_iter()
            .map(|(byte, target)| (byte, offsets[target])).collect();
        let offset = if let Some(&offset) = interned.get(&row) {
            offset
        } else {
            let offset = u16::try_from(output.len()).ok()?;
            output.push(u8::try_from(row.len()).ok()?);
            for &(byte, to) in &row {
                output.push(byte);
                output.extend(u16::to_le_bytes(to));
            }
            interned.insert(row, offset);
            offset
        };
        offsets[index] = offset;
    }
    output[4..6].copy_from_slice(&offsets[0].to_le_bytes());
    Some(output)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn shares_suffixes_only_for_prefix_free_alternatives() {
        let words = [b"abc".to_vec(), b"xbc".to_vec(), b"ybc".to_vec()];
        let encoded = table(&words).unwrap();
        let root = usize::from(u16::from_le_bytes(encoded[4..6].try_into().unwrap()));
        assert_eq!(encoded[root], 3);
        assert_eq!([encoded[root + 1], encoded[root + 4], encoded[root + 7]], *b"axy");
        assert_eq!(encoded[root + 2..root + 4], encoded[root + 5..root + 7]);
        assert_eq!(encoded[root + 2..root + 4], encoded[root + 8..root + 10]);
        assert!(table(&[b"a\n".to_vec(), b"a".to_vec()]).is_none());
        assert!(table(&[b"a".to_vec(), b"a\n".to_vec()]).is_none());
    }
}
