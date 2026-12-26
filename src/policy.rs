use anyhow::{Result, bail, ensure};

const SQL_LIMIT: usize = 8 << 20;

pub(crate) fn check_sql_size(sql: &str) -> Result<()> {
    ensure!(
        sql.len() <= SQL_LIMIT && !sql.trim().is_empty(),
        "SQL 为空或超过 8 MiB"
    );
    Ok(())
}

/// Return the original statement for execution. Only the read policy uses
/// this scanner. Writable scripts pass through to their database driver.
fn read_statement(input: &str) -> Result<&str> {
    // Treat EOF as the last separator, including for statements without a semicolon.
    let mut chars = input.char_indices().chain([(input.len(), ';')]).peekable();
    let mut start = 0;
    let mut statement = "";
    let mut count = 0;
    let mut supported = true;
    while let Some((i, c)) = chars.next() {
        match c {
            '\'' | '"' | '`' => loop {
                let (_, ch) = chars
                    .next()
                    .ok_or_else(|| anyhow::anyhow!("未闭合的引号"))?;
                ensure!(ch != '\\', "只读模式不允许反斜杠转义");
                if ch == c && chars.next_if(|&(_, next)| next == c).is_none() {
                    break;
                }
            },
            '#' => bail!("只读模式不接收注释"),
            '/' if input[i..].starts_with("/*") => bail!("只读模式不接收注释"),
            '-' if input[i..].starts_with("--")
                && input
                    .as_bytes()
                    .get(i + 2)
                    .is_none_or(u8::is_ascii_whitespace) =>
            {
                bail!("只读模式不接收注释");
            }
            ';' => {
                let part = &input[start..i];
                if !part.trim_ascii().is_empty() {
                    count += 1;
                    statement = part;
                }
                start = i + 1;
            }
            _ => {
                supported &= c.is_ascii_alphanumeric()
                    || c.is_whitespace()
                    || "_.,()*/+-%><=!?|&".contains(c)
            }
        }
    }
    ensure!((1..=128).contains(&count), "需要 1 至 128 条语句");
    ensure!(count == 1, "只读请求只接受一条语句");
    ensure!(supported, "只读语句含不支持的符号");
    Ok(statement.trim())
}

/// Borrow words and punctuation from a single uppercase copy. Quotes have
/// already been checked and their contents are never treated as SQL keywords.
fn read_tokens(upper: &str) -> impl Iterator<Item = &str> {
    let mut chars = upper.char_indices().peekable();
    std::iter::from_fn(move || {
        loop {
            let (start, c) = chars.next()?;
            if c.is_whitespace() {
                continue;
            }
            if matches!(c, '\'' | '"' | '`') {
                while let Some((_, ch)) = chars.next() {
                    if ch == c && chars.next_if(|&(_, next)| next == c).is_none() {
                        break;
                    }
                }
                return Some(if c == '`' { "QUOTED ID" } else { "QUOTED" });
            }
            if c.is_ascii_alphanumeric() || c == '_' {
                while chars
                    .next_if(|&(_, ch)| ch.is_ascii_alphanumeric() || ch == '_')
                    .is_some()
                {}
            }
            let end = chars.peek().map_or(upper.len(), |&(i, _)| i);
            return Some(&upper[start..end]);
        }
    })
}

/// Supplements database grants. Use a dedicated SELECT-only account.
/// Only unqualified, explicitly recognized functions are accepted.
pub fn read(sql: &str) -> Result<&str> {
    checked_read(sql, false, false)
}

/// 只接受不带参数、注释或附加语句的内置诊断。调用方仍须验证租约和目标库。
pub(crate) fn session_diagnostic(sql: &str) -> Option<&'static str> {
    if sql.len() > SQL_LIMIT {
        return None;
    }
    let sql = sql.trim_ascii();
    let mut words = sql
        .strip_suffix(';')
        .unwrap_or(sql)
        .split_ascii_whitespace();
    let (first, second) = (words.next()?, words.next()?);
    if words.next().is_some() {
        return None;
    }
    if first.eq_ignore_ascii_case("SELECT") {
        if second.eq_ignore_ascii_case("ROW_COUNT()") {
            return Some("SELECT ROW_COUNT()");
        }
        if second.eq_ignore_ascii_case("FOUND_ROWS()") {
            return Some("SELECT FOUND_ROWS()");
        }
    } else if first.eq_ignore_ascii_case("SHOW") && second.eq_ignore_ascii_case("WARNINGS") {
        return Some("SHOW WARNINGS");
    }
    None
}

/// Match the complete SQL emitted by ServerReport. Only an isolated desktop
/// read can obtain a report connection. No parameters, suffix or alternate
/// account can be supplied, including in a SHOW GRANTS request.
pub(crate) fn desktop_report(sql: &str, sqlite: bool) -> bool {
    if sqlite {
        matches!(
            sql,
            "SELECT sqlite_version() AS version"
                | "PRAGMA database_list"
                | "PRAGMA compile_options"
        )
    } else {
        matches!(
            sql,
            "SELECT VERSION() AS version, CURRENT_USER() AS account"
                | "SHOW FULL PROCESSLIST"
                | "SHOW GLOBAL VARIABLES"
                | "SHOW GLOBAL STATUS"
                | "SHOW GRANTS"
                | "SHOW ENGINES"
                | "SHOW CHARACTER SET"
                | "SHOW COLLATION"
        )
    }
}

/// Desktop metadata extensions are engine-specific. SQLite can inspect
/// generated columns and index terms. MySQL can inspect a fully qualified stored object or
/// the process list, variables and status visible to the connected account.
/// MCP always runs the narrower read() check before a query reaches Link.
pub fn desktop_read(sql: &str, sqlite: bool) -> Result<&str> {
    checked_read(sql, sqlite, !sqlite)
}

fn checked_read(sql: &str, sqlite: bool, desktop_mysql: bool) -> Result<&str> {
    let s = read_statement(sql)?;
    let upper = s.to_ascii_uppercase();
    let mut rest = read_tokens(&upper);
    // The longest exact SHOW form has six tokens. Keep one more to detect a suffix.
    let tokens: Vec<_> = rest.by_ref().take(7).collect();
    let first = tokens.first().copied().unwrap_or("");
    match tokens.as_slice() {
        ["SHOW", "PROCESSLIST" | "STATUS" | "VARIABLES"] | ["SHOW", "FULL", "PROCESSLIST"]
            if desktop_mysql =>
        {
            return Ok(s);
        }
        [
            "SHOW",
            "CREATE",
            "PROCEDURE" | "FUNCTION" | "TRIGGER" | "EVENT",
            name @ ..,
        ] if desktop_mysql => {
            // A bare word cannot match QUOTED ID, which contains a space.
            ensure!(name == ["QUOTED ID", ".", "QUOTED ID"], "只允许查看元数据");
            return Ok(s);
        }
        ["SHOW", "CREATE", "TABLE" | "VIEW", ..] => {}
        ["SHOW", "CREATE", ..] => bail!("只允许查看表或视图定义"),
        [
            "SHOW",
            "DATABASES" | "TABLES" | "FULL" | "COLUMNS" | "INDEX" | "INDEXES" | "KEYS" | "FIELDS",
            ..,
        ] => {}
        ["SHOW", ..] => bail!("只允许查看元数据"),
        ["EXPLAIN", "QUERY", "PLAN", "SELECT" | "WITH", ..]
        | ["EXPLAIN", "SELECT" | "WITH", ..] => {}
        [
            "EXPLAIN" | "DESC" | "DESCRIBE",
            "EXTENDED",
            "SELECT" | "WITH",
            ..,
        ] if desktop_mysql => {}
        ["EXPLAIN", ..] | ["DESC" | "DESCRIBE", "EXTENDED", "SELECT" | "WITH", ..] => {
            bail!("只允许 EXPLAIN SELECT")
        }
        ["SELECT" | "DESCRIBE" | "DESC" | "WITH", ..] => {}
        _ => bail!("只读模式仅允许 SELECT、SHOW、DESCRIBE、EXPLAIN"),
    }
    let mut previous = ["", ""];
    for (i, t) in tokens.into_iter().chain(rest).enumerate() {
        match t {
            "INSERT" | "UPDATE" | "DELETE" | "REPLACE" | "CREATE" | "DROP" | "ALTER"
            | "TRUNCATE" | "HANDLER" | "CALL" | "DO" | "PREPARE" | "EXECUTE" | "DEALLOCATE"
            | "ATTACH" | "DETACH" | "PRAGMA" | "GRANT" | "REVOKE" | "INTO" | "OUTFILE"
            | "DUMPFILE" | "FOR" | "LOCK" | "PROCEDURE" | "UNLOCK" | "LOAD" | "ANALYZE" | "SET"
            | "SLEEP" | "BENCHMARK" | "NEXTVAL" | "NEXT" | "SETVAL" | "PASSWORD" | "GLOBAL"
            | "PROCESSLIST" | "LOGS" | "EVENTS" | "VARIABLES" | "GRANTS" | "MASTER" | "REPLICA"
            | "SLAVE" | "PLUGIN"
                if !(first == "SHOW" && i == 1 && t == "CREATE") =>
            {
                bail!("只读模式禁止此操作")
            }
            "(" if i > 0 => {
                let [qualifier, f] = previous;
                ensure!(qualifier != ".", "禁止调用限定名称函数");
                if f.chars()
                    .next()
                    .is_some_and(|c| c.is_alphanumeric() || c == '_')
                {
                    ensure!(
                        matches!(
                            f,
                            "IN" | "WHERE"
                                | "AND"
                                | "OR"
                                | "NOT"
                                | "SELECT"
                                | "AS"
                                | "EXISTS"
                                | "ON"
                                | "OVER"
                                | "BY"
                                | "HAVING"
                                | "VALUES"
                                | "DISTINCT"
                                | "COUNT"
                                | "MIN"
                                | "MAX"
                                | "AVG"
                                | "SUM"
                                | "IFNULL"
                                | "NULLIF"
                                | "COALESCE"
                                | "CONCAT"
                                | "SUBSTR"
                                | "SUBSTRING"
                                | "UPPER"
                                | "LOWER"
                                | "LENGTH"
                                | "CHAR_LENGTH"
                                | "ROUND"
                                | "ABS"
                                | "DATE"
                                | "DATE_FORMAT"
                                | "NOW"
                                | "CURRENT_TIMESTAMP"
                                | "VERSION"
                                | "SQLITE_VERSION"
                                | "DATABASE"
                                | "HEX"
                                | "CAST"
                                | "JSON_EXTRACT"
                                | "JSON_UNQUOTE"
                                | "ROW_NUMBER"
                                | "PRAGMA_TABLE_INFO"
                                | "PRAGMA_INDEX_LIST"
                                | "PRAGMA_FOREIGN_KEY_LIST"
                                | "PRAGMA_INDEX_INFO"
                        ) || (sqlite && matches!(f, "PRAGMA_TABLE_XINFO" | "PRAGMA_INDEX_XINFO")),
                        "此函数不在只读允许列表中"
                    );
                }
            }
            _ => (),
        }
        previous = [previous[1], t];
    }
    Ok(s)
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn diagnostics_are_complete_fixed_requests_not_a_read_policy_exception() {
        assert_eq!(
            session_diagnostic(" select\nRow_Count() ; "),
            Some("SELECT ROW_COUNT()")
        );
        assert_eq!(
            session_diagnostic("SELECT FOUND_ROWS()"),
            Some("SELECT FOUND_ROWS()")
        );
        assert_eq!(session_diagnostic("show warnings;"), Some("SHOW WARNINGS"));
        for sql in [
            "SHOW WARNINGS LIMIT 1",
            "SELECT ROW_COUNT(); SELECT 1",
            "SHOW WARNINGS;;",
            "SHOW /*x*/ WARNINGS",
            "SELECT ROW_COUNT() AS n",
            "SELECT db.FOUND_ROWS()",
            "SELECT OTHER()",
        ] {
            assert_eq!(session_diagnostic(sql), None);
        }
        for sql in ["SHOW WARNINGS", "SELECT ROW_COUNT()", "SELECT FOUND_ROWS()"] {
            assert!(read(sql).is_err());
            assert!(desktop_read(sql, false).is_err());
        }
    }

    #[test]
    fn only_explain_one_read() {
        assert!(desktop_read("EXPLAIN EXTENDED SELECT 1", false).is_ok());
        assert!(desktop_read("EXPLAIN EXTENDED SELECT 1", true).is_err());
        assert!(read("EXPLAIN EXTENDED SELECT 1").is_err());
        assert!(read("DESC EXTENDED SELECT 1").is_err());
        assert!(read("DESCRIBE EXTENDED WITH q AS (SELECT 1) SELECT * FROM q").is_err());
        assert!(read("DESCRIBE extended").is_ok());
        assert!(desktop_read("DESC EXTENDED SELECT 1", false).is_ok());
        assert!(read("EXPLAIN QUERY PLAN SELECT 1").is_ok());
        for sql in [
            "EXPLAIN SELECT 1; DELETE FROM t",
            "EXPLAIN EXTENDED ANALYZE SELECT 1",
            "EXPLAIN EXTENDED UPDATE t SET x=1",
            "EXPLAIN QUERY x",
            "EXPLAIN QUERY PLAN DELETE FROM t",
        ] {
            assert!(desktop_read(sql, false).is_err());
            assert!(desktop_read(sql, true).is_err());
            assert!(read(sql).is_err());
        }
    }

    #[test]
    fn reports_match_only_the_complete_engine_specific_statement() {
        for (sqlite, sql) in [
            (true, "SELECT sqlite_version() AS version"),
            (true, "PRAGMA database_list"),
            (true, "PRAGMA compile_options"),
            (
                false,
                "SELECT VERSION() AS version, CURRENT_USER() AS account",
            ),
            (false, "SHOW FULL PROCESSLIST"),
            (false, "SHOW GLOBAL VARIABLES"),
            (false, "SHOW GLOBAL STATUS"),
            (false, "SHOW GRANTS"),
            (false, "SHOW ENGINES"),
            (false, "SHOW CHARACTER SET"),
            (false, "SHOW COLLATION"),
        ] {
            assert!(desktop_report(sql, sqlite), "{sql}");
            assert!(!desktop_report(sql, !sqlite), "{sql}");
            // Preserve both pre-existing scopes. A normal SQLite version
            // SELECT was already permitted in the standard read policy.
            let version = sql == "SELECT sqlite_version() AS version";
            assert_eq!(read(sql).is_ok(), version, "{sql}");
            assert_eq!(
                desktop_read(sql, sqlite).is_ok(),
                version || sql == "SHOW FULL PROCESSLIST",
                "{sql}"
            );
            for suffix in [
                "; DELETE FROM t",
                "; SELECT 1",
                " /* note */",
                " -- comment",
                "\0",
            ] {
                let extended = format!("{sql}{suffix}");
                assert!(!desktop_report(&extended, sqlite));
                assert!(desktop_read(&extended, sqlite).is_err());
                assert!(read(&extended).is_err());
            }
        }
        for sql in [
            "SHOW GRANTS FOR CURRENT_USER()",
            "SHOW GRANTS FOR 'other'@'localhost'",
            "SHOW GLOBAL VARIABLES LIKE 'secret%'",
            "PRAGMA database_list = 1",
            "PRAGMA main.compile_options",
            "KILL QUERY 55",
        ] {
            for sqlite in [false, true] {
                assert!(!desktop_report(sql, sqlite));
                assert!(desktop_read(sql, sqlite).is_err());
            }
            assert!(read(sql).is_err());
        }
    }

    #[test]
    fn stored_definitions_are_desktop_mysql_only() {
        for kind in ["PROCEDURE", "FUNCTION", "TRIGGER", "EVENT"] {
            let query = format!("SHOW CREATE {kind} `db``name`.`a;b 中文`;");
            assert!(desktop_read(&query, false).is_ok());
            assert!(desktop_read(&query, true).is_err());
            assert!(read(&query).is_err());
        }
        for sql in [
            "SHOW CREATE PROCEDURE",
            "SHOW CREATE PROCEDURE `name`",
            "SHOW CREATE EVENT 'db'.'name'",
            "SHOW CREATE EVENT db.name",
            "SHOW CREATE TRIGGER `d`.`t` INTO OUTFILE 'out'",
            "SHOW CREATE FUNCTION `d`.`f`()",
            "SHOW CREATE PROCEDURE `d`.`p`;CALL p()",
            "SHOW CREATE PROCEDURE `d`.`p` /* ignored */",
            "SHOW CREATE USER `d`.`u`",
            "SELECT `d`.`f`()",
        ] {
            assert!(desktop_read(sql, false).is_err(), "{sql}");
        }
    }

    #[test]
    fn desktop_process_list_is_one_complete_mysql_statement() {
        for sql in [
            "show processlist;",
            " SHOW   PROCESSLIST ",
            "show status;",
            "Show Variables",
            "ShOw\nFuLl\tPrOcEsSlIsT ;",
        ] {
            assert!(desktop_read(sql, false).is_ok(), "{sql}");
            assert!(desktop_read(sql, true).is_err(), "{sql}");
            assert!(read(sql).is_err(), "{sql}");
        }
        for sql in [
            "SHOW PROCESSLIST; UPDATE t SET n=1",
            "SHOW VARIABLES; SET SESSION autocommit = 0",
            "SHOW STATUS; UPDATE t SET n=1",
            "SHOW FULL PROCESSLIST; KILL 42",
            "SHOW PROCESSLIST INTO OUTFILE 'x'",
            "SHOW FULL PROCESSLIST WHERE id=1",
            "SHOW PROCESSLIST /* ignored */",
            "SHOW /*! FULL */ PROCESSLIST",
            "SHOW FULL PROCESSLIST -- extra",
            "KILL 123",
        ] {
            assert!(desktop_read(sql, false).is_err(), "{sql}");
            assert!(read(sql).is_err(), "{sql}");
        }
    }

    #[test]
    fn allowed() {
        for q in [
            "SELECT id,status FROM orders",
            "SELECT 'a;b' AS v;",
            "SHOW CREATE TABLE `users`",
            "WITH t AS (SELECT 1) SELECT COUNT(*) FROM t",
            "SELECT * FROM orders WHERE id IN (1,2)",
            "EXPLAIN SELECT 1",
        ] {
            assert!(read(q).is_ok(), "{q}")
        }
        assert_eq!(
            read(" ; select 'a;''b', `c``d` ;; ").unwrap(),
            "select 'a;''b', `c``d`"
        );
        assert!(read("SELECT 1,2,3,4,5,6,7,8,9,10 FOR UPDATE").is_err());
        assert!(read("SELECT 1,2,3,db.count(1)").is_err());
        assert!(desktop_read("SHOW CREATE PROCEDURE `a`.`b` extra", false).is_err());
    }
    #[test]
    fn generated_columns_are_desktop_sqlite_only() {
        let query = "SELECT name,hidden FROM pragma_table_xinfo('t')";
        assert!(desktop_read(query, true).is_ok());
        assert!(desktop_read(query, false).is_err());
        assert!(read(query).is_err());
        for bad in [
            "PRAGMA table_xinfo('t')",
            "PRAGMA index_xinfo('ix')",
            "SELECT * FROM main.pragma_index_xinfo('ix')",
            "SELECT * FROM pragma_index_xinfo('ix'); DELETE FROM t",
            "SELECT * FROM main.pragma_table_xinfo('t')",
            "SELECT * FROM pragma_table_xinfo('t'); DELETE FROM t",
        ] {
            assert!(desktop_read(bad, true).is_err());
        }
    }
    #[test]
    fn denied() {
        for q in [
            "",
            "SELECT 1; DELETE FROM t",
            "/*! SELECT 1 */",
            "SELECT 1 INTO OUTFILE 'file'",
            "SELECT @var",
            "SELECT sleep(1)",
            "WITH t AS (SELECT 1) DELETE FROM x",
            "SELECT db.count(1)",
            "SELECT x()",
            "SELECT 1 FOR UPDATE",
            "EXPLAIN ANALYZE SELECT 1",
            "SELECT 'unclosed",
            "SELECT NEXT VALUE FOR seq",
        ] {
            assert!(read(q).is_err(), "{q}")
        }
    }
}
