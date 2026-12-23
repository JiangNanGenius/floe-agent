// SPDX-License-Identifier: MPL-2.0
//! Thin iroh transport mirroring `FloeDeviceLink` /
//! `FloeDeviceLinkConnection` from `FloeDeviceLink/Sources/FloeDeviceLink`.
//!
//! Trust decisions live in the managed `LinkEngine`; this crate only owns
//! binding, mutually authenticated QUIC connections and the 1 MiB bounded
//! request/response stream exchange. Wire *content* (the JSON envelope) is
//! fully managed.

use std::collections::BTreeSet;
use std::net::SocketAddr;
use std::sync::OnceLock;
use std::time::Duration;

use iroh::endpoint::Connection;
use iroh::{Endpoint, EndpointAddr, PublicKey, RelayMode, RelayUrl, SecretKey, TransportAddr};
use serde::{Deserialize, Serialize};
use tokio::runtime::Runtime;
use tokio::time::timeout;

use crate::error::{err, invalid, AbiResult, ErrorCode};

/// ALPN negotiated with every existing Floe peer (Swift `FloeDeviceLink.alpn`
/// and Kotlin `FloeDeviceLink.ALPN` both pin this exact byte string).
pub const ALPN: &[u8] = b"floe/device-link/1";

/// Per-connection and per-payload bounds from `FloeDeviceLinkConnection`.
pub const MAXIMUM_PAYLOAD_BYTES: usize = 1_048_576;
pub const MAXIMUM_DIRECT_ADDRESSES: usize = 16;
/// Matches the Apple/Kotlin peers: 8 concurrent bi streams, no uni streams.
const MAX_CONCURRENT_BI_STREAMS: u32 = 8;
const MAX_CONCURRENT_UNI_STREAMS: u32 = 0;

static RUNTIME: OnceLock<Runtime> = OnceLock::new();

pub fn runtime() -> AbiResult<&'static Runtime> {
    if let Some(runtime) = RUNTIME.get() {
        return Ok(runtime);
    }
    // OnceLock::get_or_try_init is unstable; publish manually so a losing
    // racer returns the winner's runtime.
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .thread_name("floe-link")
        .enable_all()
        .build()
        .map_err(|e| (ErrorCode::Unavailable, format!("tokio runtime: {e}")))?;
    match RUNTIME.set(runtime) {
        Ok(()) => Ok(RUNTIME.get().expect("runtime just published")),
        Err(_) => Ok(RUNTIME.get().expect("runtime published by winner")),
    }
}

/// Drive one future to completion on the shared runtime. `block_on` returns
/// the future's output directly (not a Result); callers unwrap their own
/// inner Results.
fn run<F>(future: F) -> AbiResult<F::Output>
where
    F: std::future::Future,
{
    let runtime = runtime()?;
    Ok(runtime.block_on(future))
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RelaySelection {
    Disabled,
    PublicIroh,
    Custom,
}

/// JSON view of `FloeDeviceLinkAddress`. Field names are the frozen Swift
/// Codable names shared with Android (`endpointID`, `relayURL`,
/// `directAddresses`).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AddressJson {
    pub endpointID: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub relayURL: Option<String>,
    #[serde(default)]
    pub directAddresses: Vec<String>,
}

/// A bound, host-owned endpoint. Changing peer approvals never rebinds; the
/// address (and UDP port) stays stable for the process lifetime.
pub struct EndpointInner {
    endpoint: Endpoint,
    relay_urls: BTreeSet<String>,
}

/// An authenticated QUIC connection to one peer.
pub struct ConnectionInner {
    connection: Connection,
    /// The send half of the bi stream most recently handed out by
    /// `accept_request`, waiting for `respond`/`discard`. One slot per
    /// connection matches the managed serve loop (accept -> handle ->
    /// respond).
    pending_send: Option<iroh::endpoint::SendStream>,
}

fn parse_public_key(value: &str) -> AbiResult<PublicKey> {
    value.parse::<PublicKey>().map_err(|e| {
        (
            ErrorCode::InvalidInput,
            format!("invalid endpoint id {value:?}: {e}"),
        )
    })
}

fn parse_relay_url(url: &str) -> AbiResult<RelayUrl> {
    let parsed: RelayUrl = match url.parse() {
        Ok(value) => value,
        Err(e) => {
            return err(
                ErrorCode::RelayNotAllowed,
                format!("invalid relay URL: {e}"),
            )
        }
    };
    let inner = &*parsed;
    if inner.scheme() != "https"
        || inner.host().is_none()
        || !inner.username().is_empty()
        || inner.password().is_some()
        || inner.query().is_some()
        || inner.fragment().is_some()
    {
        return err(
            ErrorCode::RelayNotAllowed,
            "relay URL must be https without credentials, query or fragment",
        );
    }
    Ok(parsed)
}

fn parse_direct_address(value: &str) -> AbiResult<SocketAddr> {
    value.parse::<SocketAddr>().map_err(|e| {
        (
            ErrorCode::InvalidInput,
            format!("invalid direct address {value:?}: {e}"),
        )
    })
}

impl EndpointInner {
    pub fn bind(
        secret_key_bytes: &[u8; 32],
        relay: RelaySelection,
        custom_relay_url: Option<&str>,
        bind_address: Option<SocketAddr>,
    ) -> AbiResult<EndpointInner> {
        let secret_key = SecretKey::from_bytes(secret_key_bytes);
        let relay_mode = match relay {
            RelaySelection::Disabled => RelayMode::Disabled,
            RelaySelection::PublicIroh => RelayMode::Default,
            RelaySelection::Custom => {
                let url = custom_relay_url.ok_or_else(|| {
                    (
                        ErrorCode::RelayNotAllowed,
                        "custom relay selected without a URL".to_string(),
                    )
                })?;
                RelayMode::custom([parse_relay_url(url)?])
            }
        };
        let relay_urls: BTreeSet<String> = relay_mode
            .relay_map()
            .urls::<Vec<_>>()
            .into_iter()
            .map(|u| u.to_string())
            .collect();

        let mut builder = Endpoint::builder(iroh::endpoint::presets::Minimal)
            .secret_key(secret_key)
            .alpns(vec![ALPN.to_vec()])
            .relay_mode(relay_mode);
        if let Some(addr) = bind_address {
            // bind_addr replaces only one family. An explicit loopback bind
            // must not leave the opposite family's wildcard socket listening.
            if addr.ip().to_canonical().is_loopback() {
                // Gateway discovery has its own UDP sockets and is unnecessary
                // on loopback. Keep relay selection independent of IP binds.
                builder = builder
                    .clear_ip_transports()
                    .portmapper_config(iroh::endpoint::PortmapperConfig::Disabled);
            }
            builder = builder
                .bind_addr(addr)
                .map_err(|e| (ErrorCode::Unavailable, format!("bind address: {e}")))?;
        }
        let endpoint = run(async move {
            builder
                .bind()
                .await
                .map_err(|e| (ErrorCode::Unavailable, format!("endpoint bind: {e}")))
        })??;
        Ok(EndpointInner {
            endpoint,
            relay_urls,
        })
    }

    pub fn endpoint_id(&self) -> String {
        self.endpoint.id().to_string()
    }

    pub fn relay_urls(&self) -> Vec<String> {
        self.relay_urls.iter().cloned().collect()
    }

    pub fn listening_port(&self) -> Option<u16> {
        self.endpoint
            .bound_sockets()
            .into_iter()
            .min_by_key(|addr| !addr.is_ipv4())
            .map(|addr| addr.port())
    }

    pub fn address(&self, include_direct_addresses: bool) -> AbiResult<AddressJson> {
        let addr = self.endpoint.addr();
        let relay_url = addr.relay_urls().next().map(|u| u.to_string());
        let direct_addresses = if include_direct_addresses {
            addr.ip_addrs()
                .take(MAXIMUM_DIRECT_ADDRESSES)
                .map(|a| a.to_string())
                .collect()
        } else {
            Vec::new()
        };
        Ok(AddressJson {
            endpointID: addr.id.to_string(),
            relayURL: relay_url,
            directAddresses: direct_addresses,
        })
    }

    /// Wait for home relay registration, mirroring
    /// `FloeDeviceLink.waitForRelayAddress()`.
    pub fn wait_online(&self, timeout_ms: u64) -> AbiResult<()> {
        if self.endpoint.is_closed() {
            return err(ErrorCode::EndpointClosed, "endpoint is closed");
        }
        if self.relay_urls.is_empty() {
            return err(ErrorCode::RelayUnavailable, "no relay configured");
        }
        let endpoint = self.endpoint.clone();
        run(async move {
            match timeout(Duration::from_millis(timeout_ms), endpoint.online()).await {
                Ok(()) => Ok(()),
                Err(_) => err(
                    ErrorCode::TimedOut,
                    "timed out waiting for relay registration",
                ),
            }
        })??;
        let addr = self.address(false)?;
        match addr.relayURL {
            Some(url) if self.relay_urls.contains(&url) => Ok(()),
            _ => err(
                ErrorCode::RelayUnavailable,
                "home relay URL not in configured relay map",
            ),
        }
    }

    /// Dial an already trusted peer. The managed side performs the trust
    /// check before calling; this still enforces relay membership and address
    /// shape so direct use stays safe.
    pub fn connect(&self, peer: &AddressJson, timeout_ms: u64) -> AbiResult<ConnectionInner> {
        if self.endpoint.is_closed() {
            return err(ErrorCode::EndpointClosed, "endpoint is closed");
        }
        let peer_id = parse_public_key(&peer.endpointID)?;
        if peer_id == self.endpoint.id() {
            return err(ErrorCode::SelfConnection, "cannot connect to self");
        }
        if peer.directAddresses.len() > MAXIMUM_DIRECT_ADDRESSES {
            return err(
                ErrorCode::TooManyDirectAddresses,
                "more than 16 direct addresses",
            );
        }
        let mut addrs: Vec<TransportAddr> = Vec::new();
        if let Some(relay_url) = peer.relayURL.as_deref() {
            if self.relay_urls.contains(relay_url) {
                addrs.push(TransportAddr::Relay(parse_relay_url(relay_url)?));
            } else if peer.directAddresses.is_empty() {
                // Never contact a relay this device has not configured.
                return err(
                    ErrorCode::RelayNotAllowed,
                    "peer relay URL is not configured locally",
                );
            }
        }
        for direct in &peer.directAddresses {
            addrs.push(TransportAddr::Ip(parse_direct_address(direct)?));
        }
        if addrs.is_empty() {
            return err(
                ErrorCode::MissingAddress,
                "no relay URL and no direct addresses",
            );
        }
        let destination = EndpointAddr::from_parts(peer_id, addrs);
        let endpoint = self.endpoint.clone();
        let connection = run(async move {
            match timeout(
                Duration::from_millis(timeout_ms),
                endpoint.connect(destination, ALPN),
            )
            .await
            {
                Ok(result) => result.map_err(|e| (ErrorCode::Unavailable, format!("connect: {e}"))),
                Err(_) => err(ErrorCode::TimedOut, "connect timed out"),
            }
        })??;
        self.validate(connection, Some(peer_id))
    }

    /// Accept one incoming, mutually authenticated connection. The managed
    /// listener re-checks the authenticated peer against its trust set.
    pub fn accept(&self, timeout_ms: u64) -> AbiResult<Option<ConnectionInner>> {
        let endpoint = self.endpoint.clone();
        let incoming = run(async move {
            match timeout(Duration::from_millis(timeout_ms), endpoint.accept()).await {
                Ok(incoming) => Ok(incoming),
                Err(_) => err(ErrorCode::TimedOut, "accept timed out"),
            }
        })??;
        let Some(incoming) = incoming else {
            return Ok(None);
        };
        let connection = run(async move {
            timeout(Duration::from_secs(5), incoming)
                .await
                .map_err(|_| (ErrorCode::TimedOut, "handshake timed out".to_string()))?
                .map_err(|e| (ErrorCode::Unavailable, format!("incoming connection: {e}")))
        })??;
        Ok(Some(self.validate(connection, None)?))
    }

    fn validate(
        &self,
        connection: Connection,
        expected_peer: Option<PublicKey>,
    ) -> AbiResult<ConnectionInner> {
        if connection.alpn() != ALPN {
            connection.close(1u32.into(), b"unexpected-protocol");
            return err(ErrorCode::UnexpectedProtocol, "unexpected ALPN");
        }
        let remote = connection.remote_id();
        if expected_peer
            .map(|expected| expected != remote)
            .unwrap_or(false)
        {
            connection.close(1u32.into(), b"unexpected-peer");
            return err(
                ErrorCode::PeerNotAuthorized,
                "connected peer does not match address",
            );
        }
        connection.set_max_concurrent_bi_streams(MAX_CONCURRENT_BI_STREAMS.into());
        connection.set_max_concurrent_uni_streams(MAX_CONCURRENT_UNI_STREAMS.into());
        Ok(ConnectionInner {
            connection,
            pending_send: None,
        })
    }

    pub fn close(&self) {
        let _ = run(self.endpoint.close());
    }
}

impl ConnectionInner {
    pub fn remote_id(&self) -> String {
        self.connection.remote_id().to_string()
    }

    fn validate_payload(payload: &[u8]) -> AbiResult<()> {
        if payload.is_empty() {
            return err(ErrorCode::EmptyPayload, "empty payload");
        }
        if payload.len() > MAXIMUM_PAYLOAD_BYTES {
            return err(ErrorCode::PayloadTooLarge, "payload exceeds 1 MiB");
        }
        Ok(())
    }

    /// Client side: one request/response over a fresh bi stream.
    pub fn request(&self, payload: &[u8], timeout_ms: u64) -> AbiResult<Vec<u8>> {
        Self::validate_payload(payload)?;
        let connection = self.connection.clone();
        let payload = payload.to_vec();
        run(async move {
            match timeout(Duration::from_millis(timeout_ms), async {
                let (mut send, mut recv) = connection
                    .open_bi()
                    .await
                    .map_err(|e| (ErrorCode::Unavailable, format!("open bi: {e}")))?;
                send.write_all(&payload)
                    .await
                    .map_err(|e| (ErrorCode::Unavailable, format!("write: {e}")))?;
                send.finish()
                    .map_err(|e| (ErrorCode::Unavailable, format!("finish: {e}")))?;
                let response = recv
                    .read_to_end(MAXIMUM_PAYLOAD_BYTES)
                    .await
                    .map_err(|e| (ErrorCode::Unavailable, format!("read: {e}")))?;
                Ok::<Vec<u8>, (ErrorCode, String)>(response)
            })
            .await
            {
                Ok(result) => result,
                Err(_) => err(ErrorCode::TimedOut, "request timed out"),
            }
        })?
    }

    /// Server side: accept the next bi stream and read the request payload.
    /// The matching send half stays queued until `respond` or `discard`.
    pub fn accept_request(&mut self, timeout_ms: u64) -> AbiResult<Vec<u8>> {
        let connection = self.connection.clone();
        let (payload, send) = run(async move {
            match timeout(Duration::from_millis(timeout_ms), async {
                let (send, mut recv) = connection
                    .accept_bi()
                    .await
                    .map_err(|e| (ErrorCode::Unavailable, format!("accept bi: {e}")))?;
                let payload = recv
                    .read_to_end(MAXIMUM_PAYLOAD_BYTES)
                    .await
                    .map_err(|e| (ErrorCode::Unavailable, format!("read: {e}")))?;
                Ok::<(Vec<u8>, iroh::endpoint::SendStream), (ErrorCode, String)>((payload, send))
            })
            .await
            {
                Ok(result) => result,
                Err(_) => err(ErrorCode::TimedOut, "accept timed out"),
            }
        })??;
        Self::validate_payload(&payload)?;
        self.pending_send = Some(send);
        Ok(payload)
    }

    /// Server side: finish the response on the pending accepted stream.
    pub fn respond(&mut self, payload: &[u8]) -> AbiResult<()> {
        Self::validate_payload(payload)?;
        let mut send = match self.pending_send.take() {
            Some(send) => send,
            None => return err(ErrorCode::Internal, "no pending request to respond to"),
        };
        let payload = payload.to_vec();
        run(async move {
            timeout(Duration::from_secs(5), send.write_all(&payload))
                .await
                .map_err(|_| (ErrorCode::TimedOut, "response timed out".to_string()))?
                .map_err(|e| (ErrorCode::Unavailable, format!("write: {e}")))?;
            send.finish()
                .map_err(|e| (ErrorCode::Unavailable, format!("finish: {e}")))?;
            Ok::<(), (ErrorCode, String)>(())
        })??;
        Ok(())
    }

    /// Server side: reset the pending accepted stream after a handler error.
    pub fn discard(&mut self) {
        if let Some(mut send) = self.pending_send.take() {
            let _ = run(async move {
                let _ = send.reset(1u32.into());
                Ok::<(), (ErrorCode, String)>(())
            });
        }
    }

    pub fn close(&self) {
        self.connection.close(0u32.into(), b"");
    }
}

/// Owned-buffer transfer to the caller (freed with `floe_link_buffer_free`).
pub fn into_raw_buffer(bytes: Vec<u8>) -> (*mut u8, usize) {
    let mut boxed = bytes.into_boxed_slice();
    let ptr = boxed.as_mut_ptr();
    let len = boxed.len();
    std::mem::forget(boxed);
    (ptr, len)
}

pub fn parse_address_json(text: &str) -> AbiResult<AddressJson> {
    match serde_json::from_str(text) {
        Ok(value) => Ok(value),
        Err(e) => invalid(format!("invalid address JSON: {e}")),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn assert_loopback_only(bind: &str) {
        let requested: SocketAddr = bind.parse().unwrap();
        let host = EndpointInner::bind(&[7; 32], RelaySelection::Disabled, None, Some(requested))
            .expect("bind explicit loopback");
        let sockets = host.endpoint.bound_sockets();
        let port = host.listening_port();
        let hints = host.address(true).unwrap();
        host.close();
        assert_eq!(sockets.len(), 1, "unexpected additional UDP listener");
        let local = sockets[0];
        assert_eq!(local.ip(), requested.ip());
        assert_ne!(local.port(), 0);
        assert_eq!(port, Some(local.port()));
        assert!(hints.relayURL.is_none());
        for hint in hints.directAddresses {
            assert_eq!(hint.parse::<SocketAddr>().unwrap(), local);
        }
    }

    #[test]
    fn ipv4_loopback_has_no_ipv6_wildcard() {
        assert_loopback_only("127.0.0.1:0");
    }

    #[test]
    fn ipv6_loopback_has_no_ipv4_wildcard() {
        if std::net::UdpSocket::bind("[::1]:0").is_ok() {
            assert_loopback_only("[::1]:0");
        }
    }
}
