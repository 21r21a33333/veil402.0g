//! Serves the enclave to buyers.

use veil402_gateway::app::{Config, serve};

/// Answers whether this service is listening, for a runtime that has no shell
/// to curl with. The socket is bound only once startup has finished, so a
/// successful connect is the same claim `/healthz` makes.
fn healthy(bind: &str) -> bool {
    use std::{net::{TcpStream, ToSocketAddrs}, time::Duration};
    bind.to_socket_addrs()
        .ok()
        .and_then(|mut addrs| addrs.next())
        .is_some_and(|addr| TcpStream::connect_timeout(&addr, Duration::from_secs(2)).is_ok())
}

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    // Read before the subscriber exists, so RUST_LOG can come from the file too.
    if std::env::args().any(|arg| arg == "--healthcheck") {
        let bind = std::env::var("VEIL_GATEWAY_BIND").unwrap_or_else(|_| "127.0.0.1:8401".into());
        std::process::exit(i32::from(!healthy(&bind)));
    }
    let environment = match dotenvy::dotenv() {
        Ok(path) => Some(path),
        Err(error) if error.not_found() => None,
        Err(error) => return Err(error.into()),
    };
    tracing_subscriber::fmt()
        .with_env_filter(tracing_subscriber::EnvFilter::from_default_env())
        .init();
    if let Some(path) = environment {
        tracing::debug!(?path, "read environment file");
    }
    Ok(serve(Config::from_env()?).await?)
}
