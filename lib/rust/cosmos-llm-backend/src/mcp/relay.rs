//! The stdio end of the tool server: what the agent actually spawns.

use std::net::SocketAddr;

use tokio::io::{AsyncRead, AsyncWrite, AsyncWriteExt};
use tokio::net::TcpStream;

/// The environment variable holding the [`ToolServer`](super::ToolServer)'s
/// address.
pub const ADDR_ENV: &str = "COSMOS_MCP_ADDR";

/// The environment variable holding its bearer token.
pub const TOKEN_ENV: &str = "COSMOS_MCP_TOKEN";

/// Connects to the server at `addr`, presents `token`, then copies bytes
/// between `input`/`output` (the relay's stdio) and the socket until both
/// directions close.
///
/// # Errors
///
/// Connecting or copying fails.
pub async fn relay_stdio<I, O>(
    addr: SocketAddr,
    token: &str,
    mut input: I,
    mut output: O,
) -> std::io::Result<()>
where
    I: AsyncRead + Unpin,
    O: AsyncWrite + Unpin,
{
    let stream = TcpStream::connect(addr).await?;
    let (mut read, mut write) = stream.into_split();
    write.write_all(format!("{token}\n").as_bytes()).await?;
    let up = async {
        tokio::io::copy(&mut input, &mut write).await?;
        write.shutdown().await
    };
    let down = async {
        tokio::io::copy(&mut read, &mut output).await?;
        output.flush().await
    };
    // The agent closing our stdin ends the session: the server finishes the
    // calls in flight, answers, and closes the socket.
    let (u, d) = tokio::join!(up, down);
    u.and(d)
}

/// [`relay_stdio`] on this process's stdin and stdout, with the address
/// and token from [`ADDR_ENV`] and [`TOKEN_ENV`]. For a host binary's own
/// relay subcommand; the `cosmos-llm-mcp-relay` binary is just this.
///
/// # Errors
///
/// A variable is missing or the address does not parse, or the relay fails.
pub async fn relay_from_env() -> std::io::Result<()> {
    let bad = |m: String| std::io::Error::new(std::io::ErrorKind::InvalidInput, m);
    let addr = std::env::var(ADDR_ENV).map_err(|_| bad(format!("{ADDR_ENV} is not set")))?;
    let addr: SocketAddr = addr
        .parse()
        .map_err(|e| bad(format!("{ADDR_ENV}={addr:?}: {e}")))?;
    let token = std::env::var(TOKEN_ENV).map_err(|_| bad(format!("{TOKEN_ENV} is not set")))?;
    relay_stdio(addr, &token, tokio::io::stdin(), tokio::io::stdout()).await
}
