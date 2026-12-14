// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.linux

import java.math.BigDecimal
import java.math.RoundingMode
import java.util.Locale

/**
 * Linux tool-group catalog and pure wire parsers, mirrored from the shipping
 * iOS `LocalLinuxComponentsService.swift` with Android PRoot adaptations:
 *
 *  * System packages install into the EXPLICITLY selected task's project
 *    dependency layer (`environmentScope = "project"`); nothing here picks a
 *    project, a temporary directory or the Android host.
 *  * Python distributions are checked through `importlib.metadata` (so both
 *    Debian `dist-packages` and the environment's `PYTHONPATH` site-packages
 *    are honoured) and installed from their Debian `python3-*` packages so the
 *    same two-phase `--download-only` / `--no-download` transaction and real
 *    size estimate cover native ARM64 dependencies without a compiler.
 *  * Every parser is pure, bounded and total: truncated output (missing the
 *    end sentinel) is NEVER treated as "not installed", and `--print-uris`
 *    output contributes byte counts only — private repository URLs are never
 *    retained.
 */
internal enum class LinuxToolGroup(val wire: String) {
    BASICS("basics"),
    DEVELOPMENT("development"),
    SCIENCE("science"),
    MULTIMEDIA("multimedia"),
    GRAPHICS("graphics"),
    ;

    val aptPackages: List<String>
        get() = when (this) {
            BASICS -> listOf("git", "curl", "wget", "less", "procps")
            DEVELOPMENT -> listOf("build-essential", "cmake", "pkg-config")
            SCIENCE -> listOf(
                "python3-scipy", "python3-pandas", "python3-pil",
                "python3-requests", "python3-aiohttp",
            )
            MULTIMEDIA -> listOf("ffmpeg", "v4l-utils")
            GRAPHICS -> listOf("mesa-utils", "vulkan-tools")
        }

    /** Python distribution metadata names (empty for apt-only groups). */
    val pythonDistributions: List<String>
        get() = when (this) {
            SCIENCE -> listOf("scipy", "pandas", "Pillow", "requests", "aiohttp")
            else -> emptyList()
        }

    /** CLI entrypoints checked after install (Python modules for [SCIENCE]). */
    val verifyCommands: List<String>
        get() = when (this) {
            BASICS -> listOf("git", "curl", "wget", "less", "ps", "top")
            DEVELOPMENT -> listOf("gcc", "g++", "make", "cmake", "pkg-config")
            SCIENCE -> listOf("scipy", "pandas", "PIL", "requests", "aiohttp")
            MULTIMEDIA -> listOf("ffmpeg", "ffprobe", "v4l2-ctl")
            GRAPHICS -> listOf("glxinfo", "vulkaninfo")
        }

    /** Package/distribution identities tracked in the installed inventory. */
    val inventoryNames: List<String>
        get() = if (this == SCIENCE) pythonDistributions else aptPackages

    /** Maps missing inventory identities back to their Debian package names. */
    fun aptPackagesFor(missingInventoryNames: List<String>): List<String> =
        if (this != SCIENCE) missingInventoryNames
        else missingInventoryNames.mapNotNull { name ->
            pythonDistributions.indexOf(name).takeIf { it >= 0 }?.let { aptPackages[it] }
        }

    fun title(zh: Boolean): String = when (this) {
        BASICS -> if (zh) "基础工具" else "Essentials"
        DEVELOPMENT -> if (zh) "开发工具" else "Development"
        SCIENCE -> if (zh) "科学计算与数据处理" else "Scientific Python"
        MULTIMEDIA -> if (zh) "音视频工具" else "Media tools"
        GRAPHICS -> if (zh) "图形诊断" else "Graphics diagnostics"
    }

    fun summary(zh: Boolean): String = when (this) {
        BASICS -> if (zh) "Git、下载与进程查看工具" else "Git, download and process tools"
        DEVELOPMENT -> if (zh) "GCC/G++、Make、CMake 与 pkg-config" else "GCC/G++, Make, CMake and pkg-config"
        SCIENCE -> if (zh) "SciPy、Pandas、Pillow、Requests 与 aiohttp" else "SciPy, Pandas, Pillow, Requests and aiohttp"
        MULTIMEDIA -> if (zh) "FFmpeg 与 V4L2 视频设备工具" else "FFmpeg and V4L2 video device tools"
        GRAPHICS -> if (zh) "Mesa OpenGL 与 Vulkan 诊断工具（不含桌面）" else "Mesa OpenGL and Vulkan diagnostics (no desktop)"
    }
}

internal data class LinuxToolPackageInfo(
    val name: String,
    val version: String,
    val sizeBytes: Long?,
)

internal data class LinuxAptEstimate(
    val downloadBytes: Long? = null,
    val diskBytes: Long? = null,
    /** Additional dependencies and upgrades apt reports beyond the request. */
    val dependencies: List<String> = emptyList(),
    /** All NEW packages apt reports (requested + pulled-in dependencies). */
    val newPackages: List<String> = emptyList(),
)

internal data class LinuxToolPlan(
    val id: String,
    val group: LinuxToolGroup,
    val targetTaskID: String,
    val environmentID: String,
    val workspaceID: String?,
    val missing: List<String>,
    val downloadBytes: Long?,
    val diskBytes: Long?,
    val dependencies: List<String>,
    val createdAtMillis: Long,
)

internal object LinuxToolGroupCatalog {
    const val MAX_VERSION_BYTES = 96
    const val MAX_DETAILS_BYTES = 8 * 1024
    const val MAX_DEPENDENCIES = 64
    const val INVENTORY_END = "inventory-end"

    enum class AptPhase { PREVIEW, DOWNLOAD, INSTALL }

    private val URL_PATTERN = Regex("(?i)\\b(?:https?|ftp)://\\S+")
    private val ANSI_PATTERN = Regex(
        "\\u001B\\[[0-9;?]*[ -/]*[@-~]|\\u001B\\][^\\u0007\\u001B]*(?:\\u0007|\\u001B\\\\)",
    )
    private val BEARER_PATTERN = Regex("(?i)\\b(Bearer|Basic)\\s+[A-Za-z0-9._~+/=-]+")
    private val KV_SECRET_PATTERN = Regex(
        "(?i)\\b(api[_-]?key|secret|token|password|passwd|authorization)\\b\\s*[:=]\\s*[^\\s,;]+",
    )
    private val TOKEN_PATTERN = Regex("\\b(?:sk-[A-Za-z0-9_-]{8,}|gh[pousr]_[A-Za-z0-9]{16,})\\b")
    private val APT_PACKAGE_NAME = Regex("^[a-z0-9][a-z0-9+._-]{0,127}(?::[a-z0-9]+)?$")
    private val NEED_TO_GET = Regex(
        "^Need to get ([0-9.]+ [kMGT]?i?B)(?:/([0-9.]+ [kMGT]?i?B))? of archives\\.$",
    )
    private val DISK_USED = Regex(
        "^After this operation, ([0-9.]+ [kMGT]?i?B) of additional disk space will be used\\.$",
    )
    private val DISK_FREED = Regex(
        "^After this operation, ([0-9.]+ [kMGT]?i?B) of disk space will be freed\\.$",
    )
    private val PRINT_URI_ROW = Regex("^'[^']+'\\s+(\\S+)\\s+([0-9]+)\\s+\\S+.*$")
    private val HUMAN_SIZE = Regex("^([0-9]+(?:\\.[0-9]+)?)\\s*([A-Za-z]*)$")

    /** POSIX single-quote escaping (safe inside `/bin/sh -c`). */
    fun quote(value: String): String = "'" + value.replace("'", "'\"'\"'") + "'"

    private fun shellWithArgs(script: String, args: List<String>): String =
        "/bin/sh -c ${quote(script)} floe-tools ${args.joinToString(" ") { quote(it) }}"

    /**
     * Read-only dpkg inventory. Missing packages make `dpkg-query` exit 1
     * AFTER printing every installed row, so exit 1 is accepted while any
     * other failure (or a truncated stream without [INVENTORY_END]) fails
     * closed in [parseInventory].
     */
    fun inventoryCommand(packages: List<String>): String {
        val script = """
            set -u
            export LC_ALL=C
            if test -x /usr/bin/dpkg-query; then
              /usr/bin/dpkg-query -W -f='${'$'}{Package}\t${'$'}{Version}\t${'$'}{db:Status-Abbrev}\t${'$'}{Installed-Size}\n' "${'$'}@" 2>/dev/null || { rc=${'$'}?; test "${'$'}rc" -eq 1 || exit "${'$'}rc"; }
            else
              exit 127
            fi
            printf '${INVENTORY_END}\n'
        """.trimIndent()
        return shellWithArgs(script, packages)
    }

    /**
     * Read-only Python distribution inventory. Deliberately NOT `-I`: on
     * Android PRoot the writable layer's `usr/lib/floe-python/site-packages`
     * arrives through `PYTHONPATH` (isolated mode would hide it). A missing
     * `python3` yields an empty-but-complete inventory rather than failing
     * the other four groups; a broken `python3` fails the sentinel check.
     */
    fun pythonInventoryCommand(distributions: List<String>): String {
        val py = """
            import importlib.metadata as m, sys
            for name in sys.argv[1:]:
                try:
                    d = m.distribution(name)
                    size = 0
                    known = False
                    for f in (d.files or ()):
                        try:
                            p = f.locate()
                            if p.is_file():
                                size += p.stat().st_size
                                known = True
                        except OSError:
                            pass
                    print(name, d.version, "install ok installed", str(size) if known else "", sep="\t")
                except m.PackageNotFoundError:
                    pass
            print("$INVENTORY_END")
        """.trimIndent()
        val script = """
            set -u
            export LC_ALL=C
            if command -v python3 >/dev/null 2>&1; then
              python3 -B -c ${quote(py)} ${distributions.joinToString(" ") { quote(it) }}
            else
              printf '${INVENTORY_END}\n'
            fi
        """.trimIndent()
        return "/bin/sh -c ${quote(script)}"
    }

    /**
     * Parses the 4-column TSV inventory (`name`, `version`, `status`, `size`).
     * Returns null when [INVENTORY_END] is absent (truncated / failed probe).
     * [installedSizeInKiB] is true for `dpkg-query` (`${Installed-Size}`) and
     * false for the Python byte count.
     */
    fun parseInventory(
        output: String,
        expected: Set<String>,
        installedSizeInKiB: Boolean,
    ): Map<String, LinuxToolPackageInfo>? {
        val lines = output.replace("\r\n", "\n").lines()
        var endIndex = lines.size - 1
        while (endIndex >= 0 && lines[endIndex].isBlank()) endIndex--
        if (endIndex < 0 || lines[endIndex].trim() != INVENTORY_END) return null
        val result = LinkedHashMap<String, LinuxToolPackageInfo>()
        for (index in 0 until endIndex) {
            val columns = lines[index].split('\t')
            if (columns.size != 4) continue
            val name = columns[0].trim()
            if (name !in expected) continue
            val status = columns[2].trim()
            if (status != "ii" && status != "install ok installed" && status != "hold ok installed") continue
            val version = columns[1].trim()
            if (version.isEmpty() || version.toByteArray(Charsets.UTF_8).size > MAX_VERSION_BYTES ||
                version.any { it.isISOControl() }
            ) continue
            val rawSize = columns[3].trim().toLongOrNull()?.takeIf { it >= 0 }
            val bytes = rawSize?.let { size ->
                if (installedSizeInKiB) {
                    if (size <= Long.MAX_VALUE / 1024L) size * 1024L else null
                } else size
            }
            result[name] = LinuxToolPackageInfo(name, version, bytes)
        }
        return result
    }

    fun updateIndexCommand(): String =
        "LC_ALL=C /usr/bin/apt-get -o APT::Color=0 -o APT::Update::Error-Mode=any update"

    fun aptCommand(phase: AptPhase, packages: List<String>): String {
        require(packages.isNotEmpty() && packages.all { APT_PACKAGE_NAME.matches(it) })
        val options = when (phase) {
            AptPhase.PREVIEW -> listOf("--print-uris", "--download-only")
            AptPhase.DOWNLOAD -> listOf("--download-only")
            AptPhase.INSTALL -> listOf("--no-download")
        }
        val argv = listOf(
            "/usr/bin/env", "LC_ALL=C", "DEBIAN_FRONTEND=noninteractive",
            "/usr/bin/apt-get", "-o", "APT::Color=0", "--no-remove", "--no-install-recommends", "-y",
        ) + options + listOf("install", "--") + packages
        return argv.joinToString(" ") { quote(it) }
    }

    /** Real availability check: resolves every CLI entrypoint / Python import. */
    fun verifyCommand(group: LinuxToolGroup): String {
        if (group == LinuxToolGroup.SCIENCE) {
            val py = "import importlib, sys; [importlib.import_module(n) for n in sys.argv[1:]]"
            val script = "set -eu\ncommand -v python3 >/dev/null 2>&1\npython3 -B -c ${quote(py)} " +
                group.verifyCommands.joinToString(" ") { quote(it) } + "\n"
            return "/bin/sh -c ${quote(script)}"
        }
        val script = """
            set -eu
            for tool in "${'$'}@"; do
              command -v "${'$'}tool" >/dev/null 2>&1 || { printf 'Missing command: %s\n' "${'$'}tool" >&2; exit 1; }
            done
        """.trimIndent()
        return shellWithArgs(script, group.verifyCommands)
    }

    /** Exact byte count for apt's decimal (`kB`/`MB`/`GB`) and binary (`KiB`/`MiB`/`GiB`) sizes. */
    fun parseSizeToBytes(text: String): Long? {
        val match = HUMAN_SIZE.matchEntire(text.trim()) ?: return null
        val number = match.groupValues[1].toBigDecimalOrNull() ?: return null
        val multiplier = when (match.groupValues[2].lowercase(Locale.ROOT)) {
            "", "b" -> BigDecimal.ONE
            "kb" -> BigDecimal(1_000L)
            "kib" -> BigDecimal(1_024L)
            "mb" -> BigDecimal(1_000_000L)
            "mib" -> BigDecimal(1_048_576L)
            "gb" -> BigDecimal(1_000_000_000L)
            "gib" -> BigDecimal(1_073_741_824L)
            "tb" -> BigDecimal("1000000000000")
            "tib" -> BigDecimal("1099511627776")
            else -> return null
        }
        return try {
            number.multiply(multiplier).setScale(0, RoundingMode.HALF_UP).longValueExact()
        } catch (_: ArithmeticException) {
            null
        }
    }

    /**
     * Extracts ONLY download/disk byte counts and package names from an apt
     * preview. `--print-uris` rows contribute their exact byte column (column
     * 3) when apt omits the human summary; URIs themselves are discarded.
     */
    fun parseAptEstimate(output: String): LinuxAptEstimate {
        var download: Long? = null
        var disk: Long? = null
        var uriBytes = 0L
        var sawUri = false
        val additional = LinkedHashSet<String>()
        val fresh = LinkedHashSet<String>()
        val upgraded = LinkedHashSet<String>()
        var section: MutableSet<String>? = null
        output.replace("\r\n", "\n").lines().forEach lineLoop@ { rawLine ->
            val line = rawLine.trimEnd()
            NEED_TO_GET.matchEntire(line.trim())?.let { match ->
                download = parseSizeToBytes(match.groupValues[1])
                return@lineLoop
            }
            DISK_USED.matchEntire(line.trim())?.let { match ->
                disk = parseSizeToBytes(match.groupValues[1])
                return@lineLoop
            }
            DISK_FREED.matchEntire(line.trim())?.let { match ->
                disk = parseSizeToBytes(match.groupValues[1])?.let { -it }
                return@lineLoop
            }
            PRINT_URI_ROW.matchEntire(line.trim())?.let { match ->
                val bytes = match.groupValues[2].toLongOrNull()
                if (bytes != null && bytes >= 0 && uriBytes <= Long.MAX_VALUE - bytes) {
                    uriBytes += bytes
                    sawUri = true
                }
                return@lineLoop
            }
            val trimmed = line.trim()
            when {
                trimmed == "The following additional packages will be installed:" -> {
                    section = additional; return@lineLoop
                }
                trimmed == "The following NEW packages will be installed:" -> {
                    section = fresh; return@lineLoop
                }
                trimmed == "The following packages will be upgraded:" -> {
                    section = upgraded; return@lineLoop
                }
                trimmed.startsWith("The following ") || trimmed.endsWith(':') && !line.startsWith(' ') -> {
                    section = null; return@lineLoop
                }
            }
            val active = section ?: return@lineLoop
            if (line.isNotBlank() && !line.startsWith(' ') && !line.startsWith('\t')) {
                section = null
                return@lineLoop
            }
            for (token in trimmed.split(Regex("\\s+"))) {
                if (APT_PACKAGE_NAME.matches(token) && active.size < MAX_DEPENDENCIES) {
                    active.add(token)
                }
            }
        }
        if (download == null && sawUri) download = uriBytes
        // `additional` already names pulled-in dependencies even when they
        // also appear under NEW packages; subtracting `fresh` would drop them.
        val dependencies = (additional + upgraded).take(MAX_DEPENDENCIES)
        return LinuxAptEstimate(
            downloadBytes = download,
            diskBytes = disk,
            dependencies = dependencies,
            newPackages = fresh.take(MAX_DEPENDENCIES),
        )
    }

    /** Strips URLs/ANSI/credential shapes and retains at most [maxBytes] of UTF-8 tail. */
    fun safeDetails(raw: String, maxBytes: Int = MAX_DETAILS_BYTES): String {
        require(maxBytes in 1..262_144)
        val cleaned = raw
            .replace(ANSI_PATTERN, "")
            .replace("\r\n", "\n")
            .replace(URL_PATTERN, "…")
            .let { BEARER_PATTERN.replace(it) { m -> "${m.groupValues[1]} …" } }
            .let { KV_SECRET_PATTERN.replace(it) { m -> "${m.groupValues[1]}=…" } }
            .replace(TOKEN_PATTERN, "…")
            .trim()
        val bytes = cleaned.toByteArray(Charsets.UTF_8)
        if (bytes.size <= maxBytes) return cleaned
        var start = bytes.size - maxBytes
        // Never resume inside a UTF-8 continuation byte.
        while (start < bytes.size && (bytes[start].toInt() and 0xC0) == 0x80) start++
        var tail = String(bytes, start, bytes.size - start, Charsets.UTF_8)
        val firstBreak = tail.indexOf('\n')
        if (firstBreak in 0 until tail.length - 1) tail = tail.substring(firstBreak + 1)
        return tail.trimStart()
    }

    /** Deterministic short size label shared by JVM tests and non-Compose callers. */
    fun formatByteSize(bytes: Long?): String {
        if (bytes == null) return "—"
        if (bytes < 0) return "−${formatByteSize(-bytes)}"
        if (bytes < 1_000L) return "$bytes B"
        val units = listOf("KB", "MB", "GB", "TB")
        var value = bytes.toBigDecimal()
        var unit = "B"
        for (candidate in units) {
            value = value.divide(BigDecimal(1_000L), 2, RoundingMode.HALF_UP)
            unit = candidate
            if (value < BigDecimal(1_000L)) break
        }
        val rounded = if (value >= BigDecimal(100L)) value.setScale(0, RoundingMode.HALF_UP)
            else value.setScale(1, RoundingMode.HALF_UP).stripTrailingZeros()
        return String.format(Locale.US, "%s %s", rounded.toPlainString(), unit)
    }
}
