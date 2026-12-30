//! Bounded binary-protocol batches. Match only primary keys, even when another
//! UNIQUE index could accept an upsert. A duplicate in such an index is an error.
use super::*;
use mysql::{Params, Value};

type Record = Vec<Value>;

struct Batch<'a> {
    item: &'a Item,
    expected: &'a Table,
    progress: &'a dyn Progress,
    columns: String,
    keys: Vec<usize>,
    names: Vec<String>,
    target: String,
}

fn placeholders(count: usize) -> String {
    format!("({})", vec!["?"; count].join(","))
}

fn size(row: &[Value]) -> usize {
    row.iter()
        .map(|v| match v {
            Value::Bytes(data) => data.len() + 16,
            _ => 24,
        })
        .sum()
}

impl<'a> Batch<'a> {
    fn new(item: &'a Item, expected: &'a Table, progress: &'a dyn Progress) -> Self {
        let names: Vec<_> = item.source.writable().map(|c| ident(&c.name)).collect();
        let keys: Option<Vec<_>> = item
            .source
            .keys()
            .map(|key| item.source.writable().position(|c| c.name == key.name))
            .collect();
        Self {
            item,
            expected,
            progress,
            columns: names.join(","),
            keys: keys.unwrap_or_default(),
            names,
            target: item.dest(),
        }
    }

    // Target rows can be much larger than the input. Compare as each row is
    // received, retaining only presence and equality for each source key.
    fn read(&self, dst: &mut Conn, input: &[Record], keys_only: bool) -> Result<Vec<Option<bool>>> {
        let key_names = self
            .keys
            .iter()
            .map(|&k| self.names[k].as_str())
            .collect::<Vec<_>>();
        let predicate = if self.keys.len() == 1 {
            key_names[0].to_owned()
        } else {
            format!("({})", key_names.join(","))
        };
        let params = input
            .iter()
            .flat_map(|r| self.keys.iter().map(|&i| r[i].clone()))
            .collect();
        let slots = if self.keys.len() == 1 {
            "?".into()
        } else {
            placeholders(self.keys.len())
        };
        let select = if keys_only {
            key_names.join(",")
        } else {
            self.columns.clone()
        };
        let sql = format!(
            "SELECT {select} FROM {} WHERE {predicate} IN ({}) FOR UPDATE",
            self.target,
            vec![slots; input.len()].join(",")
        );
        let mut found = vec![None; input.len()];
        for row in dst.exec_iter(sql, Params::Positional(params))? {
            let row = row?.unwrap();
            ensure!(
                row.len()
                    == if keys_only {
                        self.keys.len()
                    } else {
                        self.names.len()
                    },
                "copy.changed"
            );
            // Do not conflate distinct byte keys under a case-insensitive collation.
            let i = input
                .iter()
                .position(|r| {
                    self.keys
                        .iter()
                        .enumerate()
                        .all(|(j, &k)| row[if keys_only { j } else { k }] == r[k])
                })
                .context("copy.ambiguous")?;
            ensure!(
                found[i].replace(!keys_only && row == input[i]).is_none(),
                "copy.ambiguous"
            );
        }
        Ok(found)
    }

    fn update(&self, dst: &mut Conn, row: &[Value]) -> Result<()> {
        // Set even equal source values explicitly. Otherwise MySQL can replace
        // an unchanged ON UPDATE timestamp with the target server's clock.
        let changed = (0..row.len())
            .filter(|i| !self.keys.contains(i))
            .collect::<Vec<_>>();
        let set = changed
            .iter()
            .map(|&i| format!("{}=?", self.names[i]))
            .chain(
                self.expected
                    .auto_updates
                    .iter()
                    .map(|name| ident(name))
                    .filter(|name| !changed.iter().any(|&i| self.names[i] == *name))
                    .map(|name| format!("{name}={name}")),
            )
            .collect::<Vec<_>>()
            .join(",");
        let predicate = self
            .keys
            .iter()
            .map(|&i| format!("{}=?", self.names[i]))
            .collect::<Vec<_>>()
            .join(" AND ");
        let mut values: Vec<_> = changed.iter().map(|&i| row[i].clone()).collect();
        values.extend(self.keys.iter().map(|&i| row[i].clone()));
        dst.exec_drop(
            format!("UPDATE {} SET {set} WHERE {predicate}", self.target),
            Params::Positional(values),
        )?;
        ensure!(
            dst.affected_rows() == 1 && dst.warnings() == 0,
            "copy.verify"
        );
        Ok(())
    }

    fn write(&self, dst: &mut Conn, batch: &[Record]) -> Result<Counts> {
        let mut counts = Counts::default();
        self.expected.check_locked(dst, self.item)?;
        let previous = if self.item.action == Action::Merge {
            self.read(dst, batch, self.item.conflict != Conflict::Update)?
        } else {
            vec![None; batch.len()]
        };
        let mut inserts = Vec::new();
        for (row, prev) in batch.iter().zip(&previous) {
            self.progress.check()?;
            if let Some(identical) = prev {
                match self.item.conflict {
                    Conflict::Stop => bail!("copy.duplicate"),
                    Conflict::Skip => counts.skipped += 1,
                    Conflict::Update if *identical => counts.unchanged += 1,
                    Conflict::Update => {
                        self.update(dst, row)?;
                        counts.updated += 1;
                    }
                }
            } else {
                counts.inserted += 1;
                inserts.extend(row.iter().cloned());
            }
        }
        if !inserts.is_empty() {
            self.progress.check()?;
            let values = vec![placeholders(self.names.len()); counts.inserted as usize].join(",");
            dst.exec_drop(
                format!(
                    "INSERT INTO {} ({}) VALUES {values}",
                    self.target, self.columns
                ),
                Params::Positional(inserts),
            )?;
            ensure!(
                dst.affected_rows() == counts.inserted && dst.warnings() == 0,
                "copy.verify"
            );
        }
        if !self.keys.is_empty() && counts.inserted + counts.updated > 0 {
            // Skipped rows were locked but never assigned. Do not download their
            // potentially large payloads merely to verify other inserts.
            let inserted;
            let verify = if counts.skipped != 0 {
                inserted = batch
                    .iter()
                    .zip(previous)
                    .filter(|(_, found)| found.is_none())
                    .map(|(row, _)| row.clone())
                    .collect::<Vec<_>>();
                &inserted[..]
            } else {
                batch
            };
            for equal in self.read(dst, verify, false)? {
                ensure!(equal == Some(true), "copy.verify");
            }
        }
        Ok(counts)
    }

    fn commit(
        &self,
        dst: &mut Conn,
        batch: &[Record],
        bytes: usize,
        report: &mut Report,
    ) -> Result<()> {
        self.progress.check()?;
        dst.query_drop("START TRANSACTION")?;
        let result = self.write(dst, batch).and_then(|counts| {
            self.progress.check()?;
            Ok(counts)
        });
        let delta = match result {
            Ok(counts) => counts,
            Err(e) => {
                let rollback = dst.query_drop("ROLLBACK AND NO CHAIN NO RELEASE");
                if rollback.is_err() || !self.expected.transactional {
                    report.unknown = true;
                }
                return Err(e);
            }
        };
        report.unknown = true;
        dst.query_drop("COMMIT AND NO CHAIN NO RELEASE")?;
        report.unknown = false;
        report.counts.inserted += delta.inserted;
        report.counts.updated += delta.updated;
        report.counts.skipped += delta.skipped;
        report.counts.unchanged += delta.unchanged;
        report.counts.bytes += bytes as u64;
        Ok(())
    }
}

pub(super) fn transfer(
    pair: &mut Pair<'_>,
    item: &Item,
    expected: &Table,
    index: usize,
    packet: usize,
    report: &mut Report,
) -> Result<()> {
    let batch = Batch::new(item, expected, pair.progress);
    let limit = (60_000 / batch.names.len()).clamp(1, 256);
    let capacity = (packet / 2).min(4 << 20);
    let mut records = Vec::new();
    let mut bytes = 0;
    let mut total = 0;
    let sql = format!(
        "SELECT {} FROM {}",
        batch.columns,
        qualified(&item.from, &item.table)
    );
    for row in pair.src.exec_iter(sql, ())? {
        pair.progress.check()?;
        let row = row?.unwrap();
        ensure!(row.len() == batch.names.len(), "copy.changed");
        let len = size(&row);
        ensure!(len + 256 < packet, "copy.packet");
        if !records.is_empty() && (records.len() >= limit || bytes + len > capacity) {
            batch.commit(pair.dst, &records, bytes, report)?;
            pair.progress.record(index, report);
            records.clear();
            bytes = 0;
        }
        records.push(row);
        bytes += len;
        total += 1;
    }
    if !records.is_empty() {
        batch.commit(pair.dst, &records, bytes, report)?;
        pair.progress.record(index, report);
    }
    let c = report.counts;
    ensure!(
        total == c.inserted + c.skipped + c.unchanged + c.updated,
        "copy.verify"
    );
    if item.action != Action::Merge {
        let count: Option<u64> = pair
            .dst
            .query_first(format!("SELECT COUNT(*) FROM {}", item.dest()))?;
        ensure!(count == Some(total), "copy.verify");
    }
    Ok(())
}
