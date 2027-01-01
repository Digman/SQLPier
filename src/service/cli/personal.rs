//! A terminal owns its own workspace and lease. Explicit changes open a candidate
//! first so a failed connection never discards the working session.
use super::*;
use uuid::Uuid;

pub(super) fn rpc(request: Value) -> Result<Value> {
    response(super::super::send_request(request, false)?)
}

pub(super) fn profiles() -> Result<Vec<Value>> {
    let result = response(super::super::request(json!({"op":"list"}))?)?;
    Ok(serde_json::from_value(result)?)
}

// Only browsing favorites may start the service. A workspace that went
// away during editing must never be reopened by a completion request.
fn completion_read(request: Value) -> Result<Value> {
    let allow_start = request["op"] == "list";
    response(super::super::timed_request(
        request,
        allow_start,
        Duration::from_secs(2),
    )?)
}

pub(super) fn favorite_names() -> Result<Vec<Value>> {
    Ok(serde_json::from_value(completion_read(
        json!({"op":"list"}),
    )?)?)
}

pub(super) fn sqlite(p: &Value) -> bool {
    p["id"] == "demo" || p["sqlite"].as_str().is_some_and(|file| !file.is_empty())
}

fn describe(p: &Value) -> Value {
    let lite = sqlite(p);
    json!({"id":p["id"],"name":p["name"],"environment":p["environment"],
        "database":if lite {json!("main")} else {p["database"].clone()},
        "engine":if lite {"sqlite"} else {"mysql"},"locked":p["locked"],"readOnly":p["readonly"]})
}

fn lookup(args: &Value) -> Result<Value> {
    let id = field(args, "connection")?;
    profiles()?
        .into_iter()
        .find(|p| p["id"] == id)
        .ok_or_else(|| error("connection_not_found", "Unknown connection ID"))
}

/// Disambiguate identical names without looking up a row number in a newer list.
#[derive(PartialEq, serde::Serialize)]
pub(super) struct Binding {
    pub id: String,
    pub revision: u64,
    #[serde(rename = "viewRevision")]
    view: u64,
}

impl Binding {
    pub(super) fn from_profile(p: &Value) -> Result<Self> {
        Ok(Self {
            id: field(p, "id")?.to_owned(),
            revision: p["revision"].as_u64().context("Missing profile revision")?,
            view: p["viewRevision"]
                .as_u64()
                .context("Missing display revision")?,
        })
    }

    /// The returned socket owns this exact saved revision until it is dropped.
    pub(super) fn open(&self, for_copy: bool) -> Result<(UnixStream, String)> {
        let owner = socket()?;
        let mut request = json!(self);
        request["op"] = json!("cli.2.open");
        let reply = response(send(&owner, request, super::super::FRAME)?)?;
        ensure!(Self::from_profile(&reply)? == *self, "Connection changed");
        // Older desktop services understand copyPlan, but do not bind a CLI
        // preview to its display revision or preserve the caller for audit.
        if for_copy && reply["copyProtocol"] != 1 {
            return Err(error(
                "copy_unavailable",
                "The running service does not support CLI copy. Finish active work and use the matching SQLPier service.",
            ));
        }
        Ok((owner, field(&reply, "workspace")?.to_owned()))
    }
}

pub(super) type Choices = std::collections::HashMap<String, Binding>;

pub(super) fn list(args: &Value, mut choices: Option<&mut Choices>) -> Result<Value> {
    command::validate("list_connections", args).map_err(reject)?;
    let page = mcp::Page::new(args);
    let mut result = page.connections(Value::Array(profiles()?), args);
    let rows = result["connections"]
        .as_array_mut()
        .context("Missing connections")?;
    for (i, profile) in rows.iter_mut().enumerate() {
        let mut row = describe(profile);
        if let Some(ref mut choices) = choices {
            let number = format!("#{}", page.range().0 + i + 1);
            row["shortcut"] = json!(number);
            choices.insert(number, Binding::from_profile(profile)?);
        }
        *profile = row;
    }
    Ok(result)
}

pub(super) fn connections(cmd: &Command) -> Result<Value> {
    let args = &cmd.args;
    match cmd.action {
        "list_connections" => list(args, None),
        "show" => Ok(json!({"connections":[summary(&lookup(args)?)]})),
        "test" => {
            let session = Session::connect(args, None)?;
            Ok(
                json!({"columns":["connection","database","ok"],"rows":[[session.binding.id,session.database,true]]}),
            )
        }
        _ => change(cmd.action, args),
    }
}

fn summary(p: &Value) -> Value {
    let mut value = describe(p);
    for key in [
        "revision",
        "viewRevision",
        "accessRevision",
        "mcp",
        "credentialCleanupRequired",
    ] {
        if let Some(field) = p.get(key) {
            value[key] = field.clone();
        }
    }
    value
}

// A JSON map normally keeps the last duplicate. A second target revision or
// read-only setting must instead invalidate the change before the first RPC.
#[derive(Deserialize)]
struct Change(#[serde(deserialize_with = "fields")] Value);

fn fields<'de, D: serde::Deserializer<'de>>(d: D) -> Result<Value, D::Error> {
    struct Fields;
    impl<'de> serde::de::Visitor<'de> for Fields {
        type Value = Value;

        fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
            f.write_str("a connection request or profile")
        }

        fn visit_map<M: serde::de::MapAccess<'de>>(self, mut map: M) -> Result<Value, M::Error> {
            let mut obj = serde_json::Map::new();
            while let Some(key) = map.next_key::<String>()? {
                if obj.contains_key(&key) {
                    return Err(serde::de::Error::custom("Duplicate field"));
                }
                let value = if key == "profile" {
                    map.next_value::<Change>()?.0
                } else {
                    map.next_value()?
                };
                obj.insert(key, value);
            }
            Ok(Value::Object(obj))
        }
    }
    d.deserialize_map(Fields)
}

fn change(action: &str, args: &Value) -> Result<Value> {
    // Connection secrets must not pass through argv or be echoed by a terminal.
    ensure!(
        !io::stdin().is_terminal(),
        "Supply a connection request through protected stdin"
    );
    let bytes = input(io::stdin(), super::super::FRAME)?;
    let Change(mut request) =
        serde_json::from_slice(&bytes).map_err(|_| reject(mcp::Problem::Arguments))?;
    let fields = request
        .as_object()
        .ok_or_else(|| reject(mcp::Problem::Arguments))?;
    let editing = matches!(action, "add" | "update");
    let valid = fields.keys().all(|key| match key.as_str() {
        "profile" => editing,
        "folder" => editing && request[key].is_string(),
        "password" => action != "remove" && request[key].is_string(),
        "revision" | "viewRevision" => action != "add",
        "accessRevision" | "expectedMCP" => action == "update",
        "reuse" => action == "update" && request[key].is_boolean(),
        _ => false,
    });
    if !valid
        || action != "add" && (!request["revision"].is_u64() || !request["viewRevision"].is_u64())
        || action == "update"
            && (!request["accessRevision"].is_u64() || !request["expectedMCP"].is_boolean())
        || action == "unlock" && !request["password"].is_string()
        || request["reuse"] == true && request.get("password").is_some()
        || editing
            && !request["profile"].as_object().is_some_and(|map| {
                !map.is_empty()
                    && map.iter().all(|(key, value)| match key.as_str() {
                        "name" | "host" | "user" | "database" | "environment" | "mode" | "ca"
                        | "ssh" | "sqlite" => value.is_string(),
                        "port" => value.as_u64().is_some_and(|n| u16::try_from(n).is_ok()),
                        "databases" => value
                            .as_array()
                            .is_some_and(|a| a.iter().all(Value::is_string)),
                        "tls" | "readonly" | "remember" => value.is_boolean(),
                        _ => false,
                    })
            })
    {
        return Err(reject(mcp::Problem::Arguments));
    }
    request["op"] = json!(if action == "add" { "save" } else { action });
    if action != "add" {
        request["id"] = args["connection"].clone();
    }
    let uncertain = || {
        error(
            "operation_outcome_unknown",
            "Check the connection list before taking further action. Do not retry.",
        )
    };
    let raw = super::super::request(request).map_err(|_| uncertain())?;
    let reply = response(raw)?;
    if editing {
        ensure!(
            reply["id"].is_string()
                && (action == "add" || reply["id"] == args["connection"])
                && reply["revision"].is_u64()
                && reply["viewRevision"].is_u64(),
            uncertain()
        );
        Ok(json!({"connections":[summary(&reply)]}))
    } else {
        ensure!(reply == true, uncertain());
        Ok(json!({"action":action,"connection":args["connection"],"ok":true}))
    }
}

pub(super) struct Session {
    pub binding: Binding,
    pub name: String,
    pub database: String,
    pub sqlite: bool,
    pub environment: String,
    pub readonly: bool,
    pub transaction: bool,
    pub lost: bool,
    target: String,
    session: String,
    lease: String,
    owner: UnixStream,
}

/// Read-only completion target. Deliberately excludes the session and its lease.
pub(super) struct Catalog {
    target: String,
    revision: u64,
    pub sqlite: bool,
    pub database: String,
}

impl Catalog {
    pub fn names(&self, kind: command::Names<'_>, prefix: &str) -> Result<Vec<String>> {
        let sql = kind
            .sql(self.sqlite, &self.database, prefix)
            .context("Invalid metadata target")?;
        let data = completion_read(json!({"op":"desktop.1.query","id":self.target,
            "revision":self.revision,"sql":sql}))?;
        let rows = data["rows"].as_array().context("Missing metadata")?;
        Ok(rows
            .iter()
            .filter_map(|r| r[0].as_str())
            .filter(|s| mcp::valid_name(s))
            .map(str::to_owned)
            .collect())
    }
}

impl Session {
    pub(super) fn catalog(&self) -> Option<Catalog> {
        (!self.lost).then(|| Catalog {
            target: self.target.clone(),
            revision: self.binding.revision,
            sqlite: self.sqlite,
            database: self.database.clone(),
        })
    }

    // A reconnect can replace the workspace without changing the favorite ID.
    pub(super) fn input_scope(&self) -> (String, String, bool) {
        (self.session.clone(), self.database.clone(), self.lost)
    }

    fn open(args: &Value, previous: Option<&Binding>) -> Result<Self> {
        let p = lookup(args)?;
        let binding = Binding::from_profile(&p)?;
        if let Some(old) = previous {
            ensure!(
                old == &binding,
                "Connection changed. Use \\l again or \\connect ID to select it explicitly."
            );
        }
        if p["locked"] == true {
            return Err(reject(mcp::Problem::Locked));
        }
        let sqlite = sqlite(&p);
        let database = if sqlite {
            if args.get("database").is_some() && args["database"] != "main" {
                return Err(reject(mcp::Problem::DatabaseUnknown));
            }
            "main".into()
        } else if let Some(db) = args.get("database") {
            db.as_str()
                .filter(|s| mcp::valid_name(s))
                .context("Invalid database")?
                .to_owned()
        } else {
            p["database"].as_str().unwrap_or_default().to_owned()
        };
        let (owner, target) = binding.open(false)?;
        Ok(Self {
            binding,
            name: p["name"].as_str().unwrap_or_default().to_owned(),
            database,
            sqlite,
            target,
            session: Uuid::new_v4().to_string(),
            lease: String::new(),
            owner,
            readonly: p["readonly"].as_bool().context("Missing access mode")?,
            transaction: false,
            lost: false,
            environment: p["environment"].as_str().unwrap_or_default().to_owned(),
        })
    }

    pub fn connect(args: &Value, previous: Option<&Binding>) -> Result<Self> {
        let mut next = Self::open(args, previous)?;
        next.probe()?;
        Ok(next)
    }

    fn probe(&mut self) -> Result<()> {
        let check = self.query("SELECT 1")?;
        ensure!(
            check["rows"] == json!([["1"]]),
            "Could not verify the selected connection"
        );
        Ok(())
    }

    pub fn owner_lost(&mut self) -> bool {
        if self.lost || !super::super::transport::disconnected(&self.owner) {
            return false;
        }
        self.lost = true;
        true
    }

    pub fn query(&mut self, sql: &str) -> Result<Value> {
        self.owner_lost();
        ensure!(
            !self.lost,
            "Session lost. Verify prior changes before reconnecting."
        );
        let mut request = json!({"op":"cli.2.start","id":self.target,"revision":self.binding.revision,
            "database":self.database,"session":self.session,"lease":self.lease,"sql":sql,
            "confirmed":!self.readonly,"requestID":Uuid::new_v4().to_string()});
        let start = match super::super::send_request(request.clone(), false) {
            Ok(reply) if reply["code"] != "outcome_unknown" => response(reply)?,
            _ => {
                // A lost reply and an explicit unknown outcome both require the original receipt.
                request["op"] = json!("receipt");
                request.as_object_mut().unwrap().remove("sql");
                rpc(request).map_err(|_| self.unconfirmed())?
            }
        };
        let lease = field(&start, "lease").map_err(|_| self.unconfirmed())?;
        if !self.lease.is_empty() && lease != self.lease {
            return Err(self.unconfirmed());
        }
        self.lease = lease.to_owned();
        let job = field(&start, "job").map_err(|_| self.unconfirmed())?;
        let result = self.read_result(job);
        // A failed cache release never changes a statement's result.
        let _ = rpc(json!({"op":"release","job":job}));
        result
    }

    fn unconfirmed(&mut self) -> anyhow::Error {
        self.lost = true;
        if self.readonly {
            error("session_lost", "Session lost. Reconnect to continue.")
        } else {
            error(
                "write_outcome_unknown",
                "Outcome unknown. Verify the target before continuing. Do not retry.",
            )
        }
    }

    fn read_result(&mut self, job: &str) -> Result<Value> {
        let mut cancelled = false;
        let mut observed = 0;
        let mut result = loop {
            if interrupted() && !cancelled {
                let _ = rpc(json!({"op":"cancel","job":job}));
                cancelled = true;
            }
            let page = rpc(json!({"op":"page","job":job,"typed":true,"waitMs":200,
                "observed":observed,"skipUnchanged":true}))
            .map_err(|_| self.unconfirmed())?;
            if page["done"] == true {
                break page;
            }
            if page["waiting"] != true && page["done"] != false {
                return Err(self.unconfirmed());
            }
            observed = page["total"].as_u64().context("Missing row count")?;
        };
        if result["outcomeUnknown"] == true {
            return Err(self.unconfirmed());
        }
        self.lost = result["sessionLost"] == true;
        if let Some(active) = result["transactionActive"].as_bool() {
            self.transaction = active;
        }
        if let Some(db) = result["sessionDatabase"].as_str() {
            self.database = db.to_owned();
        }
        if let Some(message) = result["error"].as_str() {
            if cancelled {
                return Err(error("interrupted", "Cancellation requested"));
            }
            return Err(error("query_failed", message));
        }
        ensure!(result["sets"] == 1, "Expected a single result set");
        let pages = result["pages"].as_u64().context("Invalid page count")?;
        for n in 1..pages {
            if interrupted() {
                return Err(error("interrupted", "Stopped reading results"));
            }
            let mut next = rpc(json!({"op":"page","job":job,"page":n,"typed":true}))?;
            ensure!(
                next["page"] == n && next["columns"] == result["columns"],
                "Inconsistent page"
            );
            result["rows"]
                .as_array_mut()
                .context("Missing rows")?
                .append(next["rows"].as_array_mut().context("Missing page")?);
        }
        ensure!(
            result["rows"]
                .as_array()
                .is_some_and(|rows| result["count"] == rows.len()),
            "Incomplete result"
        );
        Ok(result)
    }
}
