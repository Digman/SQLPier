use anyhow::{Result, ensure};
use std::borrow::Cow;

const SQL_LIMIT: usize = 8 << 20;

pub(crate) fn check_sql_size(sql: &str) -> Result<()> {
    ensure!(
        sql.len() <= SQL_LIMIT && !sql.trim().is_empty(),
        "SQL 为空或超过 8 MiB"
    );
    Ok(())
}

/// 只接受设计器的标准形式。单引号和反引号用双写转义，反斜杠必须成对。
/// 保留标识符的原始字节。普通编辑器、导入和 MCP 不走这个转换。
pub(crate) fn schema_sql(sql: &str, no_escapes: bool) -> Result<Cow<'_, str>> {
    const INVALID: &str = "Cannot verify DDL encoding";
    ensure!(
        (sql.starts_with("CREATE TABLE ") || sql.starts_with("ALTER TABLE "))
            && sql.ends_with(';')
            && !sql.contains('\0'),
        INVALID
    );
    let mut output = String::new();
    let mut start = 0;
    let mut quote = None;
    let mut chars = sql.char_indices().peekable();
    while let Some((i, c)) = chars.next() {
        if let Some(mark) = quote {
            if mark == '\'' && c == '\\' {
                ensure!(chars.next_if(|&(_, next)| next == '\\').is_some(), INVALID);
                if no_escapes {
                    output.push_str(&sql[start..=i]);
                    start = i + 2;
                }
            } else if c == mark && chars.next_if(|&(_, next)| next == mark).is_none() {
                quote = None;
            }
        } else {
            match c {
                '\'' | '`' => quote = Some(c),
                ';' => ensure!(i + 1 == sql.len(), INVALID),
                '"' | '#' | '\\' => anyhow::bail!(INVALID),
                '/' | '-' => ensure!(
                    !sql[i..].starts_with("/*") && !sql[i..].starts_with("--"),
                    INVALID
                ),
                _ => (),
            }
        }
    }
    ensure!(quote.is_none(), INVALID);
    if start == 0 {
        return Ok(Cow::Borrowed(sql));
    }
    output.push_str(&sql[start..]);
    Ok(Cow::Owned(output))
}

/// 只返回固定提示、已知系统变量标签和从 1 开始的字符位置，不回显 SQL、对象名或参数。
#[derive(Clone, Copy, Debug, PartialEq, serde::Serialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum Reason {
    Statement,
    MultipleStatements,
    QuotedText,
    Escaping,
    UnclosedComment,
    ExecutableComment,
    Variable,
    Symbol,
    Metadata,
    Plan,
    SideEffect,
    QualifiedFunction,
    Function,
    FunctionVersion,
    IndexHint,
    Cte,
    ProcessData,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) struct ReadIssue {
    pub reason: Reason,
    pub position: usize,
    variable: Option<VariableIssue>,
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum VariableIssue {
    Scope(&'static str),
    Restricted(&'static str),
    Unlisted,
    Assignment(&'static str),
}

impl ReadIssue {
    fn at(sql: &str, byte: usize, reason: Reason) -> Self {
        Self {
            reason,
            position: sql[..byte].chars().count() + 1,
            variable: None,
        }
    }

    pub fn hint(self) -> &'static str {
        match self.reason {
            Reason::Statement => {
                "Use one SELECT, WITH … SELECT, supported SHOW, DESCRIBE or EXPLAIN statement."
            }
            Reason::MultipleStatements => "Run one read statement at a time.",
            Reason::QuotedText => "Close the quoted string or identifier.",
            Reason::Escaping => {
                "Use doubled quotes or bound values to avoid ambiguous MySQL backslash escapes."
            }
            Reason::UnclosedComment => "Close the block comment with */.",
            Reason::ExecutableComment => {
                "Executable comments are not allowed. Ordinary comments and optimizer hints are supported."
            }
            Reason::Variable => match self.variable {
                Some(VariableIssue::Scope(_)) => "Invalid scope. Use @@name or @@global.name.",
                Some(VariableIssue::Restricted(_)) => "This server setting is restricted.",
                Some(VariableIssue::Unlisted) => "Unrecognized or unsupported system variable.",
                Some(VariableIssue::Assignment(_)) => {
                    "Variable assignment is not allowed in a read."
                }
                None => {
                    "Only supported MySQL and MariaDB system variables can be read. User variables and assignments are not allowed."
                }
            },
            Reason::Symbol => "Check this character and quote special identifiers.",
            Reason::ProcessData => {
                "Use the authorized process_list report instead of reading raw process data."
            }
            Reason::Metadata => {
                "Use the supported metadata tools or a fixed SHOW statement without comments."
            }
            Reason::Plan => "Explain a read without ANALYZE or other executing modifiers.",
            Reason::SideEffect => {
                "Remove writes, locking clauses, session changes, file access and other side effects."
            }
            Reason::QualifiedFunction => {
                "Only unqualified, approved built-in functions are allowed."
            }
            Reason::FunctionVersion => {
                "This built-in requires a supported MySQL or MariaDB server version. Check the server handshake."
            }
            Reason::Function => {
                "Use a read-only built-in for this database engine. Stored functions and extensions are not allowed."
            }
            Reason::IndexHint => "Check the MySQL index hint and its list of index names.",
            Reason::Cte => {
                "Check the common table expression name, optional column list and AS clause."
            }
        }
    }
}

impl std::fmt::Display for ReadIssue {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "At character {}", self.position)?;
        if let Some(
            VariableIssue::Scope(name)
            | VariableIssue::Restricted(name)
            | VariableIssue::Assignment(name),
        ) = self.variable
        {
            write!(f, " (@@{})", name.to_ascii_lowercase())?;
        }
        write!(f, ". {}", self.hint())
    }
}
impl std::error::Error for ReadIssue {}

type Checked<T> = std::result::Result<T, ReadIssue>;

/// 精确匹配作用域和诊断项。拒绝时只能引用静态表中的名称，不能回传用户输入。
fn mysql_environment(name: &str, assignment: bool) -> Result<(), VariableIssue> {
    const GLOBAL: &[&str] = &[
        "HOSTNAME",
        "PORT",
        "SERVER_ID",
        "VERSION",
        "VERSION_COMMENT",
        "READ_ONLY",
        "SUPER_READ_ONLY",
        "SYSTEM_TIME_ZONE",
        "LOWER_CASE_TABLE_NAMES",
        "INNODB_PAGE_SIZE",
        "INNODB_DEFAULT_ROW_FORMAT",
        "INNODB_FILE_PER_TABLE",
        "INNODB_BUFFER_POOL_SIZE",
        "MAX_CONNECTIONS",
        "LOG_BIN",
    ];
    const BOTH: &[&str] = &[
        "AUTOCOMMIT",
        "TIME_ZONE",
        "SQL_MODE",
        "CHARACTER_SET_CLIENT",
        "CHARACTER_SET_CONNECTION",
        "CHARACTER_SET_RESULTS",
        "CHARACTER_SET_SERVER",
        "CHARACTER_SET_DATABASE",
        "COLLATION_CONNECTION",
        "COLLATION_SERVER",
        "COLLATION_DATABASE",
        "TRANSACTION_ISOLATION",
        "TX_ISOLATION",
        "TRANSACTION_READ_ONLY",
        "TX_READ_ONLY",
        "DEFAULT_STORAGE_ENGINE",
        "MAX_ALLOWED_PACKET",
        "WAIT_TIMEOUT",
        "INTERACTIVE_TIMEOUT",
        "INNODB_LOCK_WAIT_TIMEOUT",
        "LOCK_WAIT_TIMEOUT",
        "BINLOG_FORMAT",
        "BINLOG_ROW_IMAGE",
    ];
    // 这些名称只用于区分已知限制与拼写错误。未列出的变量一律拒绝。
    const RESTRICTED: &[&str] = &[
        "DATADIR",
        "SECURE_FILE_PRIV",
        "INIT_CONNECT",
        "GENERAL_LOG_FILE",
        "SLOW_QUERY_LOG_FILE",
        "LOG_ERROR",
        "PLUGIN_DIR",
        "SOCKET",
    ];
    let (scope, name) = name
        .split_once('.')
        .map_or((None, name), |(s, n)| (Some(s), n));
    let known = |names: &'static [&'static str]| names.iter().copied().find(|&n| n == name);
    let (label, session) = if let Some(label) = known(GLOBAL) {
        (label, false)
    } else if let Some(label) = known(BOTH) {
        (label, true)
    } else if let Some(label) = known(RESTRICTED) {
        return Err(VariableIssue::Restricted(label));
    } else {
        return Err(VariableIssue::Unlisted);
    };
    match scope {
        _ if assignment => Err(VariableIssue::Assignment(label)),
        None | Some("GLOBAL") => Ok(()),
        Some("SESSION" | "LOCAL") if session => Ok(()),
        _ => Err(VariableIssue::Scope(label)),
    }
}

#[derive(Clone, Copy, PartialEq)]
enum Purpose {
    Read,
    Write,
    // Locate the end of an interactive draft only. Never authorizes execution.
    Terminal,
    Interactive,
    // 仅用于已执行语句的回读判断，不能授权执行 SQL。
    UsedDatabase,
}

struct Scanned<'a> {
    sql: Cow<'a, str>,
    upper: Vec<u8>,
    comments: bool,
    bindings: Option<usize>,
}

/// 校验副本把注释替换成等长空格，避免注释两侧的词合并，
/// 同时保留 OceanBase 路由、优化器提示和跟踪信息。
fn statement(input: &str, sqlite: bool, purpose: Purpose) -> Checked<Scanned<'_>> {
    if let Some(i) = input.find('\0') {
        return Err(ReadIssue::at(input, i, Reason::Symbol));
    }
    let mut upper = input.as_bytes().to_ascii_uppercase();
    let mut chars = input.char_indices().chain([(input.len(), ';')]).peekable();
    let mut start = 0;
    let mut statement = None;
    let mut last_comment = 0;
    let mut bindings = Some(0);
    while let Some((i, c)) = chars.next() {
        let tail = &input[i..];
        let issue = |reason| ReadIssue::at(input, i, reason);
        match c {
            '\'' | '"' | '`' | '[' if c != '[' || sqlite => {
                let close = if c == '[' { ']' } else { c };
                loop {
                    let (pos, ch) = chars.next().ok_or_else(|| issue(Reason::QuotedText))?;
                    if ch == '\\' && !sqlite && purpose != Purpose::Terminal {
                        return Err(ReadIssue::at(input, pos, Reason::Escaping));
                    }
                    if ch == close && (c == '[' || chars.next_if(|&(_, next)| next == c).is_none())
                    {
                        // 保留起始标记，分词时无需再次解析转义和结束引号。
                        upper[i + 1..=pos].fill(b' ');
                        break;
                    }
                }
            }
            ';' => {
                if !upper[start..i].trim_ascii().is_empty() {
                    if statement.is_some() {
                        let offset = upper[start..i]
                            .iter()
                            .position(|b| !b.is_ascii_whitespace())
                            .unwrap_or(0);
                        return Err(ReadIssue::at(
                            input,
                            start + offset,
                            Reason::MultipleStatements,
                        ));
                    }
                    statement = Some(start..i);
                }
                start = i + 1;
            }
            _ if tail.starts_with("/*")
                || (c == '#' && !sqlite)
                || (tail.starts_with("--")
                    && (sqlite || tail.as_bytes().get(2).is_none_or(u8::is_ascii_whitespace))) =>
            {
                let end = if let Some(body) = tail.strip_prefix("/*") {
                    if purpose != Purpose::Terminal
                        && (body.starts_with('!')
                            || body.starts_with("M!")
                            || body.starts_with("m!"))
                    {
                        return Err(issue(Reason::ExecutableComment));
                    }
                    i + 4
                        + body
                            .find("*/")
                            .ok_or_else(|| issue(Reason::UnclosedComment))?
                } else {
                    i + tail.find('\n').unwrap_or(tail.len())
                };
                while chars.next_if(|&(pos, _)| pos < end).is_some() {}
                upper[i..end].fill(b' ');
                last_comment = end;
            }
            _ if matches!(purpose, Purpose::Terminal | Purpose::Interactive) => {}
            '@' if purpose == Purpose::Read && !sqlite && tail.starts_with("@@") => {
                chars.next(); // 第二个 @
                while chars.next_if(|&(_, ch)| word(ch) || ch == '.').is_some() {}
                let end = chars.peek().unwrap().0;
                let name =
                    std::str::from_utf8(&upper[i + 2..end]).map_err(|_| issue(Reason::Variable))?;
                if let Err(problem) =
                    mysql_environment(name, input[end..].trim_start().starts_with(":="))
                {
                    return Err(ReadIssue {
                        variable: Some(problem),
                        ..issue(Reason::Variable)
                    });
                }
                // 保留一个独立的值标记和原始位置；GLOBAL 等限定词不是管理命令。
                upper[i + 1..end].fill(b' ');
            }
            '@' => return Err(issue(Reason::Variable)),
            // 批次只接受匿名占位符；保留单条语句原先的 SQLite ?NNN 语义。
            '?' => {
                if tail.as_bytes().get(1).is_some_and(u8::is_ascii_digit) {
                    bindings = None;
                } else if let Some(n) = &mut bindings {
                    *n += 1;
                }
            }
            _ if purpose == Purpose::UsedDatabase && (c == '$' || !c.is_ascii()) => {
                upper[i..i + c.len_utf8()].fill(b'X');
            }
            _ if c.is_alphanumeric()
                || c.is_ascii_whitespace()
                || "_.,()*/+-%><=!?|&".contains(c) => {}
            _ => return Err(issue(Reason::Symbol)),
        }
    }
    let range = statement.ok_or_else(|| ReadIssue::at(input, 0, Reason::Statement))?;
    // MySQL 的多语句连接会把分号后的注释作为第二个空结果。只抹去真正的
    // 末尾分隔符，保留原始路由、提示、换行和注释内的分号。
    let sql = if last_comment > range.end {
        let mut query = String::with_capacity(last_comment - range.start);
        query.push_str(input[range.clone()].trim_start());
        for (i, c) in input[range.end..last_comment].char_indices() {
            query.push(if upper[range.end + i] == b';' { ' ' } else { c });
        }
        Cow::Owned(query)
    } else {
        Cow::Borrowed(input[range].trim())
    };
    Ok(Scanned {
        sql,
        upper,
        comments: last_comment > 0,
        bindings,
    })
}

type Token<'a> = (usize, &'a str);

fn word(c: char) -> bool {
    c.is_alphanumeric() || c == '_'
}

/// 标识符、字符串和注释不参与关键字匹配。位置始终指向原始 SQL 的字节边界。
pub(crate) fn read_tokens(upper: &str, sqlite: bool) -> impl Iterator<Item = Token<'_>> + Clone {
    let mut chars = upper.char_indices().peekable();
    std::iter::from_fn(move || {
        loop {
            let (start, c) = chars.next()?;
            if c.is_ascii_whitespace() || c == ';' {
                continue;
            }
            if matches!(c, '\'' | '"' | '`' | '[') {
                let id = c == '`' || (sqlite && matches!(c, '"' | '['));
                return Some((start, if id { "QUOTED ID" } else { "QUOTED TEXT" }));
            }
            if word(c) {
                while chars.next_if(|&(_, ch)| word(ch)).is_some() {}
            }
            let end = chars.peek().map_or(upper.len(), |&(i, _)| i);
            return Some((start, &upper[start..end]));
        }
    })
}

pub(crate) type Handshake = ((u16, u16, u16), bool);

/// 在不提供该内置函数的版本上，同名调用可能解析为存储函数。以实际连接握手为准。
#[derive(Clone, Copy, Debug, PartialEq)]
enum Feature {
    AnyValue,
    Grouping,
    GroupingOrder,
    Uuid,
    Window,
    RegexpLike,
    Regexp,
    Json,
    JsonShared,
    JsonAppend,
    JsonMerge,
    JsonAggregate,
    JsonPretty,
    JsonStorageSize,
    JsonStorageFree,
    JsonTable,
    JsonValue,
    JsonOverlaps,
}

impl Feature {
    fn function(name: &str, qualifier: &str, order_by: bool) -> Option<Self> {
        Some(match name {
            "ANY_VALUE" => Self::AnyValue,
            "GROUPING" if order_by => Self::GroupingOrder,
            "GROUPING" => Self::Grouping,
            "IS_UUID" | "UUID_TO_BIN" | "BIN_TO_UUID" => Self::Uuid,
            "ROW_NUMBER" | "RANK" | "DENSE_RANK" | "NTILE" | "LEAD" | "LAG" | "FIRST_VALUE"
            | "LAST_VALUE" | "NTH_VALUE" | "PERCENT_RANK" | "CUME_DIST" => Self::Window,
            "REGEXP_LIKE" => Self::RegexpLike,
            "REGEXP_INSTR" | "REGEXP_REPLACE" | "REGEXP_SUBSTR" => Self::Regexp,
            "JSON_EXTRACT" | "JSON_ARRAY" | "JSON_OBJECT" | "JSON_VALID" | "JSON_TYPE"
            | "JSON_INSERT" | "JSON_REPLACE" | "JSON_SET" | "JSON_REMOVE" | "JSON_QUOTE" => {
                Self::JsonShared
            }
            "JSON_UNQUOTE" | "JSON_LENGTH" | "JSON_KEYS" | "JSON_CONTAINS"
            | "JSON_ARRAY_INSERT" | "JSON_CONTAINS_PATH" | "JSON_DEPTH" | "JSON_SEARCH"
            | "JSON_MERGE" => Self::Json,
            "JSON_ARRAY_APPEND" => Self::JsonAppend,
            "JSON_MERGE_PATCH" | "JSON_MERGE_PRESERVE" => Self::JsonMerge,
            "JSON_ARRAYAGG" | "JSON_OBJECTAGG" => Self::JsonAggregate,
            "JSON_PRETTY" => Self::JsonPretty,
            "JSON_STORAGE_SIZE" => Self::JsonStorageSize,
            "JSON_STORAGE_FREE" => Self::JsonStorageFree,
            "JSON_TABLE" if matches!(qualifier, "FROM" | "JOIN" | "STRAIGHT_JOIN" | ",") => {
                Self::JsonTable
            }
            "JSON_VALUE" => Self::JsonValue,
            "JSON_OVERLAPS" => Self::JsonOverlaps,
            _ => return None,
        })
    }

    fn supported(self, (v, maria): Handshake) -> bool {
        if maria {
            return match self {
                Self::AnyValue
                | Self::Uuid
                | Self::RegexpLike
                | Self::Grouping
                | Self::GroupingOrder
                | Self::JsonStorageSize
                | Self::JsonStorageFree => false,
                Self::Window => v >= (10, 2, 0),
                Self::Regexp => v >= (10, 0, 5),
                Self::Json | Self::JsonShared | Self::JsonAppend | Self::JsonValue => {
                    v >= (10, 2, 3)
                }
                // 这些别名分别回移到了多个维护分支，不能只比较一个最低版本。
                Self::JsonMerge => v >= (10, 4, 5) || matches!(v, (10, 2, 25..) | (10, 3, 16..)),
                Self::JsonPretty => {
                    v >= (10, 11, 2)
                        || matches!(
                            v,
                            (10, 4, 28..)
                                | (10, 5, 19..)
                                | (10, 6, 12..)
                                | (10, 7, 8..)
                                | (10, 8, 7..)
                                | (10, 9, 5..)
                                | (10, 10, 3..)
                        )
                }
                Self::JsonAggregate => v >= (10, 5, 0),
                Self::JsonTable => v >= (10, 6, 0),
                Self::JsonOverlaps => v >= (10, 9, 1),
            };
        }
        v.0 < 10
            && v >= match self {
                Self::AnyValue => (5, 7, 5),
                Self::Uuid => (8, 0, 0),
                Self::GroupingOrder => (8, 0, 12),
                Self::Window | Self::JsonStorageFree => (8, 0, 2),
                Self::Regexp | Self::RegexpLike | Self::JsonTable => (8, 0, 4),
                Self::Json | Self::JsonShared => (5, 7, 8),
                Self::JsonAppend => (5, 7, 9),
                Self::JsonMerge
                | Self::JsonPretty
                | Self::JsonAggregate
                | Self::JsonStorageSize
                    if v.0 == 5 =>
                {
                    (5, 7, 22)
                }
                Self::JsonStorageSize => (8, 0, 2),
                Self::JsonPretty | Self::JsonAggregate | Self::Grouping => (8, 0, 1),
                Self::JsonMerge => (8, 0, 3),
                Self::JsonValue => (8, 0, 21),
                Self::JsonOverlaps => (8, 0, 17),
            }
    }
}

/// 只读校验和实际执行绑定到同一份规范化 SQL。跨线程仅转移所有权，不重新解释语句。
#[derive(Debug, PartialEq)]
pub(crate) struct ReadSql<'a> {
    sql: Cow<'a, str>,
    sqlite: bool,
    features: Vec<(Feature, usize)>,
    pub(crate) bindings: Option<usize>,
}

impl ReadSql<'_> {
    pub(crate) fn for_engine(&self, sqlite: bool) -> Result<&str> {
        ensure!(self.sqlite == sqlite, "Read dialect mismatch");
        Ok(&self.sql)
    }

    pub(crate) fn check_server(&self, server: Option<Handshake>) -> Checked<()> {
        for &(feature, position) in &self.features {
            if !server.is_some_and(|s| feature.supported(s)) {
                return Err(ReadIssue {
                    reason: Reason::FunctionVersion,
                    position,
                    variable: None,
                });
            }
        }
        Ok(())
    }

    pub(crate) fn into_owned(self) -> ReadSql<'static> {
        ReadSql {
            sql: Cow::Owned(self.sql.into_owned()),
            sqlite: self.sqlite,
            features: self.features,
            bindings: self.bindings,
        }
    }
}

/// Supplements database grants. Use a dedicated SELECT-only account.
/// Only unqualified, explicitly recognized functions are accepted.
pub fn read(sql: &str) -> Checked<ReadSql<'_>> {
    checked_read(sql, false, false, None)
}

/// MCP 只能通过固定报表查看进程。即使开启报表，也不能借通用入口读取地址或 SQL 正文。
/// 检查直接引用，不展开视图；间接访问仍须由数据库权限限制。
pub(crate) fn mcp_read<'a>(sql: &'a str, database: &str) -> Checked<ReadSql<'a>> {
    checked_read(sql, false, false, Some(database))
}

fn process_source(db: &str, table: &str) -> bool {
    if db.eq_ignore_ascii_case("information_schema") {
        return table.eq_ignore_ascii_case("processlist")
            || table.eq_ignore_ascii_case("innodb_trx");
    }
    if db.eq_ignore_ascii_case("performance_schema") {
        const STATEMENTS: &str = "events_statements_";
        return [
            "processlist",
            "threads",
            "user_variables_by_thread",
            "prepared_statements_instances",
            "session_connect_attrs",
            "session_account_connect_attrs",
        ]
        .iter()
        .any(|name| table.eq_ignore_ascii_case(name))
            || table
                .get(..STATEMENTS.len())
                .is_some_and(|prefix| prefix.eq_ignore_ascii_case(STATEMENTS));
    }
    if db.eq_ignore_ascii_case("sys") {
        let view = table
            .strip_prefix("x$")
            .or_else(|| table.strip_prefix("X$"))
            .unwrap_or(table);
        return [
            "session",
            "processlist",
            "innodb_lock_waits",
            "schema_table_lock_waits",
        ]
        .iter()
        .any(|name| view.eq_ignore_ascii_case(name));
    }
    false
}

// 分词副本已抹去注释和引号内容。只恢复标识符候选，不把字符串内容当 SQL 解析。
// 双引号在 ANSI_QUOTES 下也可引用标识符，单引号始终是文本。
fn mysql_name<'a>(sql: &'a str, (pos, t): Token<'a>) -> &'a str {
    if t != "QUOTED ID" && t != "QUOTED TEXT" {
        return t;
    }
    let quote = sql.as_bytes()[pos];
    if quote == b'\'' {
        return "";
    }
    let rest = &sql[pos + 1..];
    if quote == b'[' {
        return rest.split_once(']').map_or("", |(name, _)| name);
    }
    match rest.split_once(quote as char) {
        Some((name, after)) if !after.starts_with(quote as char) => name,
        _ => "",
    }
}

// 只在表来源位置检查。MySQL 的 `.表` 与未限定表名一样使用默认库。
// 点号必须是实际分隔符，不能把引号里的 `.` 或列别名当成库名。
fn process_reference<'a>(
    sql: &'a str,
    database: &str,
    first: Token<'a>,
    mut rest: impl Iterator<Item = Token<'a>>,
) -> bool {
    let (db, table) = if first.1 == "." {
        (database, rest.next())
    } else if matches!(rest.next(), Some((_, "."))) {
        (mysql_name(sql, first), rest.next())
    } else {
        (database, Some(first))
    };
    table.is_some_and(|token| process_source(db, mysql_name(sql, token)))
}

/// 授权写入按语句类型分流，不使用只读函数白名单，由驱动预处理整条 SQL。
pub(crate) struct WritePlan<'a> {
    pub sql: Cow<'a, str>,
    pub ddl: bool,
    pub confirm: bool,
}

/// 只开放业务表 DML 和表、索引 DDL。库名是默认库，不是授权边界。
/// 额外确认针对语法上没有外层 WHERE 的修改，不推测谓词实际会命中多少行。
pub(crate) fn write<'a>(input: &'a str, sqlite: bool, database: &str) -> Option<WritePlan<'a>> {
    let Scanned { sql, upper, .. } = statement(input, sqlite, Purpose::Write).ok()?;
    classify_write(input, sqlite, database, sql, &upper)
}

fn classify_write<'a>(
    input: &'a str,
    sqlite: bool,
    database: &str,
    sql: Cow<'a, str>,
    upper: &[u8],
) -> Option<WritePlan<'a>> {
    let tokens = read_tokens(std::str::from_utf8(upper).ok()?, sqlite);
    let system = |name: &str| {
        ["mysql", "information_schema", "performance_schema", "sys"]
            .iter()
            .any(|db| name.eq_ignore_ascii_case(db))
    };
    if !sqlite && system(database) {
        return None;
    }
    #[derive(Clone, Copy, PartialEq)]
    enum Clause {
        Tables,
        JoinSource,
        Expression,
        JoinCondition,
    }
    // 只看语句头及最外层子句。CTE、子查询、字符串和普通注释中的 WHERE 不算。
    let mut words = tokens.clone().peekable();
    let mut command = words.peek()?.1;
    let mut clause = Clause::Tables;
    let mut parents = Vec::new();
    let mut previous = "";
    let mut has_where = false;
    let mut drops = false;
    while let Some((pos, t)) = words.next() {
        let next = words.peek().map(|w| w.1);
        // 表达式中的两段列名可以使用同名别名。库.表.列和库.函数() 仍须拒绝。
        if !sqlite
            && next == Some(".")
            && system(mysql_name(input, (pos, t)))
            && (matches!(clause, Clause::Tables | Clause::JoinSource)
                || matches!(words.clone().nth(2), Some((_, "." | "("))))
        {
            return None;
        }
        let outer = parents.is_empty();
        if outer && command == "WITH" && previous == ")" && !matches!(t, "," | "AS") {
            command = t;
            if !matches!(command, "INSERT" | "UPDATE" | "DELETE" | "REPLACE") {
                return None;
            }
        }
        match t {
            "(" => {
                parents.push(clause);
                if clause == Clause::JoinCondition {
                    clause = Clause::Expression;
                }
            }
            ")" => clause = parents.pop()?,
            "WHERE" if previous != "." => {
                has_where |= outer;
                clause = Clause::Expression;
            }
            "SELECT" | "HAVING" if previous != "." => clause = Clause::Expression,
            // 索引提示中的 FOR ORDER BY / FOR GROUP BY 仍属于表来源。
            "ORDER" | "GROUP" if next == Some("BY") && !matches!(previous, "." | "FOR") => {
                clause = Clause::Expression;
            }
            "SET" if outer && matches!(command, "UPDATE" | "INSERT" | "REPLACE") => {
                clause = Clause::Expression;
            }
            "FROM" | "TABLE" | "INTO" | "USING" | "REFERENCES" => {
                clause = Clause::Tables;
            }
            // JOIN 的 ON 条件后可以继续逗号连接，函数参数中的逗号则不切换子句。
            "JOIN" | "STRAIGHT_JOIN" => clause = Clause::JoinSource,
            "ON" if clause == Clause::JoinSource => clause = Clause::JoinCondition,
            "," if clause == Clause::JoinCondition => clause = Clause::Tables,
            "DROP" | "TRUNCATE" if outer && command == "ALTER" => drops = true,
            "RETURNING" | "OUTFILE" | "DUMPFILE" => return None,
            _ if next == Some("(")
                && ["load_file", "load_extension", "readfile", "writefile"]
                    .iter()
                    .any(|name| mysql_name(input, (pos, t)).eq_ignore_ascii_case(name)) =>
            {
                return None;
            }
            _ if !sqlite && matches!(command, "ALTER" | "CREATE") => match t {
                "DIRECTORY" if matches!(previous, "DATA" | "INDEX") => return None,
                "CONNECTION" if matches!(next, Some("=" | "QUOTED TEXT")) => return None,
                "TABLESPACE" | "IMPORT" | "DISCARD" | "FEDERATED" => return None,
                _ => (),
            },
            _ => (),
        }
        previous = t;
    }
    if !parents.is_empty() {
        return None;
    }
    let mut head = tokens.skip(1).map(|(_, t)| t);
    let (ddl, confirm) = match command {
        "INSERT" | "REPLACE" => (false, false),
        "UPDATE" | "DELETE" => (false, !has_where),
        "CREATE" => match head.next()? {
            "TABLE" | "INDEX" => (true, false),
            "UNIQUE" | "FULLTEXT" | "SPATIAL" if head.next()? == "INDEX" => (true, false),
            _ => return None,
        },
        "ALTER" if head.next()? == "TABLE" => (true, drops),
        "DROP" if matches!(head.next()?, "TABLE" | "INDEX") => (true, true),
        "TRUNCATE" if !sqlite => (true, true),
        _ => return None,
    };
    Some(WritePlan { sql, ddl, confirm })
}

/// 事务只接受目标可确定的单表 DML。保留标识符原始大小写，不将别名或参数当成表名。
pub(crate) struct TransactionDml<'a> {
    pub plan: WritePlan<'a>,
    pub table: &'a str,
    pub verb: &'static str,
    pub bindings: usize,
}

pub(crate) fn transaction_dml<'a>(
    input: &'a str,
    sqlite: bool,
    database: &str,
) -> Option<TransactionDml<'a>> {
    let Scanned {
        sql,
        upper,
        bindings,
        ..
    } = statement(input, sqlite, Purpose::Write).ok()?;
    let plan = classify_write(input, sqlite, database, sql, &upper)?;
    let mut tokens = read_tokens(std::str::from_utf8(&upper).ok()?, sqlite).peekable();
    let verb = match tokens.next()?.1 {
        "INSERT" if tokens.next()?.1 == "INTO" => "INSERT",
        "DELETE" if tokens.next()?.1 == "FROM" => "DELETE",
        "UPDATE" => "UPDATE",
        _ => return None,
    };
    let name = |(pos, token): Token<'_>| {
        let value = if token == "QUOTED ID" {
            mysql_name(input, (pos, "QUOTED ID"))
        } else {
            input.get(pos..pos + token.len())?
        };
        (!value.is_empty() && value.chars().all(word)).then_some(value)
    };
    let mut table = name(tokens.next()?)?;
    if tokens.next_if(|t| t.1 == ".").is_some() {
        if table != database && !(sqlite && table.eq_ignore_ascii_case(database)) {
            return None;
        }
        table = name(tokens.next()?)?;
    }
    if sqlite && table.to_ascii_lowercase().starts_with("sqlite_") {
        return None;
    }
    let next = tokens.peek().map(|t| t.1);
    match verb {
        "INSERT" if matches!(next, Some("(" | "VALUES")) => (),
        "UPDATE" if next == Some("SET") => (),
        "DELETE" if matches!(next, None | Some("WHERE" | "ORDER" | "LIMIT")) => (),
        _ => return None,
    }
    // 不放行子查询、多表写或任意函数调用。表达式括号和 INSERT 列表不属于函数。
    let mut previous = ["", ""];
    let mut values = false;
    let mut depth = 0;
    for (_, t) in tokens {
        let [before, prev] = previous;
        // SQLite 把 IN 表名（含 NOT IN）和括号内的 VALUES 都解释为子查询。
        if sqlite && prev == "IN" && t != "(" {
            return None;
        }
        match t {
            "SELECT" | "WITH" | "JOIN" | "FROM" | "USING" | "RETURNING" | "INTO" | "REPLACE"
            | "CONFLICT" | "DUPLICATE" | "IGNORE" | "INSERT" | "DELETE" | "UPDATE" | "TABLE"
            | "NEXTVAL" | "SETVAL" | "NEXT" | "PROCEDURE" | "CALL" | "MATCH" | "REGEXP" => {
                return None;
            }
            "VALUES" if verb == "INSERT" && depth == 0 && !values => values = true,
            "VALUES" => return None,
            "(" if before == "."
                || ((prev.starts_with("QUOTED ") || prev.chars().next().is_some_and(word))
                    && !matches!(
                        prev,
                        "VALUES"
                            | "IN"
                            | "WHERE"
                            | "AND"
                            | "OR"
                            | "NOT"
                            | "WHEN"
                            | "THEN"
                            | "ELSE"
                            | "SET"
                    )) =>
            {
                return None;
            }
            "(" => depth += 1,
            ")" => depth -= 1,
            _ => (),
        }
        previous = [prev, t];
    }
    (verb != "INSERT" || values).then_some(TransactionDml {
        plan,
        table,
        verb,
        bindings: bindings?,
    })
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

/// SQLite 的 -- 无须后接空格，# 不是行注释。仅固定结构工具允许内省生成列。
pub(crate) fn sqlite_read(sql: &str, schema: bool) -> Checked<ReadSql<'_>> {
    checked_read(sql, true, schema, None)
}

/// 仅识别单条 USE 来触发回读，实际库名始终由执行连接提供。
pub(crate) fn use_statement(sql: &str) -> bool {
    if !matches!(
        sql.trim_start().as_bytes().first(),
        Some(b'U' | b'u' | b'/' | b'#' | b'-' | b';')
    ) {
        return false;
    }
    let Ok(Scanned { upper, .. }) = statement(sql, false, Purpose::UsedDatabase) else {
        return false;
    };
    let Ok(text) = std::str::from_utf8(&upper) else {
        return false;
    };
    let mut words = read_tokens(text, false);
    matches!(words.next(), Some((_, "USE")))
        && words
            .next()
            .is_some_and(|(_, t)| identifier(t) || t == "QUOTED TEXT")
        && words.next().is_none()
}

/// Desktop metadata extensions are engine-specific. SQLite can inspect
/// generated columns and index terms. MySQL can inspect a fully qualified stored object or
/// the process list, variables and status visible to the connected account.
/// User-supplied MCP reads use their own additional restrictions on the same base policy.
pub fn desktop_read(sql: &str, sqlite: bool) -> Checked<ReadSql<'_>> {
    checked_read(sql, sqlite, true, None)
}

/// The shell and desktop share editor permissions. Unlike the desktop, the
/// shell never accepts a script. Reject ambiguous escapes and executable comments.
pub(crate) fn interactive(sql: &str, sqlite: bool) -> Checked<Cow<'_, str>> {
    statement(sql, sqlite, Purpose::Interactive).map(|s| s.sql)
}

/// A terminal only submits a completed line. The server still checks the entire
/// statement, including any text following an unquoted separator.
pub(crate) fn terminal_complete(sql: &str, sqlite: bool) -> bool {
    if !sql.contains(';') {
        return false;
    }
    match statement(sql, sqlite, Purpose::Terminal) {
        Ok(scanned) => scanned.upper.contains(&b';'),
        Err(issue) => matches!(issue.reason, Reason::MultipleStatements),
    }
}

/// 供终端高亮和补全定位，保留字节位置，屏蔽注释和引号中的内容。不授权执行。
pub(crate) fn terminal_code(sql: &str, sqlite: bool) -> Option<String> {
    let scanned = statement(sql, sqlite, Purpose::Terminal).ok()?;
    String::from_utf8(scanned.upper).ok()
}

/// 按方言和用途判定可读内置函数。补全还包含锁、等待、会话写入等操作，不能作为授权依据。
fn builtin(name: &str, sqlite: bool, extended: bool) -> bool {
    match name {
        "COUNT" | "MIN" | "MAX" | "AVG" | "SUM" | "GROUP_CONCAT" => true,
        // 标量、字符串与数学运算
        "CAST" | "IFNULL" | "NULLIF" | "COALESCE" | "CONCAT" | "CONCAT_WS" | "SUBSTR"
        | "SUBSTRING" | "UPPER" | "LOWER" | "LENGTH" | "TRIM" | "LTRIM" | "RTRIM" | "REPLACE"
        | "INSTR" | "CHAR" | "HEX" | "UNHEX" | "QUOTE" | "FORMAT" | "OCTET_LENGTH" | "DATE"
        | "TIME" | "CURRENT_TIMESTAMP" | "CURRENT_DATE" | "CURRENT_TIME" => true,
        "ABS" | "ROUND" | "SIGN" | "MOD" | "FLOOR" | "CEIL" | "CEILING" | "POW" | "POWER"
        | "SQRT" | "EXP" | "LN" | "LOG" | "LOG2" | "LOG10" | "PI" | "DEGREES" | "RADIANS"
        | "SIN" | "COS" | "TAN" | "ASIN" | "ACOS" | "ATAN" | "ATAN2" => true,
        // SQLite 固定元数据和普通表达式的权限不同。
        "PRAGMA_TABLE_XINFO" | "PRAGMA_INDEX_XINFO" => sqlite && extended,
        "PRAGMA_TABLE_INFO"
        | "PRAGMA_INDEX_LIST"
        | "PRAGMA_FOREIGN_KEY_LIST"
        | "PRAGMA_INDEX_INFO" => sqlite,
        "SQLITE_VERSION" | "DATETIME" | "STRFTIME" | "JULIANDAY" | "UNIXEPOCH" | "IIF"
        | "TOTAL" | "PRINTF" | "TYPEOF" | "UNICODE" | "LIKELY" | "UNLIKELY" | "LIKELIHOOD"
        | "TRUNC" | "GLOB" | "RANDOM" | "STRING_AGG" | "LIKE" | "ACOSH" | "ASINH" | "ATANH"
        | "COSH" | "SINH" | "TANH" => sqlite,
        "JSON"
        | "JSON_ARRAY_LENGTH"
        | "JSON_GROUP_ARRAY"
        | "JSON_GROUP_OBJECT"
        | "JSON_EACH"
        | "JSON_TREE"
        | "JSON_PATCH"
        | "JSON_ERROR_POSITION" => sqlite,
        "JSONB" | "JSONB_ARRAY" | "JSONB_OBJECT" | "JSONB_EXTRACT" | "JSONB_GROUP_ARRAY"
        | "JSONB_GROUP_OBJECT" | "JSONB_INSERT" | "JSONB_PATCH" | "JSONB_REMOVE"
        | "JSONB_REPLACE" | "JSONB_SET" => sqlite,
        _ if sqlite => false,
        // MySQL / MariaDB 会话身份、字符集和聚合
        "VERSION" | "DATABASE" | "SCHEMA" | "CURRENT_USER" | "SESSION_USER" | "SYSTEM_USER"
        | "USER" | "CONNECTION_ID" | "CHARSET" | "COLLATION" | "COERCIBILITY" | "IF" | "ISNULL"
        | "BIT_AND" | "BIT_OR" | "BIT_XOR" | "STD" | "STDDEV" | "STDDEV_POP" | "STDDEV_SAMP"
        | "VARIANCE" | "VAR_POP" | "VAR_SAMP" => true,
        "DATE_FORMAT" | "NOW" | "UNIX_TIMESTAMP" | "FROM_UNIXTIME" | "UTC_TIMESTAMP"
        | "UTC_DATE" | "UTC_TIME" | "CURDATE" | "CURTIME" | "LOCALTIME" | "LOCALTIMESTAMP"
        | "CONVERT_TZ" | "DATEDIFF" | "DATE_ADD" | "DATE_SUB" | "ADDDATE" | "SUBDATE"
        | "TIMESTAMP" | "TIMESTAMPDIFF" | "TIMESTAMPADD" | "TIMEDIFF" | "LAST_DAY" | "YEAR"
        | "QUARTER" | "MONTH" | "WEEK" | "WEEKDAY" | "DAY" | "DAYOFMONTH" | "DAYOFWEEK"
        | "DAYOFYEAR" | "YEARWEEK" | "WEEKOFYEAR" | "STR_TO_DATE" | "TIME_FORMAT"
        | "TIME_TO_SEC" | "SEC_TO_TIME" | "HOUR" | "MINUTE" | "SECOND" | "MICROSECOND"
        | "EXTRACT" | "DAYNAME" | "MONTHNAME" | "TO_DAYS" | "FROM_DAYS" | "TO_SECONDS"
        | "ADDTIME" | "SUBTIME" | "MAKEDATE" | "MAKETIME" | "PERIOD_ADD" | "PERIOD_DIFF"
        | "GET_FORMAT" => true,
        "CHAR_LENGTH" | "CHARACTER_LENGTH" | "GREATEST" | "LEAST" | "TRUNCATE" | "COT" | "CONV"
        | "SUBSTRING_INDEX" | "LEFT" | "RIGHT" | "LPAD" | "RPAD" | "LOCATE" | "FIELD"
        | "FIND_IN_SET" | "CONVERT" | "ASCII" | "BIN" | "BIT_COUNT" | "BIT_LENGTH" | "CRC32"
        | "ELT" | "LCASE" | "UCASE" | "MID" | "OCT" | "ORD" | "POSITION" | "REPEAT" | "REVERSE"
        | "SPACE" | "STRCMP" | "TO_BASE64" | "FROM_BASE64" | "INET_ATON" | "INET_NTOA"
        | "INET6_ATON" | "INET6_NTOA" => true,
        "IS_IPV4" | "IS_IPV6" | "IS_IPV4_COMPAT" | "IS_IPV4_MAPPED" | "MAKE_SET" | "EXPORT_SET"
        | "WEIGHT_STRING" | "SOUNDEX" | "SYSDATE" | "ROW" | "RAND" | "MD5" | "SHA" | "SHA1"
        | "SHA2" => true,
        "POINT" | "ST_X" | "ST_Y" | "ST_ASTEXT" | "ST_ASBINARY" | "ST_ASGEOJSON" | "ST_AREA"
        | "ST_CONTAINS" | "ST_DISTANCE" | "ST_INTERSECTS" | "ST_LENGTH" | "ST_WITHIN" => true,
        _ => false,
    }
}

fn identifier(t: &str) -> bool {
    t == "QUOTED ID" || t.chars().all(word)
}

// 只消费逗号分隔的标识符。列表内不允许表达式、函数、子查询或限定名。
fn identifiers<'a>(tokens: &mut impl Iterator<Item = Token<'a>>, empty: bool) -> bool {
    if !matches!(tokens.next(), Some((_, "("))) {
        return false;
    }
    let mut allow_close = empty;
    loop {
        match tokens.next() {
            Some((_, ")")) if allow_close => return true,
            Some((_, name)) if identifier(name) => {}
            _ => return false,
        }
        match tokens.next() {
            Some((_, ")")) => return true,
            Some((_, ",")) => allow_close = false,
            _ => return false,
        }
    }
}

fn index_hint<'a>(
    tokens: &mut std::iter::Peekable<impl Iterator<Item = Token<'a>>>,
    empty: bool,
) -> bool {
    tokens.next(); // INDEX / KEY
    if tokens.next_if(|&(_, t)| t == "FOR").is_some() {
        match tokens.next() {
            Some((_, "JOIN")) => {}
            Some((_, "GROUP" | "ORDER")) if matches!(tokens.next(), Some((_, "BY"))) => {}
            _ => return false,
        }
    }
    identifiers(tokens, empty)
}

fn cte_header<'a>(
    tokens: &mut std::iter::Peekable<impl Iterator<Item = Token<'a>>>,
    sqlite: bool,
) -> bool {
    if !matches!(tokens.next(), Some((_, t)) if identifier(t)) {
        return false;
    }
    if matches!(tokens.peek(), Some((_, "("))) && !identifiers(tokens, false) {
        return false;
    }
    if !matches!(tokens.next(), Some((_, "AS"))) {
        return false;
    }
    if sqlite {
        if tokens.next_if(|&(_, t)| t == "NOT").is_some() {
            return matches!(tokens.next(), Some((_, "MATERIALIZED")))
                && matches!(tokens.peek(), Some((_, "(")));
        }
        tokens.next_if(|&(_, t)| t == "MATERIALIZED");
    }
    matches!(tokens.peek(), Some((_, "(")))
}

fn checked_read<'s>(
    sql: &'s str,
    sqlite: bool,
    extended: bool,
    mcp_database: Option<&str>,
) -> Checked<ReadSql<'s>> {
    let desktop_mysql = extended && !sqlite;
    let Scanned {
        sql: normalized,
        upper,
        comments,
        bindings,
    } = statement(sql, sqlite, Purpose::Read)?;
    let mut read = ReadSql {
        sql: normalized,
        sqlite,
        features: Vec::new(),
        bindings,
    };
    let text = std::str::from_utf8(&upper).map_err(|_| ReadIssue::at(sql, 0, Reason::Symbol))?;
    let mut words = read_tokens(text, sqlite).peekable();
    let first_byte = words.peek().map_or(0, |t| t.0);
    let invalid = |reason| ReadIssue::at(sql, first_byte, reason);
    // 最长的固定 SHOW 形式有七个词，再取一词以拒绝额外后缀。
    let head: Vec<_> = words.clone().take(8).map(|t| t.1).collect();
    let first = head.first().copied().unwrap_or("");
    if comments
        && !matches!(first, "SELECT" | "WITH" | "EXPLAIN")
        && !(desktop_mysql && matches!(first, "SHOW" | "DESC" | "DESCRIBE"))
    {
        return Err(invalid(Reason::Metadata));
    }
    if desktop_mysql && first == "SHOW" {
        let filtered = head.strip_suffix(&["LIKE", "QUOTED TEXT"]).unwrap_or(&head);
        match filtered {
            ["SHOW", "STATUS" | "VARIABLES"]
            | ["SHOW", "SESSION" | "GLOBAL", "STATUS" | "VARIABLES"]
            | ["SHOW", "TABLE", "STATUS"] => return Ok(read),
            ["SHOW", "TABLE", "STATUS", "FROM" | "IN", db] if identifier(db) => return Ok(read),
            _ => (),
        }
    }
    match head.as_slice() {
        ["SHOW", "CREATE", "DATABASE" | "SCHEMA", db]
        | [
            "SHOW",
            "CREATE",
            "DATABASE" | "SCHEMA",
            "IF",
            "NOT",
            "EXISTS",
            db,
        ] if desktop_mysql && identifier(db) => return Ok(read),
        ["SHOW", "PROCESSLIST"] | ["SHOW", "FULL", "PROCESSLIST"] if desktop_mysql => {
            return Ok(read);
        }
        [
            "SHOW",
            "CREATE",
            "PROCEDURE" | "FUNCTION" | "TRIGGER" | "EVENT",
            "QUOTED ID",
            ".",
            "QUOTED ID",
        ] if desktop_mysql => return Ok(read),
        ["SHOW", "CREATE", "TABLE" | "VIEW", ..] => {}
        [
            "SHOW",
            "DATABASES" | "TABLES" | "FULL" | "COLUMNS" | "INDEX" | "INDEXES" | "KEYS" | "FIELDS",
            ..,
        ] => {}
        ["SHOW", ..] => return Err(invalid(Reason::Metadata)),
        ["EXPLAIN", "QUERY", "PLAN", "SELECT" | "WITH", ..]
        | ["EXPLAIN", "SELECT" | "WITH", ..] => {}
        [
            "EXPLAIN",
            "FORMAT",
            "=",
            "JSON" | "TREE" | "TRADITIONAL",
            "SELECT" | "WITH",
            ..,
        ] if !sqlite => {}
        [
            "EXPLAIN" | "DESC" | "DESCRIBE",
            "EXTENDED",
            "SELECT" | "WITH",
            ..,
        ] if desktop_mysql => {}
        ["EXPLAIN", ..] | ["DESC" | "DESCRIBE", "EXTENDED", "SELECT" | "WITH", ..] => {
            let skip = match head.as_slice() {
                ["EXPLAIN", "QUERY", "PLAN", ..] if sqlite => 3,
                _ => 1,
            };
            let pos = words.nth(skip).map_or(first_byte, |t| t.0);
            return Err(ReadIssue::at(sql, pos, Reason::Plan));
        }
        ["SELECT" | "DESCRIBE" | "DESC" | "WITH", ..] => {}
        _ => return Err(invalid(Reason::Statement)),
    }
    let mut previous = ["", ""];
    let mut last_byte = first_byte;
    let mut aliases = Vec::new();
    let mut in_keys = false;
    // GROUPING 在 ORDER BY 中的版本门槛更高，嵌套表达式继承它，子查询独立判断。
    let mut order_by = false;
    let mut in_from = false;
    let mut before_select = true;
    let mut frames = Vec::new();
    let mut container = "";
    while let Some((pos, t)) = words.next() {
        let [qualifier, last] = previous;
        let alias_position = in_keys && matches!(last, "BY" | "," | "HAVING" | "AND" | "OR" | "(");
        let issue = |reason| ReadIssue::at(sql, pos, reason);
        // 子查询、逗号连接与 TABLE 查询也能直接读取表。列、别名、注释不是表来源。
        let source = matches!(last, "FROM" | "JOIN" | "STRAIGHT_JOIN" | "TABLE")
            || (in_from && matches!(last, "," | "("));
        if let Some(database) = mcp_database
            && source
            && process_reference(sql, database, (pos, t), words.clone())
        {
            return Err(issue(Reason::ProcessData));
        }
        match t {
            "FORCE" | "USE" | "IGNORE"
                if !sqlite && matches!(words.peek(), Some((_, "INDEX" | "KEY"))) =>
            {
                if last == "." || !index_hint(&mut words, t == "USE") {
                    return Err(issue(Reason::IndexHint));
                }
                previous = ["", ")"];
                continue;
            }
            // WITH ROLLUP 也可能紧跟名为 plan、tree 等的字段。
            _ if (t == "WITH" && (before_select || last == "("))
                || (t == "," && last == "CTE END") =>
            {
                if t == "WITH" {
                    words.next_if(|&(_, w)| w == "RECURSIVE");
                }
                if !cte_header(&mut words, sqlite) {
                    return Err(issue(Reason::Cte));
                }
                previous = ["CTE", "AS"];
                continue;
            }
            "FROM" | "JOIN" | "STRAIGHT_JOIN" => in_from = true,
            "WHERE" | "GROUP" | "ORDER" if last != "." => in_from = false,
            "BY" if matches!(last, "GROUP" | "ORDER") => {
                in_keys = true;
                order_by = last == "ORDER";
            }
            "HAVING" if last != "." => {
                in_keys = true;
                order_by = false;
                in_from = false;
            }
            "SELECT" | "LIMIT" | "UNION" if last != "." => {
                if t == "SELECT" {
                    before_select = false;
                }
                in_keys = false;
                order_by = false;
                in_from = false;
            }
            ")" => {
                let (outer_keys, outer_order, outer_from, cte, outer) =
                    frames.pop().unwrap_or_default();
                container = outer;
                in_keys = outer_keys;
                order_by = outer_order;
                in_from = outer_from;
                if cte {
                    previous = ["", "CTE END"];
                    continue;
                }
            }
            "GRANTS" | "EVENTS" | "LOGS" | "VARIABLES"
                if matches!(first, "SELECT" | "WITH" | "EXPLAIN") && last == "AS" =>
            {
                if !aliases.contains(&t) {
                    aliases.push(t);
                }
            }
            _ if alias_position && aliases.contains(&t) => {}
            "FOR" if container == "COLUMNS" && matches!(words.peek(), Some((_, "ORDINALITY"))) => {}
            // 此处只区分关键字和函数调用；是否可用仍由下方的方言检查决定。
            "REPLACE" | "TRUNCATE" if matches!(words.peek(), Some((_, "("))) => {}
            "INSERT" | "UPDATE" | "DELETE" | "REPLACE" | "CREATE" | "DROP" | "ALTER"
            | "TRUNCATE" | "HANDLER" | "CALL" | "DO" | "PREPARE" | "EXECUTE" | "DEALLOCATE"
            | "ATTACH" | "DETACH" | "PRAGMA" | "GRANT" | "REVOKE" | "INTO" | "OUTFILE"
            | "DUMPFILE" | "FOR" | "LOCK" | "PROCEDURE" | "UNLOCK" | "LOAD" | "ANALYZE" | "SET"
            | "SLEEP" | "BENCHMARK" | "NEXTVAL" | "NEXT" | "SETVAL" | "PASSWORD" | "GLOBAL"
            | "PROCESSLIST" | "LOGS" | "EVENTS" | "VARIABLES" | "GRANTS" | "MASTER" | "REPLICA"
            | "SLAVE" | "PLUGIN" | "LOAD_FILE" | "GET_LOCK" | "RELEASE_LOCK"
                if !(first == "SHOW" && previous == ["", "SHOW"] && t == "CREATE") =>
            {
                return Err(issue(Reason::SideEffect));
            }
            "(" => {
                frames.push((
                    in_keys,
                    order_by,
                    in_from,
                    previous == ["CTE", "AS"],
                    container,
                ));
                let parent = container;
                container = last;
                // HAVING (alias > 0) 与 ORDER BY (alias) 仍在同一分组或排序表达式内。
                in_keys = alias_position;
                in_from = source;
                if qualifier == "." {
                    return Err(ReadIssue::at(sql, last_byte, Reason::QualifiedFunction));
                }
                let syntax = match last {
                    "COLUMNS"
                        if qualifier == "QUOTED TEXT"
                            && matches!(parent, "JSON_TABLE" | "COLUMNS") =>
                    {
                        true
                    }
                    "VARCHAR" | "DECIMAL" | "NUMERIC" | "VARBINARY" | "BINARY" | "TIME"
                    | "DATETIME"
                        if parent == "COLUMNS" && identifier(qualifier) =>
                    {
                        true
                    }
                    "FROM" | "JOIN" => matches!(words.peek(), Some((_, "SELECT" | "WITH"))),
                    "IN" | "WHERE" | "AND" | "OR" | "NOT" | "SELECT" | "AS" | "EXISTS" | "ON"
                    | "OVER" | "BY" | "HAVING" | "VALUES" | "DISTINCT" | "USING" | "WHEN"
                    | "THEN" | "ELSE" | "BETWEEN" | "XOR" => true,
                    "FILTER" => sqlite && matches!(words.peek(), Some((_, "WHERE"))),
                    "DECIMAL" | "CHAR" | "NUMERIC" | "TIME" | "DATETIME" | "BINARY"
                        if qualifier == "AS" =>
                    {
                        true
                    }
                    _ => false,
                };
                if !syntax && last.chars().next().is_some_and(word) {
                    match Feature::function(last, qualifier, order_by) {
                        Some(feature) if !sqlite => {
                            if !read.features.iter().any(|&(f, _)| f == feature) {
                                let position = sql[..last_byte].chars().count() + 1;
                                read.features.push((feature, position));
                            }
                        }
                        Some(Feature::Window | Feature::JsonShared | Feature::JsonPretty) => {}
                        None if builtin(last, sqlite, extended) => {}
                        _ => return Err(ReadIssue::at(sql, last_byte, Reason::Function)),
                    }
                }
            }
            _ => (),
        }
        last_byte = pos;
        previous = [last, t];
    }
    Ok(read)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn schema_escapes_follow_verified_sql_mode() {
        let sql = r"ALTER TABLE `sl\\ash` COMMENT='C:\\临时\\''x; DROP y; -- \\';";
        assert_eq!(schema_sql(sql, false).unwrap(), sql);
        assert_eq!(
            schema_sql(sql, true).unwrap(),
            r"ALTER TABLE `sl\\ash` COMMENT='C:\临时\''x; DROP y; -- \';"
        );
        for invalid in [
            r"ALTER TABLE t COMMENT='foo\';",
            "ALTER TABLE t COMMENT='bar'; DROP TABLE t;",
            "CREATE TABLE t (a TEXT) /*! ALTER */;",
            "CREATE TABLE t (a INT) COMMENT='x;",
            "UPDATE t SET x=1;",
        ] {
            assert!(schema_sql(invalid, true).is_err());
        }
    }

    #[test]
    fn transaction_targets_and_positional_bindings() {
        for (sql, sqlite, expected) in [
            (
                "/*?*/ INSERT INTO `app`.`Orders`(id,note) VALUES (?, 'x;?'),(?,?)",
                false,
                3,
            ),
            (
                "UPDATE Orders SET amount=amount-0.50 WHERE id IN (?,?)",
                false,
                2,
            ),
            ("UPDATE [Orders] SET label=? WHERE (id=? OR id=2)", true, 2),
            ("DELETE FROM \"Orders\" WHERE id=?; -- ?", true, 1),
            ("DELETE FROM Orders", false, 0),
        ] {
            let dml = transaction_dml(sql, sqlite, "app").unwrap_or_else(|| panic!("{sql}"));
            assert_eq!(dml.table, "Orders");
            assert_eq!(dml.bindings, expected);
        }
        for sql in [
            "BEGIN",
            "COMMIT",
            "ROLLBACK",
            "TRUNCATE TABLE t",
            "CREATE TABLE t(a INT)",
            "UPDATE t JOIN u ON t.id=u.id SET t.x=0",
            "UPDATE t,u SET t.x=1",
            "DELETE FROM t USING t,u",
            "DELETE FROM other.t",
            "UPDATE `other`.`t` SET a=?",
            "INSERT INTO t SELECT 1",
            "INSERT INTO t VALUES (?) ON DUPLICATE KEY UPDATE n=1",
            "UPDATE t SET a=(SELECT 1)",
            "UPDATE t SET x=other.f(?)",
            "DELETE FROM t WHERE `f`(?)",
            "UPDATE t SET x=next value for seq",
            "UPDATE t SET a=1; COMMIT",
            "UPDATE t SET a=1 /*! COMMIT */",
            "UPDATE t SET a=1 RETURNING *",
            "UPDATE t SET a=?2",
            "UPDATE t SET n=1 WHERE id=(WITH c AS (SELECT 1) SELECT * FROM c)",
        ] {
            assert!(transaction_dml(sql, false, "app").is_none(), "{sql}");
        }
        assert!(transaction_dml("UPDATE t SET x=1", false, "sys").is_none());
        let qualified = "UPDATE MAIN.Orders SET n=1 WHERE id=2";
        assert!(transaction_dml(qualified, true, "main").is_some());
        assert!(transaction_dml(qualified, false, "main").is_none());
        assert!(transaction_dml("DELETE FROM TEMP.Orders", true, "main").is_none());
        assert!(transaction_dml("DELETE FROM [sqlite_schema]", true, "main").is_none());
    }

    #[test]
    fn sql_writes_use_outer_statement_not_the_read_function_list() {
        for sql in [
            "INSERT INTO t(a,b) VALUES (?,?),(?,?) ON DUPLICATE KEY UPDATE b=VALUES(b)",
            "INSERT INTO t SELECT * FROM s",
            "REPLACE INTO t VALUES(?,?)",
            "UPDATE t JOIN s USING(id) SET t.x=TRUNCATE(s.n,2) WHERE s.id IN (1,2)",
            "UPDATE t SET directory=?,connection=? WHERE id=?",
            "UPDATE orders AS sys SET sys.status=? WHERE sys.id=?",
            "UPDATE orders AS sys SET sys.status=?, sys.note=COALESCE(sys.note,?) WHERE sys.id=?",
            "UPDATE orders sys JOIN items i ON COALESCE(i.id,sys.id)=sys.id SET sys.n=1 WHERE (sys.n=0)",
            "UPDATE orders AS sys SET n=(SELECT MAX(n) FROM items), note=sys.note WHERE sys.id=?",
            "INSERT INTO audit_log SELECT sys.id FROM orders AS sys JOIN items i ON sys.id=i.order_id",
            "CREATE TABLE items2 AS SELECT sys.id FROM orders sys JOIN items i ON sys.id=i.id",
            "UPDATE t AS `mysql` SET a=`mysql`.b WHERE `mysql`.id=?",
            "CREATE TABLE files (directory VARCHAR(100), connection VARCHAR(32))",
            "CREATE INDEX idx ON files(directory, connection)",
            "WITH c(n) AS (SELECT 1), d AS (SELECT 2) DELETE FROM t WHERE id IN (SELECT n FROM c)",
            "/* fixture */ CREATE TABLE t(a INT)",
            "CREATE UNIQUE INDEX i ON t(a)",
            "ALTER TABLE t ADD COLUMN d DATE",
            "DELETE FROM t WHERE n=?; -- end",
        ] {
            assert!(!write(sql, false, "app").unwrap().confirm, "{sql}");
        }
        for sql in [
            "TRUNCATE TABLE t",
            "DROP TABLE IF EXISTS t",
            "DROP INDEX i ON t",
            "ALTER TABLE t DROP COLUMN c",
            "ALTER TABLE t TRUNCATE PARTITION p",
            "DELETE FROM t /* WHERE id=1 */",
            "UPDATE t SET a='WHERE; DROP'",
            "UPDATE t SET n=(SELECT count(*) FROM s WHERE n>0)",
            "WITH c AS (SELECT * FROM s WHERE n=1) DELETE FROM t",
        ] {
            assert!(write(sql, false, "app").unwrap().confirm, "{sql}");
        }
        for sql in [
            "SELECT 1",
            "WITH c AS (SELECT 1) SELECT * FROM c",
            "START TRANSACTION",
            "UPDATE t SET c=1; DELETE FROM s",
            "/*! DELETE FROM t */ INSERT INTO t VALUES(1)",
            "DROP DATABASE app",
            "CREATE USER test",
            "GRANT SELECT ON t TO user",
            "CALL p()",
            "CREATE TABLE t(n int) DATA DIRECTORY='/tmp'",
            "ALTER TABLE t INDEX /* comment */ DIRECTORY '/tmp'",
            "CREATE TABLE t(n int) CONNECTION='fixture'",
            "ALTER TABLE t CONNECTION 'fixture'",
            "CREATE INDEX i ON sys.t(n)",
            "ALTER TABLE t RENAME TO mysql.t",
            "UPDATE t SET a=mysql.f(?) WHERE id=?",
            "UPDATE t SET a=1 WHERE sys.t.id=?",
            "UPDATE t, mysql.user SET t.a=1 WHERE t.id=?",
            "UPDATE t JOIN u ON t.id=u.id, sys.t AS other SET t.a=1 WHERE t.id=?",
            "UPDATE t SET a=COALESCE((SELECT n FROM sys.t),0) WHERE id=?",
            "INSERT INTO t SELECT * FROM (SELECT 1) s, mysql.user",
            "INSERT INTO t SELECT n FROM orders o JOIN sys.t s ON s.id=o.id",
            "INSERT INTO t SELECT n FROM orders o JOIN items i ON i.id=o.id, sys.t",
            "INSERT INTO t SELECT LOAD_FILE(?)",
            "INSERT INTO t VALUES (`LoAd_FiLe` /* comment */ (?))",
            r#"UPDATE t SET x="LOAD_FILE"(?) WHERE id=?"#,
            "UPDATE `mysql`.`user` SET n=3",
            "INSERT INTO t SELECT * FROM `Performance_schema`.threads",
            "CREATE TABLE t AS SELECT * FROM sys.session",
            "DELETE FROM t RETURNING n",
        ] {
            assert!(write(sql, false, "app").is_none(), "{sql}");
        }
        assert!(write("DELETE FROM user", false, "mysql").is_none());
        assert!(write("ATTACH 'x' AS db", true, "main").is_none());
    }

    #[test]
    fn write_sort_and_group_distinguish_aliases_from_system_schemas() {
        for sql in [
            "INSERT INTO audit_log SELECT sys.id FROM orders AS sys ORDER BY sys.id",
            "INSERT INTO audit_log SELECT `mysql`.id FROM orders AS `mysql` GROUP BY `mysql`.id",
            "INSERT INTO t SELECT sys.id FROM orders sys JOIN items i ON i.id=sys.id ORDER BY i.n, sys.id",
        ] {
            assert!(
                write(sql, false, "app").is_some_and(|p| !p.confirm),
                "{sql}"
            );
        }
        for sql in [
            "INSERT INTO t SELECT id FROM orders ORDER BY sys.t.id",
            "INSERT INTO t SELECT id FROM orders GROUP BY mysql.f(id)",
            "INSERT INTO t SELECT id FROM orders USE INDEX FOR ORDER BY (k), sys.t",
            "INSERT INTO t SELECT id FROM orders FORCE KEY FOR GROUP BY (k), mysql.t",
        ] {
            assert!(write(sql, false, "app").is_none(), "{sql}");
        }
    }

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
            // 两种引擎的版本查询也属于普通读取；管理报告本身始终要求整句匹配。
            let version = sql.starts_with("SELECT ");
            let standard = |sql: &str| {
                if sqlite {
                    sqlite_read(sql, false).is_ok()
                } else {
                    read(sql).is_ok()
                }
            };
            assert_eq!(standard(sql), version, "{sql}");
            assert_eq!(
                desktop_read(sql, sqlite).is_ok(),
                version
                    || matches!(
                        sql,
                        "SHOW FULL PROCESSLIST" | "SHOW GLOBAL STATUS" | "SHOW GLOBAL VARIABLES"
                    ),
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
                let plain_version = version && matches!(suffix, " /* note */" | " -- comment");
                assert_eq!(
                    desktop_read(&extended, sqlite).is_ok(),
                    plain_version
                        || (matches!(suffix, " /* note */" | " -- comment")
                            && matches!(
                                sql,
                                "SHOW FULL PROCESSLIST"
                                    | "SHOW GLOBAL STATUS"
                                    | "SHOW GLOBAL VARIABLES"
                            )),
                    "{extended}"
                );
                assert_eq!(standard(&extended), plain_version);
            }
        }
        for sql in [
            "SHOW GRANTS FOR CURRENT_USER()",
            "SHOW GRANTS FOR 'other'@'localhost'",
            "SHOW GLOBAL VARIABLES LIKE other()",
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
            "SHOW CREATE PROCEDURE `d`.`p` /*! ignored */",
            "SHOW CREATE USER `d`.`u`",
            "SELECT `d`.`f`()",
        ] {
            assert!(desktop_read(sql, false).is_err(), "{sql}");
        }
    }

    #[test]
    fn use_detection_never_grants_execution() {
        for sql in [
            "USE sales$2026",
            "/* route */ USE `a;b`; -- app",
            "use /* region */ 账单",
            "USE $foo",
        ] {
            assert!(use_statement(sql), "{sql}");
            assert!(desktop_read(sql, false).is_err());
            assert!(mcp_read(sql, "demo").is_err());
        }
        for sql in [
            "USEFUL sales",
            "USE db; DROP TABLE t",
            "USE",
            "SELECT 'USE sales'",
        ] {
            assert!(!use_statement(sql), "{sql}");
        }
    }

    #[test]
    fn desktop_show_filters_stay_out_of_mcp() {
        for sql in [
            "SHOW VARIABLES LIKE 'sql_mode'",
            "/* route */ SHOW GLOBAL STATUS LIKE 'Threads%'",
            "SHOW SESSION VARIABLES",
            "SHOW TABLE STATUS",
            "SHOW TABLE STATUS FROM `app` LIKE 't%'",
            "SHOW CREATE DATABASE IF NOT EXISTS app",
            "SHOW CREATE SCHEMA `app`",
            "SHOW PROCESSLIST /* note */",
            "SHOW FULL PROCESSLIST -- note",
            "SHOW CREATE PROCEDURE `d`.`p` /* note */",
            "DESCRIBE /* route */ `app`.`t`",
        ] {
            assert!(desktop_read(sql, false).is_ok(), "{sql}");
            assert!(desktop_read(sql, true).is_err(), "{sql}");
            assert!(mcp_read(sql, "app").is_err(), "{sql}");
        }
        for sql in [
            "SHOW VARIABLES LIKE f()",
            "SHOW GLOBAL STATUS LIKE 'a' INTO OUTFILE 'b'",
            "SHOW TABLE STATUS FROM db LIKE 't' suffix",
            "SHOW CREATE DATABASE d.extra",
            "SHOW CREATE DATABASE d; SET @x=2",
            "SHOW TABLE STATUS /*! WHERE 1 */",
        ] {
            assert!(desktop_read(sql, false).is_err(), "{sql}");
        }
    }

    #[test]
    fn versioned_builtins_require_the_execution_server() {
        let vocabulary = include_str!("../macOS/Query/SQLVocabulary.swift");
        for (name, version, sql) in [
            ("ANY_VALUE", (5, 7, 5), "SELECT ANY_VALUE(v) FROM t"),
            (
                "JSON_STORAGE_SIZE",
                (5, 7, 22),
                "SELECT JSON_STORAGE_SIZE(?)",
            ),
            (
                "JSON_STORAGE_FREE",
                (8, 0, 2),
                "SELECT JSON_STORAGE_FREE(j) FROM t",
            ),
            (
                "GROUPING",
                (8, 0, 1),
                "SELECT a, GROUPING(a,b) FROM t GROUP BY a,b WITH ROLLUP HAVING GROUPING(a) = 1",
            ),
            (
                "GROUPING",
                (8, 0, 12),
                "SELECT a FROM t GROUP BY a WITH ROLLUP ORDER BY IF(GROUPING(a),1,0)",
            ),
            ("IS_UUID", (8, 0, 0), "SELECT IS_UUID(?)"),
            ("UUID_TO_BIN", (8, 0, 0), "SELECT UUID_TO_BIN(?)"),
            ("BIN_TO_UUID", (8, 0, 0), "SELECT BIN_TO_UUID(?)"),
            ("REGEXP_LIKE", (8, 0, 4), "SELECT REGEXP_LIKE(v, ?) FROM t"),
            (
                "JSON_TABLE",
                (8, 0, 4),
                "SELECT * FROM JSON_TABLE(?, '$[*]' COLUMNS (n FOR ORDINALITY, v VARCHAR(40) PATH '$')) jt",
            ),
        ] {
            assert!(vocabulary.contains(name));
            for read in [mcp_read(sql, "app"), desktop_read(sql, false)] {
                let read = read.unwrap().into_owned();
                assert!(read.check_server(None).is_err(), "{name}");
                assert!(read.check_server(Some(((5, 7, 4), false))).is_err());
                assert!(read.check_server(Some((version, false))).is_ok());
                assert!(read.check_server(Some(((10, 5, 1), true))).is_err());
                assert_eq!(
                    read.check_server(Some(((10, 6, 0), true))).is_ok(),
                    name == "JSON_TABLE"
                );
            }
            assert!(sqlite_read(sql, false).is_err());
        }
        for sql in [
            "SELECT JSON_TABLE(1)",
            "SELECT columns(1)",
            "SELECT d.ANY_VALUE(1)",
            "SELECT * FROM JSON_TABLE(f(), '$' COLUMNS (v INT PATH '$')) j",
            "SELECT * FROM JSON_TABLE(?, '$' COLUMNS (v INT PATH '$')) j FOR UPDATE",
            "SELECT IS_UUID(LOAD_FILE('x'))",
            "SELECT app.JSON_STORAGE_SIZE(j) FROM t",
            "SELECT JSON_STORAGE_FREE(custom(j)) FROM t",
            "SELECT JSON_STORAGE_SIZE(LOAD_FILE('x'))",
            "SELECT JSON_STORAGE_SIZE(@@datadir)",
            "SELECT app.GROUPING(a) FROM t GROUP BY a WITH ROLLUP",
            "SELECT GROUPING(custom(a)) FROM t GROUP BY a WITH ROLLUP",
            "SELECT GROUPING(a) FROM t GROUP BY a WITH ROLLUP FOR UPDATE",
        ] {
            assert!(desktop_read(sql, false).is_err(), "{sql}");
            assert!(mcp_read(sql, "app").is_err(), "{sql}");
        }
    }

    #[test]
    fn json_storage_and_rollup_observe_branch_and_clause_boundaries() {
        for (sql, before, first) in [
            ("SELECT JSON_STORAGE_SIZE('{}')", (5, 7, 21), (5, 7, 22)),
            ("SELECT JSON_STORAGE_SIZE(j) FROM t", (8, 0, 1), (8, 0, 2)),
            ("SELECT JSON_STORAGE_FREE(j) FROM t", (8, 0, 1), (8, 0, 2)),
            (
                "SELECT a FROM t GROUP BY a WITH ROLLUP HAVING GROUPING(a)",
                (8, 0, 0),
                (8, 0, 1),
            ),
            (
                "SELECT GROUPING(a) FROM t GROUP BY a WITH ROLLUP ORDER BY (GROUPING(a))",
                (8, 0, 11),
                (8, 0, 12),
            ),
        ] {
            for read in [desktop_read(sql, false), mcp_read(sql, "app")] {
                let read = read.unwrap();
                let error = read.check_server(Some((before, false))).unwrap_err();
                assert_eq!(error.reason, Reason::FunctionVersion);
                assert!(read.check_server(Some((first, false))).is_ok(), "{sql}");
            }
        }
    }

    #[test]
    fn server_function_boundaries_and_backports() {
        for (names, mysql, maria) in [
            ("ROW_NUMBER LEAD", (8, 0, 2), (10, 2, 0)),
            (
                "REGEXP_INSTR REGEXP_SUBSTR REGEXP_REPLACE",
                (8, 0, 4),
                (10, 0, 5),
            ),
            (
                "JSON_EXTRACT JSON_SET JSON_MERGE JSON_ARRAY_INSERT",
                (5, 7, 8),
                (10, 2, 3),
            ),
            ("JSON_ARRAY_APPEND", (5, 7, 9), (10, 2, 3)),
            ("JSON_PRETTY", (5, 7, 22), (10, 4, 28)),
            (
                "JSON_MERGE_PATCH JSON_MERGE_PRESERVE",
                (5, 7, 22),
                (10, 2, 25),
            ),
            ("JSON_ARRAYAGG JSON_OBJECTAGG", (5, 7, 22), (10, 5, 0)),
            ("JSON_VALUE", (8, 0, 21), (10, 2, 3)),
            ("JSON_OVERLAPS", (8, 0, 17), (10, 9, 1)),
        ] {
            for name in names.split_whitespace() {
                let sql = format!("SELECT '汉', {name}(?)");
                for read in [mcp_read(&sql, "app"), desktop_read(&sql, false)] {
                    let read = read.unwrap().into_owned();
                    let err = read.check_server(None).unwrap_err();
                    assert_eq!(err.reason, Reason::FunctionVersion);
                    assert_eq!(err.position, 13);
                    for ((major, minor, patch), maria) in [(mysql, false), (maria, true)] {
                        let prev = if patch > 0 {
                            (major, minor, patch - 1)
                        } else {
                            (major, minor - 1, 99)
                        };
                        assert!(read.check_server(Some((prev, maria))).is_err(), "{name}");
                        assert!(
                            read.check_server(Some(((major, minor, patch), maria)))
                                .is_ok(),
                            "{name}"
                        );
                    }
                }
            }
        }
        for (name, maria, version, valid) in [
            ("JSON_MERGE_PATCH", true, (10, 3, 15), false),
            ("JSON_MERGE_PATCH", true, (10, 3, 16), true),
            ("JSON_MERGE_PATCH", true, (10, 4, 4), false),
            ("JSON_PRETTY", true, (10, 6, 11), false),
            ("JSON_PRETTY", true, (10, 6, 12), true),
            ("JSON_MERGE_PATCH", false, (8, 0, 2), false),
            ("JSON_MERGE_PATCH", false, (8, 0, 3), true),
            ("JSON_ARRAYAGG", false, (8, 0, 0), false),
        ] {
            let sql = format!("SELECT {name}(?)");
            let read = mcp_read(&sql, "app").unwrap();
            assert_eq!(
                read.check_server(Some((version, maria))).is_ok(),
                valid,
                "{name}"
            );
        }
        let mixed = mcp_read("SELECT JSON_LENGTH(?), JSON_VALUE(?, '$')", "app").unwrap();
        assert!(mixed.check_server(Some(((8, 0, 20), false))).is_err());
        assert!(mixed.check_server(Some(((8, 0, 21), false))).is_ok());
        assert!(
            sqlite_read("SELECT JSON_EXTRACT(?, '$')", false)
                .unwrap()
                .check_server(None)
                .is_ok()
        );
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
            "SHOW PROCESSLIST /* ignored */ KILL 1",
            "SHOW /*! FULL */ PROCESSLIST",
            "SHOW FULL PROCESSLIST -- extra\n; KILL 1",
            "KILL 123",
        ] {
            assert!(desktop_read(sql, false).is_err(), "{sql}");
            assert!(read(sql).is_err(), "{sql}");
        }
    }

    #[test]
    fn mcp_restricts_direct_process_sources_not_column_names() {
        for (db, sql) in [
            (
                "",
                "SELECT * FROM `InFoRmAtIoN_ScHeMa` /* source */ . `ProcessList`",
            ),
            ("", r#"SELECT * FROM "performance_schema"."threads""#),
            ("information_schema", "SELECT id FROM .`PROCESSLIST`"),
            ("PERFORMANCE_SCHEMA", "SELECT * FROM .threads"),
            (
                "performance_schema",
                "SELECT * FROM events_statements_history_long",
            ),
            (
                "performance_schema",
                "SELECT * FROM user_variables_by_thread",
            ),
            ("sys", "SELECT * FROM `x$session`"),
            (
                "app",
                "WITH q AS (SELECT * FROM sys.session) SELECT * FROM q",
            ),
            (
                "app",
                "EXPLAIN SELECT a.id FROM a JOIN performance_schema.threads t ON a.id=t.thread_id",
            ),
            (
                "app",
                "SELECT * FROM a STRAIGHT_JOIN information_schema.innodb_trx",
            ),
            (
                "app",
                "SELECT * FROM a JOIN b ON a.n=b.n, (sys.`x$processlist`)",
            ),
            ("sys", "SELECT * FROM (SELECT 1) a, session"),
            (
                "app",
                "SELECT * FROM a USE INDEX FOR ORDER BY (k), performance_schema.threads",
            ),
            ("app", "SELECT 1 UNION TABLE performance_schema.threads"),
            (
                "app",
                "SELECT * FROM (SELECT * FROM sys.innodb_lock_waits) t",
            ),
        ] {
            assert_eq!(
                mcp_read(sql, db).unwrap_err().reason,
                Reason::ProcessData,
                "{sql}"
            );
        }
        for (db, sql) in [
            ("app", "SELECT * FROM `PROCESSLIST`"),
            (
                "sys",
                "SELECT 'sys.session', 1 AS session /* FROM sys.session */",
            ),
            (
                "sys",
                "SELECT session, t.session FROM app.session t ORDER BY t.id, session",
            ),
            (
                "performance_schema",
                "SELECT `threads`, 1 AS threads FROM app.threads",
            ),
            (
                "performance_schema",
                "SELECT 'threads', \"threads\" FROM app.`a``b`",
            ),
            ("app", "WITH threads AS (SELECT 1) SELECT * FROM threads"),
            ("app", "SELECT sys.session FROM app.t sys"),
            ("app", "SELECT * FROM `sys.session`"),
            ("app", "SELECT * FROM information_schema.TABLES"),
        ] {
            assert_eq!(mcp_read(sql, db).unwrap().sql, sql, "{sql}");
        }
        assert!(desktop_read("SELECT * FROM performance_schema.threads", false).is_ok());
        assert!(sqlite_read("SELECT * FROM sys.session", false).is_ok());
        assert!(mcp_read("SHOW FULL PROCESSLIST", "app").is_err());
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
            read(" ; select 'a;''b', `c``d` ;; ").unwrap().sql,
            "select 'a;''b', `c``d`"
        );
        assert!(read("SELECT 1,2,3,4,5,6,7,8,9,10 FOR UPDATE").is_err());
        assert!(read("SELECT 1,2,3,db.count(1)").is_err());
        assert!(desktop_read("SHOW CREATE PROCEDURE `a`.`b` extra", false).is_err());
    }
    #[test]
    fn analytics_keep_engine_and_statement_boundaries() {
        for sql in [
            "SELECT UNIX_TIMESTAMP(), FROM_UNIXTIME(1700000000, '%Y-%m-%d %H:%i')",
            "SELECT HOUR(FROM_UNIXTIME(t)), COUNT(DISTINCT IF(ok=1,uid,NULL)) AS grants FROM t GROUP BY 1",
            "SELECT FLOOR(100*SUM(v)/COUNT(*)), GROUP_CONCAT(v ORDER BY v) AS events FROM t",
            "SELECT SUM(IF(v=1,1,0)) AS grants FROM (SELECT 1 AS v UNION ALL SELECT 0) a ORDER BY grants",
            "SELECT a.id FROM a JOIN (/* scope */ SELECT id FROM b) b ON b.id=a.id",
            "SELECT n AS day, COUNT(*) AS grants FROM seq GROUP BY n ORDER BY day, grants DESC",
            "SELECT n AS events, v FROM seq GROUP BY v, events ORDER BY SUM(v), events",
            "SELECT COUNT(*) AS grants FROM t ORDER BY (SELECT 0), grants DESC",
            "SELECT COUNT(*) AS events FROM t HAVING events > 0 ORDER BY (events)",
            "SELECT SUM(ok) AS grants, COUNT(*) AS events FROM t HAVING (events > 0 AND grants > 1)",
            "SELECT TIMESTAMPDIFF(DAY,DATE_SUB(CURDATE(),INTERVAL 1 DAY),NOW())",
            "EXPLAIN SELECT 1 AS /* comment */ grants",
        ] {
            assert_eq!(read(sql).unwrap().sql, sql);
            assert_eq!(desktop_read(sql, false).unwrap().sql, sql);
        }
        let lite = "SELECT strftime('%Y-%m-%d',datetime(?, 'unixepoch'))";
        assert!(sqlite_read(lite, false).is_ok());
        assert!(read(lite).is_err());
        assert!(sqlite_read("SELECT FROM_UNIXTIME(1)", false).is_err());
        for sql in [
            "SHOW GRANTS",
            "SHOW FULL PROCESSLIST",
            "SELECT * FROM information_schema.EVENTS",
            "SELECT app.UNIX_TIMESTAMP()",
            "SELECT db./* note */IF(1,2,3)",
            "SELECT 1 AS grants; SHOW GRANTS",
            "SELECT 1 AS grants INTO OUTFILE 'f'",
            "SELECT 1 AS grants FOR UPDATE",
            "SELECT IF(1,GET_LOCK('a',1),0)",
            "SELECT 1 AS grants()",
            "SELECT 1 AS grants, @@datadir",
            "SELECT * FROM (SELECT GET_LOCK('a', 1)) a",
            "SELECT * FROM t JOIN (SELECT 1 INTO OUTFILE 'f') a ON 1=1",
            "SELECT db.FROM(SELECT 1)",
            "SELECT * FROM t ORDER BY grants()",
            "SELECT n AS grants FROM t ORDER BY day, grants()",
            "SELECT n AS grants FROM t, grants",
            "SELECT n AS grants FROM t ORDER BY day, t.grants",
            "SELECT n AS grants FROM t ORDER BY COALESCE(day, grants)",
            "SELECT n AS grants FROM t, (SELECT n AS grants FROM u ORDER BY grants) a, grants",
            "SELECT n AS grants FROM t ORDER BY day, events",
            "SELECT COUNT(*) AS events FROM t HAVING logs > 1",
            "SELECT COUNT(*) AS events FROM t HAVING events() > 1",
            "SELECT COUNT(*) AS events FROM t HAVING (t.events > 1)",
            "SELECT COUNT(*) AS events FROM t HAVING (events > 1) FOR UPDATE",
        ] {
            assert!(read(sql).is_err(), "{sql}");
        }
    }

    #[test]
    fn shared_editor_functions_have_a_read_policy() {
        // 补全词条只在测试里用于发现遗漏，不能给运行中的客户端扩权。
        let vocabulary = include_str!("../macOS/Query/SQLVocabulary.swift");
        let (common, specific) = vocabulary.split_once("if db.lite {").unwrap();
        let names = |s: &'static str| {
            s.lines()
                .filter_map(|line| line.split_once("fn(\"")?.1.split_once('"').map(|s| s.0))
                .flat_map(str::split_ascii_whitespace)
        };
        assert!(names(common).any(|n| n == "COUNT"));
        for name in names(common) {
            for sqlite in [true, false] {
                assert!(
                    desktop_read(&format!("SELECT {name}(?)"), sqlite).is_ok(),
                    "{name} sqlite={sqlite}"
                );
            }
        }
        for name in [
            "DATABASE",
            "CURRENT_USER",
            "USER",
            "CONNECTION_ID",
            "VERSION",
            "SESSION_USER",
            "SYSTEM_USER",
            "SCHEMA",
        ] {
            assert!(names(specific).any(|n| n == name), "{name}");
            let sql = format!("SELECT {name}()");
            assert!(
                mcp_read(&sql, "app").is_ok() && sqlite_read(&sql, false).is_err(),
                "{name}"
            );
        }
        for name in [
            "SLEEP",
            "BENCHMARK",
            "GET_LOCK",
            "RELEASE_LOCK",
            "LAST_INSERT_ID",
            "NEXTVAL",
        ] {
            assert!(
                vocabulary.contains(name) && !builtin(name, false, false),
                "{name}"
            );
        }
    }

    #[test]
    fn mysql_environment_reads_are_expressions_not_statement_exceptions() {
        for sql in [
            "SELECT @@hostname, @@port, DATABASE(), CURRENT_USER()",
            "SELECT @@GLOBAL.hostname AS server_hostname, @@PORT AS server_port, DATABASE() AS current_database, CURRENT_USER() AS authenticated_user",
            "SELECT CURRENT_USER, CURRENT_USER(), USER(), SESSION_USER(), SYSTEM_USER(), CONNECTION_ID(), SCHEMA()",
            "SELECT @@version, @@version_comment, @@global.read_only, @@session.time_zone, @@system_time_zone",
            "SELECT @@session.autocommit, @@local.tx_isolation, @@transaction_isolation, @@session.transaction_read_only, @@tx_read_only",
            "SELECT @@character_set_client, @@character_set_connection, @@collation_connection, @@sql_mode",
            "SELECT @@session.character_set_server, @@session.collation_server, @@global.time_zone",
            "SELECT @@InnoDB_Page_Size, @@global.innodb_default_row_format, @@innodb_file_per_table, @@global.innodb_buffer_pool_size, @@max_connections, @@log_bin",
            "SELECT @@session.character_set_database, @@local.collation_database, @@default_storage_engine, @@global.max_allowed_packet, @@wait_timeout, @@interactive_timeout",
            "SELECT @@session.innodb_lock_wait_timeout, @@local.lock_wait_timeout, @@global.binlog_format, @@binlog_row_image",
            "/* route */ WITH env AS (SELECT @@HoStNaMe AS host) SELECT host, COALESCE(@@port, ?) FROM env",
            "EXPLAIN SELECT @@port WHERE @@global.port = ?",
            "SELECT 'x@y', '@@datadir', `user@host`, CURRENT_USER /* note */ ()",
        ] {
            assert_eq!(desktop_read(sql, false).unwrap().sql, sql);
            assert_eq!(mcp_read(sql, "app").unwrap().sql, sql);
            assert!(sqlite_read(sql, false).is_err(), "{sql}");
        }
        for expr in [
            "@user",
            "@x:=1",
            "@@",
            "@@hostname_extra",
            "@@port.name",
            "@@global.",
            "@@datadir",
            "@@global.secure_file_priv",
            "@@session.init_connect",
            "@@global.general_log_file",
            "@@session.hostname",
            "@@SESSION.innodb_page_size",
            "@@local.innodb_buffer_pool_size",
            "@@innodb_page_size_extra",
            "@@session.collation_database.other",
            "@@innodb_page_size := 4096",
            "@@session.wait_timeout:=1",
            "@@unknown.time_zone",
            "@@global.`hostname`",
            "@@port:=42",
        ] {
            let sql = format!("/* 中文 */ SELECT {expr}");
            let issue = mcp_read(&sql, "app").unwrap_err();
            assert_eq!(issue, desktop_read(&sql, false).unwrap_err());
            assert_eq!(
                issue.position,
                "/* 中文 */ SELECT ".chars().count() + 1,
                "{expr}"
            );
            assert_eq!(issue.reason, Reason::Variable, "{expr}");
        }
        for sql in [
            "SELECT @@port, app.current_user()",
            "SELECT @@hostname, unknown_fn()",
            "SELECT @@port, GET_LOCK('t', 1)",
            "SELECT @@version INTO OUTFILE 'file'",
            "SELECT @@read_only; UPDATE t SET a=1",
            "SELECT @@port FOR UPDATE",
            "SELECT @@hostname, LAST_INSERT_ID(1)",
            "SELECT @@port, @@global.datadir",
            "SELECT @@port, @user:=42",
            "SELECT @@port, `other`(?)",
            "SELECT @@port, SLEEP(1)",
        ] {
            assert!(desktop_read(sql, false).is_err(), "{sql}");
            assert!(mcp_read(sql, "app").is_err(), "{sql}");
        }
        assert!(mcp_read("SELECT @@port FROM performance_schema.threads", "app").is_err());
        assert!(write("INSERT INTO t SELECT @@hostname", false, "app").is_none());
        assert!(
            write(
                "UPDATE t SET a=@@session.time_zone WHERE id=?",
                false,
                "app"
            )
            .is_none()
        );
    }

    #[test]
    fn editor_and_mcp_read_the_same_analytics_without_rewriting() {
        for sql in [
            "SELECT DATABASE() AS db_name, NOW() AS db_time, UNIX_TIMESTAMP() AS db_epoch",
            "/*route=a*/ SELECT /*+ QUERY_TIMEOUT(1000000) */ DATE_FORMAT(FROM_UNIXTIME(p.ts),'%H') AS 小时, COUNT(DISTINCT p.uid) FROM periods AS p FORCE INDEX (idx_ts, `PRIMARY`) JOIN (SELECT id FROM awards USE KEY FOR JOIN (idx_id)) w ON w.id=p.id GROUP BY 小时",
            "WITH RECURSIVE seq(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM seq WHERE n<8), p(a,b) AS (SELECT n, n*n FROM seq) SELECT a,SUM(b) OVER (ORDER BY a) FROM p",
            "SELECT * FROM orders USE INDEX () IGNORE KEY FOR ORDER BY (i1) FORCE INDEX FOR GROUP BY (i2) GROUP BY id",
            "EXPLAIN FORMAT=JSON WITH t(x) AS (SELECT COUNT(*) FROM a FORCE INDEX FOR JOIN (ix)) SELECT x FROM t",
            "SELECT ROW_NUMBER() OVER (PARTITION BY uid ORDER BY created), REPLACE(label, 'x','y'), TRIM(CAST(v AS CHAR(24))) FROM t",
            "SELECT DATE_ADD(?, INTERVAL 1 HOUR), TIME_FORMAT(TIMEDIFF(NOW(), ?), '%H:%i')",
            "SELECT TRUNCATE(AVG(value), 2), BIT_OR(flags), LOG10(100), POW(2,3) FROM t",
            "SELECT JSON_UNQUOTE(JSON_EXTRACT(JSON_SET('{}', '$.n', 1), '$.n')), JSON_DEPTH('{}')",
            "SELECT REVERSE(HEX(UNHEX('61'))), REGEXP_REPLACE('abc', 'a', 'A'), DAYNAME(CURDATE())",
            "SELECT ST_AsText(POINT(1,2)), ST_Distance(POINT(1,2), POINT(3,4))",
            "SELECT t.plan, COUNT(*) FROM t GROUP BY t.plan WITH ROLLUP",
            "EXPLAIN FORMAT=TREE SELECT t.tree, SUM(n) FROM t GROUP BY t.tree WITH ROLLUP",
            "WITH quoted(quoted) AS (SELECT 42) SELECT quoted FROM quoted",
        ] {
            assert_eq!(read(sql).unwrap().sql, sql);
            assert_eq!(desktop_read(sql, false).unwrap().sql, sql);
        }
        for sql in [
            r#"WITH "recent" AS (SELECT 1 AS n) SELECT n FROM "recent""#,
            r#"WITH "x"("n") AS (SELECT 1) SELECT "n" FROM "x""#,
            "WITH [with]([group]) AS (SELECT 42) SELECT [group] FROM [with]",
            "SELECT [a;-- DELETE] FROM [测试]",
            "WITH x(v) AS NOT MATERIALIZED (SELECT 1) SELECT sum(v) FILTER (WHERE v>0) FROM x",
            "SELECT json_group_array(value) FROM json_each(json_set('{}', '$.n', 2))",
            "SELECT sqlite_version(), quote('x'), printf('%d', 1), typeof(1), likelihood(1, 0.5)",
            "SELECT 'C:\\files\\data', sqlite_version(), printf('%d', 1), typeof(1)",
        ] {
            assert_eq!(sqlite_read(sql, false).unwrap().sql, sql);
            assert_eq!(desktop_read(sql, true).unwrap().sql, sql);
            assert!(read(sql).is_err());
        }
    }

    #[test]
    fn hints_and_cte_lists_never_hide_other_expressions() {
        for (sql, reason) in [
            ("SELECT * FROM t FORCE INDEX ()", Reason::IndexHint),
            ("SELECT * FROM t USE KEY FOR UPDATE (i)", Reason::IndexHint),
            ("SELECT * FROM t IGNORE INDEX (x,)", Reason::IndexHint),
            ("SELECT * FROM t FORCE INDEX (db.i)", Reason::IndexHint),
            ("SELECT * FROM t FORCE INDEX (other(x))", Reason::IndexHint),
            (
                "SELECT * FROM t FORCE INDEX (x) FOR UPDATE",
                Reason::SideEffect,
            ),
            ("WITH x(f()) AS (SELECT 1) SELECT * FROM x", Reason::Cte),
            (
                "WITH x(a) AS (SELECT 1), y(b) AS (SELECT other()) SELECT * FROM y",
                Reason::Function,
            ),
            ("WITH x(a) AS (SELECT 1) DELETE FROM t", Reason::SideEffect),
            ("WITH 'x' AS (SELECT 1) SELECT * FROM x", Reason::Cte),
            (
                "SELECT * FROM (WITH x AS (SELECT 1) DELETE FROM t) y",
                Reason::SideEffect,
            ),
            ("SELECT 1 INTO OUTFILE 'a'", Reason::SideEffect),
            (
                "EXPLAIN FORMAT=JSON SELECT s.COUNT(1)",
                Reason::QualifiedFunction,
            ),
            ("SELECT `other`(1)", Reason::Function),
            ("SELECT FILTER(1)", Reason::Function),
            ("SELECT sqlite_version()", Reason::Function),
            ("SELECT @a:=1", Reason::Variable),
            ("EXPLAIN ANALYZE SELECT 1", Reason::Plan),
            ("SELECT 1; DROP TABLE x", Reason::MultipleStatements),
        ] {
            let issue = read(sql).unwrap_err();
            assert_eq!(issue.reason, reason, "{sql}");
            assert_eq!(desktop_read(sql, false), Err(issue), "{sql}");
        }
        for sql in [
            "SELECT [unknown](1)",
            "SELECT [x]] FROM t",
            "SELECT [x]; DELETE FROM t",
            "SELECT [unfinished",
        ] {
            assert!(sqlite_read(sql, false).is_err(), "{sql}");
        }
        let issue = read("/* 测试 */ SELECT 未知('secret')").unwrap_err();
        assert_eq!(issue.reason, Reason::Function);
        assert_eq!(issue.position, "/* 测试 */ SELECT ".chars().count() + 1);
        assert!(!issue.to_string().contains("未知") && !issue.to_string().contains("secret"));
    }

    #[test]
    fn query_comments_and_hints_reach_the_driver_intact() {
        for sql in [
            "/*trace_id=abc*/ SELECT /*+ QUERY_TIMEOUT(1000000) READ_CONSISTENCY(WEAK) */ 1",
            "SELECT /*+ MAX_EXECUTION_TIME(1000) */ DATABASE()",
            "-- 说明：' ; DELETE FROM a\r\nWITH t AS (SELECT 1) SELECT * FROM t",
            "SELECT 1 # 笔记 ; ' /* */\n + 2",
            "SELECT '/* not a hint */', 'a;--b', '/*! text */', `#` /* note */",
            "SELECT 1 /* ordinary */ + 2 -- OK",
            "SELECT 1--2",
        ] {
            assert_eq!(read(sql).unwrap().sql, sql);
            assert_eq!(desktop_read(sql, false).unwrap().sql, sql);
        }
        for (sql, expected) in [
            (
                "EXPLAIN /* 路由 */ SELECT 1; -- 末尾",
                "EXPLAIN /* 路由 */ SELECT 1  -- 末尾",
            ),
            (
                "SELECT ';';/* x;y */; -- 追踪;\n",
                "SELECT ';' /* x;y */  -- 追踪;",
            ),
            ("SELECT 1 -- a;\n;# b;", "SELECT 1 -- a;\n # b;"),
        ] {
            assert_eq!(read(sql).unwrap().sql, expected);
            assert_eq!(desktop_read(sql, false).unwrap().sql, expected);
            assert_eq!(read(expected).unwrap().sql, expected);
        }
        assert!(sqlite_read("SELECT 1--note ;\n + 2", false).is_ok());
        assert!(sqlite_read("SELECT 1 # note", false).is_err());
        assert!(read("SELECT 1--2; SELECT 2").is_err());
    }

    #[test]
    fn comments_do_not_hide_unchecked_operations() {
        for sql in [
            "/* nothing */",
            "-- only",
            "SELECT /* missing",
            "SELECT 1 /*/",
            "SELECT 1 /*! + 2 */",
            "SELECT /*M!100100 1 */ 1",
            "SELECT /*m! 1 */ 2",
            "/* trace */ UPDATE t SET v=1",
            "SELECT 1; /* ; */ DELETE FROM t",
            "SELECT 1; -- note\n SELECT 2",
            "SELECT 1 /* note */ FOR UPDATE",
            "SELECT other/**/(1)",
            "SELECT db./* note */COUNT(1)",
            "SELECT 1 /* note */ INTO OUTFILE 'f'",
            "EXPLAIN /*+ TRACE */ ANALYZE SELECT 1",
            "SELECT 'unfinished -- x",
            "SELECT 1 /*\0*/",
            "SELECT 1 -- ok\n; SELECT 2",
        ] {
            assert!(read(sql).is_err(), "{sql}");
            assert!(desktop_read(sql, false).is_err(), "{sql}");
            assert!(sqlite_read(sql, false).is_err(), "{sql}");
        }
    }

    #[test]
    fn generated_columns_require_fixed_sqlite_metadata_or_desktop() {
        let query = "SELECT name,hidden FROM pragma_table_xinfo('t')";
        assert!(desktop_read(query, true).is_ok());
        assert!(sqlite_read(query, true).is_ok());
        assert!(sqlite_read(query, false).is_err());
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
