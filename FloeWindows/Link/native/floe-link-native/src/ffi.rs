// SPDX-License-Identifier: MPL-2.0
//! C ABI consumed by `Floe.Windows.Link` via P/Invoke (Windows x64).
//!
//! Ownership rules:
//! - Handles are raw `Box`ed pointers; the caller frees exactly once with the
//!   matching `*_free` function.
//! - `out` string/buffer parameters are heap allocations owned by the caller,
//!   released with `floe_link_string_free` / `floe_link_buffer_free`.
//! - All functions return `0` on success, a negative `ErrorCode` on failure;
//!   `floe_link_last_error` returns a borrowed message pointer valid until
//!   the next call on the same thread.

use std::ffi::{c_char, CString};
use std::net::SocketAddr;

use iroh::PublicKey;

use crate::endpoint::{
    into_raw_buffer, parse_address_json, ConnectionInner, EndpointInner, RelaySelection,
};
use crate::error::{
    bytes_from_c, capture, clear_last_error, err, invalid, last_error_ptr, str_from_c, AbiResult,
    ErrorCode,
};

const ABI_VERSION: u32 = 1;

/// Connect/accept/request timeout ceiling passed down from managed defaults.
const DEFAULT_TIMEOUT_MS: u64 = 30_000;

#[no_mangle]
pub extern "C" fn floe_link_abi_version() -> u32 {
    ABI_VERSION
}

#[no_mangle]
pub extern "C" fn floe_link_last_error() -> *const c_char {
    last_error_ptr()
}

#[no_mangle]
pub unsafe extern "C" fn floe_link_string_free(ptr: *mut c_char) {
    if !ptr.is_null() {
        drop(unsafe { CString::from_raw(ptr) });
    }
}

#[no_mangle]
pub unsafe extern "C" fn floe_link_buffer_free(ptr: *mut u8, len: usize) {
    if !ptr.is_null() {
        drop(unsafe { Box::from_raw(std::ptr::slice_from_raw_parts_mut(ptr, len)) });
    }
}

fn out_string(value: String) -> AbiResult<*mut c_char> {
    match CString::new(value) {
        Ok(value) => Ok(value.into_raw()),
        Err(_) => err(ErrorCode::Internal, "string contains NUL"),
    }
}

fn write_out_json<T: serde::Serialize>(value: &T, out: *mut *mut c_char) -> AbiResult<()> {
    if out.is_null() {
        return invalid("null out pointer");
    }
    let text = match serde_json::to_string(value) {
        Ok(text) => text,
        Err(e) => return err(ErrorCode::Internal, format!("serialize: {e}")),
    };
    let raw = out_string(text)?;
    unsafe { *out = raw };
    Ok(())
}

/// Canonicalize an endpoint ID exactly like `EndpointId.fromString` +
/// `description` on the Apple/Android peers.
#[no_mangle]
pub unsafe extern "C" fn floe_canonical_endpoint_id(
    value: *const c_char,
    out: *mut *mut c_char,
) -> i32 {
    clear_last_error();
    let result = (|| {
        let value = str_from_c(value, "endpoint id")?
            .ok_or_else(|| (ErrorCode::InvalidInput, "null endpoint id".to_string()))?;
        let canonical: PublicKey = value.parse().map_err(|e| {
            (
                ErrorCode::InvalidInput,
                format!("invalid endpoint id {value:?}: {e}"),
            )
        })?;
        write_out_json(&canonical.to_string(), out)
    })();
    capture(result)
}

/// Bind a host-owned endpoint.
///
/// `relay_mode`: 0 = disabled, 1 = public iroh, 2 = custom (`custom_relay_url`
/// required). `bind_address` may be NULL ("0.0.0.0:0" default).
#[no_mangle]
pub unsafe extern "C" fn floe_endpoint_create(
    secret_key: *const u8,
    secret_key_len: usize,
    relay_mode: u32,
    custom_relay_url: *const c_char,
    bind_address: *const c_char,
    out_handle: *mut *mut EndpointInner,
) -> i32 {
    clear_last_error();
    let result = (|| {
        if out_handle.is_null() {
            return invalid("null out handle");
        }
        let key_bytes = bytes_from_c(secret_key, secret_key_len)?.ok_or_else(|| {
            (
                ErrorCode::InvalidInput,
                "secret key required (32 bytes)".to_string(),
            )
        })?;
        let key: &[u8; 32] = key_bytes.try_into().map_err(|_| {
            (
                ErrorCode::InvalidInput,
                "secret key must be exactly 32 bytes".to_string(),
            )
        })?;
        let relay = match relay_mode {
            0 => RelaySelection::Disabled,
            1 => RelaySelection::PublicIroh,
            2 => RelaySelection::Custom,
            other => return invalid(format!("unknown relay mode {other}")),
        };
        let custom = str_from_c(custom_relay_url, "custom relay URL")?;
        let bind = match str_from_c(bind_address, "bind address")? {
            Some(text) => Some(text.parse::<SocketAddr>().map_err(|e| {
                (
                    ErrorCode::InvalidInput,
                    format!("invalid bind address {text:?}: {e}"),
                )
            })?),
            None => None,
        };
        let inner = EndpointInner::bind(key, relay, custom, bind)?;
        unsafe { *out_handle = Box::into_raw(Box::new(inner)) };
        Ok(())
    })();
    capture(result)
}

/// # Safety: `handle` must come from `floe_endpoint_create` and not be used
/// afterwards.
#[no_mangle]
pub unsafe extern "C" fn floe_endpoint_free(handle: *mut EndpointInner) -> i32 {
    clear_last_error();
    if handle.is_null() {
        return ErrorCode::Success.as_result();
    }
    let inner = unsafe { Box::from_raw(handle) };
    inner.close();
    ErrorCode::Success.as_result()
}

fn with_endpoint<T>(
    handle: *const EndpointInner,
    operation: impl FnOnce(&EndpointInner) -> AbiResult<T>,
) -> AbiResult<T> {
    if handle.is_null() {
        return invalid("null endpoint handle");
    }
    let inner = unsafe { &*handle };
    operation(inner)
}

#[no_mangle]
pub unsafe extern "C" fn floe_endpoint_id(
    handle: *const EndpointInner,
    out: *mut *mut c_char,
) -> i32 {
    clear_last_error();
    let result = with_endpoint(handle, |e| write_out_json(&e.endpoint_id(), out));
    capture(result)
}

#[no_mangle]
pub unsafe extern "C" fn floe_endpoint_relay_urls(
    handle: *const EndpointInner,
    out: *mut *mut c_char,
) -> i32 {
    clear_last_error();
    let result = with_endpoint(handle, |e| write_out_json(&e.relay_urls(), out));
    capture(result)
}

#[no_mangle]
pub unsafe extern "C" fn floe_endpoint_listening_port(
    handle: *const EndpointInner,
    out_port: *mut u16,
) -> i32 {
    clear_last_error();
    let result = with_endpoint(handle, |e| {
        if out_port.is_null() {
            return invalid("null out port");
        }
        unsafe { *out_port = e.listening_port().unwrap_or(0) };
        Ok(())
    });
    capture(result)
}

#[no_mangle]
pub unsafe extern "C" fn floe_endpoint_address(
    handle: *const EndpointInner,
    include_direct_addresses: i32,
    out: *mut *mut c_char,
) -> i32 {
    clear_last_error();
    let result = with_endpoint(handle, |e| {
        let address = e.address(include_direct_addresses != 0)?;
        write_out_json(&address, out)
    });
    capture(result)
}

/// Wait (bounded) for home relay registration. Returns `relayUnavailable`
/// when no relay is configured.
#[no_mangle]
pub unsafe extern "C" fn floe_endpoint_wait_online(
    handle: *const EndpointInner,
    timeout_ms: u64,
) -> i32 {
    clear_last_error();
    let result = with_endpoint(handle, |e| e.wait_online(timeout_ms));
    capture(result)
}

/// Accept the next incoming connection. Returns `timedOut` when the wait
/// elapsed without a connection; the managed listener treats that as a
/// heartbeat and calls again.
#[no_mangle]
pub unsafe extern "C" fn floe_endpoint_accept(
    handle: *const EndpointInner,
    timeout_ms: u64,
    out_connection: *mut *mut ConnectionInner,
) -> i32 {
    clear_last_error();
    let result = with_endpoint(handle, |e| {
        if out_connection.is_null() {
            return invalid("null out connection");
        }
        let timeout_ms = if timeout_ms == 0 {
            DEFAULT_TIMEOUT_MS
        } else {
            timeout_ms
        };
        match e.accept(timeout_ms)? {
            Some(connection) => {
                unsafe { *out_connection = Box::into_raw(Box::new(connection)) };
                Ok(())
            }
            None => err(ErrorCode::EndpointClosed, "endpoint closed"),
        }
    });
    capture(result)
}

/// Dial a trusted peer from its JSON address.
#[no_mangle]
pub unsafe extern "C" fn floe_endpoint_connect(
    handle: *const EndpointInner,
    peer_json: *const c_char,
    timeout_ms: u64,
    out_connection: *mut *mut ConnectionInner,
) -> i32 {
    clear_last_error();
    let result = with_endpoint(handle, |e| {
        if out_connection.is_null() {
            return invalid("null out connection");
        }
        let text = str_from_c(peer_json, "peer address")?
            .ok_or_else(|| (ErrorCode::InvalidInput, "null peer address".to_string()))?;
        let peer = parse_address_json(text)?;
        let timeout_ms = if timeout_ms == 0 {
            DEFAULT_TIMEOUT_MS
        } else {
            timeout_ms
        };
        let connection = e.connect(&peer, timeout_ms)?;
        unsafe { *out_connection = Box::into_raw(Box::new(connection)) };
        Ok(())
    });
    capture(result)
}

/// # Safety: `handle` must come from accept/connect and not be used after.
#[no_mangle]
pub unsafe extern "C" fn floe_connection_free(handle: *mut ConnectionInner) {
    if !handle.is_null() {
        let mut inner = unsafe { Box::from_raw(handle) };
        inner.discard();
        inner.close();
    }
}

fn with_connection<T>(
    handle: *const ConnectionInner,
    operation: impl FnOnce(&mut ConnectionInner) -> AbiResult<T>,
) -> AbiResult<T> {
    if handle.is_null() {
        return invalid("null connection handle");
    }
    // Each accepted connection is served by a single managed thread; the raw
    // pointer is not aliased concurrently by the wrapper.
    let inner = unsafe { &mut *(handle as *mut ConnectionInner) };
    operation(inner)
}

#[no_mangle]
pub unsafe extern "C" fn floe_connection_remote_id(
    handle: *const ConnectionInner,
    out: *mut *mut c_char,
) -> i32 {
    clear_last_error();
    let result = with_connection(handle, |c| write_out_json(&c.remote_id(), out));
    capture(result)
}

/// Server side: accept the next request bi stream and return its payload
/// (allocated; freed with `floe_link_buffer_free`).
#[no_mangle]
pub unsafe extern "C" fn floe_connection_accept_request(
    handle: *const ConnectionInner,
    timeout_ms: u64,
    out_payload: *mut *mut u8,
    out_len: *mut usize,
) -> i32 {
    clear_last_error();
    let result = with_connection(handle, |c| {
        if out_payload.is_null() || out_len.is_null() {
            return invalid("null out payload");
        }
        let timeout_ms = if timeout_ms == 0 {
            DEFAULT_TIMEOUT_MS
        } else {
            timeout_ms
        };
        let payload = c.accept_request(timeout_ms)?;
        let (ptr, len) = into_raw_buffer(payload);
        unsafe {
            *out_payload = ptr;
            *out_len = len;
        }
        Ok(())
    });
    capture(result)
}

/// Server side: write the response on the pending accepted stream.
#[no_mangle]
pub unsafe extern "C" fn floe_connection_respond(
    handle: *const ConnectionInner,
    payload: *const u8,
    len: usize,
) -> i32 {
    clear_last_error();
    let result = with_connection(handle, |c| {
        let payload = bytes_from_c(payload, len)?
            .ok_or_else(|| (ErrorCode::InvalidInput, "null response payload".to_string()))?;
        c.respond(payload)
    });
    capture(result)
}

/// Server side: drop the pending accepted stream without responding.
#[no_mangle]
pub unsafe extern "C" fn floe_connection_discard(handle: *const ConnectionInner) -> i32 {
    clear_last_error();
    let result = with_connection(handle, |c| {
        c.discard();
        Ok(())
    });
    capture(result)
}

/// Client side: one request/response exchange over a fresh bi stream.
#[no_mangle]
pub unsafe extern "C" fn floe_connection_request(
    handle: *const ConnectionInner,
    payload: *const u8,
    len: usize,
    timeout_ms: u64,
    out_payload: *mut *mut u8,
    out_len: *mut usize,
) -> i32 {
    clear_last_error();
    let result = with_connection(handle, |c| {
        if out_payload.is_null() || out_len.is_null() {
            return invalid("null out payload");
        }
        let payload = bytes_from_c(payload, len)?
            .ok_or_else(|| (ErrorCode::InvalidInput, "null request payload".to_string()))?;
        let timeout_ms = if timeout_ms == 0 {
            DEFAULT_TIMEOUT_MS
        } else {
            timeout_ms
        };
        let response = c.request(payload, timeout_ms)?;
        let (ptr, len) = into_raw_buffer(response);
        unsafe {
            *out_payload = ptr;
            *out_len = len;
        }
        Ok(())
    });
    capture(result)
}

#[no_mangle]
pub unsafe extern "C" fn floe_connection_close(
    handle: *const ConnectionInner,
    error_code: u64,
) -> i32 {
    clear_last_error();
    let result = with_connection(handle, |c| {
        let _ = error_code;
        c.close();
        Ok(())
    });
    capture(result)
}
