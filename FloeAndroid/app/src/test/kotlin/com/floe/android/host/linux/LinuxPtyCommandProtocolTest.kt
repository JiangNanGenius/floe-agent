// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.linux

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

/** Focused JVM regressions for the hidden-session PTY framing contract. */
class LinuxPtyCommandProtocolTest {
    private val nonce = "0123456789abcdef0123456789abcdef"

    @Test fun wrappedCommandIsolatesExitAndFitsCanonicalPtyLines() {
        val wrapped = LinuxPtyCommandProtocol.wrapCommand("set -eu\nexit 69\n", nonce)
        assertTrue(wrapped.startsWith("(\n"))
        assertTrue(wrapped.contains("\n); __floe_rc=$?; "))
        assertTrue(wrapped.contains("'\\nFLOE_TOOL_%s:%s:%s\\n' 'DONE' '$nonce'"))
        for (line in wrapped.split('\n')) {
            assertTrue(line.toByteArray(Charsets.UTF_8).size <= LinuxPtyCommandProtocol.MAX_CANON_LINE_BYTES)
        }
    }

    @Test fun everyGeneratedCatalogAndDiagnosticScriptFitsPtyBounds() {
        for (group in LinuxToolGroup.entries) {
            val commands = listOf(
                LinuxToolGroupCatalog.inventoryCommand(group.aptPackages),
                LinuxToolGroupCatalog.pythonInventoryCommand(group.pythonDistributions.ifEmpty { listOf("scipy") }),
                LinuxToolGroupCatalog.aptCommand(LinuxToolGroupCatalog.AptPhase.PREVIEW, group.aptPackages),
                LinuxToolGroupCatalog.aptCommand(LinuxToolGroupCatalog.AptPhase.DOWNLOAD, group.aptPackages),
                LinuxToolGroupCatalog.aptCommand(LinuxToolGroupCatalog.AptPhase.INSTALL, group.aptPackages),
                LinuxToolGroupCatalog.verifyCommand(group),
            )
            for (command in commands) {
                val wrapped = LinuxPtyCommandProtocol.wrapCommand(command, nonce)
                for (line in wrapped.split('\n')) {
                    assertTrue(
                        "line exceeds canonical bound for ${group.wire}: ${line.length}",
                        line.toByteArray(Charsets.UTF_8).size <= LinuxPtyCommandProtocol.MAX_CANON_LINE_BYTES,
                    )
                }
            }
        }
        for (probe in LinuxDiagnosticProbe.entries) {
            LinuxPtyCommandProtocol.wrapCommand(LinuxToolDiagnostics.script(probe), nonce)
        }
        val allApt = LinuxToolGroup.entries.filter { it != LinuxToolGroup.SCIENCE }.flatMap { it.aptPackages }
        LinuxPtyCommandProtocol.wrapCommand(LinuxToolGroupCatalog.inventoryCommand(allApt), nonce)
    }

    @Test fun overlongSingleLineIsRefusedBeforeWriting() {
        try {
            LinuxPtyCommandProtocol.wrapCommand("echo " + "x".repeat(5000), nonce)
            fail("a >4095-byte canonical PTY line must be refused")
        } catch (_: IllegalArgumentException) {
            // expected
        }
        try {
            LinuxPtyCommandProtocol.wrapCommand("echo ok", "not-a-nonce")
            fail("non-hex nonce must be refused")
        } catch (_: IllegalArgumentException) {
            // expected
        }
    }

    @Test fun echoedCommandLineNeverCompletesThePendingCommand() {
        val buffer = LinuxPtyCommandProtocol.OutputBuffer()
        buffer.arm(nonce)
        val echoed = LinuxPtyCommandProtocol.wrapCommand("echo hello", nonce)
        assertNull(buffer.accept(echoed))
        assertNull(buffer.accept("hello\r\n"))
        assertEquals(0, buffer.accept("\r\nFLOE_TOOL_DONE:$nonce:0\r\n"))
    }

    @Test fun splitAndAnsiWrappedSentinelCompletesWithRealExitCode() {
        val buffer = LinuxPtyCommandProtocol.OutputBuffer()
        buffer.arm(nonce)
        assertNull(buffer.accept("\u001B[32m\r\nFLOE_TOOL_DONE:${nonce.substring(0, 16)}"))
        assertEquals(69, buffer.accept("${nonce.substring(16)}:69\u001B[0m\r\n"))
    }

    @Test fun actualPtyReplyEndsAtInventoryMarkerAndWaitsForCompleteExit() {
        val buffer = LinuxPtyCommandProtocol.OutputBuffer()
        buffer.arm(nonce)
        assertNull(buffer.accept("git\\t2.39\\tii \\t64\\r\\ninventory-end\\r\\n\\r\\nFLOE_TOOL_DONE:$nonce:0"))
        assertEquals(0, buffer.accept("\\r\\n$ "))
        assertNull(buffer.accept("prompt"))
        val payload = LinuxToolGroupCatalog.safeDetails(buffer.snapshot())
        val result = LinuxToolGroupCatalog.parseInventory(payload, setOf("git"), true)
        assertEquals("2.39", result?.get("git")?.version)
        assertFalse(payload.contains(nonce))
    }

    @Test fun ringStaysBoundedAndMarksTruncation() {
        val buffer = LinuxPtyCommandProtocol.OutputBuffer()
        buffer.arm(nonce)
        repeat(8) { buffer.accept("x".repeat(100_000)) }
        assertTrue(buffer.truncated)
        assertTrue(buffer.snapshot().length <= LinuxPtyCommandProtocol.MAX_RING_CHARS)
        assertFalse(buffer.snapshot().contains("FLOE_TOOL_DONE"))
    }
}
