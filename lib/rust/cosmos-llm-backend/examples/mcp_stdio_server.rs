//! A `ToolServer` on stdio over a small registry, for MCP clients to test
//! against: the Ruby `cosmos-llm-mcp` gem's integration test runs it as a
//! real peer. Every call is allowed.
//!
//! ```text
//! cargo build --example mcp_stdio_server --features mcp
//! ```

use std::sync::Arc;

use cosmos_llm_backend::mcp::ToolServer;
use cosmos_llm_tool::{AllowAll, ParameterType, Registry, ToolDefinition};
use serde_json::json;

#[tokio::main(flavor = "current_thread")]
async fn main() -> std::io::Result<()> {
    let mut registry = Registry::new();
    registry.register(
        ToolDefinition::new("echo")
            .description("Echoes text")
            .param("text", ParameterType::String, true, "what to echo")
            .read_only(true)
            .idempotent(true)
            .handler(|p| Ok(p["text"].clone())),
    );
    registry.register(
        ToolDefinition::new("paint")
            .description("Paints a picture")
            .destructive(true)
            .billable(true)
            .handler(|_| Ok(json!("painted"))),
    );
    let server = ToolServer::new(Arc::new(registry), Arc::new(AllowAll)).name("cosmos-example");
    server.serve(tokio::io::stdin(), tokio::io::stdout()).await
}
