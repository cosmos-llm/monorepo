//! The stdio MCP server a foreign agent is given for our tools: it relays
//! to the host's `ToolServer` at `COSMOS_MCP_ADDR`, authenticating with
//! `COSMOS_MCP_TOKEN`. See `cosmos_llm_backend::mcp`.

#[tokio::main(flavor = "current_thread")]
async fn main() {
    if let Err(e) = cosmos_llm_backend::mcp::relay_from_env().await {
        eprintln!("cosmos-llm-mcp-relay: {e}");
        std::process::exit(1);
    }
}
