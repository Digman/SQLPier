use anyhow::{Result, ensure};
use serde_json::{Value, json};
use std::{cmp::Ordering, sync::Arc};

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(super) enum Kind {
    Table,
    View,
    Pending,
}

impl Kind {
    pub(super) fn from_server(value: &str) -> Self {
        // Only confirmed tables get table-only actions.
        match value {
            "BASE TABLE" | "SYSTEM VERSIONED" => Self::Table,
            _ => Self::View,
        }
    }

    pub(super) fn label(self) -> &'static str {
        match self {
            Self::Table => "table",
            Self::View => "view",
            Self::Pending => "pending",
        }
    }
}

const MAX_OBJECTS: usize = 2_000_000;
pub(super) const MAX_BYTES: usize = 128 << 20;

pub(super) fn valid_name(name: &str) -> bool {
    !name.is_empty() && name.len() <= 256 && !name.contains('\0') && name.chars().count() <= 64
}

// Two packed strings avoid hundreds of thousands of heap allocations. Lowercase
// ASCII identifiers share their original bytes. All offsets come from UTF-8
// boundaries computed here, never from a request or a cache file.
struct Entry {
    start: u32,
    folded: u32,
    len: u16,
    folded_len: u16,
}

#[derive(Default)]
pub(super) struct Names {
    original: String,
    lower: String,
    entries: Vec<Entry>,
}

impl Names {
    fn append(&mut self, name: &str) -> Result<u32> {
        ensure!(valid_name(name), "Invalid catalog name");
        let id = self.entries.len();
        ensure!(
            id < MAX_OBJECTS && self.original.len() + name.len() + 2 * (id + 1) <= MAX_BYTES,
            "Object catalog limit exceeded"
        );
        let start = self.original.len() as u32;
        self.original.push_str(name);
        let folded = self.lower.len();
        if !name.is_ascii() || name.bytes().any(|b| b.is_ascii_uppercase()) {
            self.lower.push_str(&name.to_lowercase());
        }
        self.entries.push(Entry {
            start,
            len: name.len() as u16,
            folded: folded as u32,
            folded_len: (self.lower.len() - folded) as u16,
        });
        Ok(id as u32)
    }

    fn name(&self, id: u32) -> &str {
        let e = &self.entries[id as usize];
        &self.original[e.start as usize..e.start as usize + e.len as usize]
    }

    fn key(&self, id: u32) -> &str {
        let e = &self.entries[id as usize];
        if e.folded_len == 0 {
            self.name(id)
        } else {
            &self.lower[e.folded as usize..e.folded as usize + e.folded_len as usize]
        }
    }

    fn compare(&self, a: u32, other: &Names, b: u32) -> Ordering {
        self.key(a)
            .cmp(other.key(b))
            .then_with(|| self.name(a).cmp(other.name(b)))
    }
}

#[derive(Default)]
pub(super) struct Index {
    names: Arc<Names>,
    kinds: Vec<Kind>,
    order: Vec<u32>,
    groups: [Vec<u32>; 3],
    sorted: bool,
}

impl Index {
    pub(super) fn len(&self) -> usize {
        self.order.len()
    }

    pub(super) fn append(&mut self, name: &str, kind: Kind) -> Result<()> {
        let names = Arc::get_mut(&mut self.names)
            .ok_or_else(|| anyhow::anyhow!("Catalog already published"))?;
        let id = names.append(name)?;
        self.kinds.push(kind);
        self.order.push(id);
        self.groups[kind as usize].push(id);
        Ok(())
    }

    /// Share only the immutable identifier bytes while sorting a cold stream.
    /// Readers can keep searching the arrival order until its replacement is ready.
    pub(super) fn snapshot(&self) -> Self {
        Self {
            names: self.names.clone(),
            kinds: self.kinds.clone(),
            order: self.order.clone(),
            ..Self::default()
        }
    }

    pub(super) fn finish(&mut self, already_sorted: bool) -> Result<()> {
        let names = &self.names;
        if !already_sorted {
            self.order
                .sort_unstable_by(|&a, &b| names.compare(a, names, b));
        }
        ensure!(
            self.order
                .windows(2)
                .all(|w| names.compare(w[0], names, w[1]).is_lt()),
            "Duplicate or unordered catalog name"
        );
        for group in &mut self.groups {
            group.clear();
        }
        for &id in &self.order {
            self.groups[self.kinds[id as usize] as usize].push(id);
        }
        self.sorted = true;
        Ok(())
    }

    /// Compare sorted names byte for byte. A rename, removal, new object or
    /// missing type requires a new classification, even if counts are equal.
    pub(super) fn matches(&self, other: &Self) -> bool {
        self.len() == other.len()
            && self
                .order
                .iter()
                .zip(&other.order)
                .all(|(&a, &b)| self.names.name(a) == other.names.name(b))
    }

    pub(super) fn typed(&self) -> bool {
        self.groups[Kind::Pending as usize].is_empty()
    }

    pub(super) fn kind(&self, name: &str) -> Option<Kind> {
        let key = name.to_lowercase();
        let pos = self
            .order
            .binary_search_by(|&id| {
                self.names
                    .key(id)
                    .cmp(&key)
                    .then_with(|| self.names.name(id).cmp(name))
            })
            .ok()?;
        Some(self.kinds[self.order[pos] as usize])
    }

    pub(super) fn encode(&self) -> Vec<u8> {
        let mut blob = Vec::with_capacity(self.names.original.len() + self.len() * 2);
        for &id in &self.order {
            blob.push(match self.kinds[id as usize] {
                Kind::Table => b't',
                Kind::View => b'v',
                Kind::Pending => b'?',
            });
            blob.extend_from_slice(self.names.name(id).as_bytes());
            blob.push(0);
        }
        blob
    }

    pub(super) fn decode(blob: &[u8], count: usize) -> Result<Self> {
        ensure!(
            blob.len() <= MAX_BYTES && count <= MAX_OBJECTS && count <= blob.len() / 3,
            "Invalid catalog size"
        );
        let mut index = Self {
            names: Arc::new(Names {
                original: String::with_capacity(blob.len()),
                entries: Vec::with_capacity(count),
                ..Names::default()
            }),
            kinds: Vec::with_capacity(count),
            order: Vec::with_capacity(count),
            ..Self::default()
        };
        let mut rest = blob;
        while let Some((&mark, bytes)) = rest.split_first() {
            let kind = match mark {
                b't' => Kind::Table,
                b'v' => Kind::View,
                b'?' => Kind::Pending,
                _ => anyhow::bail!("Invalid catalog kind"),
            };
            let end = bytes
                .iter()
                .take(257)
                .position(|b| *b == 0)
                .ok_or_else(|| anyhow::anyhow!("Incomplete catalog"))?;
            index.append(std::str::from_utf8(&bytes[..end])?, kind)?;
            rest = &bytes[end + 1..];
        }
        ensure!(index.len() == count, "Incomplete catalog");
        index.finish(true)?;
        Ok(index)
    }

    pub(super) fn prefix(&self, prefix: &str) -> Value {
        let prefix = prefix.to_lowercase();
        let begin = if self.sorted {
            self.order
                .partition_point(|&id| self.names.key(id) < prefix.as_str())
        } else {
            0
        };
        let mut values = Vec::new();
        for &id in &self.order[begin..] {
            if self.names.key(id).starts_with(&prefix) {
                values.push(self.names.name(id));
                if values.len() == 100 {
                    break;
                }
            } else if self.sorted {
                break;
            }
        }
        json!(values)
    }

    /// The normal scroll path just slices the index. Search returns a bounded
    /// window per group, including the total number of matches outside it.
    pub(super) fn page(
        &self,
        query: &str,
        starts: [usize; 3],
        limit: usize,
        anchor: &str,
        selected: &str,
    ) -> Value {
        let needle = query.to_lowercase();
        let mut groups = Vec::with_capacity(3);
        for (i, ids) in self.groups.iter().enumerate() {
            let mut matches: Vec<u32>;
            let hits = if needle.is_empty() {
                &ids[..]
            } else {
                matches = ids
                    .iter()
                    .copied()
                    .filter(|&id| self.names.key(id).contains(&needle))
                    .collect();
                // Return must select the requested identifier even if many
                // other names contain it and sort ahead of it.
                if let Some(pos) = matches.iter().position(|&id| self.names.name(id) == query) {
                    matches[..=pos].rotate_right(1);
                }
                &matches
            };
            let mut start = starts[i].min(hits.len().saturating_sub(limit));
            let position = |name: &str| {
                if name.is_empty() {
                    None
                } else if self.sorted && needle.is_empty() {
                    let key = name.to_lowercase();
                    hits.binary_search_by(|&id| {
                        self.names
                            .key(id)
                            .cmp(&key)
                            .then_with(|| self.names.name(id).cmp(name))
                    })
                    .ok()
                } else {
                    hits.iter().position(|&id| self.names.name(id) == name)
                }
            };
            if let Some(row) = position(anchor)
                && !(start..start + limit).contains(&row)
            {
                start = row
                    .saturating_sub(limit / 2)
                    .min(hits.len().saturating_sub(limit));
            }
            let names: Vec<_> = hits[start..]
                .iter()
                .take(limit)
                .map(|&id| self.names.name(id))
                .collect();
            let mut group = json!({"start":start, "total":hits.len(), "names":names});
            // Preserve a selected object outside the visible window without
            // using it as the scroll anchor or keeping it after a deletion.
            if selected != anchor
                && let Some(row) = position(selected)
                && !(start..start + limit).contains(&row)
            {
                group["pin"] = json!({"name":selected,"row":row});
            }
            groups.push(group);
        }
        Value::Array(groups)
    }
}
