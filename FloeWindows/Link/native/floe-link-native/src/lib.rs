// SPDX-License-Identifier: MPL-2.0
//! `floe_link_native.dll` — the Windows transport half of
//! `Floe.Windows.Link`.
//!
//! This crate is a deliberately thin C ABI over iroh 1.2.0 (the same version
//! bound by `iroh-ffi` 1.2.0 / `iroh-android` 1.2.0 used on the Apple and
//! Android peers). It binds one mutually-authenticated QUIC endpoint with
//! ALPN `floe/device-link/1`, moves 1 MiB-bounded request/response payloads
//! over bidirectional streams, and performs canonical endpoint-ID parsing.
//! All pairing, trust, revocation, envelope and remote-control semantics live
//! in the managed `Floe.Windows.Link` assembly so the wire contract has a
//! single implementation per language, mirroring FloeDeviceLink on Apple
//! platforms and FloeAndroid's devicelink module.

mod endpoint;
mod error;
mod ffi;

pub use endpoint::{
    AddressJson, ConnectionInner, EndpointInner, RelaySelection, ALPN, MAXIMUM_DIRECT_ADDRESSES,
    MAXIMUM_PAYLOAD_BYTES,
};
pub use error::ErrorCode;
