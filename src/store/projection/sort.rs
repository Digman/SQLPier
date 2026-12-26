//! Stable ordering over disk-backed rows. A run contains just the selected
//! key and source coordinates. Once the key budget is reached we merge
//! unlinked runs instead of retaining a copy of the result in the daemon.
use super::Index;
use anyhow::{Context, Result, ensure};
use std::{
    cmp::Ordering,
    collections::BinaryHeap,
    fs::File,
    io::{BufReader, BufWriter, Read, Seek, Write},
};

/// Null, SQLite number, numeric text, ordinary text, encoded text, blob.
#[derive(Debug)]
pub(super) struct Key {
    rank: u8,
    numeric: f64,
    raw: Vec<u8>,
    folded: Option<Box<[u8]>>,
}

impl Key {
    pub(super) fn new(rank: u8, raw: Vec<u8>) -> Result<Self> {
        let value = if (1..=3).contains(&rank) {
            std::str::from_utf8(&raw)?.parse::<f64>().ok().filter(|n| {
                n.is_finite() || (rank == 1 && matches!(raw.as_slice(), b"inf" | b"-inf"))
            })
        } else {
            None
        };
        ensure!(rank != 1 || value.is_some(), "Invalid numeric cell");
        // Fold at most once per key, outside the comparison loop. ASCII
        // letters can be compared in place and CJK keys often need no copy.
        let folded = if rank == 3 && value.is_none() && !raw.is_ascii() {
            let upper = std::str::from_utf8(&raw)?.to_uppercase();
            (!upper.as_bytes().eq_ignore_ascii_case(&raw))
                .then(|| upper.into_bytes().into_boxed_slice())
        } else {
            None
        };
        Ok(Self {
            folded,
            rank: if rank == 3 && value.is_some() {
                2
            } else {
                rank
            },
            numeric: value.unwrap_or(0.0),
            raw,
        })
    }

    pub(super) fn compare(&self, other: &Self) -> Ordering {
        let order = self.rank.cmp(&other.rank);
        if order != Ordering::Equal || self.raw == other.raw {
            return order;
        }
        if matches!(self.rank, 1 | 2) {
            // BIGINTs and DECIMAL values may round to the same f64.
            let order = self
                .numeric
                .partial_cmp(&other.numeric)
                .unwrap()
                .then_with(|| exact(&self.raw).cmp(&exact(&other.raw)));
            if order != Ordering::Equal || self.rank == 1 {
                return order;
            }
        }
        if self.rank == 3 {
            let lhs = self.folded.as_deref().unwrap_or(&self.raw);
            let rhs = other.folded.as_deref().unwrap_or(&other.raw);
            return natural(lhs, rhs).then_with(|| self.raw.cmp(&other.raw));
        }
        self.raw.cmp(&other.raw)
    }
}

/// Normalize finite decimal text into a sign, base-ten exponent and
/// significand. Only used to break numeric ties, never to parse row data.
fn exact(bytes: &[u8]) -> (i8, i64, Vec<u8>) {
    let mut value = std::str::from_utf8(bytes).unwrap();
    let negative = value.starts_with('-');
    value = value.trim_start_matches(['-', '+']);
    let (mantissa, exponent) = value.split_once(['e', 'E']).map_or((value, 0), |(m, e)| {
        (m, e.parse::<i64>().unwrap_or(i64::MIN))
    });
    let mut digits = mantissa.bytes().filter(|b| *b != b'.').collect::<Vec<_>>();
    let Some(start) = digits.iter().position(|b| *b != b'0') else {
        return (0, 0, Vec::new());
    };
    let power =
        exponent.saturating_add(mantissa.find('.').unwrap_or(mantissa.len()) as i64 - start as i64);
    digits.drain(..start);
    while digits.last() == Some(&b'0') {
        digits.pop();
    }
    if negative {
        for digit in &mut digits {
            *digit = b'9' - *digit;
        }
        digits.push(10);
        (-1, power.saturating_neg(), digits)
    } else {
        (1, power, digits)
    }
}

fn natural(mut a: &[u8], mut b: &[u8]) -> Ordering {
    while let (Some(x), Some(y)) = (a.first(), b.first()) {
        if x.is_ascii_digit() && y.is_ascii_digit() {
            let i = a.iter().take_while(|c| c.is_ascii_digit()).count();
            let j = b.iter().take_while(|c| c.is_ascii_digit()).count();
            let lhs = &a[..i];
            let rhs = &b[..j];
            let lhs = &lhs[lhs.iter().take_while(|&&n| n == b'0').count()..];
            let rhs = &rhs[rhs.iter().take_while(|&&n| n == b'0').count()..];
            let cmp = lhs.len().cmp(&rhs.len()).then_with(|| lhs.cmp(rhs));
            if cmp != Ordering::Equal {
                return cmp;
            }
            a = &a[i..];
            b = &b[j..];
        } else {
            let cmp = x.to_ascii_lowercase().cmp(&y.to_ascii_lowercase());
            if cmp != Ordering::Equal {
                return cmp;
            }
            a = &a[1..];
            b = &b[1..];
        }
    }
    a.len().cmp(&b.len())
}

struct Record {
    key: Key,
    pos: u32,
    bytes: u32,
    descending: bool,
    run: usize,
}

impl Ord for Record {
    fn cmp(&self, other: &Self) -> Ordering {
        let order = self.key.compare(&other.key);
        (if self.descending {
            order.reverse()
        } else {
            order
        })
        .then_with(|| self.pos.cmp(&other.pos))
    }
}
impl PartialOrd for Record {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}
impl PartialEq for Record {
    fn eq(&self, other: &Self) -> bool {
        self.cmp(other) == Ordering::Equal
    }
}
impl Eq for Record {}

struct Run {
    file: BufReader<File>,
    remaining: usize,
}

impl Run {
    fn next(&mut self, run: usize, descending: bool) -> Result<Option<Record>> {
        if self.remaining == 0 {
            return Ok(None);
        }
        self.remaining -= 1;
        let mut buf = [0u8; 13];
        self.file.read_exact(&mut buf)?;
        let word = |start| u32::from_le_bytes(buf[start..start + 4].try_into().unwrap());
        let mut raw = vec![0; word(8) as usize];
        self.file.read_exact(&mut raw)?;
        Ok(Some(Record {
            key: Key::new(buf[12], raw)?,
            pos: word(0),
            bytes: word(4),
            run,
            descending,
        }))
    }
}

#[derive(Default)]
pub(super) struct Sorter {
    runs: Vec<Run>,
    buf: Vec<Record>,
    key_bytes: usize,
}

impl Sorter {
    pub(super) fn add(&mut self, key: Key, pos: u32, bytes: u32, descending: bool) -> Result<()> {
        self.key_bytes += key.raw.len() + key.folded.as_ref().map_or(0, |v| v.len());
        self.buf.push(Record {
            key,
            pos,
            bytes,
            descending,
            run: 0,
        });
        if self.buf.len() >= 65_536 || self.key_bytes >= 8 << 20 {
            self.spill()?;
        }
        Ok(())
    }

    fn spill(&mut self) -> Result<()> {
        self.buf.sort_unstable();
        let remaining = self.buf.len();
        let mut out =
            BufWriter::new(tempfile::tempfile().context("Result sort storage unavailable")?);
        for row in self.buf.drain(..) {
            out.write_all(&row.pos.to_le_bytes())?;
            out.write_all(&row.bytes.to_le_bytes())?;
            out.write_all(&u32::try_from(row.key.raw.len())?.to_le_bytes())?;
            out.write_all(&[row.key.rank])?;
            out.write_all(&row.key.raw)?;
        }
        out.rewind()?;
        self.key_bytes = 0;
        self.runs.push(Run {
            file: BufReader::new(out.into_inner()?),
            remaining,
        });
        Ok(())
    }

    pub(super) fn finish(
        mut self,
        index: &mut Index,
        descending: bool,
        check: &impl Fn() -> Result<()>,
    ) -> Result<()> {
        check()?;
        if self.runs.is_empty() {
            self.buf.sort_unstable();
            for row in self.buf {
                index.push(row.pos, row.bytes);
            }
            return check();
        }
        if !self.buf.is_empty() {
            self.spill()?;
        }
        let mut heap = BinaryHeap::new();
        for (id, run) in self.runs.iter_mut().enumerate() {
            if let Some(head) = run.next(id, descending)? {
                heap.push(std::cmp::Reverse(head));
            }
        }
        while let Some(std::cmp::Reverse(row)) = heap.pop() {
            if index.positions.len().is_multiple_of(1024) {
                check()?;
            }
            index.push(row.pos, row.bytes);
            if let Some(head) = self.runs[row.run].next(row.run, descending)? {
                heap.push(std::cmp::Reverse(head));
            }
        }
        Ok(())
    }
}
