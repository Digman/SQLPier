//! Compatibility is negotiated per stdio process. The local envelope is built
//! here, never copied from client metadata. It carries no access rights.
use super::{Problem, State, request, respond, tools};
use serde_json::{Value, json};
use std::sync::Arc;
use uuid::Uuid;

pub(super) const META: &str = "io.github.digman.sqlpier/service";
const HELPER: &str = "io.github.digman.sqlpier/bridge";
const WIRE: u64 = 2;
const VERSIONS: [&str; 4] = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"];

pub(super) fn negotiate(version: Option<&str>) -> &'static str {
    VERSIONS
        .into_iter()
        .find(|v| Some(*v) == version)
        .unwrap_or(VERSIONS[0])
}

pub(crate) fn capabilities() -> Value {
    let catalog = tools::catalog();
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

/// 桥接版本不符时直接拒绝，不降级工具或猜测写入回执。
pub(crate) fn route(s: &Arc<State>, frame: &Value, client: Uuid) -> Value {
    let r = frame.get("checkedRequest").unwrap_or(&frame["request"]);
    if frame["bridgeProtocol"] != WIRE || client.is_nil() {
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
    if r["method"] == "tools/call"
        && let Some(cached) = frame["toolset"].as_str()
        && cached != tools::catalog().fingerprint
    {
        return error(
            r,
            -32003,
            "tools_changed",
            "SQLPier tools changed. Refresh with tools/list or reconnect. No tool ran. Do not automatically replay SQL.",
        );
    }
    respond(s, r, client)
}

pub(super) struct Bridge {
    id: Uuid,
    protocol: Option<String>,
    toolset: Option<String>,
}

fn lost_reply(r: &Value) -> Value {
    let params = &r["params"];
    let outcome = match (r["method"].as_str(), params["name"].as_str()) {
        (Some("tools/call"), Some("execute_sql")) => Problem::OutcomeUnknown,
        (Some("tools/call"), Some(name))
            if tools::side_effect(name) && params["arguments"].get("confirmation").is_some() =>
        {
            Problem::OperationUnknown
        }
        _ => {
            return error(
                r,
                -32603,
                "service_unavailable",
                "SQLPier service unavailable. Open SQLPier or start sqlpier serve.",
            );
        }
    };
    let result = super::tool_result(outcome.details(), true);
    json!({"jsonrpc":"2.0","id":r["id"],"result":result})
}

impl Bridge {
    pub(super) fn new() -> Self {
        Self {
            id: Uuid::new_v4(),
            protocol: None,
            toolset: None,
        }
    }

    pub(super) fn forward(&mut self, buf: &[u8]) -> Value {
        let Ok(r) = serde_json::from_slice::<Value>(buf) else {
            return json!({"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"Parse error"}});
        };
        let initialize = r["method"] == "initialize";
        // 不识别版本协商的旧后台只分发 request。不能让它在降级后执行工具。
        let field = if initialize {
            "request"
        } else {
            "checkedRequest"
        };
        let mut frame =
            json!({"op":"mcp","bridge":self.id.to_string(),"bridgeProtocol":WIRE,(field):r});
        if !initialize {
            frame["negotiatedProtocol"] = json!(self.protocol);
            frame["toolset"] = json!(self.toolset);
        }
        let reply = request(frame);
        if r.get("id").is_none() && r["method"].is_string() {
            return Value::Null;
        }
        let mut data = match reply {
            Ok(mut v) if v["ok"] == true => v["data"].take(),
            _ => return lost_reply(&r),
        };
        if !initialize
            && data["id"].is_null()
            && data["error"]["code"] == -32600
            && r["jsonrpc"] == "2.0"
            && r["method"].is_string()
            && super::valid_id(&r["id"])
        {
            return incompatible(&r);
        }
        if data["jsonrpc"] != "2.0"
            || data["id"] != r["id"]
            || data["result"].is_object() == data["error"].is_object()
        {
            return lost_reply(&r);
        }
        if (initialize || r["method"] == "tools/list") && data["result"].is_object() {
            let result = &mut data["result"];
            let meta = &result["_meta"][META];
            let Some(toolset) = meta["toolset"].as_str().filter(|s| !s.is_empty()) else {
                return incompatible(&r);
            };
            if meta["bridgeProtocol"] != WIRE {
                return incompatible(&r);
            }
            self.toolset = Some(toolset.to_owned());
            if initialize {
                self.protocol = result["protocolVersion"].as_str().map(str::to_owned);
                result["_meta"][HELPER] = helper_info();
            }
        }
        data
    }
}
