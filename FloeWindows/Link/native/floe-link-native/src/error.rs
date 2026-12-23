// SPDX-License-Identifier: MPL-2.0
//! Thread-local last-error storage for the C ABI.
//!
//! Every FFI function returns `0` on success and a negative [`ErrorCode`] on
//! failure. After a failure, the managed side calls `floe_link_last_error`
//! to retrieve a human-readable message. The returned pointer is borrowed
//! and stays valid until the next FFI call on the same thread.

use std::cell::RefCell;
use std::ffi::{c_char, CString};

/// Error codes mirroring `FloeDeviceLinkError` / `DeviceHistorySyncError` on
/// the Apple/Android peers. The managed side maps these onto its public
/// exception kinds; the numeric values are part of the ABI (v1) and must stay
/// stable.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(i32)]
pub enum ErrorCode {
    Success = 0,
    /// Catch-all transport/bind failure.
    Unavailable = -1,
    EndpointClosed = -2,
    RelayUnavailable = -3,
    RelayNotAllowed = -4,
    MissingAddress = -5,
    TooManyDirectAddresses = -6,
    SelfConnection = -7,
    PeerNotAuthorized = -8,
    UnexpectedProtocol = -9,
    EmptyPayload = -10,
    PayloadTooLarge = -11,
    InvalidInput = -12,
    TimedOut = -13,
    UnsupportedVersion = -14,
    NotShared = -15,
    InvalidResponse = -16,
    TooLarge = -17,
    Internal = -18,
}

impl ErrorCode {
    pub fn as_result(self) -> i32 {
        self as i32
    }
}

pub type AbiResult<T> = Result<T, (ErrorCode, String)>;

pub fn err<T>(code: ErrorCode, message: impl Into<String>) -> AbiResult<T> {
    Err((code, message.into()))
}

pub fn invalid<T>(message: impl Into<String>) -> AbiResult<T> {
    err(ErrorCode::InvalidInput, message)
}

thread_local! {
    static LAST_ERROR: RefCell<Option<CString>> = const { RefCell::new(None) };
}

static EMPTY: &[u8] = b"\0";

pub fn set_last_error(message: impl AsRef<str>) {
    let text = message.as_ref();
    let cleaned: String = text.chars().filter(|c| *c != '\0').collect();
    LAST_ERROR.with(|cell| *cell.borrow_mut() = Some(CString::new(cleaned).expect("no NUL")));
}

pub fn set_last_error_fmt(args: std::fmt::Arguments) {
    set_last_error(format!("{args}"));
}

pub fn last_error_ptr() -> *const c_char {
    LAST_ERROR.with(|cell| match cell.borrow().as_ref() {
        Some(value) => value.as_ptr(),
        None => EMPTY.as_ptr().cast(),
    })
}

/// Clear the thread-local error (called at the top of every FFI entry point).
pub fn clear_last_error() {
    LAST_ERROR.with(|cell| *cell.borrow_mut() = None);
}

pub fn capture<T>(result: AbiResult<T>) -> i32 {
    match result {
        Ok(_) => ErrorCode::Success.as_result(),
        Err((code, message)) => {
            set_last_error(message);
            code.as_result()
        }
    }
}

/// # Safety: `ptr` must be NULL or a valid NUL-terminated C string.
pub unsafe fn str_from_c<'a>(ptr: *const c_char, what: &str) -> AbiResult<Option<&'a str>> {
    if ptr.is_null() {
        return Ok(None);
    }
    let bytes = unsafe { std::ffi::CStr::from_ptr(ptr) }.to_bytes();
    match std::str::from_utf8(bytes) {
        Ok(value) => Ok(Some(value)),
        Err(_) => invalid(format!("{what} is not valid UTF-8")),
    }
}

/// # Safety: `ptr`/`len` must describe a readable byte range when non-null.
pub unsafe fn bytes_from_c<'a>(ptr: *const u8, len: usize) -> AbiResult<Option<&'a [u8]>> {
    if ptr.is_null() {
        if len == 0 {
            return Ok(None);
        }
        return invalid("non-zero length with null pointer");
    }
    Ok(Some(unsafe { std::slice::from_raw_parts(ptr, len) }))
}
