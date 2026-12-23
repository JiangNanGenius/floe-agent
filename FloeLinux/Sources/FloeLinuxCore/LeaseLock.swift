// SPDX-License-Identifier: MPL-2.0
import Foundation

/// Exclusive execution lease over one state root. The lease file lives beside
/// the journal; acquiring is `flock(LOCK_EX|LOCK_NB)` on a 0600 file owned by
/// the current user, and the descriptor stays open (and thus the lock held)
/// until `release()` or process death. A holder that dies without settling the
/// run leaves a non-terminal tail, which status reports as `stale` and which
/// only an explicit recover may settle.
// All access to the mutable descriptor is serialized by `lock`.
public final class FloeLinuxLeaseLock: @unchecked Sendable {
    public enum Acquisition: Sendable, Equatable {
        case acquired
        case heldByOther
        case error(Int32)
    }

    private let path: String
    private let lock = NSLock()
    private var fd: Int32 = -1

    public init(path: String) {
        self.path = path
    }

    deinit { release() }

    /// Non-blocking exclusive acquire. The first caller creates the lease
    /// file 0600; an existing file is opened and its ownership/permissions
    /// re-validated before locking.
    public func acquire() -> Acquisition {
        lock.lock()
        defer { lock.unlock() }
        if fd >= 0 { return .acquired }

        let flags = O_RDWR | O_CREAT | O_NOFOLLOW
        let result = FloePOSIX.openFile(path, flags: flags, mode: 0o600)
        if result.fd < 0 && result.errno == ELOOP {
            return .error(ELOOP)
        }
        if result.fd < 0 {
            return .error(result.errno)
        }
        let descriptor = result.fd
        guard let info = FloePOSIX.fstatFD(descriptor) else {
            _ = close(descriptor)
            return .error(EBADF)
        }
        guard info.isRegularFile, info.uid == FloePOSIX.effectiveUID, info.nlink == 1 else {
            _ = close(descriptor)
            return .error(EPERM)
        }
        guard let bits = FloePOSIX.permissionBits(path), bits == 0o600 else {
            _ = close(descriptor)
            return .error(EPERM)
        }
        let rc = FloePOSIX.flockFD(descriptor, operation: LOCK_EX | LOCK_NB)
        if rc == EWOULDBLOCK { _ = close(descriptor); return .heldByOther }
        if rc != 0 { _ = close(descriptor); return .error(rc) }
        fd = descriptor
        return .acquired
    }

    /// Best-effort non-mutating probe: returns true when the lease is
    /// currently held by anyone (including this process).
    public static func isHeld(path: String) -> Bool {
        let result = FloePOSIX.openFile(path, flags: O_RDWR | O_NOFOLLOW)
        guard result.fd >= 0 else { return false }
        defer { _ = close(result.fd) }
        let rc = FloePOSIX.flockFD(result.fd, operation: LOCK_EX | LOCK_NB)
        if rc == EWOULDBLOCK { return true }
        return false
    }

    public var isHeldByMe: Bool {
        lock.lock()
        defer { lock.unlock() }
        return fd >= 0
    }

    public func release() {
        lock.lock()
        defer { lock.unlock() }
        guard fd >= 0 else { return }
        _ = FloePOSIX.flockFD(fd, operation: LOCK_UN)
        _ = close(fd)
        fd = -1
    }
}
