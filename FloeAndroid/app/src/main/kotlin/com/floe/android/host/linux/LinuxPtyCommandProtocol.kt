// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.linux

/**
 * Pure, Android-free PTY command framing for the owned hidden guest session.
 *
 *  * Commands run in a `( ... )` subshell so a script's `exit 69` never exits
 *    the interactive session shell before later commands or cleanup.
 *  * The completion sentinel's format string is split
 *    (`printf '\nFLOE_TOOL_%s:%s:%s\n' 'DONE' '<nonce>' "$__floe_rc"`) so the
 *    PTY's own command echo can never be mistaken for a finished command,
 *    including the very first line before `stty -echo` takes effect.
 *  * Every line is bounded below the POSIX canonical-mode PTY limit
 *    (`MAX_CANON - 1` = 4095 bytes) BEFORE any byte is written, so canonical
 *    input can never silently truncate a long package/script line.
 *  * [OutputBuffer] keeps a bounded 512 KiB ring and matches a sentinel even
 *    when it is split across two PTY reads or wrapped in ANSI sequences.
 */
internal object LinuxPtyCommandProtocol {
    const val MAX_CANON_LINE_BYTES = 4095
    const val MAX_WRAPPED_SCRIPT_BYTES = 32 * 1024
    const val MAX_RING_CHARS = 512 * 1024
    const val SENTINEL_WINDOW_CHARS = 4096

    private val HEX_NONCE = Regex("[a-f0-9]{32}")
    private val ANSI_PATTERN = Regex(
        "\\u001B\\[[0-9;?]*[ -/]*[@-~]|\\u001B\\][^\\u0007\\u001B]*(?:\\u0007|\\u001B\\\\)",
    )

    fun wrapCommand(command: String, nonce: String): String {
        require(HEX_NONCE.matches(nonce)) { "invalid nonce" }
        val wrapped = "(\n$command\n); __floe_rc=${'$'}?; " +
            "printf '\\nFLOE_TOOL_%s:%s:%s\\n' 'DONE' '$nonce' \"${'$'}__floe_rc\"; unset __floe_rc\n"
        require(wrapped.toByteArray(Charsets.UTF_8).size <= MAX_WRAPPED_SCRIPT_BYTES) {
            "wrapped script exceeds bound"
        }
        for (line in wrapped.split('\n')) {
            require(line.toByteArray(Charsets.UTF_8).size <= MAX_CANON_LINE_BYTES) {
                "command line exceeds PTY canonical bound"
            }
        }
        return wrapped
    }

    fun readyCommand(nonce: String): String {
        require(HEX_NONCE.matches(nonce)) { "invalid nonce" }
        return "export PS1='' PS2='' PROMPT_COMMAND='' TERM=dumb LC_ALL=C; " +
            "stty -echo 2>/dev/null || true; " +
            "printf '\\nFLOE_TOOL_%s:%s:0\\n' 'READY' '$nonce'\n"
    }

    fun sentinelPattern(nonce: String, kind: String = "DONE"): Regex {
        require(HEX_NONCE.matches(nonce)) { "invalid nonce" }
        require(kind == "DONE" || kind == "READY") { "invalid sentinel kind" }
        return Regex("(?:^|[\\r\\n])FLOE_TOOL_${kind}:${Regex.escape(nonce)}:(-?[0-9]{1,3})(?=[\\r\\n])")
    }

    fun stripAnsi(text: String): String = ANSI_PATTERN.replace(text, "")

    /**
     * Bounded output ring + single-pending-command sentinel matcher.
     * [arm] clears the previous command's bytes; [accept] appends a PTY chunk
     * and returns the real exit code ONLY when this command's sentinel line
     * arrives (echoed command text never matches).
     */
    class OutputBuffer {
        private val buffer = StringBuilder()
        private var overflowed = false
        private var pendingNonce: String? = null
        private var pendingPattern: Regex? = null

        val truncated: Boolean get() = synchronized(this) { overflowed }

        fun arm(nonce: String, kind: String = "DONE") {
            synchronized(this) {
                buffer.setLength(0)
                overflowed = false
                pendingNonce = nonce
                pendingPattern = sentinelPattern(nonce, kind)
            }
        }

        fun disarm(nonce: String) {
            synchronized(this) {
                if (pendingNonce == nonce) {
                    pendingNonce = null
                    pendingPattern = null
                }
            }
        }

        fun snapshot(maxChars: Int = Int.MAX_VALUE): String = synchronized(this) {
            if (buffer.length <= maxChars) buffer.toString()
            else buffer.substring(buffer.length - maxChars)
        }

        fun accept(text: String): Int? {
            if (text.isEmpty()) return null
            synchronized(this) {
                val pattern = pendingPattern ?: return null
                if (buffer.length > MAX_RING_CHARS) {
                    buffer.delete(0, buffer.length - MAX_RING_CHARS / 2)
                    overflowed = true
                }
                buffer.append(text)
                val start = (buffer.length - SENTINEL_WINDOW_CHARS).coerceAtLeast(0)
                val window = stripAnsi(buffer.substring(start))
                val match = pattern.find(window) ?: return null
                // Keep the PTY framing and subsequent prompt out of the payload.
                // Only the tail has been decolorized; keep the raw prefix intact.
                buffer.setLength(start)
                buffer.append(window, 0, match.range.first)
                pendingPattern = null
                return match.groupValues[1].toIntOrNull()
            }
        }
    }
}
