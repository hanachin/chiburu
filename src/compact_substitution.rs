//! Sorted fixed-width groups for a source-proved prefix-free language.
use indexmap::IndexMap;
use std::collections::HashMap;

pub(crate) fn table(
    words: &[Vec<u8>],
    replacements: &HashMap<Vec<u8>, Vec<u8>>,
) -> Option<Vec<u8>> {
    let mut words: Vec<_> = words.iter().collect();
    words.sort();
    if words.iter().any(|word| word.is_empty())
        || words.windows(2).any(|pair| pair[1].starts_with(pair[0]))
    {
        return None;
    }
    let mut mask = [0u8; 32];
    let mut groups: IndexMap<(usize, usize), (Vec<u8>, Vec<u8>)> = IndexMap::new();
    for word in words {
        mask[usize::from(word[0] / 8)] |= 1 << (word[0] % 8);
        let value = replacements.get(word).map(Vec::as_slice).unwrap_or_default();
        let (keys, values) = groups.entry((word.len(), value.len())).or_default();
        keys.extend(word);
        values.extend(value);
    }
    // The tag distinguishes this layout from the existing ordered trie.
    let mut output = u32::MAX.to_le_bytes().to_vec();
    output.extend(mask);
    output.extend(u32::try_from(groups.len()).ok()?.to_le_bytes());
    for ((key_width, value_width), (keys, values)) in groups {
        for count in [key_width, value_width, keys.len()] {
            output.extend(u32::try_from(count).ok()?.to_le_bytes());
        }
        output.extend(keys);
        output.extend(u32::try_from(values.len()).ok()?.to_le_bytes());
        output.extend(values);
    }
    Some(output)
}
