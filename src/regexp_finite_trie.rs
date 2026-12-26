use std::collections::{BTreeMap, HashMap};

/// Share suffixes of a prefix-free finite language. For absolute start and
/// end anchors, there is at most one matching word, so priority is immaterial.
pub(crate) fn table(words: &[Vec<u8>]) -> Option<Vec<u8>> {
    sequence(std::iter::once(words))
}

/// Link the accepting leaves of each atom to the root of the next.
/// Even a long product of independent choices needs only the sum of
/// their trie sizes. Offsets use the existing compact matcher format.
pub(crate) fn sequence<'a>(
    parts: impl DoubleEndedIterator<Item = &'a [Vec<u8>]>,
) -> Option<Vec<u8>> {
    let mut output = u32::MAX.to_le_bytes().to_vec();
    output.extend([0, 0]);
    let mut interned = HashMap::new();
    let mut next = None;
    for words in parts.rev() {
        next = Some(prepend(words, next, &mut output, &mut interned)?);
    }
    output[4..6].copy_from_slice(&next?.to_le_bytes());
    Some(output)
}

fn prepend(
    words: &[Vec<u8>], next: Option<u16>, output: &mut Vec<u8>,
    interned: &mut HashMap<Vec<(u8, u16)>, u16>,
) -> Option<u16> {
    if words.is_empty() { return None; }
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

    let mut offsets = vec![0; states.len()];
    for (index, state) in states.into_iter().enumerate().rev() {
        if state.accepts {
            if let Some(target) = next {
                offsets[index] = target;
                continue;
            }
        }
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
    Some(offsets[0])
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn links_choice_sets_without_enumerating_their_product() {
        let choices = [b"x".to_vec(), b"%78".to_vec()];
        let encoded = sequence(std::iter::repeat_n(choices.as_slice(), 32)).unwrap();
        assert!(encoded.len() < 512);
        let accepts = |input: &[u8]| {
            let offset = |pair: &[u8]| usize::from(u16::from_le_bytes([pair[0], pair[1]]));
            let mut at = offset(&encoded[4..]);
            for byte in input {
                let row = &encoded[at + 1..][..3 * encoded[at] as usize];
                let Some(edge) = row.chunks_exact(3).find(|edge| edge[0] == *byte) else { return false };
                at = offset(&edge[1..]);
            }
            encoded[at] == 0
        };
        assert!(accepts(&b"%78x".repeat(16)));
        assert!(!accepts(&b"x".repeat(31)));
        assert!(!accepts(&b"x".repeat(33)));
    }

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
