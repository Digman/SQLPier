//! Ordered local requests. Only the original live channel can confirm a preview.
use super::*;
use std::time::Instant;

struct Channel {
    socket: UnixStream,
    seq: u64,
}

impl Channel {
    fn open() -> Result<Self> {
        Self::handshake(true)
    }

    fn handshake(allow_upgrade: bool) -> Result<Self> {
        let socket = match socket() {
            Err(e) if failed_with(&e, "service_offline") => {
                // Autostart only before the handshake. Never reconnect a submitted command.
                response(super::super::request(json!({"op":"ping"}))?)?;
                socket()?
            }
            other => other?,
        };
        let hello = send(
            &socket,
            json!({"op":"cli.2.channel","build":super::super::lifecycle::build()}),
            mcp::REQUEST_BYTES,
        )?;
        if hello["ok"] != true || hello["data"]["cli"] != 2 {
            return Err(error(
                "cli_unavailable",
                "CLI protocol unavailable. Check the running SQLPier service.",
            ));
        }
        if !super::super::lifecycle::compatible(&hello["data"]) {
            drop(socket);
            if allow_upgrade && hello["data"]["mode"] == "cli" {
                super::super::lifecycle::prepare()?;
                return Self::handshake(false);
            }
            return Err(error(
                "cli_unavailable",
                "Incompatible service. Check sqlpier status and restart after finishing work.",
            ));
        }
        Ok(Self { socket, seq: 0 })
    }

    fn packet(&mut self, action: &str, args: &Value) -> Result<Vec<u8>> {
        self.seq += 1;
        let frame = json!({"seq":self.seq,"request":{"action":action,"args":args}});
        encode(frame, mcp::REQUEST_BYTES)
    }

    fn submit(&self, packet: &[u8]) -> Result<Value> {
        let reply = exchange(&self.socket, packet)?;
        ensure!(reply["seq"] == self.seq, "Invalid response sequence");
        Ok(reply)
    }

    fn call(&mut self, action: &str, args: &Value) -> Result<Value> {
        let packet = self.packet(action, args)?;
        let data = response(self.submit(&packet)?)?;
        ensure!(data.is_object(), "Invalid response shape");
        if data.get("code").is_some() {
            return Err(Failure(data).into());
        }
        Ok(data)
    }

    fn read(&mut self, mut request: Value) -> Result<Value> {
        let args = request.as_object_mut().context("Invalid query arguments")?;
        let options = ["compact", "timing"].map(|key| (key, args.remove(key)));
        let task = self.call("read", &request)?;
        let owner = json!({"connection":request["connection"],"task":field(&task,"task")?});
        drop(request);
        let mut page = owner.clone();
        for (key, value) in options {
            if let Some(v) = value {
                page[key] = v;
            }
        }
        let mut rows = Vec::new();
        let mut snapshot: Option<Value> = None;
        loop {
            if interrupted() {
                self.call("cancel_query", &owner)?;
                return Err(error("interrupted", "Cancellation requested"));
            }
            let mut next = self.call("get_query", &page)?;
            if next["done"] == false {
                continue;
            }
            let count = next["rows"].as_array().context("Missing query rows")?.len();
            let cached = next["cachedRows"]
                .as_u64()
                .context("Missing cached row count")?;
            let end = (rows.len() + count) as u64;
            ensure!(
                next["done"] == true
                    && next["offset"] == rows.len()
                    && next["count"] == count
                    && next["sourceTruncated"].is_boolean()
                    && next["hasMore"] == (end < cached)
                    && end <= cached
                    && cached <= mcp::QUERY_ROWS as u64
                    && (count > 0 || cached == 0)
                    && snapshot.as_ref().is_none_or(|first| {
                        [
                            "columns",
                            "redactedColumns",
                            "cachedRows",
                            "sourceTruncated",
                        ]
                        .iter()
                        .all(|key| first[*key] == next[*key])
                    }),
                "Invalid result page"
            );
            rows.append(next["rows"].as_array_mut().unwrap());
            if next["hasMore"] == false {
                ensure!(next["nextOffset"].is_null(), "Invalid final cursor");
                next["count"] = json!(rows.len());
                next["offset"] = json!(0);
                next.as_object_mut().unwrap().remove("limit");
                next["rows"] = Value::Array(rows);
                return Ok(next);
            }
            ensure!(
                next["nextOffset"] == rows.len() && next["task"] == owner["task"],
                "Invalid cursor"
            );
            page["offset"] = next["nextOffset"].take();
            snapshot.get_or_insert(next);
        }
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Confirmation {
    confirmation: String,
}

fn unknown(action: &str) -> anyhow::Error {
    let mut data = if action == "execute_sql" {
        let mut problem = mcp::Problem::OutcomeUnknown.details();
        problem["transaction"] = json!("unknown");
        problem
    } else {
        mcp::Problem::OperationUnknown.details()
    };
    data["phase"] = json!("delivery");
    data["retryable"] = json!(false);
    Failure(data).into()
}

fn valid_preview(action: &str, args: &Value, preview: &Value) -> bool {
    if preview["preview"] != true
        || preview["expiresIn"] != 60
        || preview["connection"] != args["connection"]
        || preview["confirmation"]
            .as_str()
            .is_none_or(|v| uuid::Uuid::parse_str(v).is_err())
    {
        return false;
    }
    match action {
        "execute_sql" => {
            preview["database"] == args["database"]
                && args["statements"].as_array().is_none_or(|items| {
                    preview["transaction"] == "not_started"
                        && preview["statementCount"] == items.len()
                        && preview["results"]
                            .as_array()
                            .is_some_and(|rows| rows.len() == items.len())
                })
        }
        "export_results" => {
            preview["format"] == args["format"].as_str().unwrap_or("json")
                && preview["path"]
                    .as_str()
                    .is_some_and(|s| s.starts_with("Exports/"))
                && args
                    .get("database")
                    .is_none_or(|db| db == &preview["database"])
                && args["path"]
                    .as_str()
                    .is_none_or(|name| preview["path"] == format!("Exports/{name}"))
        }
        "kill_query" => preview["process_id"] == args["process_id"],
        _ => false,
    }
}

fn validate_receipt(action: &str, args: &Value, preview: &Value, receipt: &Value) -> bool {
    let failed = receipt.get("code").is_some();
    if let Some(items) = args["statements"].as_array() {
        return command::transaction_outcome(receipt, failed, items, args["database"].as_str());
    }
    if failed {
        return receipt["code"].is_string()
            && receipt["message"].is_string()
            && [
                "preview",
                "affectedRows",
                "rowsExported",
                "stopRequested",
                "transaction",
            ]
            .iter()
            .all(|key| receipt.get(*key).is_none());
    }
    if receipt["preview"] != false {
        return false;
    }
    match action {
        "execute_sql" => {
            receipt["database"] == args["database"]
                && receipt["affectedRows"].is_u64()
                && receipt["warnings"].is_u64()
                && receipt.get("transaction").is_none()
        }
        "export_results" => {
            receipt["path"] == preview["path"]
                && receipt["format"] == preview["format"]
                && receipt["rowsExported"].is_u64()
        }
        "kill_query" => {
            receipt["process_id"] == args["process_id"] && receipt["stopRequested"] == true
        }
        _ => false,
    }
}

fn confirm(action: &str, mut args: Value) -> Result<Value> {
    let mut lines = shell::Lines::new()?;
    if action != "kill_query" && args.get("sql").is_none() {
        let line = lines
            .next(mcp::REQUEST_BYTES as usize + 1, None)?
            .context("Missing request")?;
        let sql: SqlInput =
            serde_json::from_str(&line).map_err(|_| reject(mcp::Problem::Arguments))?;
        set_sql(&mut args, sql)?;
    }
    command::validate(action, &args).map_err(reject)?;
    let mut channel = Channel::open()?;
    let mut preview = channel.call(action, &args)?;
    ensure!(
        valid_preview(action, &args, &preview),
        "Invalid operation preview"
    );
    // A request that only fits without its token cannot be submitted.
    args["confirmation"] = preview["confirmation"].clone();
    let packet = channel.packet(action, &args).map_err(|_| {
        Failure(json!({
            "code":"invalid_arguments","transaction":"not_started",
            "message":"Confirmation exceeds the request limit. No operation submitted."
        }))
    })?;
    preview["version"] = json!(1);
    let deadline = Instant::now() + Duration::from_secs(60);
    let tty = io::stdin().is_terminal();
    output::line(&mut io::stdout().lock(), &preview)?;
    if tty {
        if let Some(sql) = args["sql"].as_str() {
            eprintln!("{}", output::visible(sql, false));
        }
        eprint!("Confirm {action} on this target? Type yes to proceed: ");
        io::stderr().flush()?;
    }
    let confirmation = match lines.next(4096 + 1, Some(deadline)) {
        Ok(reply) => reply,
        Err(e) if failed_with(&e, "interrupted") => {
            return Err(
                Failure(json!({"code":"interrupted","transaction":"not_started",
                "message":"Cancelled before confirmation. No operation submitted."}))
                .into(),
            );
        }
        Err(_) => None,
    };
    let confirmed = confirmation.is_some_and(|line| {
        (tty && line.trim() == "yes")
            || serde_json::from_str::<Confirmation>(&line)
                .is_ok_and(|reply| reply.confirmation == preview["confirmation"])
    });
    if !confirmed || Instant::now() >= deadline || interrupted() {
        return Err(Failure(
            json!({"code":"confirmation_invalid","transaction":"not_started",
            "message":"Not confirmed on this channel. No operation submitted."}),
        )
        .into());
    }
    // Only this frame can have side effects. Never replay it.
    let reply = channel.submit(&packet).map_err(|_| unknown(action))?;
    if reply["ok"] == false
        && reply["code"] == "busy"
        && reply["error"].is_string()
        && reply.get("data").is_none()
    {
        return Err(Failure(json!({"code":"busy","transaction":"not_started","phase":"validation",
            "message":"Service busy. No operation submitted.","executedStatements":0,"retryable":false})).into());
    }
    if reply.get("error").is_some() || reply.get("code").is_some() {
        return Err(unknown(action));
    }
    let receipt = response(reply).map_err(|_| unknown(action))?;
    if !validate_receipt(action, &args, &preview, &receipt) {
        return Err(unknown(action));
    }
    if receipt.get("code").is_some() {
        return Err(Failure(receipt).into());
    }
    Ok(receipt)
}

pub(super) fn run(cmd: Command) -> Result<Value> {
    match cmd.action {
        "execute_sql" | "export_results" | "kill_query" => confirm(cmd.action, cmd.args),
        "run_query"
            if ["statements", "limit", "offset"]
                .iter()
                .all(|key| cmd.args.get(*key).is_none()) =>
        {
            Channel::open()?.read(cmd.args)
        }
        _ => Channel::open()?.call(cmd.action, &cmd.args),
    }
}
