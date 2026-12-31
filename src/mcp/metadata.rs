//! SQL for built-in metadata tools. All generated statements pass the MCP
//! policy as well as driver-level read-only enforcement.
use super::tools::{PAGE_DEFAULT, Problem, SAMPLE_DEFAULT};
use crate::db::ident;
use serde_json::{Value, json};

#[derive(Clone, Copy)]
pub(crate) struct Page {
    limit: usize,
    offset: u64,
    pub(super) timing: bool,
    pub(super) result_index: Option<usize>,
    pub(super) window: bool,
    pub(super) wait: bool,
    pub(super) redact: bool,
}
impl Page {
    pub fn new(args: &Value) -> Self {
        Self::with_default(args, PAGE_DEFAULT)
    }

    pub fn with_default(args: &Value, default: u64) -> Self {
        Self {
            limit: args["limit"].as_u64().unwrap_or(default) as usize,
            offset: args["offset"].as_u64().unwrap_or(0),
            timing: args["timing"] == true,
            result_index: args["resultIndex"].as_u64().map(|n| n as usize),
            window: args.get("offset").is_some() || args.get("limit").is_some(),
            wait: false,
            redact: true,
        }
    }

    pub fn range(self) -> (usize, usize) {
        (self.offset as usize, self.limit)
    }

    fn suffix(self) -> String {
        format!(" LIMIT {} OFFSET {}", self.limit + 1, self.offset)
    }

    // Request one extra record so a page boundary never requires a COUNT(*).
    // The row count describes this page, not an estimate of the entire schema.
    pub fn finish(self, result: &mut Value, key: &str) {
        let rows = result[key].as_array_mut().unwrap();
        let more = rows.len() > self.limit;
        rows.truncate(self.limit);
        let count = rows.len();
        self.describe(result, count, more);
    }

    pub fn describe(self, result: &mut Value, count: usize, more: bool) {
        result["count"] = json!(count);
        result["limit"] = json!(self.limit);
        result["offset"] = json!(self.offset);
        result["hasMore"] = json!(more);
        result["truncated"] = json!(more);
        if more {
            result["nextOffset"] = json!(self.offset + count as u64)
        } else {
            result["nextOffset"] = Value::Null
        }
        if let Some(o) = result.as_object_mut() {
            for attr in ["total", "page", "pages"] {
                o.remove(attr);
            }
        }
    }

    /// 只有已缓存的行可以续页。来源截断时即使已到缓存末尾也要提示结果不完整。
    pub(super) fn finish_query(
        self,
        mut result: Value,
        cached: usize,
        clipped: bool,
        task: uuid::Uuid,
    ) -> Result<Value, Problem> {
        let count = result["rows"].as_array().ok_or(Problem::Failed)?.len();
        let more = self.offset as usize + count < cached;
        self.describe(&mut result, count, more);
        result["cachedRows"] = json!(cached);
        result["sourceTruncated"] = json!(clipped);
        if clipped {
            result["truncated"] = json!(true);
        }
        if more {
            result["task"] = json!(task.to_string());
        }
        if self.redact {
            super::mask(&mut result);
        }
        Ok(result)
    }

    pub fn connections(self, mut list: Value, args: &Value) -> Value {
        let keyword = args["keyword"].as_str().unwrap_or("").to_lowercase();
        let rows: Vec<_> = list
            .as_array_mut()
            .unwrap()
            .drain(..)
            .filter(|r| {
                keyword.is_empty()
                    || ["name", "database"].iter().any(|k| {
                        r[k].as_str()
                            .is_some_and(|s| s.to_lowercase().contains(&keyword))
                    })
            })
            .skip(self.offset as usize)
            .take(self.limit + 1)
            .collect();
        let mut data = json!({"connections":rows});
        self.finish(&mut data, "connections");
        data
    }
}

pub(super) fn literal(s: &str) -> String {
    format!("'{}'", s.replace('\'', "''"))
}

fn escape_like(word: &str) -> String {
    word.replace('!', "!!")
        .replace('%', "!%")
        .replace('_', "!_")
}

pub(crate) enum Names<'a> {
    Databases,
    Tables,
    Columns(&'a str),
}

impl Names<'_> {
    /// Completion uses a separate desktop reader. Its default database can
    /// differ from the shell's current database, so always scope objects explicitly.
    pub(crate) fn sql(self, lite: bool, database: &str, prefix: &str) -> Option<String> {
        if !prefix.is_empty() && !super::valid_name(prefix) {
            return None;
        }
        let db = literal(database);
        let (name, source) = match self {
            Self::Databases if lite => return Some("SELECT 'main'".into()),
            Self::Databases => (
                "SCHEMA_NAME",
                "information_schema.SCHEMATA WHERE 1=1".into(),
            ),
            Self::Tables if lite => (
                "name",
                "sqlite_schema WHERE type IN ('table','view')".into(),
            ),
            Self::Tables if super::valid_name(database) => (
                "TABLE_NAME",
                format!("information_schema.TABLES WHERE TABLE_SCHEMA={db}"),
            ),
            Self::Columns(table) if super::valid_name(table) => {
                let t = literal(table);
                if lite {
                    ("name", format!("pragma_table_info({t}) WHERE 1=1"))
                } else if super::valid_name(database) {
                    (
                        "COLUMN_NAME",
                        format!(
                            "information_schema.COLUMNS WHERE TABLE_SCHEMA={db} AND TABLE_NAME={t}"
                        ),
                    )
                } else {
                    return None;
                }
            }
            _ => return None,
        };
        let pattern = literal(&format!("{}%", escape_like(prefix)));
        Some(format!(
            "SELECT {name} FROM {source} AND {name} LIKE {pattern} ESCAPE '!' ORDER BY {name} LIMIT {PAGE_DEFAULT}"
        ))
    }
}

/// Rank before LIMIT. The default search treats spaces literally and keeps the
/// original ordering so an older client can continue paging with its offset.
fn search(args: &Value, lite: bool, columns: bool) -> String {
    let ranked = args["match"] == "all";
    let (base, name, comment, table, order) = match (lite, columns) {
        (true, false) => (
            "SELECT name,type FROM sqlite_schema WHERE type IN ('table','view')",
            "name",
            None,
            None,
            "name",
        ),
        (true, true) => (
            "SELECT s.name AS table_name,c.name AS column_name,c.type AS data_type FROM sqlite_schema AS s JOIN pragma_table_info(s.name) AS c WHERE s.type IN ('table','view')",
            "c.name",
            None,
            Some("s.name"),
            "s.name,c.cid",
        ),
        (false, false) => (
            "SELECT TABLE_NAME,TABLE_TYPE,TABLE_COMMENT FROM information_schema.TABLES WHERE TABLE_SCHEMA=DATABASE()",
            "TABLE_NAME",
            Some("TABLE_COMMENT"),
            None,
            "TABLE_NAME",
        ),
        (false, true) => (
            "SELECT TABLE_NAME,COLUMN_NAME,COLUMN_TYPE,COLUMN_COMMENT FROM information_schema.COLUMNS WHERE TABLE_SCHEMA=DATABASE()",
            "COLUMN_NAME",
            Some("COLUMN_COMMENT"),
            Some("TABLE_NAME"),
            "TABLE_NAME,ORDINAL_POSITION",
        ),
    };
    let keyword = args["keyword"].as_str().unwrap();
    let words = if ranked {
        keyword
            .split_whitespace()
            .collect::<std::collections::BTreeSet<_>>()
    } else {
        [keyword].into()
    };
    let mut sql = base.to_owned();
    let mut scores = Vec::new();
    for word in words {
        let escaped = escape_like(word);
        let contains = format!("LIKE {} ESCAPE '!'", literal(&format!("%{escaped}%")));
        sql.push_str(&format!(" AND ({name} {contains}"));
        if let Some(field) = comment {
            sql.push_str(&format!(" OR {field} {contains}"));
        }
        if ranked {
            if let Some(field) = table {
                sql.push_str(&format!(" OR {field} {contains}"));
            }
            scores.push(format!(
                "CASE WHEN {name} LIKE {} ESCAPE '!' THEN 4 WHEN {name} LIKE {} ESCAPE '!' THEN 2 WHEN {name} {contains} THEN 1 ELSE 0 END",
                literal(&escaped), literal(&format!("{escaped}%"))
            ));
        }
        sql.push(')');
    }
    sql.push_str(" ORDER BY ");
    if ranked {
        sql.push_str(&scores.join(" + "));
        sql.push_str(" DESC,");
    }
    sql.push_str(order);
    if ranked && !lite {
        // A case-insensitive metadata collation can tie distinct table names.
        sql.push_str(",CAST(TABLE_NAME AS BINARY)");
    }
    sql
}

pub(super) fn columns(lite: bool, table: &str) -> String {
    let t = literal(table);
    if lite {
        format!("SELECT * FROM pragma_table_info({t}) ORDER BY cid")
    } else {
        format!(
            "SELECT COLUMN_NAME AS `Field`,COLUMN_TYPE AS `Type`,IS_NULLABLE AS `Null`,COLUMN_KEY AS `Key`,COLUMN_DEFAULT AS `Default`,EXTRA AS `Extra`,COLLATION_NAME,COLUMN_COMMENT FROM information_schema.COLUMNS WHERE TABLE_SCHEMA=DATABASE() AND TABLE_NAME={t} ORDER BY ORDINAL_POSITION"
        )
    }
}

/// 返回的每行是复合外键的一对列。约束在来源库和来源表内分组，序号统一从 1 起。
pub(super) fn relationships(lite: bool, table: &str, direction: &str) -> String {
    let table = literal(table);
    let (source, target) = if lite {
        (
            format!("s.name={table} COLLATE NOCASE"),
            format!("f.`table`={table} COLLATE NOCASE"),
        )
    } else {
        (
            format!("k.TABLE_SCHEMA=DATABASE() AND k.TABLE_NAME={table}"),
            format!("k.REFERENCED_TABLE_SCHEMA=DATABASE() AND k.REFERENCED_TABLE_NAME={table}"),
        )
    };
    let filter = match direction {
        "outgoing" => source,
        "incoming" => target,
        _ => format!("({source}) OR ({target})"),
    };
    if lite {
        format!(
            "SELECT 'main' AS source_schema,s.name AS source_table,f.id AS constraint_id,f.seq+1 AS ordinal_position,\
            f.`from` AS source_column,'main' AS target_schema,f.`table` AS target_table,COALESCE(f.`to`,pk.name) AS target_column,\
            f.on_update AS update_rule,f.on_delete AS delete_rule \
            FROM sqlite_schema AS s JOIN pragma_foreign_key_list(s.name) AS f \
            LEFT JOIN pragma_table_info(f.`table`) AS pk ON f.`to` IS NULL AND pk.pk=f.seq+1 \
            WHERE s.type='table' AND ({filter}) ORDER BY s.name,f.id,f.seq"
        )
    } else {
        format!(
            "SELECT k.TABLE_SCHEMA AS source_schema,k.TABLE_NAME AS source_table,k.CONSTRAINT_NAME AS constraint_id,\
            k.ORDINAL_POSITION AS ordinal_position,k.COLUMN_NAME AS source_column,k.REFERENCED_TABLE_SCHEMA AS target_schema,\
            k.REFERENCED_TABLE_NAME AS target_table,k.REFERENCED_COLUMN_NAME AS target_column,\
            r.UPDATE_RULE AS update_rule,r.DELETE_RULE AS delete_rule \
            FROM information_schema.KEY_COLUMN_USAGE AS k LEFT JOIN information_schema.REFERENTIAL_CONSTRAINTS AS r \
            ON r.CONSTRAINT_SCHEMA=k.CONSTRAINT_SCHEMA AND r.TABLE_NAME=k.TABLE_NAME AND r.CONSTRAINT_NAME=k.CONSTRAINT_NAME \
            WHERE k.REFERENCED_TABLE_NAME IS NOT NULL AND ({filter}) ORDER BY k.TABLE_SCHEMA,k.TABLE_NAME,k.CONSTRAINT_NAME,k.ORDINAL_POSITION"
        )
    }
}

pub(super) fn indexes(table: &str) -> String {
    let t = literal(table);
    format!(
        "SELECT INDEX_NAME,NON_UNIQUE,SEQ_IN_INDEX,COLUMN_NAME,SUB_PART,COLLATION,INDEX_TYPE FROM information_schema.STATISTICS WHERE TABLE_SCHEMA=DATABASE() AND TABLE_NAME={t} ORDER BY INDEX_NAME,SEQ_IN_INDEX"
    )
}

pub(super) fn explain_prefix(lite: bool) -> &'static str {
    if lite {
        "EXPLAIN QUERY PLAN "
    } else {
        "EXPLAIN "
    }
}

pub(super) fn query(
    name: &str,
    a: &Value,
    lite: bool,
    database: &str,
) -> Result<(String, Option<Page>), Problem> {
    let name = if name == "get_table_ddl" {
        "show_create_table"
    } else {
        name
    };
    let table = a["table"].as_str().unwrap_or("");
    let t = literal(table);
    let mut sql = match name {
        "list_databases" if lite => "SELECT 'main' AS db".to_owned(),
        "list_databases" => {
            "SELECT SCHEMA_NAME AS db FROM information_schema.SCHEMATA ORDER BY SCHEMA_NAME"
                .to_owned()
        }
        "list_tables" if lite => "SELECT name,type FROM sqlite_schema WHERE type IN ('table','view') ORDER BY name".into(),
        "list_tables" => "SELECT TABLE_NAME,TABLE_TYPE FROM information_schema.TABLES WHERE TABLE_SCHEMA=DATABASE() ORDER BY TABLE_NAME".into(),
        "list_views" if lite => "SELECT name FROM sqlite_schema WHERE type='view' ORDER BY name".into(),
        "list_views" => "SELECT TABLE_NAME FROM information_schema.VIEWS WHERE TABLE_SCHEMA=DATABASE() ORDER BY TABLE_NAME".into(),
        "list_triggers" if lite => "SELECT name,tbl_name FROM sqlite_schema WHERE type='trigger' ORDER BY name".into(),
        "list_triggers" => "SELECT TRIGGER_NAME,EVENT_OBJECT_TABLE,ACTION_TIMING,EVENT_MANIPULATION FROM information_schema.TRIGGERS WHERE TRIGGER_SCHEMA=DATABASE() ORDER BY TRIGGER_NAME".into(),
        "list_functions" | "list_procedures" | "table_sizes" if lite => return Err(Problem::Unsupported),
        "list_functions" | "list_procedures" => {
            let kind = if name == "list_functions" { "FUNCTION" } else { "PROCEDURE" };
            format!("SELECT ROUTINE_NAME,DATA_TYPE FROM information_schema.ROUTINES WHERE ROUTINE_SCHEMA=DATABASE() AND ROUTINE_TYPE='{kind}' ORDER BY ROUTINE_NAME")
        }
        "table_sizes" => "SELECT TABLE_NAME,TABLE_ROWS AS estimated_rows,DATA_LENGTH AS data_bytes,INDEX_LENGTH AS index_bytes,DATA_LENGTH+INDEX_LENGTH AS total_bytes FROM information_schema.TABLES WHERE TABLE_SCHEMA=DATABASE() AND TABLE_TYPE='BASE TABLE' ORDER BY TABLE_NAME".into(),
        "server_info" if lite => return Ok(("SELECT sqlite_version() AS version".into(),None)),
        "count_rows" => return Ok((format!("SELECT COUNT(*) AS row_count FROM {}",ident(table)),None)),
        "get_routine_definition" => {
            let object = a["name"].as_str().ok_or(Problem::Arguments)?;
            let kind = a["type"].as_str().ok_or(Problem::Arguments)?;
            let sql = if lite {
                if !matches!(kind,"view"|"trigger") {return Err(Problem::Unsupported);}
                format!("SELECT sql FROM sqlite_schema WHERE name={} COLLATE NOCASE AND type='{kind}'", literal(object))
            } else {
                if !super::valid_name(database) {return Err(Problem::DatabaseRequired);}
                format!("SHOW CREATE {} {}.{}",kind.to_ascii_uppercase(),ident(database),ident(object))
            };
            return Ok((sql,None));
        }
        "search_schema" | "search_columns" => search(a, lite, name == "search_columns"),
        "describe_table" => columns(lite, table),
        "list_indexes" if lite => format!("SELECT * FROM pragma_index_list({t}) ORDER BY seq"),
        "list_indexes" => indexes(table),
        "list_foreign_keys" if a["direction"].is_string() => {
            relationships(lite, table, a["direction"].as_str().unwrap())
        }
        "list_foreign_keys" if lite => {
            format!("SELECT * FROM pragma_foreign_key_list({t}) ORDER BY id,seq")
        }
        "list_foreign_keys" => format!(
            "SELECT CONSTRAINT_NAME,ORDINAL_POSITION,COLUMN_NAME,REFERENCED_TABLE_SCHEMA,REFERENCED_TABLE_NAME,REFERENCED_COLUMN_NAME FROM information_schema.KEY_COLUMN_USAGE WHERE TABLE_SCHEMA=DATABASE() AND TABLE_NAME={t} AND REFERENCED_TABLE_NAME IS NOT NULL ORDER BY CONSTRAINT_NAME,ORDINAL_POSITION"
        ),
        "show_create_table" if lite => {
            return Ok((
                format!(
                    "SELECT sql FROM sqlite_schema WHERE name={t} COLLATE NOCASE AND type IN ('table','view')"
                ),
                None,
            ));
        }
        "show_create_table" => return Ok((format!("SHOW CREATE TABLE {}", ident(table)), None)),
        "sample_table" => {
            let columns = a["columns"]
                .as_array()
                .map(|cols| {
                    cols.iter()
                        .map(|c| ident(c.as_str().unwrap()))
                        .collect::<Vec<_>>()
                        .join(",")
                })
                .unwrap_or_else(|| "*".to_owned());
            let n = a["limit"].as_u64().unwrap_or(SAMPLE_DEFAULT);
            let mut sql = format!("SELECT {columns} FROM {} LIMIT {n}", ident(table));
            if let Some(offset) = a["offset"].as_u64() {
                sql.push_str(&format!(" OFFSET {offset}"));
            }
            return Ok((sql,None));
        }
        "explain_query" => {
            return Ok((
                format!("{}{}", explain_prefix(lite), a["sql"].as_str().unwrap()),
                None,
            ));
        }
        _ => return Err(Problem::Arguments),
    };
    let page = Page::new(a);
    sql.push_str(&page.suffix());
    Ok((sql, Some(page)))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn ranked_search_keeps_terms_literal_and_paginates_after_sorting() {
        let args = json!({"keyword":"%'_! -- 余额 中文 余额","match":"all","limit":3,"offset":9});
        for lite in [true, false] {
            for name in ["search_schema", "search_columns"] {
                let sql = query(name, &args, lite, "fixture").unwrap().0;
                super::super::dispatch::check_read(
                    crate::service::Caller::Stdio(uuid::Uuid::nil()),
                    lite,
                    "fixture",
                    name,
                    &sql,
                )
                .unwrap();
                assert!(sql.contains("!%''!_!!"));
                assert_eq!(sql.matches("CASE WHEN").count(), 4);
                assert!(sql.ends_with(" LIMIT 4 OFFSET 9"));
                assert_eq!(sql.contains("_COMMENT LIKE"), !lite);
                assert_eq!(sql.contains("CAST(TABLE_NAME AS BINARY)"), !lite);
            }
        }
    }

    #[test]
    fn generated_sql_passes_the_restricted_policy_for_both_engines() {
        for lite in [false, true] {
            let args = json!({"keyword":"!'%_测试","table":"odd'`;-- name","columns":["time","group","`"],"sql":"SELECT 1","limit":20,"offset":30});
            for name in [
                "list_databases",
                "list_tables",
                "list_views",
                "list_triggers",
                "get_table_ddl",
                "count_rows",
                "search_schema",
                "search_columns",
                "describe_table",
                "list_indexes",
                "list_foreign_keys",
                "show_create_table",
                "sample_table",
                "explain_query",
            ] {
                let (sql, page) = query(name, &args, lite, "fixture").unwrap();
                let checked = super::super::dispatch::check_read(
                    crate::service::Caller::Stdio(uuid::Uuid::nil()),
                    lite,
                    "fixture",
                    name,
                    &sql,
                )
                .unwrap_or_else(|e| panic!("{name}: {e:?}"));
                assert_eq!(checked.for_engine(lite).unwrap(), sql, "{name}");
                assert_eq!(sql.ends_with(" LIMIT 21 OFFSET 30"), page.is_some());
                if name == "sample_table" {
                    assert_eq!(
                        sql,
                        "SELECT `time`,`group`,```` FROM `odd'``;-- name` LIMIT 20 OFFSET 30"
                    )
                }
                if !lite
                    && matches!(
                        name,
                        "search_schema"
                            | "list_tables"
                            | "search_columns"
                            | "describe_table"
                            | "list_foreign_keys"
                            | "list_indexes"
                    )
                {
                    assert!(sql.contains("TABLE_SCHEMA=DATABASE()"));
                }
            }
        }
    }
}
