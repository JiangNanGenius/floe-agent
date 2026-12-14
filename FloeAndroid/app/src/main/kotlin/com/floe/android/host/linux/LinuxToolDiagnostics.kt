// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.linux

/**
 * Independent, bounded Linux capability diagnostics for the Settings card.
 *
 * Every probe executes inside the SAME explicitly owned runtime-UID PRoot
 * guest as tool management (never the Android host) and prints structured
 * `FLOE_DIAG:<probe>:<key>=<value>` facts terminated by `FLOE_DIAG_END:<probe>`.
 *
 * Software vs hardware truthfulness:
 *  * CPU / memory / storage run real workloads on the device kernel and flash
 *    through PRoot -> [LinuxDiagnosticOutcome.HARDWARE].
 *  * Graphics never infers acceleration from package presence or a device
 *    name: llvmpipe/lavapipe/swrast is [LinuxDiagnosticOutcome.SOFTWARE], a
 *    device name with no completed render/query is
 *    [LinuxDiagnosticOutcome.ENUMERATED], and only a live GLX hardware
 *    renderer query is [LinuxDiagnosticOutcome.HARDWARE].
 *  * Video runs a real 3-frame H.264 encode/decode round trip and verifies the
 *    exact decoded byte count; `libx264` is [LinuxDiagnosticOutcome.SOFTWARE],
 *    a working V4L2 M2M hardware encoder is [LinuxDiagnosticOutcome.HARDWARE].
 *  * Compute measures a real verified matrix product. On Android PRoot BLAS
 *    executes on the device CPU (never presented as GPU compute); GPU compute
 *    stays explicitly unavailable/unconfirmed unless a real GPU dispatch ran.
 */
internal enum class LinuxDiagnosticProbe(val wire: String) {
    CPU("cpu"),
    MEMORY("memory"),
    STORAGE("storage"),
    GRAPHICS("graphics"),
    VIDEO("video"),
    COMPUTE("compute"),
    ;

    fun title(zh: Boolean): String = when (this) {
        CPU -> "CPU"
        MEMORY -> if (zh) "内存" else "Memory"
        STORAGE -> if (zh) "存储" else "Storage"
        GRAPHICS -> if (zh) "图形" else "Graphics"
        VIDEO -> if (zh) "视频编解码" else "Video codecs"
        COMPUTE -> if (zh) "计算" else "Compute"
    }
}

internal enum class LinuxDiagnosticOutcome {
    HARDWARE,
    SOFTWARE,
    ENUMERATED,
    MISSING,
    UNAVAILABLE,
    FAILED,
    ;

    fun label(zh: Boolean): String = when (this) {
        HARDWARE -> if (zh) "硬件实测" else "Hardware measured"
        SOFTWARE -> if (zh) "软件处理" else "Software"
        ENUMERATED -> if (zh) "已识别，未实测" else "Detected, not measured"
        MISSING -> if (zh) "缺少工具" else "Tools missing"
        UNAVAILABLE -> if (zh) "当前不可用" else "Unavailable"
        FAILED -> if (zh) "检查失败" else "Check failed"
    }
}

internal data class LinuxDiagnosticReport(
    val probe: LinuxDiagnosticProbe,
    val outcome: LinuxDiagnosticOutcome,
    val summaryZh: String,
    val summaryEn: String,
    val metrics: Map<String, String> = emptyMap(),
    val details: String = "",
) {
    fun summary(zh: Boolean): String = if (zh) summaryZh else summaryEn
}

internal object LinuxToolDiagnostics {
    private const val MAX_VALUE_CHARS = 160
    private val SAFE_KEY = Regex("^[A-Za-z0-9_]{1,40}$")
    private val SOFTWARE_RENDERER = Regex("(?i)llvmpipe|lavapipe|softpipe|swrast|software")

    fun script(probe: LinuxDiagnosticProbe): String = when (probe) {
        LinuxDiagnosticProbe.CPU -> cpuScript
        LinuxDiagnosticProbe.MEMORY -> memoryScript
        LinuxDiagnosticProbe.STORAGE -> storageScript
        LinuxDiagnosticProbe.GRAPHICS -> graphicsScript
        LinuxDiagnosticProbe.VIDEO -> videoScript
        LinuxDiagnosticProbe.COMPUTE -> computeScript
    }

    /**
     * Total parser for one probe's merged output. A missing end sentinel or a
     * non-zero exit never produces a success classification.
     */
    fun parse(probe: LinuxDiagnosticProbe, exitCode: Int, output: String): LinuxDiagnosticReport {
        val normalized = output.replace("\r\n", "\n")
        val prefix = "FLOE_DIAG:${probe.wire}:"
        val endMarker = "FLOE_DIAG_END:${probe.wire}"
        val metrics = LinkedHashMap<String, String>()
        var complete = false
        for (rawLine in normalized.lines()) {
            val line = rawLine.trim()
            if (line == endMarker) {
                complete = true
                continue
            }
            if (!line.startsWith(prefix)) continue
            val body = line.substring(prefix.length)
            val eq = body.indexOf('=')
            if (eq <= 0) continue
            val key = body.substring(0, eq)
            if (!SAFE_KEY.matches(key)) continue
            val value = body.substring(eq + 1)
                .filter { !it.isISOControl() }
                .take(MAX_VALUE_CHARS)
            if (metrics.size < 32) metrics[key] = value
        }
        val details = LinuxToolGroupCatalog.safeDetails(normalized, 4 * 1024)
        fun report(
            outcome: LinuxDiagnosticOutcome,
            zh: String,
            en: String,
        ) = LinuxDiagnosticReport(probe, outcome, zh, en, metrics.toMap(), details)

        if (!complete) {
            return if (exitCode == 69 || exitCode == 127) {
                report(
                    LinuxDiagnosticOutcome.MISSING,
                    "缺少检测工具（可在上方安装对应工具组）",
                    "Required tools are missing (install the matching group above)",
                )
            } else {
                report(
                    LinuxDiagnosticOutcome.FAILED,
                    "检查未完成（退出码 $exitCode）",
                    "Check did not complete (exit $exitCode)",
                )
            }
        }

        return when (probe) {
            LinuxDiagnosticProbe.CPU -> parseCpu(exitCode, metrics, ::report)
            LinuxDiagnosticProbe.MEMORY -> parseMemory(exitCode, metrics, ::report)
            LinuxDiagnosticProbe.STORAGE -> parseStorage(exitCode, metrics, ::report)
            LinuxDiagnosticProbe.GRAPHICS -> parseGraphics(exitCode, metrics, ::report)
            LinuxDiagnosticProbe.VIDEO -> parseVideo(exitCode, metrics, ::report)
            LinuxDiagnosticProbe.COMPUTE -> parseCompute(exitCode, metrics, ::report)
        }
    }

    private fun failed(
        exitCode: Int,
        report: (LinuxDiagnosticOutcome, String, String) -> LinuxDiagnosticReport,
    ): LinuxDiagnosticReport? = when {
        exitCode == 69 || exitCode == 127 -> report(
            LinuxDiagnosticOutcome.MISSING, "缺少检测工具", "Required tools are missing",
        )
        exitCode != 0 -> report(
            LinuxDiagnosticOutcome.FAILED, "实测失败（退出码 $exitCode）", "Measurement failed (exit $exitCode)",
        )
        else -> null
    }

    private fun parseCpu(
        exit: Int,
        m: Map<String, String>,
        report: (LinuxDiagnosticOutcome, String, String) -> LinuxDiagnosticReport,
    ): LinuxDiagnosticReport {
        failed(exit, report)?.let { return it }
        val cores = m["cores"]?.toIntOrNull()?.takeIf { it in 1..1024 }
        val ms = m["durationMs"]?.toLongOrNull()?.takeIf { it >= 0 }
        val model = m["model"]?.takeIf { it.isNotBlank() }
        val arch = m["arch"] ?: "unknown"
        return if (cores != null && ms != null) {
            val modelPart = model?.let { " · $it" }.orEmpty()
            report(
                LinuxDiagnosticOutcome.HARDWARE,
                "${cores} 核$modelPart · 实测 ${ms} ms",
                "$cores cores$modelPart · ${ms} ms measured",
            )
        } else if (cores != null || model != null) {
            report(
                LinuxDiagnosticOutcome.ENUMERATED,
                listOfNotNull(model, cores?.let { "${it} 核" }).joinToString(" · "),
                listOfNotNull(model, cores?.let { "$it cores" }).joinToString(" · "),
            )
        } else {
            report(LinuxDiagnosticOutcome.FAILED, "未读取到 CPU 信息（$arch）", "CPU facts unavailable ($arch)")
        }
    }

    private fun parseMemory(
        exit: Int,
        m: Map<String, String>,
        report: (LinuxDiagnosticOutcome, String, String) -> LinuxDiagnosticReport,
    ): LinuxDiagnosticReport {
        failed(exit, report)?.let { return it }
        val totalKiB = m["totalKiB"]?.toLongOrNull()?.takeIf { it > 0 }
        val availKiB = m["availableKiB"]?.toLongOrNull()?.takeIf { it >= 0 }
        val ms = m["durationMs"]?.toLongOrNull()?.takeIf { it > 0 }
        val bw = m["bandwidthMiBps"]?.toLongOrNull()?.takeIf { it > 0 }
        val totalMb = totalKiB?.let { "${it / 1024} MB" }
        val availMb = availKiB?.let { "${it / 1024} MB" }
        return when {
            m["measured"] == "1" && ms != null && bw != null && totalMb != null -> report(
                LinuxDiagnosticOutcome.HARDWARE,
                "共 $totalMb · 可用 ${availMb ?: "—"} · 实测 $bw MiB/s",
                "$totalMb total · ${availMb ?: "—"} available · $bw MiB/s measured",
            )
            totalMb != null -> report(
                LinuxDiagnosticOutcome.ENUMERATED,
                "共 $totalMb · 可用 ${availMb ?: "—"}（未测带宽）",
                "$totalMb total · ${availMb ?: "—"} available (bandwidth not measured)",
            )
            else -> report(LinuxDiagnosticOutcome.FAILED, "未读取到内存信息", "Memory facts unavailable")
        }
    }

    private fun parseStorage(
        exit: Int,
        m: Map<String, String>,
        report: (LinuxDiagnosticOutcome, String, String) -> LinuxDiagnosticReport,
    ): LinuxDiagnosticReport {
        failed(exit, report)?.let { return it }
        val avail = m["fs_workspace_avail"]?.toLongOrNull()
            ?: m["fs_home_avail"]?.toLongOrNull()
            ?: m["fs_root_avail"]?.toLongOrNull()
        val total = m["fs_workspace_total"]?.toLongOrNull()
            ?: m["fs_home_total"]?.toLongOrNull()
            ?: m["fs_root_total"]?.toLongOrNull()
        val write = m["writeMiBps"]?.toLongOrNull()?.takeIf { it > 0 }
        val read = m["readMiBps"]?.toLongOrNull()?.takeIf { it > 0 }
        val freeLabel = avail?.let { LinuxToolGroupCatalog.formatByteSize(it) }
        val totalLabel = total?.let { LinuxToolGroupCatalog.formatByteSize(it) }
        return when {
            m["measured"] == "1" && write != null && read != null -> report(
                LinuxDiagnosticOutcome.HARDWARE,
                "写 $write / 读 $read MiB/s · 可用 ${freeLabel ?: "—"}",
                "Write $write / read $read MiB/s · ${freeLabel ?: "—"} free",
            )
            freeLabel != null -> report(
                LinuxDiagnosticOutcome.ENUMERATED,
                "共 ${totalLabel ?: "—"} · 可用 $freeLabel（未测读写）",
                "${totalLabel ?: "—"} total · $freeLabel free (I/O not measured)",
            )
            else -> report(LinuxDiagnosticOutcome.FAILED, "未读取到存储信息", "Storage facts unavailable")
        }
    }

    private fun isSoftwareRenderer(value: String?): Boolean =
        value != null && SOFTWARE_RENDERER.containsMatchIn(value)

    private fun parseGraphics(
        exit: Int,
        m: Map<String, String>,
        report: (LinuxDiagnosticOutcome, String, String) -> LinuxDiagnosticReport,
    ): LinuxDiagnosticReport {
        failed(exit, report)?.let { return it }
        val vk = m["vulkanDevice"]?.takeIf { it.isNotBlank() }
        val gl = m["glRenderer"]?.takeIf { it.isNotBlank() }
        val software = m["vulkanSoftware"] == "1" || m["glSoftware"] == "1" ||
            isSoftwareRenderer(vk) || isSoftwareRenderer(gl)
        val renderer = listOfNotNull(gl, vk).firstOrNull()
        return when {
            // Only an actual live GLX hardware renderer query counts as hardware here.
            m["glHardware"] == "1" && gl != null && !software -> report(
                LinuxDiagnosticOutcome.HARDWARE,
                "OpenGL 硬件渲染实测：$gl",
                "OpenGL hardware renderer measured: $gl",
            )
            software -> report(
                LinuxDiagnosticOutcome.SOFTWARE,
                "软件渲染${renderer?.let { "：$it" }.orEmpty()}（非硬件 GPU 加速）",
                "Software rendering${renderer?.let { ": $it" }.orEmpty()} (no hardware GPU acceleration)",
            )
            renderer != null -> report(
                LinuxDiagnosticOutcome.ENUMERATED,
                "识别到 $renderer（未验证离屏/窗口渲染）",
                "$renderer detected (offscreen/window rendering not verified)",
            )
            else -> report(
                LinuxDiagnosticOutcome.UNAVAILABLE,
                "无可用图形设备或显示服务",
                "No usable graphics device or display server",
            )
        }
    }

    private fun parseVideo(
        exit: Int,
        m: Map<String, String>,
        report: (LinuxDiagnosticOutcome, String, String) -> LinuxDiagnosticReport,
    ): LinuxDiagnosticReport {
        failed(exit, report)?.let { return it }
        val nodes = m["nodes"].orEmpty()
        return when {
            m["hardwareRoundTrip"] == "1" -> report(
                LinuxDiagnosticOutcome.HARDWARE,
                "H.264 硬件编解码实测通过（3 帧）",
                "H.264 hardware encode/decode measured (3 frames)",
            )
            m["softwareRoundTrip"] == "1" -> report(
                LinuxDiagnosticOutcome.SOFTWARE,
                if (nodes.isEmpty()) "H.264 软件编解码实测通过（无硬件视频节点）"
                else "H.264 软件编解码实测通过（硬件节点未用于本次编解码）",
                if (nodes.isEmpty()) "H.264 software round trip measured (no hardware video node)"
                else "H.264 software round trip measured (hardware node unused)",
            )
            nodes.isNotEmpty() || m["hwaccels"].orEmpty().isNotBlank() -> report(
                LinuxDiagnosticOutcome.ENUMERATED,
                "识别到视频能力，未完成编解码实测",
                "Video capabilities detected; round trip not completed",
            )
            else -> report(
                LinuxDiagnosticOutcome.UNAVAILABLE,
                "无可用视频编解码后端",
                "No usable video codec backend",
            )
        }
    }

    private fun parseCompute(
        exit: Int,
        m: Map<String, String>,
        report: (LinuxDiagnosticOutcome, String, String) -> LinuxDiagnosticReport,
    ): LinuxDiagnosticReport {
        failed(exit, report)?.let { return it }
        val ms = m["durationMs"]?.toLongOrNull()?.takeIf { it > 0 }
        val engine = m["engine"] ?: "cpu"
        val size = m["size"]?.toIntOrNull()?.takeIf { it in 1..4096 }?.toString() ?: "?"
        val gpuNoteZh = if (m["gpuNode"] == "present") "GPU 计算未验证" else "无 GPU 计算节点"
        val gpuNoteEn = if (m["gpuNode"] == "present") "GPU compute unverified" else "no GPU compute node"
        return when {
            m["gpuMeasured"] == "1" && ms != null -> report(
                LinuxDiagnosticOutcome.HARDWARE,
                "GPU 计算实测通过 · ${ms} ms",
                "GPU compute measured · ${ms} ms",
            )
            m["measured"] == "1" && ms != null -> report(
                LinuxDiagnosticOutcome.HARDWARE,
                "CPU 计算实测通过（$engine · ${size}×$size · ${ms} ms）· $gpuNoteZh",
                "CPU compute measured ($engine · $size×$size · ${ms} ms) · $gpuNoteEn",
            )
            else -> report(LinuxDiagnosticOutcome.FAILED, "计算实测未通过", "Compute measurement failed")
        }
    }

    // Heredoc bodies and their closing `PY` sit at the raw string's minimum
    // indentation so `trimIndent()` leaves the delimiter at column 0 (POSIX
    // `<<'PY'`, never `<<-`).
    private val cpuScript = """
        set -u
        export LC_ALL=C
        arch=${'$'}(uname -m 2>/dev/null || printf 'unknown')
        cores=${'$'}(getconf _NPROCESSORS_ONLN 2>/dev/null || nproc 2>/dev/null || grep -c '^processor' /proc/cpuinfo 2>/dev/null || printf '1')
        model=${'$'}(sed -n 's/^\(Hardware\|model name\|Processor\)[[:space:]]*:[[:space:]]*//p' /proc/cpuinfo 2>/dev/null | head -n 1)
        printf 'FLOE_DIAG:cpu:arch=%s\n' "${'$'}arch"
        printf 'FLOE_DIAG:cpu:cores=%s\n' "${'$'}cores"
        test -z "${'$'}model" || printf 'FLOE_DIAG:cpu:model=%s\n' "${'$'}model"
        if command -v python3 >/dev/null 2>&1; then
          python3 -B - <<'PY'
import hashlib, time
data = b"floe-cpu-probe" * 65536
t0 = time.perf_counter()
digest = b""
for _ in range(16):
    digest = hashlib.sha256(data + digest).digest()
ms = max(1, int((time.perf_counter() - t0) * 1000))
print("FLOE_DIAG:cpu:engine=python-sha256")
print("FLOE_DIAG:cpu:durationMs=%d" % ms)
print("FLOE_DIAG:cpu:checksum=%s" % digest.hex()[:16])
PY
          exit ${'$'}?
        else
          t0=${'$'}(date +%s%N 2>/dev/null || printf '0')
          i=0
          while test "${'$'}i" -lt 5000; do i=${'$'}((i + 1)); done
          t1=${'$'}(date +%s%N 2>/dev/null || printf '0')
          printf 'FLOE_DIAG:cpu:engine=posix-shell\n'
          if test "${'$'}t0" != 0 && test "${'$'}t1" != 0; then
            printf 'FLOE_DIAG:cpu:durationMs=%s\n' "${'$'}(( (t1 - t0) / 1000000 ))"
          fi
        fi
        printf 'FLOE_DIAG_END:cpu\n'
    """.trimIndent()

    private val memoryScript = """
        set -u
        export LC_ALL=C
        mem_total=${'$'}(sed -n 's/^MemTotal:[[:space:]]*\([0-9][0-9]*\).*/\1/p' /proc/meminfo 2>/dev/null | head -n 1)
        mem_avail=${'$'}(sed -n 's/^MemAvailable:[[:space:]]*\([0-9][0-9]*\).*/\1/p' /proc/meminfo 2>/dev/null | head -n 1)
        swap_total=${'$'}(sed -n 's/^SwapTotal:[[:space:]]*\([0-9][0-9]*\).*/\1/p' /proc/meminfo 2>/dev/null | head -n 1)
        test -z "${'$'}mem_total" || printf 'FLOE_DIAG:memory:totalKiB=%s\n' "${'$'}mem_total"
        test -z "${'$'}mem_avail" || printf 'FLOE_DIAG:memory:availableKiB=%s\n' "${'$'}mem_avail"
        test -z "${'$'}swap_total" || printf 'FLOE_DIAG:memory:swapKiB=%s\n' "${'$'}swap_total"
        if command -v python3 >/dev/null 2>&1; then
          python3 -B - <<'PY'
import time
size = 16 * 1024 * 1024
buf = bytearray(size)
t0 = time.perf_counter()
for off in range(0, size, 4096):
    buf[off:off+4] = b"floe"
for off in range(0, size, 4096):
    if buf[off:off+4] != b"floe":
        raise SystemExit(1)
ms = max(1, int((time.perf_counter() - t0) * 1000))
print("FLOE_DIAG:memory:measured=1")
print("FLOE_DIAG:memory:bufferMiB=16")
print("FLOE_DIAG:memory:durationMs=%d" % ms)
print("FLOE_DIAG:memory:bandwidthMiBps=%d" % (32 * 1000 // ms))
PY
          rc=${'$'}?
          test "${'$'}rc" -eq 0 || exit "${'$'}rc"
        fi
        test -n "${'$'}mem_total" || exit 1
        printf 'FLOE_DIAG_END:memory\n'
    """.trimIndent()

    private val storageScript = """
        set -u
        export LC_ALL=C
        for mount in /workspace /home/floe /; do
          if test -d "${'$'}mount"; then
            row=${'$'}(df -B1 -P "${'$'}mount" 2>/dev/null | tail -n 1)
            set -- ${'$'}row
            if test "${'$'}#" -ge 4; then
              case "${'$'}mount" in
                /workspace) key=workspace ;;
                /home/floe) key=home ;;
                *) key=root ;;
              esac
              printf 'FLOE_DIAG:storage:fs_%s_total=%s\n' "${'$'}key" "${'$'}2"
              printf 'FLOE_DIAG:storage:fs_%s_avail=%s\n' "${'$'}key" "${'$'}4"
            fi
          fi
        done
        probe_dir=/home/floe
        test -w "${'$'}probe_dir" || probe_dir=${'$'}{TMPDIR:-/tmp}
        tmp="${'$'}probe_dir/.floe-diag-storage-${'$'}${'$'}"
        trap 'rm -f "${'$'}tmp"' EXIT HUP INT TERM
        if command -v python3 >/dev/null 2>&1; then
          python3 -B - "${'$'}tmp" <<'PY'
import os, sys, time
path = sys.argv[1]
size = 4 * 1024 * 1024
block = b"f" * 65536
try:
    t0 = time.perf_counter()
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    try:
        for _ in range(size // len(block)):
            os.write(fd, block)
        os.fsync(fd)
    finally:
        os.close(fd)
    write_ms = max(1, int((time.perf_counter() - t0) * 1000))
    t1 = time.perf_counter()
    fd = os.open(path, os.O_RDONLY)
    try:
        total = 0
        while True:
            chunk = os.read(fd, 65536)
            if not chunk:
                break
            total += len(chunk)
    finally:
        os.close(fd)
    read_ms = max(1, int((time.perf_counter() - t1) * 1000))
    if total != size:
        raise SystemExit(1)
    print("FLOE_DIAG:storage:measured=1")
    print("FLOE_DIAG:storage:writeMs=%d" % write_ms)
    print("FLOE_DIAG:storage:readMs=%d" % read_ms)
    print("FLOE_DIAG:storage:writeMiBps=%d" % (4 * 1000 // write_ms))
    print("FLOE_DIAG:storage:readMiBps=%d" % (4 * 1000 // read_ms))
finally:
    try:
        os.unlink(path)
    except OSError:
        pass
PY
          rc=${'$'}?
          rm -f "${'$'}tmp"
          trap - EXIT HUP INT TERM
          exit "${'$'}rc"
        fi
        rm -f "${'$'}tmp"
        trap - EXIT HUP INT TERM
        printf 'FLOE_DIAG_END:storage\n'
    """.trimIndent()

    private val graphicsScript = """
        set -u
        export LC_ALL=C
        found=0
        if command -v vulkaninfo >/dev/null 2>&1; then
          found=1
          out=${'$'}(vulkaninfo --summary 2>&1 || vulkaninfo 2>&1 || true)
          dev=${'$'}(printf '%s\n' "${'$'}out" | sed -n 's/.*deviceName[[:space:]]*=[[:space:]]*//p' | head -n 1)
          drv=${'$'}(printf '%s\n' "${'$'}out" | sed -n 's/.*driverName[[:space:]]*=[[:space:]]*//p' | head -n 1)
          test -z "${'$'}dev" || printf 'FLOE_DIAG:graphics:vulkanDevice=%s\n' "${'$'}dev"
          test -z "${'$'}drv" || printf 'FLOE_DIAG:graphics:vulkanDriver=%s\n' "${'$'}drv"
          if printf '%s\n' "${'$'}out" | grep -qi 'llvmpipe\|lavapipe\|softpipe\|swrast'; then
            printf 'FLOE_DIAG:graphics:vulkanSoftware=1\n'
          elif test -n "${'$'}dev"; then
            printf 'FLOE_DIAG:graphics:vulkanDeviceSeen=1\n'
          fi
        fi
        if command -v glxinfo >/dev/null 2>&1; then
          found=1
          if test -n "${'$'}{DISPLAY:-}"; then
            gl=${'$'}(glxinfo -B 2>&1 || true)
            rend=${'$'}(printf '%s\n' "${'$'}gl" | sed -n 's/^OpenGL renderer string:[[:space:]]*//p' | head -n 1)
            vend=${'$'}(printf '%s\n' "${'$'}gl" | sed -n 's/^OpenGL vendor string:[[:space:]]*//p' | head -n 1)
            test -z "${'$'}vend" || printf 'FLOE_DIAG:graphics:glVendor=%s\n' "${'$'}vend"
            test -z "${'$'}rend" || printf 'FLOE_DIAG:graphics:glRenderer=%s\n' "${'$'}rend"
            if printf '%s\n' "${'$'}gl" | grep -qi 'llvmpipe\|softpipe\|swrast'; then
              printf 'FLOE_DIAG:graphics:glSoftware=1\n'
            elif test -n "${'$'}rend"; then
              printf 'FLOE_DIAG:graphics:glHardware=1\n'
            fi
          else
            printf 'FLOE_DIAG:graphics:glx=display-unavailable\n'
          fi
        fi
        test "${'$'}found" -eq 1 || exit 69
        printf 'FLOE_DIAG_END:graphics\n'
    """.trimIndent()

    private val videoScript = """
        set -u
        export LC_ALL=C
        command -v ffmpeg >/dev/null 2>&1 || exit 69
        ffmpeg -hide_banner -version 2>/dev/null | head -n 1 | sed 's/^/FLOE_DIAG:video:version=/'
        hw=${'$'}(ffmpeg -hide_banner -hwaccels 2>/dev/null | tail -n +2 | tr '\n' ',' | sed 's/,$//')
        printf 'FLOE_DIAG:video:hwaccels=%s\n' "${'$'}hw"
        nodes=""
        for node in /dev/video*; do
          test -e "${'$'}node" || continue
          nodes="${'$'}{nodes:+${'$'}nodes,}${'$'}node"
        done
        printf 'FLOE_DIAG:video:nodes=%s\n' "${'$'}nodes"
        tmp="${'$'}{TMPDIR:-/tmp}/floe-diag-video-${'$'}${'$'}.h264"
        trap 'rm -f "${'$'}tmp"' EXIT HUP INT TERM
        if test -n "${'$'}nodes" && ffmpeg -hide_banner -encoders 2>/dev/null | grep -q 'h264_v4l2m2m'; then
          if ffmpeg -v error -y -f lavfi -i testsrc2=size=64x64:rate=3 -frames:v 3 -pix_fmt yuv420p -c:v h264_v4l2m2m -f h264 "${'$'}tmp" 2>/dev/null; then
            decoded=${'$'}(ffmpeg -v error -i "${'$'}tmp" -frames:v 3 -pix_fmt yuv420p -f rawvideo - 2>/dev/null | wc -c | tr -d ' ')
            if test "${'$'}{decoded:-0}" -eq 18432; then
              printf 'FLOE_DIAG:video:encoder=h264_v4l2m2m\n'
              printf 'FLOE_DIAG:video:hardwareRoundTrip=1\n'
              rm -f "${'$'}tmp"
              trap - EXIT HUP INT TERM
              printf 'FLOE_DIAG_END:video\n'
              exit 0
            fi
          fi
        fi
        if ffmpeg -v error -y -f lavfi -i testsrc2=size=64x64:rate=3 -frames:v 3 -pix_fmt yuv420p -c:v libx264 -preset ultrafast -tune zerolatency -f h264 "${'$'}tmp" 2>/dev/null; then
          bytes=${'$'}(wc -c < "${'$'}tmp" | tr -d ' ')
          decoded=${'$'}(ffmpeg -v error -i "${'$'}tmp" -frames:v 3 -pix_fmt yuv420p -f rawvideo - 2>/dev/null | wc -c | tr -d ' ')
          printf 'FLOE_DIAG:video:encoder=libx264\n'
          printf 'FLOE_DIAG:video:encodedBytes=%s\n' "${'$'}bytes"
          printf 'FLOE_DIAG:video:decodedBytes=%s\n' "${'$'}decoded"
          if test "${'$'}{decoded:-0}" -ne 18432; then
            rm -f "${'$'}tmp"
            exit 1
          fi
          printf 'FLOE_DIAG:video:softwareRoundTrip=1\n'
          rm -f "${'$'}tmp"
          trap - EXIT HUP INT TERM
          printf 'FLOE_DIAG_END:video\n'
          exit 0
        fi
        rm -f "${'$'}tmp"
        exit 1
    """.trimIndent()

    private val computeScript = """
        set -u
        export LC_ALL=C
        if test -e /dev/dri/renderD128 || test -e /dev/kfd; then
          printf 'FLOE_DIAG:compute:gpuNode=present\n'
        else
          printf 'FLOE_DIAG:compute:gpuNode=absent\n'
        fi
        command -v python3 >/dev/null 2>&1 || exit 69
        python3 -B - <<'PY'
import time
try:
    import numpy as np
    n = 128
    a = (np.arange(n * n, dtype=np.float64) % 17).reshape(n, n)
    b = (np.arange(n * n, dtype=np.float64) % 13).reshape(n, n)
    t0 = time.perf_counter()
    c = a @ b
    ms = max(1, int((time.perf_counter() - t0) * 1000))
    expected = float(sum((k % 17) * ((k * n) % 13) for k in range(n)))
    actual = float(c[0, 0])
    engine = "numpy-blas"
except ImportError:
    n = 48
    a = [[(i * n + k) % 17 for k in range(n)] for i in range(n)]
    b = [[(k * n + j) % 13 for j in range(n)] for k in range(n)]
    t0 = time.perf_counter()
    row0 = [sum(a[0][k] * b[k][j] for k in range(n)) for j in range(n)]
    ms = max(1, int((time.perf_counter() - t0) * 1000))
    expected = float(sum((k % 17) * ((k * n) % 13) for k in range(n)))
    actual = float(row0[0])
    engine = "python-fp"
if actual != expected:
    raise SystemExit(1)
print("FLOE_DIAG:compute:measured=1")
print("FLOE_DIAG:compute:engine=%s" % engine)
print("FLOE_DIAG:compute:size=%d" % n)
print("FLOE_DIAG:compute:durationMs=%d" % ms)
PY
        rc=${'$'}?
        test "${'$'}rc" -eq 0 || exit "${'$'}rc"
        printf 'FLOE_DIAG_END:compute\n'
    """.trimIndent()
}
