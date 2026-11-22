use crate::error::FenrirError;
use serde_json::{json, Value};
use std::time::Duration;

/// Minimal MCP client over streamable HTTP (JSON or SSE replies), enough to call tools.
pub struct McpClient {
    endpoint: String,
    token: String,
    agent: ureq::Agent,
    session: Option<String>,
    next_id: u64,
    resources: bool,
}

fn net<E: std::fmt::Display>(e: E) -> FenrirError {
    FenrirError::Network(e.to_string())
}

impl McpClient {
    pub fn connect(endpoint: &str, token: &str) -> Result<Self, FenrirError> {
        let endpoint = endpoint.trim();
        if !endpoint.starts_with("http://") && !endpoint.starts_with("https://") {
            return Err(FenrirError::Invalid("MCP endpoint must be an http(s) URL".into()));
        }
        if token.trim().is_empty() {
            return Err(FenrirError::Invalid("API key is empty".into()));
        }
        let agent: ureq::Agent = ureq::Agent::config_builder()
            .http_status_as_error(false)
            .timeout_global(Some(Duration::from_secs(30)))
            .build()
            .into();
        let mut c = McpClient {
            endpoint: endpoint.into(),
            token: token.trim().into(),
            agent,
            session: None,
            next_id: 0,
            resources: false,
        };
        // Some servers redirect a bare path to the slash form and drop the POST; retry once with the slash.
        let init = match c.initialize() {
            Err(e) if !c.endpoint.ends_with('/') => {
                c.endpoint.push('/');
                c.session = None;
                c.initialize().map_err(|_| e)
            }
            r => r,
        }?;
        c.resources = init["capabilities"].get("resources").is_some();
        Ok(c)
    }

    fn initialize(&mut self) -> Result<Value, FenrirError> {
        self.rpc(
            "initialize",
            json!({"protocolVersion": "2025-03-26", "capabilities": {},
                   "clientInfo": {"name": "fenrir", "version": "0.1"}}),
        )
    }

    /// Follows `nextCursor` (a few pages at most) and collects `key` entries.
    fn paged(&mut self, method: &str, key: &str) -> Result<Vec<Value>, FenrirError> {
        let (mut out, mut cursor) = (Vec::new(), None::<String>);
        for _ in 0..5 {
            let params = cursor.as_ref().map_or(json!({}), |c| json!({"cursor": c}));
            let r = self.rpc(method, params)?;
            out.extend(r[key].as_array().cloned().unwrap_or_default());
            match r["nextCursor"].as_str() {
                Some(c) if !c.is_empty() => cursor = Some(c.into()),
                _ => break,
            }
        }
        Ok(out)
    }

    fn rpc(&mut self, method: &str, params: Value) -> Result<Value, FenrirError> {
        self.next_id += 1;
        let body = json!({"jsonrpc": "2.0", "id": self.next_id, "method": method, "params": params});
        let mut req = self
            .agent
            .post(&self.endpoint)
            .header("Authorization", &format!("Bearer {}", self.token))
            .header("Accept", "application/json, text/event-stream")
            .header("Content-Type", "application/json");
        if let Some(s) = &self.session {
            req = req.header("Mcp-Session-Id", s);
        }
        let mut resp = req.send(body.to_string()).map_err(net)?;
        let status = resp.status().as_u16();
        if let Some(s) = resp.headers().get("mcp-session-id").and_then(|v| v.to_str().ok()) {
            self.session = Some(s.into());
        }
        let text = resp.body_mut().read_to_string().map_err(net)?;
        match status {
            200..=299 => parse_rpc_reply(&text),
            429 => Err(FenrirError::Network("rate limited by the server (HTTP 429); wait a minute and retry".into())),
            401 | 403 => Err(FenrirError::Network("the server rejected the API key".into())),
            s => Err(FenrirError::Network(format!("HTTP {s}: {}", text.chars().take(200).collect::<String>()))),
        }
    }

}

/// What the connector code needs from an MCP server; `McpClient` is the real one, tests use a canned one.
pub trait Mcp {
    /// Calls a tool and returns its decoded result.
    fn call_tool(&mut self, name: &str, args: Value) -> Result<Value, FenrirError>;
    /// `tools/list` entries (name, description, inputSchema).
    fn list_tools(&mut self) -> Result<Vec<Value>, FenrirError>;
    /// `resources/list` entries (uri, name, ...).
    fn list_resources(&mut self) -> Result<Vec<Value>, FenrirError>;
    /// Text of one resource.
    fn read_resource(&mut self, uri: &str) -> Result<String, FenrirError>;
    /// Whether the server announced the `resources` capability.
    fn has_resources(&self) -> bool;
}

impl Mcp for McpClient {
    fn call_tool(&mut self, name: &str, args: Value) -> Result<Value, FenrirError> {
        let reply = self.rpc("tools/call", json!({"name": name, "arguments": args}))?;
        tool_value(&reply)
    }
    fn list_tools(&mut self) -> Result<Vec<Value>, FenrirError> {
        self.paged("tools/list", "tools")
    }
    fn list_resources(&mut self) -> Result<Vec<Value>, FenrirError> {
        self.paged("resources/list", "resources")
    }
    fn read_resource(&mut self, uri: &str) -> Result<String, FenrirError> {
        let r = self.rpc("resources/read", json!({"uri": uri}))?;
        Ok(resource_text(&r))
    }
    fn has_resources(&self) -> bool {
        self.resources
    }
}

/// Text parts of a `resources/read` result, joined.
pub fn resource_text(result: &Value) -> String {
    result["contents"]
        .as_array()
        .map(|a| a.iter().filter_map(|c| c["text"].as_str()).collect::<Vec<_>>().join("\n\n"))
        .unwrap_or_default()
}

/// Extracts the JSON-RPC message from a plain JSON body or an SSE stream.
pub fn parse_rpc_reply(body: &str) -> Result<Value, FenrirError> {
    let t = body.trim();
    let msg: Option<Value> = if t.starts_with('{') {
        serde_json::from_str(t).ok()
    } else {
        t.lines()
            .filter_map(|l| l.strip_prefix("data:"))
            .filter_map(|d| serde_json::from_str::<Value>(d.trim()).ok())
            .filter(|v| v.get("result").is_some() || v.get("error").is_some())
            .last()
    };
    let msg = msg.ok_or_else(|| FenrirError::Network("unreadable MCP reply".into()))?;
    if let Some(e) = msg.get("error") {
        let m = e.get("message").and_then(Value::as_str).unwrap_or("error");
        return Err(FenrirError::Network(format!("MCP error: {m}")));
    }
    Ok(msg["result"].clone())
}

/// Decodes a `tools/call` result: structuredContent first, else JSON in text content blocks.
pub fn tool_value(result: &Value) -> Result<Value, FenrirError> {
    let texts: Vec<&str> = result["content"]
        .as_array()
        .map(|a| a.iter().filter_map(|c| c["text"].as_str()).collect())
        .unwrap_or_default();
    if result["isError"].as_bool() == Some(true) {
        return Err(FenrirError::Network(texts.join(" ")));
    }
    if let Some(s) = result.get("structuredContent").filter(|s| !s.is_null()) {
        return Ok(s.get("result").cloned().unwrap_or_else(|| s.clone()));
    }
    let parsed: Vec<Value> = texts
        .iter()
        .map(|t| serde_json::from_str(t).unwrap_or_else(|_| Value::String((*t).into())))
        .collect();
    Ok(match parsed.len() {
        1 => parsed.into_iter().next().unwrap(),
        _ => Value::Array(parsed),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_json_and_sse_replies() {
        let j = parse_rpc_reply(r#"{"jsonrpc":"2.0","id":1,"result":{"ok":true}}"#).unwrap();
        assert_eq!(j["ok"], true);
        let sse = "event: message\ndata: {\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"n\":5}}\n\n";
        assert_eq!(parse_rpc_reply(sse).unwrap()["n"], 5);
        let e = parse_rpc_reply(r#"{"jsonrpc":"2.0","id":1,"error":{"code":-1,"message":"boom"}}"#);
        assert!(e.unwrap_err().to_string().contains("boom"));
        assert!(parse_rpc_reply("<html>").is_err());
    }

    #[test]
    fn decodes_tool_results() {
        let structured = json!({"content": [], "structuredContent": {"result": [{"a": 1}]}});
        assert_eq!(tool_value(&structured).unwrap()[0]["a"], 1);
        let one = json!({"content": [{"type": "text", "text": "{\"minutes\": \"# Hi\"}"}]});
        assert_eq!(tool_value(&one).unwrap()["minutes"], "# Hi");
        let many = json!({"content": [{"type": "text", "text": "{\"id\":\"1\"}"}, {"type": "text", "text": "{\"id\":\"2\"}"}]});
        assert_eq!(tool_value(&many).unwrap().as_array().unwrap().len(), 2);
        let bad = json!({"isError": true, "content": [{"type": "text", "text": "No such meeting"}]});
        assert!(tool_value(&bad).unwrap_err().to_string().contains("No such meeting"));
    }

    #[test]
    fn joins_resource_text() {
        let r = json!({"contents": [{"uri": "a", "text": "one"}, {"uri": "b", "blob": "xx"}, {"uri": "c", "text": "two"}]});
        assert_eq!(resource_text(&r), "one\n\ntwo");
        assert_eq!(resource_text(&json!({})), "");
    }

    #[test]
    fn rejects_bad_config_without_network() {
        assert!(McpClient::connect("ftp://x", "t").is_err());
        assert!(McpClient::connect("https://x", " ").is_err());
    }
}
