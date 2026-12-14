// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.linux

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Focused JVM regressions for the six independent diagnostics probes,
 * pinning honest software vs hardware classification (never inferring GPU or
 * hardware video acceleration from package/device presence alone).
 */
class LinuxToolDiagnosticsTest {

    private fun output(probe: LinuxDiagnosticProbe, vararg rows: String): String =
        rows.joinToString("\n", prefix = "", postfix = "\nFLOE_DIAG_END:${probe.wire}\n") {
            "FLOE_DIAG:${probe.wire}:$it"
        }

    @Test fun cpuDistinguishesMeasuredHardwareFromEnumerationAndFailure() {
        val measured = LinuxToolDiagnostics.parse(
            LinuxDiagnosticProbe.CPU, 0,
            output(LinuxDiagnosticProbe.CPU, "arch=aarch64", "cores=8", "model=Snapdragon", "durationMs=42"),
        )
        assertEquals(LinuxDiagnosticOutcome.HARDWARE, measured.outcome)
        assertTrue(measured.summaryZh.contains("8 核"))
        assertTrue(measured.summaryEn.contains("42 ms"))

        val enumerated = LinuxToolDiagnostics.parse(
            LinuxDiagnosticProbe.CPU, 0,
            output(LinuxDiagnosticProbe.CPU, "cores=4", "model=Generic"),
        )
        assertEquals(LinuxDiagnosticOutcome.ENUMERATED, enumerated.outcome)

        assertEquals(
            LinuxDiagnosticOutcome.FAILED,
            LinuxToolDiagnostics.parse(LinuxDiagnosticProbe.CPU, 0, "FLOE_DIAG:cpu:cores=8\n").outcome,
        )
        assertEquals(
            LinuxDiagnosticOutcome.MISSING,
            LinuxToolDiagnostics.parse(LinuxDiagnosticProbe.CPU, 69, "").outcome,
        )
    }

    @Test fun memoryRequiresRealBandwidthMeasurementForHardwareLabel() {
        val measured = LinuxToolDiagnostics.parse(
            LinuxDiagnosticProbe.MEMORY, 0,
            output(
                LinuxDiagnosticProbe.MEMORY,
                "totalKiB=8388608", "availableKiB=4194304", "measured=1",
                "bufferMiB=16", "durationMs=20", "bandwidthMiBps=1600",
            ),
        )
        assertEquals(LinuxDiagnosticOutcome.HARDWARE, measured.outcome)
        assertTrue(measured.summaryZh.contains("1600 MiB/s"))

        val capacityOnly = LinuxToolDiagnostics.parse(
            LinuxDiagnosticProbe.MEMORY, 0,
            output(LinuxDiagnosticProbe.MEMORY, "totalKiB=8388608", "availableKiB=4194304"),
        )
        assertEquals(LinuxDiagnosticOutcome.ENUMERATED, capacityOnly.outcome)
    }

    @Test fun storageMeasuresRealIoAndReportsWorkspaceFreeBytes() {
        val measured = LinuxToolDiagnostics.parse(
            LinuxDiagnosticProbe.STORAGE, 0,
            output(
                LinuxDiagnosticProbe.STORAGE,
                "fs_workspace_total=128000000000", "fs_workspace_avail=64000000000",
                "measured=1", "writeMiBps=180", "readMiBps=420",
            ),
        )
        assertEquals(LinuxDiagnosticOutcome.HARDWARE, measured.outcome)
        assertTrue(measured.summaryZh.contains("写 180 / 读 420 MiB/s"))
        assertTrue(measured.summaryEn.contains("64 GB free"))
    }

    @Test fun graphicsNeverClaimsHardwareForLlvmPipeOrBareVulkanEnumeration() {
        val glLlvm = LinuxToolDiagnostics.parse(
            LinuxDiagnosticProbe.GRAPHICS, 0,
            output(
                LinuxDiagnosticProbe.GRAPHICS,
                "vulkanDevice=llvmpipe (LLVM 15.0.6, 128 bits)",
                "vulkanSoftware=1", "glSoftware=1",
                "glRenderer=llvmpipe (LLVM 15.0.6, 128 bits)",
            ),
        )
        assertEquals(LinuxDiagnosticOutcome.SOFTWARE, glLlvm.outcome)

        val vkLavapipe = LinuxToolDiagnostics.parse(
            LinuxDiagnosticProbe.GRAPHICS, 0,
            output(LinuxDiagnosticProbe.GRAPHICS, "vulkanDevice=llvmpipe", "vulkanSoftware=1"),
        )
        assertEquals(LinuxDiagnosticOutcome.SOFTWARE, vkLavapipe.outcome)

        // A device name without a completed render/query is ONLY enumerated.
        val vkOnly = LinuxToolDiagnostics.parse(
            LinuxDiagnosticProbe.GRAPHICS, 0,
            output(LinuxDiagnosticProbe.GRAPHICS, "vulkanDevice=Adreno 740", "vulkanDeviceSeen=1"),
        )
        assertEquals(LinuxDiagnosticOutcome.ENUMERATED, vkOnly.outcome)

        val glHardware = LinuxToolDiagnostics.parse(
            LinuxDiagnosticProbe.GRAPHICS, 0,
            output(LinuxDiagnosticProbe.GRAPHICS, "glRenderer=Adreno 740", "glHardware=1"),
        )
        assertEquals(LinuxDiagnosticOutcome.HARDWARE, glHardware.outcome)

        val noDisplay = LinuxToolDiagnostics.parse(
            LinuxDiagnosticProbe.GRAPHICS, 0,
            output(LinuxDiagnosticProbe.GRAPHICS, "glx=display-unavailable"),
        )
        assertEquals(LinuxDiagnosticOutcome.UNAVAILABLE, noDisplay.outcome)

        assertEquals(
            LinuxDiagnosticOutcome.MISSING,
            LinuxToolDiagnostics.parse(LinuxDiagnosticProbe.GRAPHICS, 69, "").outcome,
        )
    }

    @Test fun videoRoundTripSeparatesSoftwareLibx264FromHardwareV4l2() {
        val software = LinuxToolDiagnostics.parse(
            LinuxDiagnosticProbe.VIDEO, 0,
            output(
                LinuxDiagnosticProbe.VIDEO,
                "nodes=", "encoder=libx264", "encodedBytes=512", "decodedBytes=18432", "softwareRoundTrip=1",
            ),
        )
        assertEquals(LinuxDiagnosticOutcome.SOFTWARE, software.outcome)
        assertTrue(software.summaryZh.contains("软件编解码"))

        val hardware = LinuxToolDiagnostics.parse(
            LinuxDiagnosticProbe.VIDEO, 0,
            output(
                LinuxDiagnosticProbe.VIDEO,
                "nodes=/dev/video0", "encoder=h264_v4l2m2m", "decodedBytes=18432", "hardwareRoundTrip=1",
            ),
        )
        assertEquals(LinuxDiagnosticOutcome.HARDWARE, hardware.outcome)

        val enumerated = LinuxToolDiagnostics.parse(
            LinuxDiagnosticProbe.VIDEO, 0,
            output(LinuxDiagnosticProbe.VIDEO, "nodes=/dev/video0", "hwaccels=v4l2m2m"),
        )
        assertEquals(LinuxDiagnosticOutcome.ENUMERATED, enumerated.outcome)

        assertEquals(
            LinuxDiagnosticOutcome.MISSING,
            LinuxToolDiagnostics.parse(LinuxDiagnosticProbe.VIDEO, 69, "").outcome,
        )
        assertEquals(
            LinuxDiagnosticOutcome.FAILED,
            LinuxToolDiagnostics.parse(LinuxDiagnosticProbe.VIDEO, 1, "decode mismatch").outcome,
        )
    }

    @Test fun computeReportsCpuHardwareExplicitlyWithoutImplyingGpu() {
        val cpu = LinuxToolDiagnostics.parse(
            LinuxDiagnosticProbe.COMPUTE, 0,
            output(
                LinuxDiagnosticProbe.COMPUTE,
                "gpuNode=absent", "measured=1", "engine=numpy-blas", "size=128", "durationMs=6",
            ),
        )
        assertEquals(LinuxDiagnosticOutcome.HARDWARE, cpu.outcome)
        assertTrue(cpu.summaryZh.contains("CPU 计算实测通过"))
        assertTrue(cpu.summaryZh.contains("无 GPU 计算节点"))
        assertTrue(cpu.summaryEn.contains("CPU compute measured"))
        assertTrue(cpu.summaryEn.contains("no GPU compute node"))
        assertFalse(cpu.summaryEn.contains("GPU compute measured"))

        assertEquals(
            LinuxDiagnosticOutcome.FAILED,
            LinuxToolDiagnostics.parse(LinuxDiagnosticProbe.COMPUTE, 1, "mismatch").outcome,
        )
    }

    @Test fun allProbeScriptsAreSelfTerminatedAndHeredocBalanced() {
        for (probe in LinuxDiagnosticProbe.entries) {
            val script = LinuxToolDiagnostics.script(probe)
            assertTrue(script.contains("FLOE_DIAG_END:${probe.wire}"))
            assertFalse("unexpanded Kotlin escape in $probe", script.contains("\${'$'}"))
            val heredocs = Regex("<<'([A-Z]+)'").findAll(script).count()
            if (heredocs > 0) {
                val lines = script.lines()
                val openIndices = lines.withIndex().filter { it.value.contains("<<'PY'") }.map { it.index }
                for (open in openIndices) {
                    val close = (open + 1 until lines.size).firstOrNull { lines[it] == "PY" }
                    assertTrue("closing PY at column 0 for $probe", close != null && close > open + 1)
                }
            }
        }
    }
}
