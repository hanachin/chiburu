use super::{BTreeMap, HashMap, Encoding};

// Identity-sensitive frozen strings retain distinct headers. Identical or overlapping
// contents share immutable storage.
#[derive(Default)]
pub(super) struct FrozenLiterals {
    bodies: HashMap<Vec<u8>, u32>,
    pub(super) shared: usize,
    pub(super) headers: HashMap<u32, usize>,
    pub(super) overlap_bytes: usize,
    pooled: HashMap<(Vec<u8>, Encoding), usize>,
    pub(super) reused_headers: usize,
}

impl FrozenLiterals {
    // A distinct literal keeps its inline header. It may be embedded in another
    // frozen payload only if the complete aligned header and bytes already exist.
    pub(super) fn prepare(&mut self, data: &mut Vec<u8>, literals: impl Iterator<Item=(u32, Vec<u8>, Encoding)>) {
        let mut unique = BTreeMap::new();
        for (id, bytes, encoding) in literals {
            if bytes.len() > 8 && !self.bodies.contains_key(&bytes) {
                unique.entry(bytes).or_insert((id, encoding));
            }
        }
        if unique.len() < 2 { return; }
        let mut hosts: Vec<_> = unique.iter().collect();
        hosts.sort_by_key(|(bytes, _)| std::cmp::Reverse(bytes.len()));
        for (host, &(host_id, host_encoding)) in hosts {
            if self.headers.contains_key(&host_id) { continue; }
            let mut address = None;
            for (index, header) in host.chunks_exact(8).enumerate() {
                let tag = u32::from_le_bytes(header[..4].try_into().unwrap());
                let length = u32::from_le_bytes(header[4..].try_into().unwrap()) as usize;
                let offset = 8 * index;
                let Some(bytes) = host[offset + 8..].get(..length) else { continue };
                let Some(&(id, encoding)) = unique.get(bytes) else { continue };
                if tag != Self::tag(encoding, bytes) || self.headers.contains_key(&id) { continue; }
                let base = *address.get_or_insert_with(|| self.place(data, host.clone(), host_encoding));
                self.headers.insert(host_id, base);
                let nested = base + 8 + offset;
                self.headers.insert(id, nested);
                self.bodies.insert(bytes.to_vec(), (nested + 8) as u32);
                self.overlap_bytes += 8 + length.next_multiple_of(8);
            }
        }
    }

    fn tag(encoding: Encoding, bytes: &[u8]) -> u32 {
        crate::string_mutability::FROZEN_TAG | crate::string_mutability::literal_tag(bytes) | ((encoding as u32) << 8)
    }

    pub(super) fn literal(&mut self, data: &mut Vec<u8>, id: u32, bytes: Vec<u8>, encoding: Encoding, share: bool) -> usize {
        let embedded = self.headers.remove(&id);
        if !share {
            return embedded.unwrap_or_else(|| self.place(data, bytes, encoding));
        }
        let key = (bytes, encoding);
        if let Some(&address) = self.pooled.get(&key) {
            self.reused_headers += 1;
            return address;
        }
        let address = embedded.unwrap_or_else(|| self.place(data, key.0.clone(), encoding));
        self.pooled.insert(key, address);
        address
    }

    pub(super) fn place(&mut self, data: &mut Vec<u8>, bytes: Vec<u8>, encoding: Encoding) -> usize {
        let base = data.len();
        let tag = Self::tag(encoding, &bytes);
        let length = bytes.len() as u32;
        if let Some(body) = self.bodies.get(&bytes) {
            // The prefix word identifies an indirect string to the replace runtime.
            for word in [0, tag, length, *body] {
                data.extend(word.to_le_bytes());
            }
            self.shared += 1;
            return base + 4;
        }
        data.extend(tag.to_le_bytes());
        data.extend(length.to_le_bytes());
        data.extend_from_slice(&bytes);
        data.resize(data.len().next_multiple_of(8), 0);
        if bytes.len() > 8 {
            self.bodies.insert(bytes, (base + 8) as u32);
        }
        base
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pooling_respects_encoding_and_keeps_observable_allocations_separate() {
        let mut literals = FrozenLiterals::default();
        let mut data = vec![0; 8];
        let mut literal = |id, encoding, share| {
            literals.literal(&mut data, id, b"header-field".to_vec(), encoding, share)
        };
        let first = literal(0, Encoding::Utf8, false);
        let pooled = literal(1, Encoding::Utf8, true);
        let binary = literal(2, Encoding::Binary, true);
        assert_eq!(pooled, literal(3, Encoding::Utf8, true));
        assert_eq!(binary, literal(4, Encoding::Binary, true));
        let last = literal(5, Encoding::Utf8, false);
        assert_eq!([first, pooled, binary, last].into_iter().collect::<std::collections::HashSet<_>>().len(), 4);
        assert_eq!(literals.reused_headers, 2);
    }

    #[test]
    fn ordinary_text_overlap_keeps_both_reads_inline() {
        let values = [
            b"abcdefghijklmnopqrstuvwx".as_slice(),
            b"defghijklmnopqrst",
            b"opqrstuvwxyz0123456789",
        ];
        let mut data = vec![0; 8];
        let mut literals = FrozenLiterals::default();
        literals.prepare(&mut data, values.iter().enumerate().rev()
            .map(|(i, v)| (i as u32, v.to_vec(), Encoding::Ascii)));
        let mut addresses = Vec::new();
        for (id, bytes) in values.iter().enumerate() {
            let address = literals.headers.remove(&(id as u32)).unwrap_or_else(||
                literals.place(&mut data, bytes.to_vec(), Encoding::Ascii));
            let word = |at: usize| u32::from_le_bytes(data[at..at+4].try_into().unwrap());
            assert_eq!(word(address+4), bytes.len() as u32);
            let body = if address & 4 == 0 { address+8 } else { word(address+8) as usize };
            assert_eq!(&data[body..body+bytes.len()], *bytes);
            assert_eq!(address % 8, 0);
            assert!(!addresses.contains(&address));
            addresses.push(address);
        }
        assert_eq!(literals.overlap_bytes, 0);
    }

    #[test]
    fn complete_aligned_header_reuses_bytes_without_an_indirect_load() {
        let nested = b"frozen bytes".to_vec();
        let mut host = FrozenLiterals::tag(Encoding::Ascii, &nested).to_le_bytes().to_vec();
        host.extend((nested.len() as u32).to_le_bytes());
        host.extend_from_slice(&nested);
        let mut data = vec![0; 8];
        let mut literals = FrozenLiterals::default();
        literals.prepare(&mut data, [(0, host.clone(), Encoding::Binary), (1, nested.clone(), Encoding::Ascii)].into_iter());
        let outer = literals.headers[&0];
        let inner = literals.headers[&1];
        assert_eq!(inner, outer + 8);
        assert_eq!(inner % 8, 0);
        assert_eq!(&data[inner+8..inner+8+nested.len()], &nested);
        assert_eq!(&data[outer+8..outer+8+host.len()], &host);
        assert_eq!(literals.overlap_bytes, 24);
    }

    #[test]
    fn a_short_overlap_keeps_inline_storage() {
        let mut literals = FrozenLiterals::default();
        let mut data = Vec::new();
        literals.prepare(&mut data, [b"abcdefghijk".as_slice(), b"klmnopqrstuv"]
            .into_iter().enumerate().map(|(i, v)| (i as u32, v.to_vec(), Encoding::Ascii)));
        assert!(data.is_empty());
    }
}
