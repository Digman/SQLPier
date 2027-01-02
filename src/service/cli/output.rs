use super::*;
use std::fmt::Write as _;
use unicode_segmentation::UnicodeSegmentation;
use unicode_width::UnicodeWidthStr;

#[derive(Clone, Copy, PartialEq)]
pub(super) enum Format {
    Table,
    Json,
    Markdown,
}

impl Format {
    pub(super) fn name(self) -> &'static str {
        match self {
            Self::Table => "table",
            Self::Json => "json",
            Self::Markdown => "markdown",
        }
    }

    pub(super) fn parse(word: &str) -> Result<Self> {
        match word {
            "json" => Ok(Self::Json),
            "table" => Ok(Self::Table),
            "markdown" => Ok(Self::Markdown),
            _ => bail!("Expected table, json or markdown"),
        }
    }
}

pub(super) fn failure(e: &anyhow::Error, format: Format) {
    let mut details = e
        .downcast_ref::<Failure>()
        .map(|e| e.0.clone())
        .unwrap_or_else(|| json!({"code":"cli_error","message":e.to_string()}));
    details["version"] = json!(1);
    if format == Format::Json {
        let _ = writeln!(io::stderr(), "{details}");
    } else {
        let _ = writeln!(io::stderr(), "{}", visible(&e.to_string(), false));
    }
}

pub(super) fn line(out: &mut impl Write, data: &Value) -> Result<()> {
    serde_json::to_writer(&mut *out, data)?;
    writeln!(out)?;
    out.flush()?;
    Ok(())
}

// Previews and receipts always use line(), even when a human confirms them.
fn json_result(out: &mut io::StdoutLock<'_>, data: &Value) -> Result<()> {
    if !out.is_terminal() {
        return line(out, data);
    }
    let mut buffer = io::BufWriter::new(out);
    serde_json::to_writer_pretty(&mut buffer, data)?;
    writeln!(buffer)?;
    buffer.flush()?;
    Ok(())
}

/// Workspace leases, raw saved profiles and transient read handles stay private.
pub(super) fn write(data: Value, format: Format) -> Result<()> {
    render(data, format, false)
}

pub(super) fn render(mut data: Value, format: Format, interactive_list: bool) -> Result<()> {
    let mut out = io::stdout().lock();
    ensure!(data.is_object(), "Invalid service response");
    if data["preview"] == false {
        data["version"] = json!(1);
        if line(&mut out, &data).is_err() {
            // If the consumer closed stdout after the preview, preserve the
            // verified commit in the error response. Never retry the request.
            data["code"] = json!("receipt_delivery_failed");
            data["message"] = json!(
                "Operation succeeded. Could not deliver the receipt on stdout. Do not retry."
            );
            data["phase"] = json!("delivery");
            data["retryable"] = json!(false);
            return Err(Failure(data).into());
        }
        return Ok(());
    }
    if data.get("connections").is_none() && data.get("rows").is_none() {
        data["version"] = json!(1);
        return if format == Format::Json {
            json_result(&mut out, &data)
        } else {
            structured(&mut out, &data, format == Format::Markdown)
        };
    }
    let more = data["hasMore"] == true;
    let clipped = data["sourceTruncated"] == true || (!more && data["truncated"] == true);
    let connections = data.get("connections").is_some();
    let key = if connections { "connections" } else { "rows" };
    let count = data[key].as_array().context("Missing rows")?.len();
    let mut result = json!({"version":1,"count":count,"hasMore":more,"sourceTruncated":clipped,
        "truncated":more||clipped,"nextOffset":data["nextOffset"]});
    result[key] = data[key].take();
    // Interactive queries use the desktop page format.
    if let Some(ms) = data["ms"].as_u64() {
        result["elapsedMs"] = ms.into();
    }
    for name in [
        "task",
        "done",
        "timing",
        "resultIndex",
        "index",
        "sample",
        "direction",
        "offset",
        "limit",
        "cachedRows",
        "status",
        "elapsedMs",
        "transactionActive",
        "autoCommit",
        "sessionDatabase",
    ] {
        if let Some(v) = data.get_mut(name) {
            result[name] = v.take();
        }
    }
    if !connections {
        if data["columns"].as_array().is_some_and(Vec::is_empty) && data["affected"].is_u64() {
            result["affectedRows"] = data["affected"].take();
        }
        result["columns"] = data["columns"].take();
        result["redactedColumns"] = data
            .get_mut("redactedColumns")
            .map(Value::take)
            .unwrap_or_else(|| json!([]));
        // These paths bypass table(), which validates its own inputs.
        if format == Format::Json || result["affectedRows"].is_u64() {
            table_data(&result)?;
        }
    }
    if format == Format::Json {
        return json_result(&mut out, &result);
    }
    let pretty = format == Format::Table && out.is_terminal();
    if connections {
        let saved = result["connections"].as_array().unwrap();
        // Detailed connection commands must keep all revision and permission fields.
        if pretty
            && let [one] = saved.as_slice()
            && one.get("revision").is_some()
        {
            return structured(&mut out, one, false);
        }
        let (columns, rows) = connection_rows(saved, pretty, interactive_list);
        result["columns"] = columns;
        result["rows"] = rows;
    }
    if let Some(affected) = result["affectedRows"].as_u64() {
        if pretty {
            row_count(&mut out, affected, " affected", &result)?;
        } else {
            writeln!(out, "{affected} row(s) affected")?;
        }
    } else {
        table(&mut out, &result, format == Format::Markdown)?;
        // GFM treats the first line after a table as another row, even without pipes.
        if format == Format::Markdown
            && (result["task"].is_string() || result.get("timing").is_some())
        {
            writeln!(out)?;
        }
    }
    if let Some(task) = result["task"].as_str() {
        writeln!(out, "Task {}", visible(task, format == Format::Markdown))?;
    }
    if let Some(timing) = result.get("timing") {
        writeln!(
            out,
            "Timing {}",
            visible(&timing.to_string(), format == Format::Markdown)
        )?;
    }
    page_status(&mut out, &result, interactive_list)?;
    if result["redactedColumns"]
        .as_array()
        .is_some_and(|a| !a.is_empty())
    {
        writeln!(out, "\nSome columns were redacted.")?;
    }
    out.flush()?;
    Ok(())
}

// Cached pages and source truncation are independent, including for a deferred batch result.
fn page_status(out: &mut impl Write, result: &Value, interactive_list: bool) -> Result<()> {
    if result["hasMore"] == true {
        if interactive_list {
            writeln!(out, "\nMore rows available. Continue with \\more.")?;
        } else {
            let message = if result["deferred"] == true {
                "Result deferred."
            } else {
                "More rows available."
            };
            write!(out, "\n{message} Continue with")?;
            if let Some(index) = result["index"].as_u64() {
                write!(out, " --result-index {index}")?;
            }
            writeln!(out, " --offset {}.", result["nextOffset"])?;
        }
    }
    if result["sourceTruncated"] == true {
        writeln!(out, "\nResult truncated at the source.")?;
    }
    Ok(())
}

pub(super) fn structured(out: &mut impl Write, result: &Value, markdown: bool) -> Result<()> {
    if let Some(items) = result["queries"].as_array() {
        let names = [
            "task",
            "action",
            "connection",
            "age",
            "done",
            "count",
            "error",
        ];
        let rows: Vec<_> = items
            .iter()
            .map(|item| names.iter().map(|key| &item[*key]).collect::<Vec<_>>())
            .collect();
        table(out, &json!({"columns":names,"rows":rows}), markdown)?;
    } else {
        let values: Vec<_> = result
            .as_object()
            .unwrap()
            .iter()
            .filter(|(key, _)| !matches!(key.as_str(), "version" | "results"))
            .map(|(key, value)| json!([key, value]))
            .collect();
        table(
            out,
            &json!({"columns":["field","value"],"rows":values}),
            markdown,
        )?;
        if let Some(sets) = result["results"].as_array() {
            for set in sets {
                writeln!(out, "\nResult {} ({})", set["index"], set["status"])?;
                if set.get("rows").is_some() {
                    table(out, set, markdown)?;
                }
                page_status(out, set, false)?;
            }
        }
    }
    out.flush()?;
    Ok(())
}

pub(super) fn visible(text: &str, markdown: bool) -> String {
    let mut out = String::with_capacity(text.len());
    for ch in text.chars() {
        match ch {
            '\n' if markdown => out.push_str("<br>"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if c.is_control() => out.extend(c.escape_default()),
            '&' if markdown => out.push_str("&amp;"),
            '<' if markdown => out.push_str("&lt;"),
            '>' if markdown => out.push_str("&gt;"),
            '|' | '\\' | '*' | '_' | '[' | ']' | '~' if markdown => {
                out.push('\\');
                out.push(ch);
            }
            '`' if markdown => out.push_str("&#96;"),
            _ => out.push(ch),
        }
    }
    out
}

fn cell(value: &Value, markdown: bool) -> String {
    match value {
        Value::Null => "NULL".into(),
        Value::String(s) => visible(s, markdown),
        _ => visible(&value.to_string(), markdown),
    }
}

fn access(conn: &Value) -> &'static str {
    match (conn["locked"].as_bool(), conn["readOnly"].as_bool()) {
        (Some(true), Some(true)) => "locked, read-only",
        (Some(true), Some(false)) => "locked, read-write",
        (Some(false), Some(true)) => "read-only",
        (Some(false), Some(false)) => "read-write",
        _ => "unknown",
    }
}

fn connection_rows(saved: &[Value], pretty: bool, interactive: bool) -> (Value, Value) {
    let mut fields = if pretty {
        vec!["name", "environment", "engine", "database", "access", "id"]
    } else {
        vec![
            "id",
            "name",
            "environment",
            "engine",
            "database",
            "locked",
            "readOnly",
        ]
    };
    if interactive && (pretty || !saved.is_empty()) {
        fields.insert(0, "shortcut");
    }
    if let Some(first) = saved.first() {
        for key in [
            "revision",
            "viewRevision",
            "accessRevision",
            "mcp",
            "credentialCleanupRequired",
        ] {
            if first.get(key).is_some() {
                fields.push(key);
            }
        }
    }
    let columns = if pretty {
        let mut names = vec!["Name", "Env", "Engine", "Database", "Access", "ID"];
        if interactive {
            names.insert(0, "#");
        }
        json!(names)
    } else {
        json!(fields)
    };
    let rows = saved
        .iter()
        .map(|conn| {
            Value::Array(
                fields
                    .iter()
                    .map(|key| match *key {
                        "access" => json!(access(conn)),
                        key => conn[key].clone(),
                    })
                    .collect(),
            )
        })
        .collect();
    (columns, Value::Array(rows))
}

// Preserve complete IDs and access information when the table would wrap.
fn stacked_connections(out: &mut impl Write, saved: &[Value], columns: usize) -> Result<()> {
    for conn in saved {
        let prefix = conn
            .get("shortcut")
            .map_or(String::new(), |n| format!("{}  ", cell(n, false)));
        writeln!(out, "\n  {prefix}{}", cell(&conn["name"], false))?;
        let mut line = String::new();
        for item in [
            cell(&conn["environment"], false),
            cell(&conn["engine"], false),
            cell(&conn["database"], false),
            access(conn).into(),
        ] {
            if item.is_empty() {
                continue;
            }
            if !line.is_empty() {
                if 4 + line.width() + 5 + item.width() > columns {
                    writeln!(out, "    {line}")?;
                    line.clear();
                } else {
                    line.push_str("  /  ");
                }
            }
            line.push_str(&item);
        }
        writeln!(out, "    {line}\n    ID  {}", cell(&conn["id"], false))?;
    }
    writeln!(out)?;
    Ok(())
}

fn fields(
    out: &mut impl Write,
    labels: &[String],
    values: &[Value],
    longest: usize,
    available: usize,
) -> Result<()> {
    let indent = longest + 4;
    let limit = available.saturating_sub(indent).max(2);
    for (label, value) in labels.iter().zip(values) {
        let pad = longest - label.width();
        write!(out, "  {label}{:pad$}  ", "")?;
        let value = cell(value, false);
        let (mut start, mut used) = (0, 0);
        for (index, grapheme) in value.grapheme_indices(true) {
            let n = grapheme.width();
            if used + n > limit {
                write!(out, "{}\n{:indent$}", &value[start..index], "")?;
                start = index;
                used = 0;
            }
            used += n;
        }
        writeln!(out, "{}", &value[start..])?;
    }
    Ok(())
}

// Fall back to field/value pairs before allocating a rule or padding each row.
// Only wrap rendered text, leaving the original cell and machine formats intact.
fn stacked_rows(
    out: &mut impl Write,
    columns: &[Value],
    rows: &[Value],
    available: usize,
) -> Result<()> {
    let mut labels: Vec<_> = columns.iter().map(|v| cell(v, false)).collect();
    let mut longest = labels.iter().map(|s| s.width()).max().unwrap_or(0);
    // Very long SQL expressions can also be column names. Print these once,
    // using their ordinal numbers in each row, including repeated names.
    if rows.is_empty() || longest + 4 > available / 2 {
        labels = (1..=columns.len()).map(|i| format!("#{i}")).collect();
        longest = labels.last().map_or(0, String::len);
        writeln!(out, "\nColumns")?;
        fields(out, &labels, columns, longest, available)?;
    }
    for (index, row) in rows.iter().enumerate() {
        writeln!(out, "\nRow {}", index + 1)?;
        fields(out, &labels, row.as_array().unwrap(), longest, available)?;
    }
    Ok(())
}

fn table_data(result: &Value) -> Result<(&[Value], &[Value])> {
    let columns = result["columns"].as_array().context("Missing columns")?;
    let rows = result["rows"].as_array().context("Missing rows")?;
    ensure!(
        columns.iter().all(Value::is_string)
            && rows.iter().all(|r| r
                .as_array()
                .is_some_and(|cells| cells.len() == columns.len())),
        "Invalid result dimensions"
    );
    Ok((columns, rows))
}

fn table(out: &mut impl Write, result: &Value, markdown: bool) -> Result<()> {
    let (columns, rows) = table_data(result)?;
    let terminal = !markdown && io::stdout().is_terminal();
    let mut widths = vec![if terminal { 1 } else { 3 }; columns.len()];
    if !markdown {
        for row in std::iter::once(&result["columns"]).chain(rows) {
            for (i, value) in row.as_array().unwrap().iter().enumerate() {
                let size = cell(value, false).width();
                widths[i] = widths[i].max(if terminal { size } else { size.min(64) });
            }
        }
    }
    let mut rule = String::new();
    if terminal {
        let available = terminal::columns(libc::STDOUT_FILENO);
        let too_wide = 1 + widths.iter().sum::<usize>() + 3 * widths.len() > available;
        if let Some(saved) = result["connections"].as_array() {
            if saved.is_empty() {
                writeln!(out, "\nNo matching connections.\n")?;
                return Ok(());
            }
            if too_wide {
                return stacked_connections(out, saved, available);
            }
        } else if too_wide {
            stacked_rows(out, columns, rows, available)?;
            return row_count(out, rows.len() as u64, "", result);
        }
        rule.push('+');
        for w in &widths {
            rule.push_str(&"-".repeat(*w + 2));
            rule.push('+');
        }
        writeln!(out, "\n{rule}")?;
    }
    let mut buf = String::new();
    for (idx, row) in std::iter::once(&result["columns"]).chain(rows).enumerate() {
        buf.clear();
        buf.push('|');
        for (i, value) in row.as_array().unwrap().iter().enumerate() {
            let s = cell(value, markdown);
            let pad = if markdown {
                0
            } else {
                widths[i].saturating_sub(s.width())
            };
            write!(buf, " {s}{:pad$} |", "")?;
        }
        writeln!(out, "{buf}")?;
        if idx == 0 && terminal {
            writeln!(out, "{rule}")?;
        } else if idx == 0 {
            write!(out, "|")?;
            for w in &widths {
                write!(out, " {} |", "-".repeat(*w))?;
            }
            writeln!(out)?;
        }
    }
    if terminal {
        if !rows.is_empty() {
            writeln!(out, "{rule}")?;
        }
        row_count(out, rows.len() as u64, "", result)?;
    }
    Ok(())
}

fn row_count(out: &mut impl Write, count: u64, suffix: &str, result: &Value) -> Result<()> {
    let unit = if count == 1 { "row" } else { "rows" };
    write!(out, "{count} {unit}{suffix}")?;
    if let Some(ms) = result["elapsedMs"].as_u64() {
        write!(out, " ({}.{:03} sec)", ms / 1000, ms % 1000)?;
    }
    writeln!(out, "\n")?;
    Ok(())
}

#[test]
fn batch_output_distinguishes_cached_pages_from_source_truncation() -> Result<()> {
    for (offset, clipped) in [
        (Some(500), false),
        (None, true),
        (Some(12), true),
        (Some(0), false),
        (None, false),
    ] {
        let more = offset.is_some();
        let deferred = offset == Some(0);
        let batch = json!({"results":[{"index":2,"status":"success","deferred":deferred,
            "hasMore":more,"nextOffset":offset,"sourceTruncated":clipped,"truncated":more || clipped}]});
        for markdown in [false, true] {
            let mut out = Vec::new();
            structured(&mut out, &batch, markdown)?;
            let text = String::from_utf8(out)?;
            assert_eq!(text.contains("Result truncated at the source."), clipped);
            assert_eq!(text.contains("Result deferred."), deferred);
            assert_eq!(text.contains("--offset"), more);
            if let Some(n) = offset {
                assert!(text.contains(&format!("--result-index 2 --offset {n}.")));
            }
        }
    }
    Ok(())
}

#[test]
fn row_summary_distinguishes_subsecond_and_missing_timings() -> Result<()> {
    let mut out = Vec::new();
    row_count(&mut out, 122, "", &json!({"elapsedMs": 32}))?;
    row_count(&mut out, 1, " affected", &json!({"elapsedMs": 1005}))?;
    row_count(&mut out, 0, "", &json!({"elapsedMs": 0}))?;
    row_count(&mut out, 2, "", &json!({}))?;
    assert_eq!(
        String::from_utf8(out)?,
        "122 rows (0.032 sec)\n\n1 row affected (1.005 sec)\n\n0 rows (0.000 sec)\n\n2 rows\n\n"
    );
    Ok(())
}
