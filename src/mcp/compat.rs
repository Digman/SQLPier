//! Compatibility is negotiated per stdio process. The local envelope is built
//! here, never copied from client metadata. It carries no access rights.
use super::{Problem, State, request, respond, tools};
use serde_json::{Value, json};
use std::sync::Arc;
use uuid::Uuid;

pub(super) const META: &str = "io.github.digman.sqlpier/service";
const HELPER: &str = "io.github.digman.sqlpier/bridge";
const WIRE: u64 = 1;
const VERSIONS: [&str; 4] = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"];

pub(super) fn negotiate(version: Option<&str>) -> &'static str {
    VERSIONS
        .into_iter()
        .find(|v| Some(*v) == version)
        .unwrap_or(VERSIONS[0])
}

pub(crate) fn capabilities(surface: tools::Surface) -> Value {
    let catalog = tools::catalog(surface);
    json!({"bridgeProtocol":WIRE,"protocolVersions":VERSIONS,"toolCount":catalog.schemas.len(),
        "toolset":catalog.fingerprint})
}

pub(crate) fn helper_info() -> Value {
    json!({"version":env!("CARGO_PKG_VERSION"),"bridgeProtocol":WIRE})
}

fn error(r: &Value, number: i32, code: &str, message: &str) -> Value {
    if r.get("id").is_none() && r["method"].is_string() {
        return Value::Null;
    }
    json!({"jsonrpc":"2.0","id":r["id"],"error":{"code":number,"message":message,"data":{"code":code}}})
}

fn incompatible(r: &Value) -> Value {
    error(
        r,
        -32001,
        "bridge_incompatible",
        "The SQLPier bridge and service are incompatible. Check the helper path and running service, then reconnect. Do not replay SQL.",
    )
}

/// Check the declared bridge and cached contracts before dispatch, on the
/// same socket request. Legacy helpers send only `request`.
pub(crate) fn route(s: &Arc<State>, frame: &Value, client: Uuid) -> Value {
    let r = frame.get("checkedRequest").unwrap_or(&frame["request"]);
    if frame.get("bridgeProtocol").is_some_and(|v| v != WIRE)
        || (frame.get("checkedRequest").is_some() && frame["bridgeProtocol"] != WIRE)
    {
        return incompatible(r);
    }
    if let Some(protocol) = frame["negotiatedProtocol"].as_str()
        && !VERSIONS.contains(&protocol)
    {
        return error(
            r,
            -32002,
            "reinitialize",
            "The service no longer supports this MCP protocol. Reconnect to negotiate again. No tool ran.",
        );
    }
    // Older helpers report a lost write reply as a generic transport error.
    // They retain reads, but cannot advertise or dispatch any write.
    let surface = if frame["bridgeProtocol"] != WIRE || client.is_nil() {
        tools::Surface::ReadOnly
    } else if frame["operationOutcomes"] == true {
        tools::Surface::Full
    } else {
        tools::Surface::RowWrites
    };
    if r["method"] == "tools/call"
        && r["params"]["name"]
            .as_str()
            .is_some_and(|n| !tools::available(n, surface))
    {
        return error(
            r,
            -32001,
            "bridge_incompatible",
            "This operation requires the current SQLPier stdio helper. Reconnect. No operation ran.",
        );
    }
    if r["method"] == "tools/call"
        && let Some(cached) = frame["toolset"].as_str()
        && cached != tools::catalog(surface).fingerprint
    {
        return error(
            r,
            -32003,
            "tools_changed",
            "SQLPier tools changed. Refresh with tools/list or reconnect. No tool ran. Do not automatically replay SQL.",
        );
    }
    respond(s, r, client, surface)
}

pub(super) struct Bridge {
    id: Uuid,
    protocol: Option<String>,
    toolset: Option<String>,
    checked: bool,
}

impl Bridge {
    pub(super) fn new() -> Self {
        Self {
            id: Uuid::new_v4(),
            protocol: None,
            toolset: None,
            checked: false,
        }
    }

    pub(super) fn forward(&mut self, buf: &[u8]) -> Value {
        let Ok(r) = serde_json::from_slice::<Value>(buf) else {
            return json!({"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"Parse error"}});
        };
        let initialize = r["method"] == "initialize";
        // A service predating this envelope sees no request after a downgrade,
        // so it cannot execute a call under a stale negotiated contract.
        let checked = self.checked && !initialize;
        let field = if checked { "checkedRequest" } else { "request" };
        let mut frame = json!({"op":"mcp","bridge":self.id.to_string(),"bridgeProtocol":WIRE,"operationOutcomes":true,(field):r});
        if !initialize {
            frame["negotiatedProtocol"] = json!(self.protocol);
            frame["toolset"] = json!(self.toolset);
        }
        let reply = request(frame);
        if r.get("id").is_none() && r["method"].is_string() {
            return Value::Null;
        }
        let mut data = match reply {
            Ok(mut v) if v["ok"] == true && v["data"].is_object() => v["data"].take(),
            _ if r["method"] == "tools/call"
                && r["params"]["name"].as_str().is_some_and(tools::side_effect)
                && (r["params"]["name"] == "write_row"
                    || r["params"]["arguments"].get("confirmation").is_some()) =>
            {
                let outcome = if r["params"]["name"] == "write_row" {
                    Problem::OutcomeUnknown
                } else {
                    Problem::OperationUnknown
                }
                .details();
                return json!({"jsonrpc":"2.0","id":r["id"],"result":{"content":[{"type":"text","text":outcome.to_string()}],
                    "structuredContent":outcome,"isError":true}});
            }
            _ => {
                return error(
                    &r,
                    -32603,
                    "service_unavailable",
                    "SQLPier service unavailable. Open SQLPier or start sqlpier serve.",
                );
            }
        };
        if checked
            && data["id"].is_null()
            && data["error"]["code"] == -32600
            && r["jsonrpc"] == "2.0"
            && r["method"].is_string()
            && super::valid_id(&r["id"])
        {
            return incompatible(&r);
        }
        if (initialize || r["method"] == "tools/list")
            && data["id"] == r["id"]
            && data["result"].is_object()
        {
            let result = &mut data["result"];
            let meta = &result["_meta"][META];
            if !meta.is_null() && meta["bridgeProtocol"] != WIRE {
                return incompatible(&r);
            }
            self.checked = !meta.is_null();
            self.toolset = meta["toolset"].as_str().map(str::to_owned).or_else(|| {
                result["tools"]
                    .as_array()
                    .map(|v| tools::fingerprint(v.clone()))
            });
            if initialize {
                self.protocol = result["protocolVersion"].as_str().map(str::to_owned);
                result["_meta"][HELPER] = helper_info();
            }
        }
        data
    }
}
