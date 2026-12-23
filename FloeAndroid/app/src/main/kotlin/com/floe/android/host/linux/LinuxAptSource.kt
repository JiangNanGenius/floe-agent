// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.linux

/** Only the enum key is persisted. Nothing from a task is interpolated into APT options. */
internal enum class LinuxAptSource(val key: String, internal val host: String?) {
    ENVIRONMENT("environment", null),
    DEBIAN("debian", "deb.debian.org"),
    USTC("ustc", "mirrors.ustc.edu.cn"),
    TUNA("tuna", "mirrors.tuna.tsinghua.edu.cn"),
    ALIYUN("aliyun", "mirrors.aliyun.com");

    companion object {
        fun stored(key: String?): LinuxAptSource = entries.firstOrNull { it.key == key } ?: ENVIRONMENT
    }

    // Use one short-lived list per invocation. The guest's own .list/.sources,
    // trust store and cached indexes for other repositories must survive a switch.
    fun command(args: String): String {
        val apt = "LC_ALL=C DEBIAN_FRONTEND=noninteractive /usr/bin/apt-get " +
            "-o APT::Color=0 -o Acquire::Languages=none -o Acquire::Retries=1 " +
            "-o Acquire::http::Timeout=20 -o Acquire::https::Timeout=20"
        if (host == null) return "$apt $args"
        val prefix = "deb [signed-by=/usr/share/keyrings/debian-archive-keyring.gpg] https://$host"
        return """
            set -eu
            grep -qx 'VERSION_CODENAME=bookworm' /etc/os-release || exit 78
            test -s /usr/share/keyrings/debian-archive-keyring.gpg || exit 78
            d=${'$'}(mktemp -d /tmp/floe-apt.XXXXXXXX)
            trap 'rm -f -- "${'$'}d/floe.list"; rmdir -- "${'$'}d"' EXIT
            printf '%s\n' '$prefix/debian bookworm main contrib' '$prefix/debian bookworm-updates main contrib' '$prefix/debian-security bookworm-security main contrib' > "${'$'}d/floe.list"
            $apt -o Dir::Etc::sourcelist="${'$'}d/floe.list" -o Dir::Etc::sourceparts=- -o APT::Get::List-Cleanup=0 $args
        """.trimIndent()
    }
}
