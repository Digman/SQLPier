//! A desktop copy owns two fresh connections. A preview is a frozen set of base
//! tables, never SQL supplied by the desktop and never an editor result page.
mod definition;
mod records;

use super::{Backend, Link, LinkUse, Profile, ident};
use anyhow::{Context, Result, bail, ensure};
use definition::{Definition, ForeignKey, Server, Table};
use mysql::{Conn, prelude::Queryable};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};
use std::net::TcpStream;

#[derive(Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Endpoint {
    pub id: String,
    pub revision: u64,
}
#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) enum Mode {
    Full,
    Schema,
    Data,
}
#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) enum Existing {
    Keep,
    Skip,
    Rebuild,
}
#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) enum Conflict {
    Skip,
    Update,
    Stop,
}

#[derive(Clone, Deserialize)]
#[serde(deny_unknown_fields)]
struct Mapping {
    from: String,
    to: String,
    // None means every base table, including those outside the browser window.
    tables: Option<Vec<String>>,
    #[serde(default)]
    except: Vec<String>,
    #[serde(default)]
    conflicts: BTreeMap<String, Conflict>,
}

/// The CLI validates a selection with saved IDs before opening either
/// workspace. Only a spec with bound endpoints can reach preview or execute.
#[derive(Clone, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct Spec<T = Endpoint> {
    pub source: T,
    pub target: T,
    mode: Mode,
    existing: Existing,
    conflict: Conflict,
    create: bool,
    mappings: Vec<Mapping>,
}

fn valid(name: &str) -> bool {
    !name.trim().is_empty()
        && !name.ends_with(' ')
        && name.chars().count() <= 64
        && !name.chars().any(char::is_control)
}
fn system(db: &str) -> bool {
    matches!(
        db.to_ascii_lowercase().as_str(),
        "mysql" | "sys" | "information_schema" | "performance_schema"
    )
}

impl<T> Spec<T> {
    pub fn validate(&self) -> Result<()> {
        ensure!(!self.mappings.is_empty(), "copy.empty");
        ensure!(
            self.mode != Mode::Data || (self.existing != Existing::Rebuild && !self.create),
            "copy.invalid"
        );
        let mut sources = BTreeSet::new();
        let mut targets = BTreeSet::new();
        for m in &self.mappings {
            ensure!(
                valid(&m.from) && valid(&m.to) && !system(&m.from) && !system(&m.to),
                "copy.invalid"
            );
            ensure!(
                sources.insert(&m.from) && targets.insert(&m.to),
                "copy.overlap"
            );
            if let Some(names) = &m.tables {
                ensure!(!names.is_empty() && m.except.is_empty(), "copy.empty");
            }
            let names = m.tables.as_ref().unwrap_or(&m.except);
            ensure!(
                names.iter().all(|n| valid(n))
                    && names.iter().collect::<BTreeSet<_>>().len() == names.len(),
                "copy.invalid"
            );
        }
        Ok(())
    }
}

impl Spec<String> {
    /// Reject contradictory CLI input before service discovery. The desktop
    /// still checks conflicts against the actual selected tables at preview.
    pub fn validate_input(&self) -> Result<()> {
        self.validate()?;
        for m in self.mappings.iter().filter(|m| !m.conflicts.is_empty()) {
            let names = m.tables.as_ref().unwrap_or(&m.except);
            let listed: BTreeSet<_> = names.iter().collect();
            ensure!(
                m.conflicts
                    .keys()
                    .all(|n| valid(n) && listed.contains(n) == m.tables.is_some()),
                "copy.changed"
            );
        }
        Ok(())
    }
}

#[derive(Debug, PartialEq, Eq, Serialize, Clone, Copy)]
#[serde(rename_all = "camelCase")]
pub(crate) enum Action {
    Create,
    Rebuild,
    Merge,
    Skip,
}

#[derive(PartialEq, Eq)]
pub(crate) struct Item {
    pub from: String,
    pub to: String,
    pub table: String,
    pub action: Action,
    pub conflict: Conflict,
    pub create_db: Option<String>,
    pub drop: Option<String>,
    pub create: Option<String>,
    pub constraints: Vec<ForeignKey>,
    source: Table,
    target: Option<Table>,
}

impl Item {
    fn dest(&self) -> String {
        qualified(&self.to, &self.table)
    }
    pub fn statements(&self) -> String {
        self.create_db
            .iter()
            .chain(&self.drop)
            .chain(&self.create)
            .chain(self.constraints.iter().map(|key| &key.sql))
            .map(|s| format!("{s};"))
            .collect::<Vec<_>>()
            .join("\n")
    }
}

#[derive(PartialEq, Eq)]
pub(crate) struct Plan {
    source: Server,
    target: Server,
    pub items: Vec<Item>,
    destinations: BTreeSet<(String, String)>,
}

impl Plan {
    /// Workspaces are handles, not server identities. Two saved profiles or
    /// tabs can name the same physical destination.
    pub fn overlaps(&self, other: &Plan) -> bool {
        self.target.same(&other.target) && !self.destinations.is_disjoint(&other.destinations)
    }
}

#[derive(Clone, Copy, Default, Serialize)]
pub(crate) struct Counts {
    pub inserted: u64,
    pub updated: u64,
    pub skipped: u64,
    pub unchanged: u64,
    pub bytes: u64,
}

#[derive(Default, Serialize, Clone)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Report {
    #[serde(flatten)]
    pub counts: Counts,
    pub created: bool,
    pub dropped: bool,
    pub database_created: bool,
    pub verified: bool,
    pub done: bool,
    pub constraints: usize,
    pub failed: bool,
    pub unknown: bool,
}

/// Reports contain acknowledged commits only. A stop takes effect between
/// statements or before commit. An uncertain write must never be replayed.
pub(crate) trait Progress {
    fn check(&self) -> Result<()>;
    fn reading(&self, socket: Option<TcpStream>);
    fn inspect(&self, index: usize, from: &str, to: &str, table: &str);
    fn stage(&self, index: usize, phase: &'static str);
    fn record(&self, index: usize, report: &Report);
}

pub(crate) type Login = (Profile, String);

fn connect((mut profile, pass): Login, reading: bool) -> Result<Link> {
    ensure!(
        !profile.is_sqlite() && (reading || !profile.readonly),
        "copy.readonly"
    );
    profile.database.clear();
    profile.databases.clear();
    profile.readonly = reading;
    let mut link = Link::open(&profile, pass, LinkUse::OneShot)?;
    let Backend::My(server) = &mut link.backend else {
        bail!("copy.invalid")
    };
    server.prepare_mode(reading)?;
    // Both SHOW CREATE and its consumer must use the same quoting and time zone.
    server.conn.query_drop(
        "SET SESSION sql_mode='STRICT_ALL_TABLES,NO_AUTO_VALUE_ON_ZERO,NO_ENGINE_SUBSTITUTION',
        time_zone='+00:00', sql_quote_show_create=1, autocommit=1, foreign_key_checks=1",
    )?;
    Ok(link)
}

fn qualified(db: &str, table: &str) -> String {
    format!("{}.{}", ident(db), ident(table))
}

fn select_tables(m: &Mapping, names: BTreeMap<String, String>) -> Result<Vec<String>> {
    let all = names
        .into_iter()
        .filter(|(_, ty)| ty == "BASE TABLE")
        .map(|(n, _)| n)
        .collect::<BTreeSet<_>>();
    let selected = if let Some(names) = &m.tables {
        ensure!(names.iter().all(|n| all.contains(n)), "copy.changed");
        names.iter().cloned().collect()
    } else {
        let mut included = all;
        for n in &m.except {
            ensure!(included.remove(n), "copy.changed");
        }
        included
    };
    ensure!(
        m.conflicts.keys().all(|n| selected.contains(n)),
        "copy.changed"
    );
    Ok(selected.into_iter().collect())
}

struct Pair<'a> {
    src: &'a mut Conn,
    dst: &'a mut Conn,
    spec: &'a Spec,
    progress: &'a dyn Progress,
}

impl Pair<'_> {
    fn inspect(&mut self) -> Result<Plan> {
        let source = Server::inspect(self.src)?;
        let target = Server::inspect(self.dst)?;
        ensure!(source.maria == target.maria, "copy.family");
        let mut targets = BTreeSet::new();
        let mut items = Vec::new();
        for m in &self.spec.mappings {
            self.progress.check()?;
            self.progress.inspect(items.len(), &m.from, &m.to, "");
            ensure!(targets.insert(target.key(&m.to)), "copy.overlap");
            if source.same(&target) {
                ensure!(
                    !self
                        .spec
                        .mappings
                        .iter()
                        .any(|s| target.key(&s.from) == target.key(&m.to)),
                    "copy.overlap"
                );
            }
            ensure!(source.has(self.src, &m.from)?, "copy.changed");
            let selected = select_tables(m, definition::tables(self.src, &m.from)?)?;
            if selected.is_empty() {
                continue;
            }
            let new_database = !target.has(self.dst, &m.to)?;
            ensure!(!new_database || self.spec.create, "copy.noDatabase");
            let mut create_db = if new_database {
                Some(definition::create_database(self.src, &m.from, &m.to)?)
            } else {
                None
            };
            let mut objects = BTreeMap::new();
            if !new_database {
                for (name, kind) in definition::tables(self.dst, &m.to)? {
                    objects.insert(target.key(&name), (name, kind));
                }
            }
            let mut seen = BTreeSet::new();
            for table in selected {
                self.progress.inspect(items.len(), &m.from, &m.to, &table);
                self.progress.check()?;
                let key = target.key(&table);
                ensure!(valid(&table) && seen.insert(key.clone()), "copy.overlap");
                let existing = objects.get(&key);
                let action = match (existing, self.spec.existing, self.spec.mode) {
                    (None, _, Mode::Data) => bail!("copy.noTable"),
                    (None, _, _) => Action::Create,
                    (Some(_), Existing::Skip, _) | (Some(_), Existing::Keep, Mode::Schema) => {
                        Action::Skip
                    }
                    (Some(_), Existing::Keep, _) => Action::Merge,
                    (Some(_), Existing::Rebuild, _) => Action::Rebuild,
                };
                if let Some((name, kind)) = existing {
                    ensure!(name == &table && kind == "BASE TABLE", "copy.tableKind");
                }
                let shape = Table::read(self.src, &m.from, &table)?;
                if self.spec.mode != Mode::Schema && action != Action::Skip {
                    // Confirm access before any DROP. In the execution snapshot
                    // this also protects the source definition against DDL.
                    let columns = shape
                        .writable()
                        .map(|c| ident(&c.name))
                        .collect::<Vec<_>>()
                        .join(",");
                    self.src.query_drop(format!(
                        "SELECT {columns} FROM {} LIMIT 0",
                        qualified(&m.from, &table)
                    ))?;
                }
                let prior = if existing.is_some() {
                    Some(Table::read(self.dst, &m.to, &table)?)
                } else {
                    None
                };
                if action == Action::Merge {
                    shape.compatible(prior.as_ref().context("copy.noTable")?)?;
                }
                let conflict = m
                    .conflicts
                    .get(&table)
                    .copied()
                    .unwrap_or(self.spec.conflict);
                let mut item = Item {
                    from: m.from.clone(),
                    to: m.to.clone(),
                    table,
                    action,
                    conflict,
                    create_db: create_db.take(),
                    drop: None,
                    create: None,
                    constraints: vec![],
                    source: shape,
                    target: prior,
                };
                if action == Action::Merge {
                    definition::check_writes(self.dst, &item)?;
                } else if action == Action::Rebuild {
                    item.drop = Some(format!("DROP TABLE {}", item.dest()));
                }
                items.push(item);
            }
        }
        ensure!(!items.is_empty(), "copy.empty");
        let mapping = items
            .iter()
            .map(|i| ((i.from.clone(), i.table.clone()), i.to.clone()))
            .collect();
        for (i, item) in items.iter_mut().enumerate() {
            if matches!(item.action, Action::Create | Action::Rebuild) {
                self.progress.check()?;
                self.progress.inspect(i, &item.from, &item.to, &item.table);
                let Definition {
                    create,
                    constraints,
                } = definition::build(item, &mapping)?;
                // MySQL checks REFERENCES on the mapped parent, which may be
                // in another database. MariaDB lists this privilege as unused.
                if !target.maria {
                    let parents: BTreeSet<_> =
                        constraints.iter().map(|key| &key.database).collect();
                    for parent in parents {
                        ensure!(
                            super::schema_grant(self.dst, parent, "REFERENCES")?,
                            "copy.references"
                        );
                    }
                }
                item.create = Some(create);
                item.constraints = constraints;
                if item.action == Action::Rebuild {
                    definition::check_drop(self.dst, item, self.spec.mode != Mode::Schema)?;
                } else if self.spec.mode != Mode::Schema {
                    ensure!(
                        super::schema_grant(self.dst, &item.to, "TRIGGER")?,
                        "copy.triggerAccess"
                    );
                }
            }
        }
        definition::order(self.dst, &mut items, self.progress)?;
        let destinations = items
            .iter()
            .filter(|item| item.action != Action::Skip)
            .map(|item| (target.key(&item.to), target.key(&item.table)))
            .collect();
        Ok(Plan {
            source,
            target,
            items,
            destinations,
        })
    }
}

pub(crate) fn preview(
    spec: &Spec,
    src: Login,
    dst: Login,
    progress: &dyn Progress,
) -> Result<Plan> {
    let mut a = connect(src, true)?;
    watch_source(&a, progress)?;
    let mut b = connect(dst, true)?;
    Pair {
        src: connection(&mut a)?,
        dst: connection(&mut b)?,
        spec,
        progress,
    }
    .inspect()
}

fn watch_source(link: &Link, progress: &dyn Progress) -> Result<()> {
    let Backend::My(server) = &link.backend else {
        bail!("copy.invalid")
    };
    progress.reading(server.socket());
    progress.check()
}

fn connection(link: &mut Link) -> Result<&mut Conn> {
    let Backend::My(server) = &mut link.backend else {
        bail!("copy.invalid")
    };
    Ok(&mut server.conn)
}

fn ddl(dst: &mut Conn, sql: &str, progress: &dyn Progress, report: &mut Report) -> Result<()> {
    progress.check()?;
    // COM_STMT_PREPARE accepts a single statement. The submitted text is the
    // exact generated statement in the preview, not a script or a client field.
    let stmt = dst.prep(sql)?;
    progress.check()?;
    report.unknown = true;
    if let Err(e) = dst.exec_drop(&stmt, ()) {
        report.unknown = !matches!(e, mysql::Error::MySqlError(_));
        return Err(e.into());
    }
    report.unknown = false;
    Ok(())
}

impl Pair<'_> {
    fn copy_table(
        &mut self,
        item: &Item,
        index: usize,
        packet: usize,
        report: &mut Report,
        snapshot: Option<&mut String>,
    ) -> Result<()> {
        self.progress.stage(index, "structure");
        self.progress.check()?;
        if item.action == Action::Skip {
            if let Some(ddl) = snapshot {
                ddl.clone_from(&item.target.as_ref().context("copy.changed")?.ddl);
            }
            report.done = true;
            return Ok(());
        }
        if let Some(sql) = &item.create_db {
            ddl(self.dst, sql, self.progress, report)?;
            report.database_created = true;
            self.progress.record(index, report);
        }
        if let Some(before) = &item.target {
            ensure!(
                Table::read(self.dst, &item.to, &item.table)? == *before,
                "copy.changed"
            );
        }
        if let Some(sql) = &item.drop {
            definition::can_drop(self.dst, item, self.spec.mode != Mode::Schema)?;
            ddl(self.dst, sql, self.progress, report)?;
            report.dropped = true;
            self.progress.record(index, report);
        }
        let fresh;
        let expected = if let Some(sql) = &item.create {
            ddl(self.dst, sql, self.progress, report)?;
            report.created = true;
            self.progress.record(index, report);
            fresh = Table::read(self.dst, &item.to, &item.table)?;
            ensure!(
                fresh.columns == item.source.columns && fresh.primary == item.source.primary,
                "copy.verify"
            );
            &fresh
        } else {
            item.target.as_ref().context("copy.noTable")?
        };
        if self.spec.mode != Mode::Schema {
            self.progress.stage(index, "rows");
            records::transfer(self, item, expected, index, packet, report)?;
        }
        if let Some(ddl) = snapshot {
            ddl.clone_from(&expected.ddl);
        }
        report.done = item.constraints.is_empty();
        report.verified = report.done;
        Ok(())
    }

    fn run(&mut self, plan: &Plan) -> Result<()> {
        if self.spec.mode != Mode::Schema {
            self.src
                .query_drop("SET SESSION TRANSACTION ISOLATION LEVEL REPEATABLE READ")?;
            self.src
                .query_drop("START TRANSACTION WITH CONSISTENT SNAPSHOT, READ ONLY")?;
            ensure!(self.src.warnings() == 0, "copy.snapshot");
        }
        ensure!(&self.inspect()? == plan, "copy.changed");
        // MariaDB rejects even preparing CREATE TABLE in a read-only session.
        // Validate all replacement statements on the confirmed writer before
        // the first change, including before dropping any dependent table.
        for (i, item) in plan.items.iter().enumerate() {
            if item.action == Action::Rebuild {
                self.progress.check()?;
                self.progress.inspect(i, &item.from, &item.to, &item.table);
                self.dst.prep(item.create.as_ref().context("copy.ddl")?)?;
            }
        }
        // Keep the actual destination definition for every planned table. A
        // referenced parent may have no outgoing foreign key of its own, but
        // it still needs a verified definition before a child constraint is added.
        let mut definitions: BTreeMap<_, String> = plan
            .items
            .iter()
            .map(|item| (item.dest(), String::new()))
            .collect();
        let mut reports = vec![Report::default(); plan.items.len()];
        for (i, (item, report)) in plan.items.iter().zip(&mut reports).enumerate() {
            let snapshot = definitions.get_mut(&item.dest());
            let result = self.copy_table(item, i, plan.target.packet, report, snapshot);
            report.failed = result.is_err();
            self.progress.record(i, report);
            result?;
        }
        // Rebuild constraints only after all referenced tables exist. Keeping
        // checks enabled also validates self references and circular graphs.
        for (i, (item, report)) in plan.items.iter().zip(&mut reports).enumerate() {
            if item.constraints.is_empty() {
                continue;
            }
            self.progress.stage(i, "constraints");
            for key in &item.constraints {
                if let Err(e) = key.add(self.dst, item, &mut definitions, self.progress, report) {
                    report.failed = true;
                    self.progress.record(i, report);
                    return Err(e);
                }
                self.progress.record(i, report);
            }
            report.verified = true;
            report.done = true;
            self.progress.record(i, report);
        }
        Ok(())
    }
}

pub(crate) fn execute(
    spec: &Spec,
    plan: &Plan,
    src: Login,
    dst: Login,
    progress: &dyn Progress,
) -> Result<()> {
    let mut a = connect(src, true)?;
    watch_source(&a, progress)?;
    let mut b = connect(dst, false)?;
    Pair {
        src: connection(&mut a)?,
        dst: connection(&mut b)?,
        spec,
        progress,
    }
    .run(plan)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cli_preflights_conflicts_without_changing_desktop_preview() {
        use serde_json::json;
        let mut spec = json!({
            "source":"src", "target":"dst", "mode":"schema", "existing":"keep",
            "conflict":"skip", "create":false,
            "mappings":[{"from":"shop", "to":"archive", "except":["omit"],
                         "conflicts":{"kept":"stop"}}]
        });
        Spec::<String>::deserialize(&spec)
            .unwrap()
            .validate_input()
            .unwrap();
        spec["mappings"][0]["conflicts"] = json!({"omit":"stop"});
        assert!(
            Spec::<String>::deserialize(&spec)
                .unwrap()
                .validate_input()
                .is_err()
        );
        spec["source"] = json!({"id":"src", "revision":1});
        spec["target"] = json!({"id":"dst", "revision":2});
        let desktop = Spec::<Endpoint>::deserialize(&spec).unwrap();
        desktop.validate().unwrap();
        let tables = ["omit", "kept"].map(|name| (name.into(), "BASE TABLE".into()));
        assert!(select_tables(&desktop.mappings[0], tables.into()).is_err());
    }

    #[test]
    fn select_all_is_not_the_loaded_page() {
        let names = (0..502)
            .map(|i| (format!("t{i}"), "BASE TABLE".into()))
            .chain([("view".into(), "VIEW".into())])
            .collect::<BTreeMap<_, _>>();
        let mut m = Mapping {
            from: "a".into(),
            to: "b".into(),
            tables: None,
            except: vec!["t12".into()],
            conflicts: BTreeMap::new(),
        };
        let list = select_tables(&m, names.clone()).unwrap();
        assert_eq!(list.len(), 501);
        assert!(list.contains(&"t501".into()));
        assert!(!list.contains(&"t12".into()));
        m.tables = Some(vec!["view".into()]);
        assert!(select_tables(&m, names).is_err());
    }
}
