//! Human and machine database-copy entry points.
//! The CLI keeps both workspace bindings alive for the whole plan and receipt
//! lifecycle. The copy service revalidates the selection and owns all writes.
use super::*;
use crate::{db::copy::Spec, service::library::valid_saved_id};
use personal::{Binding, rpc as service};
use serde::{Deserialize, Serialize};
use shell::{Lines, check_interrupt};
use std::{
    collections::{BTreeMap, BTreeSet},
    thread,
    time::{Duration, Instant},
};
use uuid::Uuid;

const INPUT_BYTES: usize = mcp::REQUEST_BYTES as usize;
const CONFIRMATION_TOO_LARGE: &str = "copy_confirmation_too_large";

// Serde also accepts positional arrays for named structs. Copy options must
// be explicit keys, especially where an omitted field widens the table set.
#[derive(Serialize, PartialEq)]
struct Object<T>(T);

impl<'de, T: Deserialize<'de>> Deserialize<'de> for Object<T> {
    fn deserialize<D: serde::Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct Fields<T>(std::marker::PhantomData<T>);
        impl<'de, T: Deserialize<'de>> serde::de::Visitor<'de> for Fields<T> {
            type Value = Object<T>;

            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("a JSON object")
            }

            fn visit_map<M: serde::de::MapAccess<'de>>(
                self,
                map: M,
            ) -> Result<Self::Value, M::Error> {
                T::deserialize(serde::de::value::MapAccessDeserializer::new(map)).map(Object)
            }
        }
        d.deserialize_map(Fields(std::marker::PhantomData))
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Input {
    source_connection: String,
    target_connection: String,
    #[serde(default = "full")]
    mode: String,
    #[serde(default = "keep")]
    existing: String,
    #[serde(default = "skip")]
    conflict: String,
    #[serde(default)]
    create: bool,
    mappings: Vec<Object<MappingInput>>,
    #[serde(default)]
    confirm: bool,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct MappingInput {
    from: String,
    to: String,
    // Only omission means "all". An explicit null must never widen a selection.
    #[serde(
        default,
        deserialize_with = "tables",
        skip_serializing_if = "Option::is_none"
    )]
    tables: Option<Vec<String>>,
    #[serde(default)]
    except: Vec<String>,
    #[serde(default, deserialize_with = "conflicts")]
    conflicts: BTreeMap<String, String>,
}

fn full() -> String {
    "full".into()
}
fn keep() -> String {
    "keep".into()
}
fn skip() -> String {
    "skip".into()
}

fn tables<'de, D: serde::Deserializer<'de>>(d: D) -> Result<Option<Vec<String>>, D::Error> {
    Vec::<String>::deserialize(d).map(Some)
}

// A later duplicate must never replace a table's stop policy with update.
fn conflicts<'de, D: serde::Deserializer<'de>>(d: D) -> Result<BTreeMap<String, String>, D::Error> {
    struct Policies;
    impl<'de> serde::de::Visitor<'de> for Policies {
        type Value = BTreeMap<String, String>;

        fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
            f.write_str("one conflict policy per table")
        }

        fn visit_map<M: serde::de::MapAccess<'de>>(
            self,
            mut map: M,
        ) -> Result<Self::Value, M::Error> {
            let mut policies = BTreeMap::new();
            while let Some((name, rule)) = map.next_entry()? {
                if policies.insert(name, rule).is_some() {
                    return Err(serde::de::Error::custom("Duplicate table conflict policy"));
                }
            }
            Ok(policies)
        }
    }
    d.deserialize_map(Policies)
}

#[derive(Deserialize, Serialize, PartialEq)]
#[serde(deny_unknown_fields)]
struct Confirmation {
    confirmation: String,
    #[serde(default)]
    rebuild: Vec<Object<RebuildTarget>>,
}

#[derive(Deserialize, Serialize, PartialEq)]
#[serde(deny_unknown_fields)]
struct RebuildTarget {
    to: String,
    table: String,
}

fn binding(id: &str, all: &[Value]) -> Result<Binding> {
    let profile = all
        .iter()
        .find(|p| p["id"] == id)
        .ok_or_else(|| error("connection_not_found", "Unknown connection ID"))?;
    Binding::from_profile(profile)
}

fn selection(input: &Input) -> Result<Value> {
    ensure!(
        !input.confirm,
        "Confirm the preview with its one-time confirmation, not confirm=true"
    );
    ensure!(
        valid_saved_id(&input.source_connection) && valid_saved_id(&input.target_connection),
        "Expected saved connection IDs"
    );
    ensure!(
        input.source_connection != input.target_connection,
        "Source and target connections must differ"
    );
    let spec = json!({
        "source":input.source_connection, "target":input.target_connection,
        "mode":input.mode, "existing":input.existing, "conflict":input.conflict,
        "create":input.create, "mappings":input.mappings,
    });
    Spec::<String>::deserialize(&spec)
        .map_err(|_| anyhow::anyhow!("Invalid copy options. See sqlpier copy --help."))?
        .validate_input()
        .context("Invalid database mapping, table selection or copy policy")?;
    Ok(spec)
}

// Read only the first page while a copy is changing. A ready plan and a final
// receipt must be complete and internally consistent before being published.
fn status(job: &str, receipt: Option<&str>) -> Result<Value> {
    let page = |offset: usize| {
        let mut request = json!({"op":"copyStatus","job":job,"offset":offset});
        if let Some(id) = receipt {
            request["op"] = json!("copyReceipt");
            request["requestID"] = json!(id);
        } else {
            check_interrupt()?;
        }
        service(request)
    };
    let mut data = page(0)?;
    if matches!(data["phase"].as_str(), Some("planning" | "running")) {
        return Ok(data);
    }
    ensure!(data["offset"] == 0, "Invalid copy offset");
    let total = data["total"].as_u64().context("Missing copy total")? as usize;
    let mut items = data["items"].take();
    let rows = items.as_array_mut().context("Missing copy items")?;
    while rows.len() < total {
        let mut next = page(rows.len())?;
        ensure!(
            next["phase"] == data["phase"]
                && next["total"] == total
                && next["offset"] == rows.len(),
            "Copy status changed"
        );
        let chunk = next["items"].as_array_mut().context("Missing copy items")?;
        ensure!(!chunk.is_empty(), "Incomplete copy status");
        rows.append(chunk);
    }
    ensure!(rows.len() == total, "Inconsistent copy total");
    data["items"] = items;
    Ok(data)
}

fn wait_ready(job: &str) -> Result<Value> {
    loop {
        let data = status(job, None)?;
        match data["phase"].as_str() {
            Some("ready") => return Ok(data),
            Some("planning") => thread::sleep(Duration::from_millis(100)),
            Some("cancelled") => return Err(error("interrupted", "Copy planning cancelled")),
            Some("failed") => {
                return Err(error(
                    "copy_plan_failed",
                    data["error"].as_str().unwrap_or("Copy plan failed"),
                ));
            }
            _ => return Err(error("invalid_response", "Invalid copy plan state")),
        }
    }
}

fn ask(lines: &mut Lines, prompt: &str) -> Result<String> {
    let mut err = io::stderr().lock();
    write!(err, "{prompt}")?;
    err.flush()?;
    let line = lines
        .next(8192, None)?
        .ok_or_else(|| error("interrupted", "Copy cancelled"))?;
    Ok(line.trim().to_owned())
}

fn choose(lines: &mut Lines, prompt: &str, values: &[&str], default: usize) -> Result<String> {
    loop {
        let value = ask(lines, &format!("{prompt} [{}]: ", values[default]))?;
        let value = if value.is_empty() {
            values[default].into()
        } else {
            value
        };
        if values.iter().any(|v| *v == value) {
            return Ok(value);
        }
        eprintln!("Choose one of: {}", values.join(", "));
    }
}

fn interactive(lines: &mut Lines, all: &[Value]) -> Result<Input> {
    let mut sources = Vec::new();
    let mut targets = Vec::new();
    eprintln!("Saved connections (ID, name, environment):");
    for p in all {
        let id = p["id"].as_str().unwrap_or_default();
        if !valid_saved_id(id) || personal::sqlite(p) {
            continue;
        }
        sources.push(id);
        let readonly = p["readonly"] == true;
        if !readonly {
            targets.push(id);
        }
        eprintln!(
            "  {id}  {} [{}]{}",
            output::visible(p["name"].as_str().unwrap_or(""), false),
            output::visible(p["environment"].as_str().unwrap_or_default(), false),
            if readonly { " (source only)" } else { "" }
        );
    }
    ensure!(
        sources.len() >= 2 && !targets.is_empty(),
        "Copy requires two saved MySQL or MariaDB connections, including a writable target"
    );
    let source_connection = loop {
        let id = ask(lines, "Source connection ID: ")?;
        if sources.contains(&id.as_str()) && targets.iter().any(|target| *target != id) {
            break id;
        }
        eprintln!("Choose a listed source with a different writable target.");
    };
    let target_connection = loop {
        let id = ask(lines, "Target connection ID: ")?;
        if id != source_connection && targets.contains(&id.as_str()) {
            break id;
        }
        eprintln!("Choose a different, writable connection ID.");
    };
    let mode = choose(
        lines,
        "Mode (full/schema/data)",
        &["full", "schema", "data"],
        0,
    )?;
    let policies: &[&str] = if mode == "data" {
        &["keep", "skip"]
    } else {
        &["keep", "skip", "rebuild"]
    };
    let existing = choose(
        lines,
        &format!("Existing tables ({})", policies.join("/")),
        policies,
        0,
    )?;
    let conflict = choose(
        lines,
        "Conflict (skip/update/stop)",
        &["skip", "update", "stop"],
        0,
    )?;
    let create = mode != "data"
        && ask(lines, "Create missing databases? [y/N]: ")?.eq_ignore_ascii_case("y");
    let mut mappings = Vec::new();
    loop {
        let from = ask(lines, "Source database (empty to finish): ")?;
        if from.is_empty() {
            break;
        }
        let to = ask(lines, "Target database: ")?;
        let list = ask(
            lines,
            "Tables comma-separated; empty=all; prefix !=exclude: ",
        )?;
        let excluded = list.strip_prefix('!');
        let names: Vec<_> = excluded
            .unwrap_or(&list)
            .split(',')
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned)
            .collect();
        ensure!(list.is_empty() || !names.is_empty(), "Expected table names");
        let (tables, except) = if excluded.is_some() {
            (None, names)
        } else {
            ((!list.is_empty()).then_some(names), Vec::new())
        };
        mappings.push(Object(MappingInput {
            from,
            to,
            tables,
            except,
            conflicts: BTreeMap::new(),
        }));
        if !ask(lines, "Add another mapping? [y/N]: ")?.eq_ignore_ascii_case("y") {
            break;
        }
    }
    Ok(Input {
        source_connection,
        target_connection,
        mode,
        existing,
        conflict,
        create,
        mappings,
        confirm: false,
    })
}

// Stream a pretty-printed plan through serde once. Lines retains the second
// frame for confirmation and checks SIGINT while a partial line is pending.
fn request_input(lines: &mut Lines) -> Result<Input> {
    struct PlanReader<'a> {
        lines: &'a mut Lines,
        line: io::Cursor<Vec<u8>>,
        left: usize,
        failure: Option<anyhow::Error>,
    }
    impl Read for PlanReader<'_> {
        fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
            // serde_json may read again to finish a container after an error.
            // Once interrupted, never poll the still-open input pipe again.
            if self.failure.is_some() {
                return Ok(0);
            }
            if self.line.position() as usize == self.line.get_ref().len() && !buf.is_empty() {
                let mut line = match self.lines.next(self.left, None) {
                    Ok(Some(line)) => line.into_bytes(),
                    Ok(None) => return Ok(0),
                    Err(e) => {
                        self.failure = Some(e);
                        return Ok(0);
                    }
                };
                line.push(b'\n');
                self.left -= line.len();
                self.line = io::Cursor::new(line);
            }
            self.line.read(buf)
        }
    }
    let mut reader = PlanReader {
        lines,
        line: io::Cursor::default(),
        left: INPUT_BYTES + 1,
        failure: None,
    };
    let decoded =
        Object::<Input>::deserialize(&mut serde_json::Deserializer::from_reader(&mut reader));
    if let Some(e) = reader.failure {
        return Err(e);
    }
    let invalid = || {
        error(
            "invalid_arguments",
            "Invalid copy JSON. See sqlpier copy --help.",
        )
    };
    let Object(input) = decoded.map_err(|_| invalid())?;
    ensure!(
        reader.line.fill_buf()?.iter().all(u8::is_ascii_whitespace),
        invalid()
    );
    Ok(input)
}

fn display(data: &Value, format: Format) -> Result<()> {
    let out = &mut io::stdout().lock();
    match format {
        Format::Json => output::line(out, data),
        Format::Markdown => output::structured(out, data, true),
        Format::Table => {
            writeln!(
                out,
                "Copy {} -> {}   {}   {} / {} tables",
                data["sourceConnection"],
                data["targetConnection"],
                data["phase"],
                data["complete"],
                data["total"]
            )?;
            if data["phase"] == "ready" {
                writeln!(
                    out,
                    "Mode {}   Existing {}   Conflict {}   Create databases {}",
                    data["mode"], data["existing"], data["conflict"], data["create"]
                )?;
            }
            for item in data["items"].as_array().into_iter().flatten() {
                write!(
                    out,
                    "  {}.{} -> {}.{}  {}  conflict {}",
                    item["from"],
                    item["table"],
                    item["to"],
                    item["table"],
                    item["action"],
                    item["conflict"]
                )?;
                if item["createDatabase"] == true {
                    write!(out, "  create database")?;
                }
                if data["phase"] != "ready" {
                    write!(out, "  {}", item["report"])?;
                }
                writeln!(out)?;
            }
            if let Some(id) = data["requestID"].as_str() {
                writeln!(out, "Job {}   Request {id}", data["job"])?;
            }
            out.flush()?;
            Ok(())
        }
    }
}

fn rebuild_targets(data: &Value) -> Result<Vec<Object<RebuildTarget>>> {
    let items = data["items"].as_array().context("Missing copy plan")?;
    let mut rebuild = Vec::new();
    let mut seen = BTreeSet::new();
    let mut actionable = false;
    for item in items {
        let table = field(item, "table")?;
        let to = field(item, "to")?;
        field(item, "from")?;
        match field(item, "action")? {
            "skip" => continue,
            "rebuild" => {
                ensure!(seen.insert((to, table)), "Duplicate rebuild target");
                rebuild.push(Object(RebuildTarget {
                    to: to.to_owned(),
                    table: table.to_owned(),
                }));
            }
            "create" | "merge" => {}
            _ => bail!("Invalid copy action"),
        }
        actionable = true;
    }
    ensure!(
        data["destructive"] == !rebuild.is_empty() && data["actionable"] == actionable,
        "Inconsistent copy plan"
    );
    Ok(rebuild)
}

fn confirm(lines: &mut Lines, mut ready: Value, format: Format, request: bool) -> Result<bool> {
    let required = Confirmation {
        rebuild: rebuild_targets(&ready)?,
        confirmation: Uuid::new_v4().to_string(),
    };
    // Only the complete preview distinguishes existing tables from new ones.
    // Never offer a token if the exact JSON answer cannot pass Lines::next.
    if request && super::super::json_size(&required)? > INPUT_BYTES {
        check_interrupt()?;
        return Err(error(
            CONFIRMATION_TOO_LARGE,
            "The complete JSON confirmation exceeds 8 MiB. Select fewer tables and preview again.",
        ));
    }
    let destructive = !required.rebuild.is_empty();
    ready["preview"] = json!(true);
    ready["rebuild"] = json!(required.rebuild);
    ready["nextAction"] = json!(if ready["actionable"] == true {
        "confirm"
    } else {
        "none"
    });
    if ready["actionable"] == true {
        ready["confirmation"] = json!(required.confirmation);
        ready["expiresIn"] = json!(60);
    }
    check_interrupt()?;
    display(&ready, format)?;
    if ready["actionable"] != true {
        return Err(error("copy_empty", "No tables require changes."));
    }
    let deadline = Instant::now() + Duration::from_secs(60);
    // A fixed answer can be queued in the TTY before the preview exists.
    // Require a fresh code even when the next plan has the same table count.
    let expected = if request {
        None
    } else {
        let mut err = io::stderr().lock();
        let code = &required.confirmation[..8];
        let answer = if destructive {
            writeln!(err, "Rebuild on {}:", ready["targetConnection"])?;
            for Object(target) in &required.rebuild {
                writeln!(err, "  {}.{}", json!(target.to), json!(target.table))?;
            }
            format!("REBUILD {} {code}", required.rebuild.len())
        } else {
            format!("COPY {code}")
        };
        write!(
            err,
            "Type {answer} to execute this exact plan within 60 seconds: "
        )?;
        err.flush()?;
        Some(answer)
    };
    let line = lines.next(INPUT_BYTES + 1, Some(deadline))?;
    let confirmed = match (line, expected) {
        (Some(value), None) => serde_json::from_str::<Object<Confirmation>>(&value)
            .is_ok_and(|Object(answer)| answer == required),
        (Some(value), Some(answer)) => value.trim() == answer,
        (None, _) => false,
    };
    check_interrupt()?;
    if !confirmed || Instant::now() >= deadline {
        return Err(error(
            "confirmation_invalid",
            "Plan not confirmed. No copy started.",
        ));
    }
    Ok(destructive)
}

fn release(job: &str) {
    // Cleanup errors must never change a confirmed database outcome.
    let _ = service(json!({"op":"copyRelease","job":job}));
}

// Only used before submission. Cancellation stops the source reader, but
// the target may still be connecting. Never release a busy or unknown job.
fn discard_plan(job: &str, planning: bool) -> Result<()> {
    let deadline = Instant::now() + Duration::from_secs(5);
    let call = |op: &str| {
        let remaining = deadline.saturating_duration_since(Instant::now());
        ensure!(!remaining.is_zero(), "Copy cleanup timed out");
        response(super::super::timed_request(
            json!({"op":op,"job":job}),
            false,
            remaining,
        )?)
    };
    if planning {
        call("copyCancel")?;
        loop {
            match call("copyStatus")?["phase"].as_str() {
                Some("cancelled" | "failed" | "ready") => break,
                Some("planning") => thread::sleep(Duration::from_millis(100)),
                _ => bail!("Unexpected copy status"),
            }
        }
    }
    ensure!(call("copyRelease")? == true, "Copy release not confirmed");
    Ok(())
}

fn plan_error(job: &str, cause: anyhow::Error, planning: bool) -> anyhow::Error {
    if discard_plan(job, planning).is_ok() {
        return cause;
    }
    let code = ["interrupted", CONFIRMATION_TOO_LARGE]
        .into_iter()
        .find(|code| failed_with(&cause, code))
        .unwrap_or("copy_cleanup_pending");
    Failure(json!({
        "code":code,"job":job,"started":false,"phase":"unknown","outcome":"unknown",
        "retryable":false,"nextAction":"status",
        "message":format!("{cause} Copy was not started. Cleanup unconfirmed. Check copyStatus for job {job}.")
    })).into()
}

// Once copyStart might have been sent, only the original receipt can prove
// what happened. An unavailable or inconsistent receipt is not a refusal.
fn receipt(job: &str, id: &str) -> Value {
    let deadline = Instant::now() + Duration::from_secs(3600);
    let mut cancelled = false;
    while Instant::now() < deadline {
        if !cancelled && interrupted() {
            cancelled = true;
            let _ = service(json!({"op":"copyCancel","job":job}));
        }
        let Ok(data) = status(job, Some(id)) else {
            break;
        };
        match data["phase"].as_str() {
            Some("running") => thread::sleep(Duration::from_millis(500)),
            Some("finished" | "failed" | "cancelled" | "unknown") => return data,
            _ => break,
        }
    }
    json!({"phase":"unknown","error":"copy.noReceipt"})
}

fn finish(mut result: Value, format: Format) -> Result<()> {
    let job = field(&result, "job")?.to_owned();
    let unknown = result["phase"] == "unknown";
    result["preview"] = json!(false);
    result["retryable"] = json!(false);
    result["outcome"] = json!(if unknown { "unknown" } else { "known" });
    result["nextAction"] = json!(if unknown { "receipt" } else { "none" });
    if display(&result, format).is_err() {
        result["code"] = json!("receipt_delivery_failed");
        result["message"] = json!(format!(
            "Cannot deliver copy receipt for job {job}, request {}. Do not retry.",
            result["requestID"]
        ));
        result["nextAction"] = json!("receipt");
        return Err(Failure(result).into());
    }
    if !unknown {
        release(&job);
    }
    let (code, message) = match result["phase"].as_str() {
        Some("finished") => return Ok(()),
        Some("failed") => (
            "copy_failed",
            "Copy failed. Check the receipt for completed changes.",
        ),
        Some("cancelled") => (
            "interrupted",
            "Copy cancelled. Check the receipt for completed changes.",
        ),
        _ => (
            "operation_outcome_unknown",
            "Copy outcome unknown. Check the original receipt. Do not retry.",
        ),
    };
    Err(Failure(
        json!({"code":code,"message":message,"job":job,"requestID":result["requestID"],
        "outcome":result["outcome"],"nextAction":result["nextAction"],"retryable":false,
        "error":result["error"]}),
    )
    .into())
}

pub(super) fn run(cmd: Command) -> Result<()> {
    let request = cmd.args["copyInput"] == true;
    let mut lines = Lines::new()?;
    let (input, profiles) = if request {
        (request_input(&mut lines)?, None)
    } else {
        ensure!(
            io::stdin().is_terminal(),
            "Use copy --request for redirected input"
        );
        let profiles = personal::profiles()?;
        (interactive(&mut lines, &profiles)?, Some(profiles))
    };
    let mut spec = selection(&input).map_err(|e| error("invalid_arguments", &e.to_string()))?;
    check_interrupt()?;
    let profiles = match profiles {
        Some(profiles) => profiles,
        None => personal::profiles()?,
    };
    let source = binding(&input.source_connection, &profiles)?;
    let target = binding(&input.target_connection, &profiles)?;
    check_interrupt()?;
    // Keep both owners alive through confirmation, receipt and cleanup.
    let (_source_owner, src) = source.open(true)?;
    let (_target_owner, dst) = target.open(true)?;
    spec["source"] = json!({"id":src,"revision":source.revision});
    spec["target"] = json!({"id":dst,"revision":target.revision});
    check_interrupt()?;
    let planned = service(json!({"op":"copyPlan","spec":spec}))?;
    let job = field(&planned, "job")?;
    let decorate = |mut data: Value| {
        data["version"] = json!(1);
        data["job"] = json!(job);
        data["sourceConnection"] = json!(source.id);
        data["targetConnection"] = json!(target.id);
        data["source"] = json!(source);
        data["target"] = json!(target);
        data
    };
    let mut ready = decorate(wait_ready(job).map_err(|e| plan_error(job, e, true))?);
    for name in ["mode", "existing", "conflict", "create"] {
        ready[name] = spec[name].clone();
    }
    let discard_ready = |e| plan_error(job, e, false);
    let rebuild = confirm(&mut lines, ready, cmd.format, request).map_err(discard_ready)?;
    let id = Uuid::new_v4().to_string();
    let start =
        json!({"op":"copyStart","job":job,"requestID":id,"confirmed":true,"rebuild":rebuild});
    check_interrupt().map_err(discard_ready)?;
    // Exactly one send. Only an explicit service refusal proves non-admission.
    if let Ok(reply) = super::super::send_request(start, false)
        && reply["ok"] == false
        && reply.get("data").is_none()
        && matches!(reply["code"].as_str(), Some("busy" | "error"))
    {
        return response(reply).map(|_| ()).map_err(discard_ready);
    }
    let mut result = decorate(receipt(job, &id));
    result["requestID"] = json!(id);
    finish(result, cmd.format)
}
