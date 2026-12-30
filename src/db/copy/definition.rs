use super::*;
use mysql::Row;

fn field(row: &Row, idx: usize) -> Result<String> {
    row.get_opt(idx)
        .and_then(Result::ok)
        .context("copy.invalid")
}

#[derive(PartialEq, Eq)]
pub(super) struct Server {
    host: String,
    port: u16,
    id: u32,
    user: String,
    version: String,
    insensitive: bool,
    pub maria: bool,
    pub packet: usize,
    uuid: Option<String>,
}

impl Server {
    pub fn inspect(conn: &mut Conn) -> Result<Self> {
        let row: Row = conn
            .query_first(
                "SELECT @@hostname, @@port, @@server_id, CURRENT_USER(), VERSION(), \
                 @@lower_case_table_names, @@max_allowed_packet",
            )?
            .context("copy.invalid")?;
        let version = field(&row, 4)?;
        let maria = version.to_ascii_lowercase().contains("mariadb");
        let uuid = if maria {
            None
        } else {
            let row: Option<Row> = conn.query_first("SHOW VARIABLES LIKE 'server_uuid'")?;
            row.as_ref().map(|r| field(r, 1)).transpose()?
        };
        Ok(Self {
            host: field(&row, 0)?,
            port: field(&row, 1)?.parse()?,
            id: field(&row, 2)?.parse()?,
            user: field(&row, 3)?,
            version,
            insensitive: field(&row, 5)? != "0",
            maria,
            packet: field(&row, 6)?.parse()?,
            uuid,
        })
    }
    pub fn same(&self, other: &Self) -> bool {
        match (&self.uuid, &other.uuid) {
            (Some(a), Some(b)) => a == b,
            _ => self.host == other.host && self.port == other.port && self.id == other.id,
        }
    }
    pub fn key(&self, name: &str) -> String {
        if self.insensitive {
            name.to_lowercase()
        } else {
            name.to_owned()
        }
    }
    pub fn has(&self, c: &mut Conn, name: &str) -> Result<bool> {
        let names: Vec<String> = c.exec(
            "SELECT SCHEMA_NAME FROM information_schema.SCHEMATA WHERE SCHEMA_NAME = ?",
            (name,),
        )?;
        Ok(names.iter().any(|n| self.key(n) == self.key(name)))
    }
}

pub(super) fn tables(c: &mut Conn, db: &str) -> Result<BTreeMap<String, String>> {
    let rows: Vec<(String, String)> = c.query(format!("SHOW FULL TABLES FROM {}", ident(db)))?;
    Ok(rows.into_iter().collect())
}

pub(super) fn create_database(c: &mut Conn, from: &str, to: &str) -> Result<String> {
    let (charset, collation): (String, String) = c
        .exec_first(
            "SELECT DEFAULT_CHARACTER_SET_NAME,DEFAULT_COLLATION_NAME \
             FROM information_schema.SCHEMATA WHERE BINARY SCHEMA_NAME=?",
            (from,),
        )?
        .context("copy.noDatabase")?;
    ensure!(
        [&charset, &collation]
            .iter()
            .all(|s| !s.is_empty() && s.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_')),
        "copy.invalid"
    );
    Ok(format!(
        "CREATE DATABASE {} CHARACTER SET {charset} COLLATE {collation}",
        ident(to)
    ))
}

#[derive(PartialEq, Eq)]
pub(super) struct Column {
    pub name: String,
    pub kind: String,
    collation: Option<String>,
    generated: bool,
}

#[derive(PartialEq, Eq)]
pub(super) struct Table {
    pub ddl: String,
    pub columns: Vec<Column>,
    pub primary: Vec<usize>,
    pub auto_updates: Vec<String>,
    pub transactional: bool,
}

impl Table {
    pub fn read(conn: &mut Conn, db: &str, name: &str) -> Result<Self> {
        let target = qualified(db, name);
        let ddl = show_create(conn, &target)?;
        ensure!(
            ddl.starts_with(&format!("CREATE TABLE {} (", ident(name))),
            "copy.tableKind"
        );
        let engine: String = conn
            .exec_first(
                "SELECT ENGINE FROM information_schema.TABLES WHERE BINARY TABLE_SCHEMA=? \
                 AND BINARY TABLE_NAME=? AND TABLE_TYPE='BASE TABLE'",
                (db, name),
            )?
            .context("copy.tableKind")?;
        ensure!(
            matches!(
                engine.to_ascii_lowercase().as_str(),
                "innodb" | "myisam" | "aria" | "memory"
            ),
            "copy.engine"
        );
        let mut columns = Vec::new();
        let mut auto_updates = Vec::new();
        for row in conn.query_iter(format!("SHOW FULL COLUMNS FROM {target}"))? {
            let row = row?;
            let extra = field(&row, 6)?;
            if extra.to_ascii_lowercase().contains("on update") {
                auto_updates.push(field(&row, 0)?);
            }
            let generated = extra
                .split_ascii_whitespace()
                .any(|s| s.eq_ignore_ascii_case("GENERATED"));
            columns.push(Column {
                name: field(&row, 0)?,
                kind: field(&row, 1)?,
                collation: row
                    .get_opt(2)
                    .and_then(Result::ok)
                    .context("copy.invalid")?,
                generated,
            });
        }
        ensure!(columns.iter().any(|c| !c.generated), "copy.columns");
        let mut keys = BTreeMap::new();
        for row in conn.query_iter(format!("SHOW INDEX FROM {target}"))? {
            let row = row?;
            if field(&row, 2)? == "PRIMARY" {
                let key = field(&row, 4)?;
                let pos = columns
                    .iter()
                    .position(|c| c.name == key)
                    .context("copy.keys")?;
                keys.insert(field(&row, 3)?.parse::<usize>()?, pos);
            }
        }
        Ok(Self {
            ddl,
            columns,
            primary: keys.into_values().collect(),
            auto_updates,
            transactional: engine.eq_ignore_ascii_case("InnoDB"),
        })
    }

    pub fn writable(&self) -> impl Iterator<Item = &Column> {
        self.columns.iter().filter(|c| !c.generated)
    }
    /// The metadata lock is held until the batch commits. SHOW CREATE compares
    /// keys, columns, engine and options, including any target-only columns.
    pub fn check_locked(&self, c: &mut Conn, item: &Item) -> Result<()> {
        let dest = item.dest();
        c.query_drop(format!("SELECT 1 FROM {dest} LIMIT 0"))?;
        check_definition(c, &dest, &self.ddl)?;
        check_writes(c, item)
    }
    pub fn keys(&self) -> impl Iterator<Item = &Column> {
        self.primary.iter().map(|&i| &self.columns[i])
    }
    pub fn compatible(&self, target: &Self) -> Result<()> {
        ensure!(
            !self.primary.is_empty()
                && self.keys().all(|c| !c.generated)
                && self.keys().eq(target.keys()),
            "copy.keys"
        );
        ensure!(
            self.writable()
                .all(|c| target.writable().any(|other| other == c)),
            "copy.columns"
        );
        Ok(())
    }
}

fn show_create(c: &mut Conn, table: &str) -> Result<String> {
    let row: Row = c
        .query_first(format!("SHOW CREATE TABLE {table}"))?
        .context("copy.changed")?;
    field(&row, 1)
}

fn check_definition(c: &mut Conn, table: &str, expected: &str) -> Result<()> {
    ensure!(
        structure(&show_create(c, table)?) == structure(expected),
        "copy.changed"
    );
    Ok(())
}

/// Ignore only the live next ID immediately following the engine, never a
/// matching string inside a column default or table comment.
fn structure(ddl: &str) -> (&str, &str) {
    let Some((_, options)) = ddl.split_once("\n) ENGINE=") else {
        return (ddl, "");
    };
    let engine = options.split_ascii_whitespace().next().unwrap_or("");
    let (prefix, suffix) = ddl.split_at(ddl.len() - options.len() + engine.len());
    let Some(n) = suffix.strip_prefix(" AUTO_INCREMENT=") else {
        return (prefix, suffix);
    };
    let rest = n.trim_start_matches(|c: char| c.is_ascii_digit());
    if rest.len() == n.len() || (!rest.is_empty() && !rest.starts_with(' ')) {
        return (prefix, suffix);
    }
    (prefix, rest)
}

/// An empty TRIGGERS result cannot prove absence without TRIGGER visibility.
fn check_triggers(c: &mut Conn, item: &Item, dropping: bool) -> Result<()> {
    ensure!(
        super::super::schema_grant(c, &item.to, "TRIGGER")?,
        "copy.triggerAccess"
    );
    let trigger: Option<u8> = c.exec_first(
        "SELECT 1 FROM information_schema.TRIGGERS WHERE BINARY EVENT_OBJECT_SCHEMA=?
         AND BINARY EVENT_OBJECT_TABLE=? AND (? OR EVENT_MANIPULATION='INSERT'
         OR (? AND EVENT_MANIPULATION='UPDATE')) LIMIT 1",
        (
            &item.to,
            &item.table,
            dropping,
            item.conflict == Conflict::Update,
        ),
    )?;
    ensure!(trigger.is_none(), "copy.trigger");
    Ok(())
}

/// An UPDATE of a referenced secondary key can silently write unselected
/// children. The primary key is never assigned by the merge writer.
pub(super) fn check_writes(c: &mut Conn, item: &Item) -> Result<()> {
    check_triggers(c, item, false)?;
    if item.action != Action::Merge || item.conflict != Conflict::Update {
        return Ok(());
    }
    let parents: Vec<String> = c.exec(
        "SELECT DISTINCT k.REFERENCED_COLUMN_NAME
         FROM information_schema.KEY_COLUMN_USAGE k JOIN information_schema.REFERENTIAL_CONSTRAINTS r
         ON r.CONSTRAINT_SCHEMA=k.CONSTRAINT_SCHEMA AND r.CONSTRAINT_NAME=k.CONSTRAINT_NAME
         AND r.TABLE_NAME=k.TABLE_NAME
         WHERE BINARY k.REFERENCED_TABLE_SCHEMA=? AND BINARY k.REFERENCED_TABLE_NAME=?
         AND r.UPDATE_RULE IN ('CASCADE','SET NULL','SET DEFAULT')",
        (&item.to, &item.table),
    )?;
    ensure!(
        parents
            .iter()
            .all(|name| item.source.keys().any(|key| &key.name == name)),
        "copy.cascade"
    );
    Ok(())
}

pub(super) fn check_drop(c: &mut Conn, item: &Item, data: bool) -> Result<()> {
    check_triggers(c, item, true)?;
    let mut privileges = vec!["SELECT", "DROP", "CREATE"];
    if data {
        privileges.push("INSERT");
    }
    if !item.constraints.is_empty() {
        privileges.push("ALTER");
    }
    for privilege in privileges {
        ensure!(
            super::super::schema_grant(c, &item.to, privilege)?,
            "copy.rebuildAccess"
        );
    }
    Ok(())
}

fn referencing(c: &mut Conn, item: &Item) -> Result<Vec<(String, String)>> {
    Ok(c.exec(
        "SELECT DISTINCT TABLE_SCHEMA, TABLE_NAME FROM information_schema.KEY_COLUMN_USAGE
         WHERE BINARY REFERENCED_TABLE_SCHEMA=? AND BINARY REFERENCED_TABLE_NAME=?
         AND NOT (BINARY TABLE_SCHEMA=? AND BINARY TABLE_NAME=?)",
        (&item.to, &item.table, &item.to, &item.table),
    )?)
}

pub(super) fn can_drop(c: &mut Conn, item: &Item, data: bool) -> Result<()> {
    check_drop(c, item, data)?;
    ensure!(referencing(c, item)?.is_empty(), "copy.dependencies");
    Ok(())
}

/// Drop children before parents, and insert parents before children in retained
/// tables. New tables get their foreign keys only after the data phase. Never
/// disable checks, even temporarily, to make a destructive plan possible.
pub(super) fn order(c: &mut Conn, items: &mut [Item], progress: &dyn Progress) -> Result<()> {
    let indexes: BTreeMap<_, _> = items
        .iter()
        .enumerate()
        .map(|(i, t)| ((t.to.clone(), t.table.clone()), i))
        .collect();
    let mut links = vec![Vec::new(); items.len()];
    let mut pending = vec![0usize; items.len()];
    for (index, item) in items.iter().enumerate() {
        if !matches!(item.action, Action::Rebuild | Action::Merge) {
            continue;
        }
        progress.check()?;
        progress.inspect(index, &item.from, &item.to, &item.table);
        for name in referencing(c, item)? {
            let child = indexes
                .get(&name)
                .copied()
                .filter(|&i| items[i].action == item.action);
            let (first, second) = if item.action == Action::Rebuild {
                (child.context("copy.dependencies")?, index)
            } else if let Some(child) = child {
                (index, child)
            } else {
                continue;
            };
            links[first].push(second);
            pending[second] += 1;
        }
    }
    let mut available: BTreeSet<_> = (0..items.len()).filter(|&i| pending[i] == 0).collect();
    let mut rank = vec![usize::MAX; items.len()];
    let mut next = 0;
    while let Some(i) = available.pop_first() {
        rank[i] = next;
        next += 1;
        for &child in &links[i] {
            pending[child] -= 1;
            if pending[child] == 0 {
                available.insert(child);
            }
        }
    }
    if let Some(i) =
        (0..items.len()).find(|&i| pending[i] > 0 && items[i].action == Action::Rebuild)
    {
        let item = &items[i];
        progress.inspect(i, &item.from, &item.to, &item.table);
        bail!("copy.dependencies");
    }
    items.sort_by_cached_key(|t| rank[indexes[&(t.to.clone(), t.table.clone())]]);
    Ok(())
}

pub(super) struct Definition {
    pub create: String,
    pub constraints: Vec<ForeignKey>,
}

#[derive(PartialEq, Eq)]
pub(crate) struct ForeignKey {
    pub(super) sql: String,
    pub(super) database: String,
    table: String,
    name: String,
}

impl ForeignKey {
    pub(super) fn parent(&self) -> String {
        qualified(&self.database, &self.table)
    }

    /// A different table may have taken either name while other rows were
    /// copying. Compare both definitions immediately before each ALTER. After
    /// the DDL, verify the mapped reference before accepting the new shape.
    pub(super) fn add(
        &self,
        c: &mut Conn,
        item: &Item,
        expected: &mut BTreeMap<String, String>,
        progress: &dyn Progress,
        report: &mut Report,
    ) -> Result<()> {
        progress.check()?;
        let child = item.dest();
        let parent = self.parent();
        if parent != child {
            check_definition(c, &parent, expected.get(&parent).context("copy.changed")?)?;
        }
        let previous = expected.get_mut(&child).context("copy.changed")?;
        check_definition(c, &child, previous)?;
        ddl(c, &self.sql, progress, report)?;
        report.constraints += 1;
        let present: Option<u8> = c.exec_first(
            "SELECT 1 FROM information_schema.KEY_COLUMN_USAGE
             WHERE BINARY TABLE_SCHEMA=? AND BINARY TABLE_NAME=? AND BINARY CONSTRAINT_NAME=?
             AND BINARY REFERENCED_TABLE_SCHEMA=? AND BINARY REFERENCED_TABLE_NAME=? LIMIT 1",
            (
                &item.to,
                &item.table,
                &self.name,
                &self.database,
                &self.table,
            ),
        )?;
        ensure!(present.is_some(), "copy.verify");
        *previous = show_create(c, &child)?;
        Ok(())
    }
}

type DatabaseMap = BTreeMap<(String, String), String>;

/// Split only the top-level column list. Treat names, comments stored as column
/// literals, enum members and expressions as opaque. Neither side uses ANSI_QUOTES
/// or NO_BACKSLASH_ESCAPES. Unknown executable comments are never forwarded.
fn split(ddl: &str) -> Result<(Vec<&str>, &str)> {
    let mut parts = Vec::new();
    let mut start = 0;
    let mut depth = 0;
    let mut chars = ddl.char_indices().peekable();
    let mut end = None;
    while let Some((i, ch)) = chars.next() {
        let tail = &ddl[i..];
        match ch {
            '`' | '\'' | '"' => loop {
                let (_, c) = chars.next().context("copy.ddl")?;
                if c == '\\' && ch != '`' {
                    chars.next().context("copy.ddl")?;
                } else if c == ch && chars.next_if(|(_, c)| *c == ch).is_none() {
                    break;
                }
            },
            ';' | '\0' | '#' => bail!("copy.ddl"),
            _ if tail.starts_with("--") || tail.starts_with("/*") => bail!("copy.ddl"),
            '(' => depth += 1,
            ')' if depth == 0 => {
                ensure!(end.is_none(), "copy.ddl");
                parts.push(ddl[start..i].trim());
                end = Some(i + 1);
            }
            ')' => depth -= 1,
            ',' if depth == 0 && end.is_none() => {
                parts.push(ddl[start..i].trim());
                start = i + 1;
            }
            c if c.is_ascii_alphabetic() || c == '_' => {
                while chars
                    .next_if(|(_, c)| c.is_ascii_alphanumeric() || *c == '_')
                    .is_some()
                {}
                let word = &ddl[i..chars.peek().map_or(ddl.len(), |(j, _)| *j)];
                ensure!(
                    !matches!(
                        word.to_ascii_uppercase().as_str(),
                        "SELECT"
                            | "OUTFILE"
                            | "DUMPFILE"
                            | "DIRECTORY"
                            | "CONNECTION"
                            | "UNION"
                            | "TABLESPACE"
                            | "FEDERATED"
                            | "DATAFILE"
                            | "INFILE"
                            | "LOAD_FILE"
                    ),
                    "copy.ddl"
                );
            }
            _ => {}
        }
    }
    ensure!(
        depth == 0 && parts.iter().all(|s| !s.is_empty()),
        "copy.ddl"
    );
    Ok((parts, ddl[end.context("copy.ddl")?..].trim()))
}

fn identifier(s: &str) -> Result<(String, &str)> {
    let s = s.trim_start().strip_prefix('`').context("copy.ddl")?;
    let mut name = String::new();
    let mut chars = s.char_indices().peekable();
    while let Some((i, c)) = chars.next() {
        if c == '`' && chars.next_if(|(_, v)| *v == '`').is_none() {
            ensure!(valid(&name), "copy.ddl");
            return Ok((name, &s[i + 1..]));
        }
        name.push(c);
    }
    bail!("copy.ddl")
}

fn foreign(part: &str, from: &str, child: &str, map: &DatabaseMap) -> Result<Option<ForeignKey>> {
    let Some(body) = part.strip_prefix("CONSTRAINT ") else {
        return Ok(None);
    };
    let (name, body) = identifier(body)?;
    if !body.trim_start().starts_with("FOREIGN KEY ") {
        return Ok(None);
    }
    let mut rest = body
        .trim_start()
        .trim_start_matches("FOREIGN KEY ")
        .trim_start();
    rest = rest.strip_prefix('(').context("copy.ddl")?;
    loop {
        (_, rest) = identifier(rest)?;
        rest = rest.trim_start();
        if let Some(more) = rest.strip_prefix(',') {
            rest = more;
        } else {
            break;
        }
    }
    rest = rest
        .strip_prefix(')')
        .context("copy.ddl")?
        .trim_start()
        .strip_prefix("REFERENCES ")
        .context("copy.ddl")?
        .trim_start();
    let prefix = &part[..part.len() - rest.len()];
    let (first, rest) = identifier(rest)?;
    let (db, table, rest) = if let Some(other) = rest.strip_prefix('.') {
        let (table, rest) = identifier(other)?;
        (first, table, rest)
    } else {
        (from.to_owned(), first, rest)
    };
    let dest = map.get(&(db, table.clone())).context("copy.dependencies")?;
    ensure!(rest.trim_start().starts_with('('), "copy.ddl");
    Ok(Some(ForeignKey {
        sql: format!(
            "ALTER TABLE {child} ADD {prefix}{}{rest}",
            qualified(dest, &table)
        ),
        database: dest.clone(),
        table,
        name,
    }))
}

pub(super) fn build(item: &Item, map: &DatabaseMap) -> Result<Definition> {
    let prefix = format!("CREATE TABLE {} (", ident(&item.table));
    let body = item.source.ddl.strip_prefix(&prefix).context("copy.ddl")?;
    let (parts, tail) = split(body)?;
    ensure!(tail.starts_with("ENGINE="), "copy.ddl");
    let mut fields = Vec::new();
    let mut constraints = Vec::new();
    let child = item.dest();
    for part in parts {
        if let Some(key) = foreign(part, &item.from, &child, map)? {
            constraints.push(key);
        } else {
            fields.push(part);
        }
    }
    let create = format!(
        "CREATE TABLE {} (\n  {}\n) {tail}",
        item.dest(),
        fields.join(",\n  ")
    );
    Ok(Definition {
        create,
        constraints,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ignore_only_auto_increment_counter() {
        let ddl = "CREATE TABLE `t` (\n  `a` int\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT=' AUTO_INCREMENT=42'";
        let changed = ddl.replace("InnoDB ", "InnoDB AUTO_INCREMENT=21 ");
        assert_eq!(structure(ddl), structure(&changed));
        assert_ne!(structure(ddl), structure(&changed.replace("42", "43")));
        assert_ne!(
            structure(ddl),
            structure(&changed.replace("InnoDB", "Aria"))
        );
    }

    #[test]
    fn keeps_literals_and_rewrites_only_the_parent_name() {
        let ddl = "`k` int, `v` enum('x,y','a;z') COMMENT 'REFERENCES `old`', CONSTRAINT `c` FOREIGN KEY (`k`, `v`) REFERENCES `old`.`p``x` (`k`, `v`) ON DELETE CASCADE) ENGINE=InnoDB";
        let (p, tail) = split(ddl).unwrap();
        assert_eq!(p.len(), 3);
        assert_eq!(tail, "ENGINE=InnoDB");
        let map = BTreeMap::from([(("old".into(), "p`x".into()), "new".into())]);
        let child = "`new`.`child`";
        assert!(foreign(p[1], "old", child, &map).unwrap().is_none());
        let key = foreign(p[2], "old", child, &map).unwrap().unwrap();
        assert_eq!(key.parent(), "`new`.`p``x`");
        assert_eq!(key.name, "c");
        assert_eq!(
            key.sql,
            "ALTER TABLE `new`.`child` ADD CONSTRAINT `c` FOREIGN KEY (`k`, `v`) REFERENCES `new`.`p``x` (`k`, `v`) ON DELETE CASCADE"
        );
        assert!(foreign(p[2], "old", child, &BTreeMap::new()).is_err());
    }

    #[test]
    fn rejects_untrusted_suffixes() {
        for ddl in [
            "`x` int); DROP TABLE y",
            "`x` int) AS SELECT 1",
            "`x` int) ENGINE=InnoDB DATA DIRECTORY='/tmp'",
            "`x` int) /*!90000 SELECT 1 */",
            "`a` int, `b` text COMMENT 'open)",
        ] {
            assert!(split(ddl).is_err(), "{ddl}");
        }
    }
}
