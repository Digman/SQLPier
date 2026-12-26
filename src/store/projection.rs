//! A desktop projection contains source row coordinates only. One immutable
//! job owns at most one index. Neither a view nor its cancellation may acquire
//! a database connection or change the original result.
mod sort;
#[cfg(test)]
mod tests;

use self::sort::{Key, Sorter};
use super::{Store, logical};
use anyhow::{Context, Result, bail, ensure};
use base64::{Engine, engine::general_purpose::STANDARD};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, HashSet},
    sync::Mutex,
    time::Instant,
};
use uuid::Uuid;

const EXPIRED: &str = "结果已过期，请重新执行";
const INVALID: &str = "Invalid result page";

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Query {
    set: usize,
    columns: Vec<String>,
    pages: usize,
    count: usize,
    lite: bool,
    truncated: bool,
    search: String,
    order: Option<Order>,
    condition: Option<Condition>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Order {
    column: usize,
    ascending: bool,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Condition {
    column: usize,
    op: Op,
    kind: String,
    value: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
enum Op {
    Eq,
    Ne,
    Lt,
    Le,
    Gt,
    Ge,
    Prefix,
    Suffix,
    Contains,
    IsNull,
    NotNull,
    Empty,
    NotEmpty,
}

impl Condition {
    fn operand(&self) -> Result<Key> {
        let key = match self.kind.as_str() {
            "number" => Key::new(1, self.value.as_bytes().to_vec())?,
            "text" => Key::new(3, self.value.as_bytes().to_vec())?,
            "encodedText" => Key::new(4, STANDARD.decode(&self.value)?)?,
            "binary" => Key::new(5, STANDARD.decode(&self.value)?)?,
            "null" if self.value.is_empty() => Key::new(0, Vec::new())?,
            _ => bail!("Invalid result condition"),
        };
        use Op::*;
        let valid = match self.op {
            IsNull | NotNull | Empty | NotEmpty => self.kind == "null",
            Prefix | Suffix | Contains => self.kind == "text" && !self.value.is_empty(),
            _ => self.kind != "null",
        };
        ensure!(valid, "Invalid result condition");
        Ok(key)
    }

    fn matches(&self, cell: Cell<'_>, reference: &Key) -> Result<bool> {
        use Op::*;
        Ok(match self.op {
            IsNull => cell.raw.is_none(),
            NotNull => cell.raw.is_some(),
            _ if cell.raw.is_none() => false,
            Empty => cell.text()?.is_empty(),
            NotEmpty => !cell.text()?.is_empty(),
            Prefix | Suffix | Contains if cell.binary || cell.numeric() => false,
            Prefix => cell.text()?.starts_with(&self.value),
            Suffix => cell.text()?.ends_with(&self.value),
            Contains => cell.text()?.contains(&self.value),
            _ => {
                let order = cell.key()?.compare(reference);
                match self.op {
                    Eq => order.is_eq(),
                    Ne => order.is_ne(),
                    Lt => order.is_lt(),
                    Le => order.is_le(),
                    Gt => order.is_gt(),
                    Ge => order.is_ge(),
                    _ => unreachable!(),
                }
            }
        })
    }
}

struct Cell<'a> {
    raw: Option<&'a str>,
    flag: u8,
    binary: bool,
}

impl<'a> Cell<'a> {
    fn numeric(&self) -> bool {
        matches!(self.flag, b'i' | b'r')
    }

    fn text(&self) -> Result<&'a str> {
        let raw = self.raw.context(INVALID)?;
        if self.binary {
            raw.strip_prefix("base64:").context(INVALID)
        } else {
            Ok(raw)
        }
    }

    fn key(&self) -> Result<Key> {
        if self.raw.is_none() {
            return Key::new(0, Vec::new());
        }
        let text = self.text()?;
        if self.binary {
            Key::new(
                if self.flag == b't' { 4 } else { 5 },
                STANDARD.decode(text)?,
            )
        } else {
            Key::new(if self.numeric() { 1 } else { 3 }, text.as_bytes().to_vec())
        }
    }
}

// Swift String(Double) writes an explicit exponent sign and at least two
// digits. SQLite storage keeps the shortest decimal, not that display form.
fn display_real(value: f64) -> String {
    let text = format!("{value:?}");
    if let Some((mantissa, exponent)) = text.split_once('e')
        && let Ok(power) = exponent.parse::<i32>()
    {
        return format!("{mantissa}e{power:+03}");
    }
    text
}

// Both desktop paths use Unicode uppercase expansion (e.g. ß -> SS and
// final sigma -> Σ). Column operators remain literal and case-sensitive.
fn includes(text: &str, needle: &str) -> bool {
    if text.len() <= 256 && text.is_ascii() && needle.is_ascii() {
        text.as_bytes()
            .windows(needle.len())
            .any(|s| s.eq_ignore_ascii_case(needle.as_bytes()))
    } else {
        text.to_uppercase().contains(needle)
    }
}

/// Each u32 encodes a physical page and a row (at most 250 per page).
/// At the two-million-row limit the coordinates occupy under 8 MiB.
pub(super) struct Index {
    id: Uuid,
    set: usize,
    positions: Vec<u32>,
    ends: Vec<usize>,
    page_bytes: u32,
    deferred: bool,
}

impl Index {
    fn new(id: Uuid, set: usize) -> Self {
        Self {
            id,
            set,
            positions: Vec::new(),
            ends: Vec::new(),
            page_bytes: 0,
            deferred: false,
        }
    }

    fn push(&mut self, position: u32, bytes: u32) {
        self.positions.push(position);
        self.page_bytes += bytes;
        if self.page_bytes >= 256 << 10
            || self.positions.len() - *self.ends.last().unwrap_or(&0) >= 250
        {
            self.ends.push(self.positions.len());
            self.page_bytes = 0;
        }
    }

    fn finish(&mut self) {
        if *self.ends.last().unwrap_or(&0) < self.positions.len() {
            self.ends.push(self.positions.len());
        }
    }
}

fn pair(v: &Value) -> Result<(usize, usize)> {
    Ok((
        v[0].as_u64().context(INVALID)? as usize,
        v[1].as_u64().context(INVALID)? as usize,
    ))
}

impl Query {
    fn validate(&self, store: &Store) -> Result<()> {
        let source = store.sets.get(self.set).context(EXPIRED)?;
        ensure!(
            store.finished
                && store.error.is_none()
                && store.typed_pages
                && source.names == self.columns
                && store.clipped == self.truncated
                && (1..=2_000_000).contains(&self.count)
                && self.count == source.count
                && self.pages == source.chunks.len()
                && (1..=self.count).contains(&self.pages),
            "{EXPIRED}"
        );
        ensure!(
            self.condition
                .as_ref()
                .is_none_or(|c| c.column < self.columns.len())
                && self
                    .order
                    .as_ref()
                    .is_none_or(|o| o.column < self.columns.len()),
            "{INVALID}"
        );
        Ok(())
    }

    fn scan(
        &self,
        store: &Mutex<Store>,
        id: Uuid,
        reference: Option<&Key>,
        stopped: &impl Fn() -> bool,
    ) -> Result<Index> {
        let mut index = Index::new(id, self.set);
        let mut sorter = Sorter::default();
        let mut visited = 0;
        let needle = self.search.to_uppercase();
        for p in 0..self.pages {
            ensure!(!stopped(), "已停止");
            let page = {
                let mut store = store.lock().unwrap();
                store.current(id, self.set)?;
                store.read_page(self.set, p, true)?
            };
            let binary = page["binaryCells"]
                .as_array()
                .context(INVALID)?
                .iter()
                .map(pair)
                .collect::<Result<HashSet<_>>>()?;
            let mut deferred = HashSet::new();
            if let Some(cells) = page["deferredCells"].as_array() {
                index.deferred = true;
                for item in cells {
                    let col = item["column"].as_u64().context(INVALID)? as usize;
                    ensure!(
                        self.order.as_ref().is_none_or(|o| o.column != col)
                            && self.condition.as_ref().is_none_or(|c| c.column != col),
                        "Unloaded projection column"
                    );
                    deferred.insert((item["row"].as_u64().context(INVALID)? as usize, col));
                }
            }
            let rows = page["rows"].as_array().context(INVALID)?;
            ensure!((1..=250).contains(&rows.len()), "{INVALID}");
            visited += rows.len();
            for (slot, raw) in rows.iter().enumerate() {
                let row = raw.as_array().context(INVALID)?;
                let flags = page["sqliteTypes"][slot].as_str().unwrap_or("").as_bytes();
                ensure!(
                    row.len() == self.columns.len()
                        && (if self.lite {
                            flags.len() == row.len()
                        } else {
                            flags.is_empty()
                        }),
                    "{INVALID}"
                );
                let cell = |column: usize| Cell {
                    raw: row[column].as_str(),
                    binary: binary.contains(&(slot, column)),
                    flag: flags.get(column).copied().unwrap_or_default(),
                };
                if let (Some(condition), Some(reference)) = (&self.condition, reference)
                    && !condition.matches(cell(condition.column), reference)?
                {
                    continue;
                }
                if !needle.is_empty()
                    && !row.iter().enumerate().any(|(col, value)| {
                        if deferred.contains(&(slot, col)) {
                            return false;
                        }
                        let text = value.as_str().unwrap_or("NULL");
                        if flags.get(col) == Some(&b'r')
                            && let Ok(n) = text.parse::<f64>()
                        {
                            return includes(&display_real(n), &needle);
                        }
                        includes(text, &needle)
                    })
                {
                    continue;
                }
                let pos = ((p as u32) << 8) | slot as u32;
                let bytes = row
                    .iter()
                    .map(|v| v.as_str().map_or(16, str::len) + 8)
                    .sum::<usize>();
                if let Some(order) = &self.order {
                    sorter.add(
                        cell(order.column).key()?,
                        pos,
                        bytes.try_into()?,
                        !order.ascending,
                    )?;
                } else {
                    index.push(pos, bytes.try_into()?);
                }
            }
        }
        ensure!(visited == self.count, "{EXPIRED}");
        if let Some(order) = &self.order {
            sorter.finish(&mut index, !order.ascending, &|| {
                ensure!(!stopped(), "已停止");
                store.lock().unwrap().current(id, self.set)?;
                Ok(())
            })?;
        }
        index.finish();
        Ok(index)
    }
}

impl Store {
    fn current(&self, id: Uuid, set: usize) -> Result<&Index> {
        self.projection
            .as_ref()
            .filter(|i| i.id == id && i.set == set)
            .context(EXPIRED)
    }

    pub(crate) fn release_projection(&mut self, id: Option<Uuid>) {
        if self
            .projection
            .as_ref()
            .is_some_and(|i| id.is_none_or(|token| token == i.id))
        {
            self.projection = None;
        }
    }
}

/// A newer scan supersedes an earlier one on this same job only. Publish
/// the index atomically after all pages have been read successfully.
pub(crate) fn project(
    store: &Mutex<Store>,
    query: Query,
    request: Option<logical::Request>,
    stopped: &impl Fn() -> bool,
) -> Result<Value> {
    let id = Uuid::new_v4();
    let operand = query
        .condition
        .as_ref()
        .map(Condition::operand)
        .transpose()?;
    {
        let mut store = store.lock().unwrap();
        query.validate(&store)?;
        ensure!(!stopped(), "已停止");
        store.projection = Some(Index::new(id, query.set));
    }
    let result = (|| {
        let index = query.scan(store, id, operand.as_ref(), stopped)?;
        {
            let mut store = store.lock().unwrap();
            store.current(id, query.set)?;
            store.projection = Some(index);
        }
        page(store, id, query.set, 0, request, stopped)
    })();
    if result.is_err() {
        store.lock().unwrap().release_projection(Some(id));
    }
    result
}

/// Gather one logical page in physical page order. Keep exactly one source
/// chunk resident and remap the binary and deferred metadata with each row.
pub(crate) fn page(
    store: &Mutex<Store>,
    id: Uuid,
    set: usize,
    page: usize,
    request: Option<logical::Request>,
    stopped: &impl Fn() -> bool,
) -> Result<Value> {
    let (response, positions) = {
        let mut store = store.lock().unwrap();
        store.touched = Instant::now();
        let view = store.current(id, set)?;
        let source = store.sets.get(set).context(EXPIRED)?;
        let mut response = json!({
            "view":id.to_string(), "set":set, "page":page, "columns":source.names,
            "pages":source.chunks.len(), "count":source.count, "truncated":store.clipped,
            "matches":view.positions.len(), "displayPages":view.ends.len(), "deferred":view.deferred,
        });
        if source.non_finite {
            response["nonFinite"] = json!(true);
        }
        let (start, end) = if let Some(request) = request {
            let range = logical::Slice::new(Some(source), view.positions.len(), page, request)?;
            range.describe(&mut response);
            (range.start, range.end)
        } else if page == 0 && view.positions.is_empty() {
            (0, 0)
        } else {
            let end = *view.ends.get(page).context(INVALID)?;
            (if page == 0 { 0 } else { view.ends[page - 1] }, end)
        };
        let positions = view.positions[start..end].to_vec();
        (response, positions)
    };
    gather(store, Some(id), set, response, positions, stopped)
}

pub(super) fn gather(
    store: &Mutex<Store>,
    id: Option<Uuid>,
    set: usize,
    mut response: Value,
    positions: Vec<u32>,
    stopped: &impl Fn() -> bool,
) -> Result<Value> {
    let mut chunks = BTreeMap::<usize, BTreeMap<usize, usize>>::new();
    let mut origins = Vec::with_capacity(positions.len());
    for (dest, pos) in positions.into_iter().enumerate() {
        let (p, r) = ((pos >> 8) as usize, (pos & 255) as usize);
        chunks.entry(p).or_default().insert(r, dest);
        origins.push((p, r));
    }
    let mut rows = vec![Value::Null; origins.len()];
    let mut types = vec![Value::Null; origins.len()];
    let mut binary = Vec::new();
    let mut deferred = Vec::new();
    for (p, slots) in chunks {
        ensure!(!stopped(), "已停止");
        let mut source = {
            let mut store = store.lock().unwrap();
            if let Some(id) = id {
                store.current(id, set)?;
            }
            store.read_page(set, p, true)?
        };
        let lite = source["sqliteTypes"].is_array();
        for (&row, &dest) in &slots {
            ensure!(source["rows"][row].is_array(), "{INVALID}");
            rows[dest] = source["rows"][row].take();
            if lite {
                types[dest] = source["sqliteTypes"][row].take();
            }
        }
        for item in source["binaryCells"].as_array().context(INVALID)? {
            let (row, column) = pair(item)?;
            if let Some(dest) = slots.get(&row) {
                binary.push((*dest, column));
            }
        }
        if let Some(cells) = source["deferredCells"].as_array_mut() {
            for cell in cells {
                let row = cell["row"].as_u64().context(INVALID)? as usize;
                if let Some(dest) = slots.get(&row) {
                    cell["row"] = json!(dest);
                    deferred.push(cell.take());
                }
            }
        }
    }
    ensure!(!stopped(), "已停止");
    if let Some(id) = id {
        store.lock().unwrap().current(id, set)?;
    }
    if id.is_some() || !deferred.is_empty() {
        response["origins"] = json!(origins);
    }
    response["rows"] = Value::Array(rows);
    response["binaryCells"] = json!(binary);
    if types.first().is_some_and(Value::is_string) {
        response["sqliteTypes"] = Value::Array(types);
    }
    if !deferred.is_empty() {
        response["deferredCells"] = Value::Array(deferred);
    }
    Ok(response)
}
