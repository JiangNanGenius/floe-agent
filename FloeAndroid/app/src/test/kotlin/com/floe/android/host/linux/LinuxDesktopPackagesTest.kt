// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.linux

import java.nio.file.Files
import java.util.concurrent.TimeUnit
import org.junit.Assert.*
import org.junit.Test

class LinuxDesktopPackagesTest {
    private val nonce = "c".repeat(32)

    private fun simulate(mode: String, source: String = "environment", custom: Boolean = false, auditOnly: Boolean = false): Pair<Int, List<String>> {
        val tmp = Files.createTempDirectory("apt-test").toFile()
        try {
            fun stub(name: String, body: String) {
                tmp.resolve(name).apply { writeText("#!/bin/bash\n$body\n"); setExecutable(true) }
            }
            stub("dpkg", when (mode) {
                "interrupted" -> "echo unpacked"
                "auditFailed" -> "exit 2"
                else -> "exit 0"
            })
            stub("dpkg-query", if (mode == "installed") "echo installed" else "exit 1")
            stub("timeout", """
                test "${'$'}1" = -k && test "${'$'}2" = 10 || exit 3
                case "$*" in
                  *--no-download*) exit 4 ;;
                  *--download-only*)
                    if test "$mode" = slow; then
                      case "$*" in
                        *sourceparts=-*) test "${'$'}3" = 480 || exit 5 ;;
                        *) test "${'$'}3" = 180 && exit 124 || exit 6 ;;
                      esac
                    fi ;;
                  *) test "${'$'}3" = 90 || exit 7 ;;
                esac
                shift 3
                exec "${'$'}@"
            """.trimIndent())
            stub("apt-get", """
                echo "call" >> calls
                case "$*" in
                  *--no-download*) ${if (mode == "apply") "echo timed out; exit 100" else "exit 0"} ;;
                  *--download-only*) ;;
                  *) exit 0 ;;
                esac
                case "$*" in *sourceparts=-*) exit 0 ;; esac
                echo 'Err:7 timed out'
                echo '$mode'
                exit 100
            """.trimIndent())
            val key = tmp.resolve("key").apply { writeText("fixture") }.absolutePath
            tmp.resolve("os").writeText("VERSION_CODENAME=bookworm")
            tmp.resolve("sources.list").writeText(if (custom) "deb custom" else
                listOf("deb.debian.org/debian bookworm", "deb.debian.org/debian bookworm-updates",
                    "security.debian.org/debian-security bookworm-security")
                    .joinToString("\n") { "deb [signed-by=\"$key\"] http://$it main contrib" })
            val script = LinuxDesktopPackages.script.replace("/etc/apt/", "./")
                .replace("/etc/os-release", "./os").replace("/var/lib/dpkg", "./")
                .replace("/usr/share/keyrings/debian-archive-keyring.gpg", "\"$key\"")
            val process = ProcessBuilder("/bin/bash", "-c", "$script\nfloe_packages $nonce $source " + if (auditOnly) "" else "blender")
                .directory(tmp).apply {
                    environment()["PATH"] = tmp.absolutePath + ":/bin:/usr/bin"
                    environment()["TMPDIR"] = tmp.absolutePath
                    redirectErrorStream(true)
                }.start()
            assertTrue(process.waitFor(5, TimeUnit.SECONDS))
            val output = process.inputStream.bufferedReader().readText()
            val phases = output.lines().mapNotNull { LinuxDesktopPackages.progress(it + "\n", nonce)?.stage }
            if (!auditOnly) assertTrue(output, phases.isNotEmpty())
            if (auditOnly) assertFalse(tmp.resolve("calls").exists())
            assertFalse(tmp.listFiles()!!.any { it.name.startsWith("floe-install.") })
            return process.exitValue() to phases
        } finally { tmp.deleteRecursively() }
    }

    @Test fun downloadTimeoutUsesSingleOfficialFallback() {
        assertEquals(0 to listOf("index","download","network","switching","index","download","apply","done"),
            simulate("timeout"))
        assertEquals(0 to listOf("done"), simulate("installed"))
    }

    @Test fun boundedSlowDownloadFallsBackOnceWithoutTimingOutDpkg() {
        assertEquals(0 to listOf("index","download","network","switching","index","download","apply","done"),
            simulate("slow"))
    }

    @Test fun restartingDesktopOnlyAuditsWhenToolsExist() {
        assertEquals(0 to emptyList<String>(), simulate("installed", auditOnly = true))
        assertEquals(1 to listOf("dependency"), simulate("interrupted", auditOnly = true))
    }

    @Test fun interruptedSetupIsNotAutomaticallyReplayed() {
        for (mode in listOf("interrupted", "auditFailed"))
            assertEquals(1 to listOf("dependency"), simulate(mode))
    }

    @Test fun recoveryNoticeSurvivesCoalescedTerminalOutput() {
        val output = "FLOE_APT:$nonce:switching:100\r\nFLOE_APT:$nonce:index:0\r\n"
        assertEquals(LinuxDesktopPackages.Progress("index", 0, true), LinuxDesktopPackages.progress(output, nonce))
        assertNull(LinuxDesktopPackages.progress(output, "a".repeat(32)))
    }

    @Test fun doNotReplayApplyOrTouchCustomRepositories() {
        assertEquals(100 to listOf("index","download","network"), simulate("timeout", custom = true))
        assertEquals(100 to listOf("index","download","apply","network"), simulate("apply", "debian"))
        assertEquals(100 to listOf("index","download","verify"), simulate("NO_PUBKEY"))
        assertEquals(100 to listOf("index","download","locked"), simulate("Could not get lock"))
    }
}
