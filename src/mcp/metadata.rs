//! SQL for built-in metadata tools. All generated statements pass the MCP
//! policy as well as driver-level read-only enforcement.
use super::tools::{PAGE_DEFAULT, Problem, SAMPLE_DEFAULT};
use serde_json::{Value, json};

#[derive(Clone, Copy)]
pub(super) struct Page {
    limit: usize,
    offset: u64,
}
impl Page {
    pub fn new(args: &Value) -> Self {
        Self {
            limit: args["limit"].as_u64().unwrap_or(PAGE_DEFAULT) as usize,
            offset: args["offset"].as_u64().unwrap_or(0),
        }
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

fn literal(s: &str) -> String {
    format!("'{}'", s.replace('\'', "''"))
}
fn ident(s: &str) -> String {
    format!("`{}`", s.replace('`', "``"))
}
fn contains(keyword: &str) -> String {
    let term = keyword
        .replace('!', "!!")
        .replace('%', "!%")
        .replace('_', "!_");
    format!("LIKE {} ESCAPE '!'", literal(&format!("%{term}%")))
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

pub(super) fn query(name: &str, a: &Value, lite: bool) -> Result<(String, Option<Page>), Problem> {
    let table = a["table"].as_str().unwrap_or("");
    let t = literal(table);
    let keyword = a["keyword"].as_str().unwrap_or("");
    let mut sql = match name {
        "list_databases" if lite => "SELECT 'main' AS db".to_owned(),
        "list_databases" => {
            "SELECT SCHEMA_NAME AS db FROM information_schema.SCHEMATA ORDER BY SCHEMA_NAME"
                .to_owned()
        }
        "list_tables" | "search_schema" => {
            let (base, column) = if lite {
                (
                    "SELECT name,type FROM sqlite_schema WHERE type IN ('table','view')",
                    "name",
                )
            } else {
                (
                    "SELECT TABLE_NAME,TABLE_TYPE FROM information_schema.TABLES WHERE TABLE_SCHEMA=DATABASE()",
                    "TABLE_NAME",
                )
            };
            let filter = if name == "search_schema" {
                format!(" AND {column} {}", contains(keyword))
            } else {
                String::new()
            };
            format!("{base}{filter} ORDER BY {column}")
        }
        "search_columns" if lite => format!(
            "SELECT s.name AS table_name,c.name AS column_name,c.type AS data_type FROM sqlite_schema AS s JOIN pragma_table_info(s.name) AS c WHERE s.type IN ('table','view') AND c.name {} ORDER BY s.name,c.cid",
            contains(keyword)
        ),
        "search_columns" => format!(
            "SELECT TABLE_NAME,COLUMN_NAME,COLUMN_TYPE,COLUMN_COMMENT FROM information_schema.COLUMNS WHERE TABLE_SCHEMA=DATABASE() AND COLUMN_NAME {} ORDER BY TABLE_NAME,ORDINAL_POSITION",
            contains(keyword)
        ),
        "describe_table" => columns(lite, table),
        "list_indexes" if lite => format!("SELECT * FROM pragma_index_list({t}) ORDER BY seq"),
        "list_indexes" => format!(
            "SELECT INDEX_NAME,NON_UNIQUE,SEQ_IN_INDEX,COLUMN_NAME,SUB_PART,COLLATION,INDEX_TYPE FROM information_schema.STATISTICS WHERE TABLE_SCHEMA=DATABASE() AND TABLE_NAME={t} ORDER BY INDEX_NAME,SEQ_IN_INDEX"
        ),
        "list_foreign_keys" if lite => {
            format!("SELECT * FROM pragma_foreign_key_list({t}) ORDER BY id,seq")
        }
        "list_foreign_keys" => format!(
            "SELECT CONSTRAINT_NAME,ORDINAL_POSITION,COLUMN_NAME,REFERENCED_TABLE_SCHEMA,REFERENCED_TABLE_NAME,REFERENCED_COLUMN_NAME FROM information_schema.KEY_COLUMN_USAGE WHERE TABLE_SCHEMA=DATABASE() AND TABLE_NAME={t} AND REFERENCED_TABLE_NAME IS NOT NULL ORDER BY CONSTRAINT_NAME,ORDINAL_POSITION"
        ),
        "show_create_table" if lite => {
            return Ok((
                format!(
                    "SELECT sql FROM sqlite_schema WHERE name={t} AND type IN ('table','view')"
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
            return Ok((
                format!("SELECT {columns} FROM {} LIMIT {n}", ident(table)),
                None,
            ));
        }
        "start_query" | "run_query" => return Ok((a["sql"].as_str().unwrap().to_owned(), None)),
        "explain_query" => {
            return Ok((
                format!(
                    "{} {}",
                    if lite {
                        "EXPLAIN QUERY PLAN"
                    } else {
                        "EXPLAIN"
                    },
                    a["sql"].as_str().unwrap()
                ),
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
    fn generated_sql_passes_the_restricted_policy_for_both_engines() {
        for lite in [false, true] {
            let args = json!({"keyword":"!'%_测试","table":"odd'`;-- name","columns":["time","group","`"],"sql":"SELECT 1","limit":20,"offset":30});
            for name in [
                "list_databases",
                "list_tables",
                "search_schema",
                "search_columns",
                "describe_table",
                "list_indexes",
                "list_foreign_keys",
                "show_create_table",
                "sample_table",
                "explain_query",
            ] {
                let (sql, page) = query(name, &args, lite).unwrap();
                crate::policy::read(&sql).unwrap_or_else(|e| panic!("{name}: {e}"));
                assert_eq!(crate::policy::split(&sql, true).unwrap().len(), 1);
                assert_eq!(sql.ends_with(" LIMIT 21 OFFSET 30"), page.is_some());
                if name == "sample_table" {
                    assert_eq!(
                        sql,
                        "SELECT `time`,`group`,```` FROM `odd'``;-- name` LIMIT 20"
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
