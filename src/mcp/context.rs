//! 每页按请求顺序读取固定的元数据。多次读取不共用用户事务，也不宣称是原子快照。
mod path;

use super::Caller;
use super::{
    Ticket, dispatch,
    metadata::{self, Page, literal},
    tools::Problem,
};
use crate::{db::Profile, service::State};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    sync::Arc,
    time::{Duration, Instant},
};

struct Reader<'a> {
    state: &'a State,
    client: Caller,
    tool: &'a str,
    lite: bool,
    // 保留首个票据，防止后续读取或序列化期间撤权、换密后交付拼接的结果。
    first: Option<Arc<Ticket>>,
    started: Instant,
}

impl Reader<'_> {
    fn check(&self) -> Result<(), Problem> {
        if let Some(t) = &self.first {
            t.check_read()?;
        }
        if self.started.elapsed() >= Duration::from_secs(20) {
            return Err(Problem::Interrupted);
        }
        Ok(())
    }

    fn run(&mut self, p: &Profile, sql: &str) -> Result<Value, Problem> {
        self.check()?;
        let (ticket, read) = dispatch::register(self.state, self.client, p, self.tool, sql)?;
        let mut data = dispatch::execute(self.state, &ticket, p, &read, &[])?;
        self.first.get_or_insert(ticket);
        if data["truncated"] != false || !data["rows"].is_array() {
            return Err(Problem::TooLarge);
        }
        Ok(json!({"columns":data["columns"].take(), "rows":data["rows"].take()}))
    }

    fn columns(&mut self, p: &Profile, table: &str, detailed: bool) -> Result<Value, Problem> {
        let sql = if self.lite && detailed {
            format!(
                "SELECT cid,name,type,`notnull`,dflt_value,pk,hidden FROM pragma_table_xinfo({}) ORDER BY cid",
                literal(table)
            )
        } else {
            metadata::columns(self.lite, table)
        };
        let result = self.run(p, &sql)?;
        if result["rows"][0].is_null() {
            return Err(Problem::TableUnknown);
        }
        Ok(result)
    }

    fn describe(
        &mut self,
        p: &Profile,
        name: &str,
        ddl: bool,
        compare: bool,
    ) -> Result<Value, Problem> {
        let columns = self.columns(p, name, true)?;
        let t = literal(name);
        let indexes = if self.lite {
            let extra = if ddl { ",s.sql" } else { "" };
            let join = if ddl {
                " LEFT JOIN sqlite_schema AS s ON s.name=i.name AND s.type='index'"
            } else {
                ""
            };
            format!(
                "SELECT i.name AS index_name,i.`unique`,i.origin,i.partial,x.seqno,x.cid,x.name AS column_name,x.`desc`,x.coll,x.`key`{extra} \
                FROM pragma_index_list({t}) AS i JOIN pragma_index_xinfo(i.name) AS x{join} \
                WHERE x.`key`=1 ORDER BY i.name,x.seqno"
            )
        } else {
            metadata::indexes(name)
        };
        let indexes = self.run(p, &indexes)?;
        let keys = self.run(
            p,
            &metadata::relationships(self.lite, name, if compare { "outgoing" } else { "both" }),
        )?;
        let mut result =
            json!({"table":name,"columns":columns,"indexes":indexes,"foreignKeys":keys});
        if ddl {
            let create = metadata::query(
                "show_create_table",
                &json!({"table":name}),
                self.lite,
                &p.database,
            )?
            .0;
            let data = self.run(p, &create)?;
            let definition = data["rows"][0][usize::from(!self.lite)]
                .as_str()
                .ok_or(Problem::TableUnknown)?;
            result["ddl"] = json!(definition);
        }
        Ok(result)
    }

    fn context(&mut self, p: &Profile, args: &Value) -> Result<Value, Problem> {
        let tables = args["tables"].as_array().unwrap();
        let endpoints = if args["include_path"] == true {
            let from = tables[0].as_str().unwrap();
            let to = tables[1].as_str().unwrap();
            if self.lite && from.eq_ignore_ascii_case(to) {
                return Err(Problem::Arguments);
            }
            Some((from, to))
        } else {
            None
        };
        let version = self.run(
            p,
            if self.lite {
                "SELECT sqlite_version()"
            } else {
                "SELECT VERSION()"
            },
        )?;
        let dialect = dialect(
            self.lite,
            version["rows"][0][0].as_str().unwrap_or_default(),
        );
        let page = Page::with_default(args, super::tools::CONTEXT_PAGE);
        let (offset, limit) = page.range();
        let mut details = Vec::new();
        let mut bytes = 0;
        for table in tables.iter().skip(offset).take(limit) {
            let entry = self.describe(
                p,
                table.as_str().unwrap(),
                args["include_ddl"] == true,
                false,
            )?;
            bytes += serde_json::to_vec(&entry).unwrap().len();
            if !details.is_empty() && bytes > 4 << 20 {
                break;
            }
            details.push(entry);
        }
        let count = details.len();
        let mut result = json!({"database":p.database,"dialect":dialect});
        result["tables"] = Value::Array(details);
        if let Some((from, to)) = endpoints {
            if count != 2 {
                return Err(Problem::TooLarge);
            }
            let keys = self.run(p, path::query(self.lite))?;
            let steps = path::shortest(&keys["rows"], from, to, self.lite)?;
            if bytes + serde_json::to_vec(&steps).unwrap().len() > 4 << 20 {
                return Err(Problem::TooLarge);
            }
            result["path"] = steps;
        }
        page.describe(&mut result, count, offset + count < tables.len());
        let stamp = format!("{:x}", Sha256::digest(serde_json::to_vec(&result).unwrap()));
        let unchanged = args["if_fingerprint"] == stamp;
        result["fingerprint"] = json!(stamp);
        result["unchanged"] = json!(unchanged);
        if unchanged {
            result["tables"] = json!([]);
            result.as_object_mut().unwrap().remove("path");
        } else if args["compact"] == true {
            let mut formats = json!({});
            for table in result["tables"].as_array_mut().unwrap() {
                for key in ["columns", "indexes", "foreignKeys"] {
                    if formats[key].is_null() {
                        formats[key] = table[key]["columns"].take();
                    } else if formats[key] != table[key]["columns"] {
                        return Err(Problem::Failed);
                    }
                    table[key] = table[key]["rows"].take();
                }
            }
            result["formats"] = formats;
        }
        Ok(result)
    }

    fn compare(&mut self, p: &Profile, args: &Value) -> Result<Value, Problem> {
        let mut other = p.clone();
        dispatch::select_database(&mut other, self.tool, args["other_database"].as_str())?;
        let a = args["table"].as_str().unwrap();
        let b = args["other_table"].as_str().unwrap();
        if args["full"] != true {
            let left = self.columns(p, a, false)?["rows"].take();
            let right = self.columns(&other, b, false)?["rows"].take();
            return Ok(json!({"equal":left==right,"left":left,"right":right,
                "scope":"describe_table","note":if self.lite {
                    "SQLite table_info omits hidden and generated columns. Set full for definitions, indexes and keys."
                } else {
                    "Column metadata only. Set full for generated expressions, indexes and constraints."
                }
            }));
        }
        let left = self.describe(p, a, true, true)?;
        let right = self.describe(&other, b, true, true)?;
        let differences: Vec<_> = ["columns", "indexes", "foreignKeys", "ddl"]
            .into_iter()
            .filter(|key| comparable(&left, key, self.lite) != comparable(&right, key, self.lite))
            .collect();
        let mut result =
            json!({"scope":"full","equal":differences.is_empty(),"differences":differences});
        if args["compact"] != true {
            result["left"] = left;
            result["right"] = right;
        }
        Ok(result)
    }
}

pub(super) fn read(
    s: &State,
    p: &Profile,
    client: Caller,
    tool: &str,
    args: &Value,
) -> Result<Value, Problem> {
    let mut reader = Reader {
        state: s,
        client,
        tool,
        lite: p.is_sqlite(),
        first: None,
        started: Instant::now(),
    };
    let result = if tool == "compare_schema" {
        reader.compare(p, args)
    } else {
        reader.context(p, args)
    }?;
    reader.check()?;
    Ok(result)
}

fn dialect(lite: bool, raw: &str) -> Value {
    let maria = !lite && raw.to_ascii_lowercase().contains("mariadb");
    let family = if lite {
        "sqlite"
    } else if maria {
        "mariadb"
    } else {
        "mysql"
    };
    let release = if maria {
        raw.trim_start_matches("5.5.5-")
    } else {
        raw
    };
    let release = release.split(['-', ' ']).next().unwrap_or_default();
    let version = (release.len() <= 40
        && release.split('.').count() >= 2
        && release
            .split('.')
            .all(|n| !n.is_empty() && n.bytes().all(|b| b.is_ascii_digit())))
    .then_some(release);
    json!({"family":family,"version":version})
}

// 只跳过定义头中的对象名，保留字符串、表达式、排序、部分索引条件及表选项。
fn after_name(input: &str) -> Option<&str> {
    let input = input.trim_start();
    let opening = input.as_bytes().first()?;
    let end = match opening {
        b'[' => b']',
        b'`' | b'"' | b'\'' => *opening,
        _ => {
            return input
                .find(|c: char| c.is_whitespace() || c == '(')
                .map(|i| input[i..].trim_start());
        }
    };
    let bytes = input.as_bytes();
    let mut i = 1;
    while i < bytes.len() {
        if bytes[i] == end {
            if end != b']' && bytes.get(i + 1) == Some(&end) {
                i += 2;
                continue;
            }
            return Some(input[i + 1..].trim_start());
        }
        i += 1;
    }
    None
}

fn definition(sql: &str) -> &str {
    for head in ["CREATE TABLE ", "CREATE VIEW ", "CREATE VIRTUAL TABLE "] {
        if let Some(rest) = sql.strip_prefix(head) {
            return after_name(rest).unwrap_or(sql);
        }
    }
    for head in ["CREATE INDEX ", "CREATE UNIQUE INDEX "] {
        if let Some(rest) = sql.strip_prefix(head)
            && let Some(tail) = after_name(rest)
                .and_then(|s| s.strip_prefix("ON "))
                .and_then(after_name)
        {
            return tail;
        }
    }
    sql
}

// MySQL prints the next value after the engine. Ignore that value only in the
// options of the outer table, never inside a default, expression or comment.
fn table_definition(sql: &str, lite: bool) -> String {
    let body = definition(sql);
    if lite || !sql.starts_with("CREATE TABLE ") || !body.contains(" AUTO_INCREMENT=") {
        return body.into();
    }
    let mut depth = 0;
    let mut chars = body.char_indices().peekable();
    while let Some((i, c)) = chars.next() {
        match c {
            '\'' | '"' | '`' => {
                while let Some((_, ch)) = chars.next() {
                    if ch == '\\' && c != '`' {
                        chars.next();
                    } else if ch == c && chars.next_if(|(_, next)| *next == c).is_none() {
                        break;
                    }
                }
            }
            '(' => depth += 1,
            ')' => {
                depth -= 1;
                if depth != 0 {
                    continue;
                }
                let Some(engine) = body[i + 1..].strip_prefix(" ENGINE=") else {
                    break;
                };
                let suffix =
                    engine.trim_start_matches(|c: char| c.is_ascii_alphanumeric() || c == '_');
                let Some(number) = suffix.strip_prefix(" AUTO_INCREMENT=") else {
                    break;
                };
                let tail = number.trim_start_matches(|c: char| c.is_ascii_digit());
                if tail.len() < number.len()
                    && (tail.is_empty() || tail.starts_with([' ', ';', '\n']))
                {
                    return format!("{}{tail}", &body[..body.len() - suffix.len()]);
                }
                break;
            }
            _ => {}
        }
    }
    body.into()
}

fn comparable(table: &Value, key: &str, lite: bool) -> Value {
    if key == "ddl" {
        return Value::String(table_definition(table[key].as_str().unwrap(), lite));
    }
    let mut rows = table[key]["rows"].clone();
    for row in rows.as_array_mut().unwrap() {
        if key == "foreignKeys" {
            row[0] = Value::Null;
            row[1] = Value::Null;
        } else if lite && key == "indexes" {
            if row[2] != "c" {
                row[0] = Value::Null;
            }
            if let Some(sql) = row[10].as_str() {
                row[10] = json!(definition(sql));
            }
        }
    }
    rows
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn auto_increment_counters_are_data_not_structure() {
        let sql = "CREATE TABLE `t` (id int AUTO_INCREMENT, s text DEFAULT ') ENGINE=X AUTO_INCREMENT=1') ENGINE=InnoDB AUTO_INCREMENT=90 COMMENT=' AUTO_INCREMENT=5'";
        let ddl = table_definition(sql, false);
        assert_eq!(ddl, table_definition(&sql.replace("=90", "=91"), false));
        assert_eq!(
            ddl,
            table_definition(&sql.replace(" AUTO_INCREMENT=90", ""), false)
        );
        assert_ne!(ddl, table_definition(&sql.replace("=1'", "=2'"), false));
        assert_ne!(ddl, table_definition(&sql.replace("=5'", "=6'"), false));
    }
    #[test]
    fn only_object_headers_are_removed() {
        assert_eq!(
            definition("CREATE TABLE `a``(xy` (t TEXT DEFAULT 'a')"),
            "(t TEXT DEFAULT 'a')"
        );
        assert_eq!(
            definition("CREATE UNIQUE INDEX [my index] ON \"a(b\" (v) WHERE v>0"),
            "(v) WHERE v>0"
        );
        assert_eq!(definition("CREATE TABLE x(a INT)"), "(a INT)");
        assert_ne!(
            definition("CREATE TABLE x(v INT DEFAULT 0)"),
            definition("CREATE TABLE y(v INT DEFAULT 1)")
        );
    }
    #[test]
    fn dialect_never_returns_server_annotations() {
        assert_eq!(
            dialect(false, "5.5.5-10.6.2-MariaDB-host"),
            json!({"family":"mariadb","version":"10.6.2"})
        );
        assert_eq!(
            dialect(false, "8.4.0-test"),
            json!({"family":"mysql","version":"8.4.0"})
        );
        assert_eq!(
            dialect(true, "3.46.1"),
            json!({"family":"sqlite","version":"3.46.1"})
        );
        assert!(dialect(false, "proxy-secret")["version"].is_null());
    }
}
