//! The semantic gateway without a server: the same protocol, hub and per-client runtimes
//! the Remote WebSocket uses, reached through in-process channels. A native app embeds this
//! instead of running `yeet remote`, so it opens no port and has no login, cookie or origin.

use std::{future::Future, sync::Arc};

use anyhow::{Result, anyhow};
use axum::extract::ws::Message;
use serde_json::{Value, json};
use tokio::sync::mpsc;

use super::{
    protocol::{
        REMOTE_PROTOCOL_FEATURES, REMOTE_PROTOCOL_MAX_VERSION, REMOTE_PROTOCOL_MIN_VERSION,
        REMOTE_PROTOCOL_VERSION,
    },
    websocket::{GatewaySocket, MAX_REMOTE_ATTACHMENT_BYTES, RemoteHub, serve_socket},
};

#[derive(Clone)]
pub struct EmbeddedGateway {
    hub: Arc<RemoteHub>,
}

impl Default for EmbeddedGateway {
    fn default() -> Self {
        Self::new()
    }
}

impl EmbeddedGateway {
    pub fn new() -> Self {
        Self { hub: Arc::new(RemoteHub::new()) }
    }

    /// What `GET /api/protocol` answers on a Remote server.
    pub fn protocol_info(&self) -> Value {
        json!({
            "version": REMOTE_PROTOCOL_VERSION,
            "minVersion": REMOTE_PROTOCOL_MIN_VERSION,
            "maxVersion": REMOTE_PROTOCOL_MAX_VERSION,
            "websocket": "/api/ws",
            "features": REMOTE_PROTOCOL_FEATURES,
        })
    }

    /// Opens one connection. `deliver` receives every server message as JSON text, in order;
    /// it is called with `None` once when the connection ends. Spawn the returned future on an
    /// async runtime; dropping the [`EmbeddedConnection`] ends it.
    pub fn open<F>(&self, deliver: F) -> (EmbeddedConnection, impl Future<Output = ()> + Send + 'static)
    where
        F: Fn(Option<String>) + Send + Sync + 'static,
    {
        let (inbound, receiver) = mpsc::unbounded_channel();
        let hub = Arc::clone(&self.hub);
        let deliver: Deliver = Arc::new(deliver);
        let socket = ChannelSocket { receiver, deliver: Arc::clone(&deliver) };
        let run = async move {
            serve_socket(socket, hub).await;
            deliver(None);
        };
        (EmbeddedConnection { inbound }, run)
    }

    pub fn store_attachment(&self, media_type: String, bytes: Vec<u8>, name: Option<String>) -> Result<Value> {
        if bytes.is_empty() {
            return Err(anyhow!("attachment body is empty"));
        }
        if bytes.len() > MAX_REMOTE_ATTACHMENT_BYTES {
            return Err(anyhow!("attachment is larger than 20 MiB"));
        }
        let size = bytes.len();
        let id = self.hub.store_attachment(media_type.clone(), bytes, name.clone())?;
        Ok(json!({ "id": id, "name": name, "media_type": media_type, "size": size }))
    }

    pub fn remove_attachment(&self, id: &str) -> Result<bool> {
        self.hub.remove_attachment(id)
    }
}

pub struct EmbeddedConnection {
    inbound: mpsc::UnboundedSender<String>,
}

impl EmbeddedConnection {
    /// Queues one client protocol message (JSON text). Order is preserved.
    pub fn send(&self, text: String) -> Result<()> {
        self.inbound.send(text).map_err(|_| anyhow!("the connection is closed"))
    }
}

type Deliver = Arc<dyn Fn(Option<String>) + Send + Sync>;

struct ChannelSocket {
    receiver: mpsc::UnboundedReceiver<String>,
    deliver: Deliver,
}

impl GatewaySocket for ChannelSocket {
    async fn recv(&mut self) -> Option<Result<Message>> {
        self.receiver.recv().await.map(|text| Ok(Message::Text(text.into())))
    }

    async fn send(&mut self, message: Message) -> Result<()> {
        match message {
            Message::Text(text) => (self.deliver)(Some(text.as_str().to_owned())),
            _ => {}
        }
        Ok(())
    }
}
