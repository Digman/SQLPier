use anyhow::{Result, bail, ensure};

/// SQL script boundaries outside strings and comments. Real MySQL scripts
/// go through a single COM_QUERY rather than being rewritten by this parser.
pub fn split(input: &str, restricted: bool) -> Result<Vec<&str>> {
    let b = input.as_bytes();
    let (mut start, mut i) = (0, 0);
    let mut parts = Vec::new();
    let mut has = false;
    while i < b.len() {
        let c = b[i];
        if c == b'\'' || c == b'"' || c == b'`' {
            has = true;
            i += 1;
            loop {
                ensure!(i < b.len(), "未闭合的引号");
                if b[i] == c {
                    i += 1;
                    if b.get(i) == Some(&c) {
                        i += 1;
                    } else {
                        break;
                    }
                } else if b[i] == b'\\' {
                    ensure!(!restricted, "只读模式不允许反斜杠转义");
                    i += 2;
                } else {
                    i += 1
                }
            }
        } else if c == b'#'
            || (b[i..].starts_with(b"--") && b.get(i + 2).is_none_or(|x| x.is_ascii_whitespace()))
        {
            ensure!(!restricted, "只读模式不接收注释");
            while i < b.len() && b[i] != b'\n' {
                i += 1;
            }
        } else if b[i..].starts_with(b"/*") {
            ensure!(!restricted, "只读模式不接收注释");
            let end = input[i + 2..]
                .find("*/")
                .ok_or_else(|| anyhow::anyhow!("未闭合的注释"))?;
            has |= b[i..].starts_with(b"/*!") || b[i..].starts_with(b"/*M!");
            i += end + 4;
        } else if c == b';' {
            if has {
                parts.push(input[start..i].trim())
            }
            i += 1;
            start = i;
            has = false;
        } else {
            has |= !c.is_ascii_whitespace();
            i += 1;
        }
    }
    if has {
        parts.push(input[start..].trim())
    }
    ensure!(
        !parts.is_empty() && parts.len() <= 128,
        "需要 1 至 128 条语句"
    );
    Ok(parts)
}

/// Supplements database grants. Use a dedicated SELECT-only account.
/// Only unqualified, explicitly recognized functions are accepted.
pub fn read(sql: &str) -> Result<&str> {
    checked_read(sql, false, false)
}

/// 只接受不带参数、注释或附加语句的内置诊断。调用方仍须验证租约和目标库。
pub(crate) fn session_diagnostic(sql: &str) -> Option<&'static str> {
    if sql.len() > 8 << 20 {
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
    let parts = split(sql, true)?;
    ensure!(parts.len() == 1, "只读请求只接受一条语句");
    let s = parts[0];
    let mut iter = s.chars().peekable();
    let mut tokens: Vec<String> = vec![];
    while let Some(c) = iter.next() {
        if c.is_whitespace() {
            continue;
        }
        if c == '\'' || c == '"' || c == '`' {
            while let Some(ch) = iter.next() {
                if ch == c {
                    if iter.peek() == Some(&c) {
                        iter.next();
                    } else {
                        break;
                    }
                }
            }
            tokens.push(if c == '`' { "QUOTED ID" } else { "QUOTED" }.into());
        } else if c.is_ascii_alphanumeric() || c == '_' {
            let mut w = c.to_string();
            while let Some(&ch) = iter.peek() {
                if ch.is_ascii_alphanumeric() || ch == '_' {
                    w.push(ch);
                    iter.next();
                } else {
                    break;
                }
            }
            tokens.push(w.to_ascii_uppercase());
        } else {
            ensure!(" .,()*/+-%><=!?|&".contains(c), "只读语句含不支持的符号");
            tokens.push(c.to_string());
        }
    }
    let first = tokens.first().map(String::as_str).unwrap_or("");
    ensure!(
        matches!(
            first,
            "SELECT" | "SHOW" | "DESCRIBE" | "DESC" | "EXPLAIN" | "WITH"
        ),
        "只读模式仅允许 SELECT、SHOW、DESCRIBE、EXPLAIN"
    );
    if first == "SHOW" {
        // The three desktop server tools use complete SHOW commands. They
        // are outside the set of metadata queries exposed over MCP.
        if desktop_mysql
            && (tokens == ["SHOW", "PROCESSLIST"]
                || tokens == ["SHOW", "FULL", "PROCESSLIST"]
                || tokens == ["SHOW", "STATUS"]
                || tokens == ["SHOW", "VARIABLES"])
        {
            return Ok(s);
        }
        ensure!(
            matches!(
                tokens.get(1).map(String::as_str),
                Some(
                    "DATABASES"
                        | "TABLES"
                        | "FULL"
                        | "COLUMNS"
                        | "INDEX"
                        | "INDEXES"
                        | "CREATE"
                        | "KEYS"
                        | "FIELDS"
                )
            ),
            "只允许查看元数据"
        );
        if tokens.get(1).is_some_and(|t| t == "CREATE") {
            if desktop_mysql
                && matches!(
                    tokens.get(2).map(String::as_str),
                    Some("PROCEDURE" | "FUNCTION" | "TRIGGER" | "EVENT")
                )
            {
                // Only the desktop's SHOW CREATE <kind> `database`.`name`.
                // A plain word cannot be a QUOTED ID token (it contains a space).
                ensure!(
                    tokens[3..] == ["QUOTED ID", ".", "QUOTED ID"],
                    "只允许查看元数据"
                );
                return Ok(s);
            }
            ensure!(
                matches!(tokens.get(2).map(String::as_str), Some("TABLE" | "VIEW")),
                "只允许查看表或视图定义"
            );
        }
    }
    let extended_alias = matches!(first, "DESC" | "DESCRIBE")
        && tokens.get(1).is_some_and(|t| t == "EXTENDED")
        && tokens.get(2).is_some_and(|t| t == "SELECT" || t == "WITH");
    if first == "EXPLAIN" || extended_alias {
        let target = match tokens.get(1).map(String::as_str) {
            Some("QUERY") if tokens.get(2).is_some_and(|word| word == "PLAN") => 3,
            Some("EXTENDED") if desktop_mysql => 2,
            _ => 1,
        };
        ensure!(
            tokens
                .get(target)
                .is_some_and(|t| t == "SELECT" || t == "WITH"),
            "只允许 EXPLAIN SELECT"
        );
    }
    for (i, t) in tokens.iter().enumerate() {
        match t.as_str() {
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
                let f = tokens[i - 1].as_str();
                ensure!(i < 2 || tokens[i - 2] != ".", "禁止调用限定名称函数");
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
            split("select ';'; /*;*/ select 2; -- trailing", false)
                .unwrap()
                .len(),
            2
        );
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
