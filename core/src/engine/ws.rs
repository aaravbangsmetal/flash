//! The small WebSocket seam under the live engines. Everything above it
//! (session setup, audio framing, event parsing) is pure and tested with
//! fixtures; only [`TungsteniteConnector`] touches the network.

use crate::engine::EngineError;
use crate::protocol::ErrorCode;
use futures_util::{SinkExt, StreamExt};
use std::fmt;
use std::future::Future;
use std::net::SocketAddr;
use std::pin::Pin;
use std::time::Duration;
use tokio::net::TcpStream;
use tokio_tungstenite::tungstenite::Message as TMessage;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::tungstenite::http::HeaderValue;

/// One WebSocket opening handshake, already built by a provider.
#[derive(Clone, PartialEq, Eq)]
pub struct WsRequest {
    pub url: String,
    pub headers: Vec<(String, String)>,
}

impl WsRequest {
    pub fn header(&self, name: &str) -> Option<&str> {
        self.headers
            .iter()
            .find(|(key, _)| key.eq_ignore_ascii_case(name))
            .map(|(_, value)| value.as_str())
    }
}

/// Never prints header values (keys). The URL carries no secret: providers
/// authenticate with headers so keys never appear in a URL.
impl fmt::Debug for WsRequest {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let headers: Vec<(&str, &str)> = self
            .headers
            .iter()
            .map(|(name, _)| {
                let shown = if is_sensitive_header(name) {
                    "<redacted>"
                } else {
                    "<value>"
                };
                (name.as_str(), shown)
            })
            .collect();
        f.debug_struct("WsRequest")
            .field("url", &self.url)
            .field("headers", &headers)
            .finish()
    }
}

fn is_sensitive_header(name: &str) -> bool {
    [
        "authorization",
        "x-goog-api-key",
        "proxy-authorization",
        "cookie",
    ]
    .iter()
    .any(|sensitive| name.eq_ignore_ascii_case(sensitive))
}

/// One incoming WebSocket message. Control frames are handled by the socket.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum WsMessage {
    Text(String),
    Binary(Vec<u8>),
    Close { code: Option<u16> },
}

pub type ConnectFuture = Pin<Box<dyn Future<Output = Result<Box<dyn Socket>, EngineError>> + Send>>;
/// One boxed socket operation. A type alias keeps the trait readable.
pub type SocketFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

/// Opens one WebSocket per session. Tests substitute a recorded fixture socket.
pub trait Connector: Send + Sync + 'static {
    fn connect(&self, request: WsRequest) -> ConnectFuture;
}

/// An open WebSocket. Writes are sent as JSON text; reads return text,
/// binary or close frames.
pub trait Socket: Send {
    fn send_text(&mut self, text: String) -> SocketFuture<'_, Result<(), EngineError>>;
    fn send_close(&mut self) -> SocketFuture<'_, ()>;
    fn recv(&mut self) -> SocketFuture<'_, Option<Result<WsMessage, EngineError>>>;
}

/// The real connector: `tokio-tungstenite` with rustls and the system roots.
pub struct TungsteniteConnector;

impl TungsteniteConnector {
    pub fn new() -> Self {
        TungsteniteConnector
    }
}

impl Default for TungsteniteConnector {
    fn default() -> Self {
        Self::new()
    }
}

impl Connector for TungsteniteConnector {
    fn connect(&self, request: WsRequest) -> ConnectFuture {
        Box::pin(async move {
            let mut client =
                request.url.as_str().into_client_request().map_err(|_| {
                    EngineError::new(ErrorCode::BrainFailed, "invalid WebSocket URL")
                })?;
            for (name, value) in &request.headers {
                let header_name =
                    tokio_tungstenite::tungstenite::http::header::HeaderName::from_bytes(
                        name.as_bytes(),
                    )
                    .map_err(|_| {
                        EngineError::new(ErrorCode::BrainFailed, "invalid request header")
                    })?;
                let header_value = HeaderValue::from_str(value).map_err(|_| {
                    EngineError::new(ErrorCode::BrainFailed, "invalid request header")
                })?;
                client.headers_mut().insert(header_name, header_value);
            }
            let tcp = connect_tcp(&client).await?;
            let (stream, _response) =
                tokio_tungstenite::client_async_tls_with_config(client, tcp, None, None)
                    .await
                    .map_err(ws_error)?;
            Ok(Box::new(TungsteniteSocket { stream }) as Box<dyn Socket>)
        })
    }
}

/// Opens the TCP connection ourselves, trying IPv4 before IPv6. The default
/// connector tries addresses in resolver order; on networks with a broken
/// IPv6 route that waits for the whole connect timeout even though IPv4 is
/// healthy.
async fn connect_tcp(
    request: &tokio_tungstenite::tungstenite::http::Request<()>,
) -> Result<TcpStream, EngineError> {
    let uri = request.uri();
    let host = uri
        .host()
        .ok_or_else(|| EngineError::new(ErrorCode::BrainFailed, "invalid WebSocket URL"))?;
    let default_port = if uri.scheme_str() == Some("ws") {
        80
    } else {
        443
    };
    let port = uri.port_u16().unwrap_or(default_port);
    let addresses: Vec<SocketAddr> = tokio::net::lookup_host((host, port))
        .await
        .map_err(|_| EngineError::new(ErrorCode::BrainFailed, "could not reach the provider"))?
        .collect();
    let (v4, v6): (Vec<SocketAddr>, Vec<SocketAddr>) =
        addresses.into_iter().partition(SocketAddr::is_ipv4);
    for address in v4.into_iter().chain(v6) {
        match tokio::time::timeout(Duration::from_secs(4), TcpStream::connect(address)).await {
            Ok(Ok(stream)) => {
                let _ = stream.set_nodelay(true);
                return Ok(stream);
            }
            _ => continue,
        }
    }
    Err(EngineError::new(
        ErrorCode::BrainFailed,
        "could not reach the provider",
    ))
}

type LiveStream =
    tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;

struct TungsteniteSocket {
    stream: LiveStream,
}

impl Socket for TungsteniteSocket {
    fn send_text(&mut self, text: String) -> SocketFuture<'_, Result<(), EngineError>> {
        Box::pin(async move {
            self.stream
                .send(TMessage::Text(text.into()))
                .await
                .map_err(ws_error)
        })
    }

    fn send_close(&mut self) -> SocketFuture<'_, ()> {
        Box::pin(async move {
            let _ = self.stream.send(TMessage::Close(None)).await;
        })
    }

    fn recv(&mut self) -> SocketFuture<'_, Option<Result<WsMessage, EngineError>>> {
        Box::pin(async move {
            loop {
                match self.stream.next().await {
                    Some(Ok(TMessage::Text(text))) => {
                        return Some(Ok(WsMessage::Text(text.as_str().to_owned())));
                    }
                    Some(Ok(TMessage::Binary(bytes))) => {
                        return Some(Ok(WsMessage::Binary(bytes.to_vec())));
                    }
                    Some(Ok(TMessage::Close(frame))) => {
                        let code = frame.map(|frame| u16::from(frame.code));
                        return Some(Ok(WsMessage::Close { code }));
                    }
                    Some(Ok(TMessage::Ping(_) | TMessage::Pong(_) | TMessage::Frame(_))) => {}
                    Some(Err(err)) => return Some(Err(ws_error(err))),
                    None => return None,
                }
            }
        })
    }
}

/// Safe for logs: no URL query, key or provider text.
fn ws_error(error: tokio_tungstenite::tungstenite::Error) -> EngineError {
    use tokio_tungstenite::tungstenite::Error as WsError;
    match error {
        WsError::Http(response) => {
            let status = response.status().as_u16();
            let message = match status {
                401 | 403 => format!("provider rejected the key (HTTP {status})"),
                _ => format!("provider returned HTTP {status}"),
            };
            EngineError::new(ErrorCode::BrainFailed, message)
        }
        WsError::Io(io) if io.kind() == std::io::ErrorKind::TimedOut => {
            EngineError::new(ErrorCode::BrainTimeout, "request timed out")
        }
        WsError::Url(_) => EngineError::new(ErrorCode::BrainFailed, "invalid WebSocket URL"),
        _ => EngineError::new(ErrorCode::BrainFailed, "could not reach the provider"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn debug_redacts_keys_in_headers() {
        let request = WsRequest {
            url: "wss://provider.test/live".into(),
            headers: vec![
                ("Authorization".into(), "Bearer sk-secret".into()),
                ("x-goog-api-key".into(), "AIza-secret".into()),
                ("Content-Type".into(), "application/json".into()),
            ],
        };
        let printed = format!("{request:?}");
        assert!(!printed.contains("sk-secret"));
        assert!(!printed.contains("AIza-secret"));
        assert!(printed.contains("<redacted>"));
        assert_eq!(request.header("x-goog-api-key"), Some("AIza-secret"));
        assert_eq!(request.header("missing"), None);
    }
}
