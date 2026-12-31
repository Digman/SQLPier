//! Compatibility is negotiated per stdio process. The local envelope is built
//! here, never copied from client metadata. It carries no access rights.
use super::{Problem, State, request, respond, tools};
use serde_json::{Value, json};
use std::sync::Arc;
use uuid::Uuid;

pub(super) const META: &str = "io.github.digman.sqlpier/service";
const HELPER: &str = "io.github.digman.sqlpier/bridge";
const WIRE: u64 = 2;
// March 2025 requires JSON-RPC batches. The local HTTP transport accepts
// one message per POST and does not implement the older SSE endpoints.
const HTTP_VERSIONS: [&str; 2] = ["2025-11-25", "2025-06-18"];
const VERSIONS: [&str; 4] = [
    HTTP_VERSIONS[0],
    HTTP_VERSIONS[1],
    "2025-03-26",
    "2024-11-05",
];
pub(crate) const PREFERRED_PROTOCOL: &str = HTTP_VERSIONS[0];

pub(super) fn negotiate(version: Option<&str>) -> &'static str {
    VERSIONS
        .into_iter()
        .find(|v| Some(*v) == version)
        .unwrap_or(PREFERRED_PROTOCOL)
}

pub(crate) fn http_protocol(version: &str) -> Option<&'static str> {
    HTTP_VERSIONS.into_iter().find(|v| *v == version)
}

/// The local status RPC reports the stdio bridge contract. HTTP advertises
/// only the versions that the listener can negotiate.
pub(crate) fn capabilities(http: bool) -> Value {
    let catalog = tools::catalog();
    let versions: &[&str] = if http { &HTTP_VERSIONS } else { &VERSIONS };
    json!({"bridgeProtocol":WIRE,"protocolVersions":versions,"toolCount":catalog.schemas.len(),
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
pub(crate) fn route(s: &Arc<State>, frame: &Value, client: Uuid, observe: impl FnOnce()) -> Value {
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
    observe();
    respond(s, r, super::Caller::Stdio(client))
}

pub(super) struct Bridge {
    id: Uuid,
    protocol: Option<String>,
    toolset: Option<String>,
}

pub(super) fn lost_reply(r: &Value) -> Value {
    let params = &r["params"];
    let args = &params["arguments"];
    let batch = args.get("statements").is_some() && args.get("sql").is_none();
    let outcome = match (r["method"].as_str(), params["name"].as_str()) {
        (Some("tools/call"), Some("execute_sql"))
            if !batch || args.get("confirmation").is_some() =>
        {
            Problem::OutcomeUnknown
        }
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
    let mut data = outcome.details();
    if batch && outcome == Problem::OutcomeUnknown {
        data["transaction"] = json!("unknown");
        data["phase"] = json!("delivery");
        data["retryable"] = json!(false);
    }
    let result = super::tool_result(data, true);
    json!({"jsonrpc":"2.0","id":r["id"],"result":result})
}

// 确认后的事务只信任能解释终态的回执，或路由层明确在分发前返回的错误。
fn transaction_receipt(reply: &Value, items: &[Value], database: Option<&str>) -> bool {
    if let Some(error) = reply.get("error") {
        return error["message"].is_string()
            && matches!(
                (error["code"].as_i64(), error["data"]["code"].as_str()),
                (Some(-32001), Some("bridge_incompatible"))
                    | (Some(-32002), Some("reinitialize"))
                    | (Some(-32003), Some("tools_changed"))
            );
    }
    let result = &reply["result"];
    let Some(failed) = result["isError"].as_bool() else {
        return false;
    };
    transaction_outcome(&result["structuredContent"], failed, items, database)
}

/// The CLI and both MCP transports must agree before reporting a transaction outcome.
pub(crate) fn transaction_outcome(
    receipt: &Value,
    failed: bool,
    items: &[Value],
    database: Option<&str>,
) -> bool {
    let state = receipt["transaction"].as_str();
    // 分发前的拒绝可以没有库名。确认提交必须有目标库，显式选库时还须与请求一致。
    if state == Some("committed") || receipt.get("database").is_some() {
        let Some(actual) = receipt["database"].as_str() else {
            return false;
        };
        if actual.is_empty() || database.is_some_and(|expected| actual != expected) {
            return false;
        }
    }
    if state == Some("committed") {
        return !failed && committed_receipt(receipt, items);
    }
    if !failed
        || receipt["preview"] == true
        || !["code", "message", "hint", "phase"]
            .iter()
            .all(|&key| receipt[key].as_str().is_some_and(|v| !v.is_empty()))
    {
        return false;
    }
    if receipt["code"] == "write_outcome_unknown" {
        return state == Some("unknown")
            && receipt["retryable"] == false
            && receipt.get("committedRows").is_none();
    }
    let Some(attempted) = receipt["executedStatements"].as_u64() else {
        return false;
    };
    let count = items.len();
    let rolled_back = state == Some("rolled_back")
        && receipt["committedRows"] == 0
        && receipt["statementCount"] == count;
    let phase = receipt["phase"].as_str();
    let consistent = match phase {
        Some("validation" | "begin") => {
            state == Some("not_started") && attempted == 0 && receipt.get("committedRows").is_none()
        }
        Some("target" | "prepare") => rolled_back && attempted == 0,
        Some("execute") => rolled_back && attempted <= count as u64,
        // SQLite 提交失败后仍可成功回滚，此时所有语句都已执行。
        Some("commit") => rolled_back && attempted == count as u64,
        _ => false,
    };
    if !consistent || receipt.get("results").is_none() {
        return consistent;
    }
    // 执行遇错即停，失败语句计入尝试数，后续语句未执行。
    let Some(rows) = receipt["results"].as_array() else {
        return false;
    };
    rows.len() == count
        && rows.iter().enumerate().all(|(i, row)| {
            let index = i as u64 + 1;
            row["index"] == index
                && match row["status"].as_str() {
                    Some("executed") => index <= attempted,
                    Some("failed") => phase == Some("execute") && index == attempted,
                    Some("not_executed") => index > attempted,
                    _ => false,
                }
        })
}

fn committed_receipt(receipt: &Value, items: &[Value]) -> bool {
    let count = items.len();
    let Some(rows) = receipt["results"].as_array() else {
        return false;
    };
    if receipt["preview"] != false
        || receipt["phase"] != "commit"
        || receipt.get("code").is_some()
        || !receipt["failedAt"].is_null()
        || count == 0
        || rows.len() != count
        || receipt["statementCount"] != count
        || receipt["executedStatements"] != count
    {
        return false;
    }
    // 已提交必须与整批逐项结果一致，不能让顶层成功掩盖失败或未执行的语句。
    let mut total = 0u64;
    for (i, row) in rows.iter().enumerate() {
        let expected = &items[i]["expectedAffectedRows"];
        if row["index"] != i + 1
            || row["status"] != "executed"
            || row.get("code").is_some()
            || row["expectedAffectedRows"] != *expected
            || (!expected.is_null() && row["affectedRows"] != *expected)
        {
            return false;
        }
        let Some(sum) = row["affectedRows"]
            .as_u64()
            .and_then(|n| total.checked_add(n))
        else {
            return false;
        };
        total = sum;
    }
    receipt["committedRows"] == total
}

pub(super) fn checked_receipt(r: &Value, data: Value) -> Value {
    let params = &r["params"];
    let args = &params["arguments"];
    if r["method"] == "tools/call"
        && params["name"] == "execute_sql"
        && let Some(items) = args["statements"].as_array()
        && args.get("confirmation").is_some()
        && !transaction_receipt(&data, items, args["database"].as_str())
    {
        return lost_reply(r);
    }
    data
}

#[test]
fn missing_commit_details_never_authorize_a_replay_on_either_transport() {
    let call = json!({"jsonrpc":"2.0","method":"tools/call","id":7,"params":{
        "name":"execute_sql","arguments":{"statements":[{"sql":"INSERT INTO t VALUES (1)"}],
        "confirmation":"fixture"}
    }});
    let partial = json!({"jsonrpc":"2.0","id":7,"result":{
        "isError":false,"structuredContent":{"transaction":"committed"}
    }});
    let reply = checked_receipt(&call, partial);
    assert_eq!(reply["id"], 7);
    let data = &reply["result"]["structuredContent"];
    assert_eq!(data["transaction"], "unknown");
    assert_eq!(data["retryable"], false);
    assert_eq!(data["code"], "write_outcome_unknown");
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
        checked_receipt(&r, data)
    }
}
