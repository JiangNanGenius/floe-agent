// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.linux

/** Only a completed download may enter dpkg. Never replay the apply phase. */
internal object LinuxDesktopPackages {
    private val mirrors = LinuxAptSource.entries.mapNotNull { source ->
        source.host?.let { "${source.key}) host=$it ;;" }
    }.joinToString("\n")

    // Fixed inputs only. Do not forward terminal output, server URLs or paths into the UI.
    val script = """
floe_packages() (
  set -u
  unset reason
  export LC_ALL=C DEBIAN_FRONTEND=noninteractive
  token=${'$'}1; src=${'$'}2; shift 2
  exec </dev/null
  say() { printf '\nFLOE_APT:%s:%s:%s\n' "${'$'}token" "${'$'}1" "${'$'}2"; }
  d=${'$'}(mktemp -d "${'$'}{TMPDIR:-/tmp}/floe-install.XXXXXXXX") || { say space 1; exit 1; }
  trap 'rm -f -- "${'$'}d/list" "${'$'}d/errors"; rmdir "${'$'}d"' EXIT
  options=(-o Acquire::Retries=0 -o Acquire::Languages=none -o Acquire::http::Timeout=18 -o Acquire::https::Timeout=18 -o APT::Color=0 -o DPkg::Lock::Timeout=0 -o APT::Update::Error-Mode=any)
  key=/usr/share/keyrings/debian-archive-keyring.gpg
  select_source() {
    test -s "${'$'}key" && grep -qx VERSION_CODENAME=bookworm /etc/os-release || return 78
    printf 'deb [signed-by=%s] https://%s/%s\n' "${'$'}key" "${'$'}1" 'debian bookworm main contrib' "${'$'}key" "${'$'}1" 'debian bookworm-updates main contrib' "${'$'}key" "${'$'}1" 'debian-security bookworm-security main contrib' > "${'$'}d/list" || return 78
    options+=(-o Dir::Etc::sourcelist="${'$'}d/list" -o Dir::Etc::sourceparts=- -o APT::Get::List-Cleanup=0)
  }
  shipped() {
    for f in /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; do test ! -e "${'$'}f" || return 1; done
    test "${'$'}(cat /etc/apt/sources.list)" = "${'$'}(printf 'deb [signed-by="%s"] http://%s\n' "${'$'}key" 'deb.debian.org/debian bookworm main contrib' "${'$'}key" 'deb.debian.org/debian bookworm-updates main contrib' "${'$'}key" 'security.debian.org/debian-security bookworm-security main contrib')"
  }
  case "${'$'}src" in
    environment) ;;
    $mirrors
    *) say source 78; exit 78 ;;
  esac
  if test "${'$'}src" != environment; then select_source "${'$'}host" || { say source 78; exit 78; }; fi
  # A steady trickle never hits the socket timeout. Limit only network
  # phases, leaving dpkg and its maintainer scripts outside the timer.
  download_limit=480
  if test "${'$'}src" = environment && shipped; then download_limit=180; fi
  phase() {
    stage=${'$'}1; shift
    say "${'$'}stage" 0
    runner=(apt-get)
    if command -v timeout >/dev/null; then
      case "${'$'}stage" in
        index) runner=(timeout -k 10 90 apt-get) ;;
        download) runner=(timeout -k 10 "${'$'}download_limit" apt-get) ;;
      esac
    fi
    "${'$'}{runner[@]}" "${'$'}{options[@]}" "${'$'}@" </dev/null 2>&1 | awk -v token="${'$'}token" -v stage="${'$'}stage" '
      /^(Get:|Unpacking |Setting up )/ { if (++n % 10 == 0) {printf "\nFLOE_APT:%s:%s:%d\n",token,stage,n; fflush()} }
      /lock .*held|Could not get lock|Unable to acquire.*lock/ {fatal="locked"}
      /NO_PUBKEY|EXPKEYSIG|BADSIG|invalid signature|signatures|not signed|Hash Sum mismatch|does not have a Release file|authentication|cannot be authenticated/ {fatal="verify"}
      /No space left|not enough free space/ {fatal="space"}
      /dpkg was interrupted|unmet dependencies|held broken packages/ {fatal="dependency"}
      /Unable to locate package|has no installation candidate/ {fatal="missing"}
      /timed out|Temporary failure resolving|Could not connect|Connection failed|Network is unreachable/ {net=1}
      END {print (fatal ? fatal : (net ? "network" : "failed")) > errorfile}' errorfile="${'$'}d/errors"
    codes=("${'$'}{PIPESTATUS[@]}")
    rc=${'$'}{codes[0]}
    if test "${'$'}{codes[1]}" != 0; then say failed 1; exit 1; fi
    if test "${'$'}rc" != 0; then
      reason=${'$'}(cat "${'$'}d/errors")
      if test "${'$'}stage" != apply && test "${'$'}rc" = 124 && test "${'$'}reason" = failed; then reason=network; fi
      say "${'$'}reason" "${'$'}rc"
      return "${'$'}rc"
    fi
  }
  fetch() {
    phase index update || return ${'$'}?
    phase download --download-only -y --no-install-recommends install "${'$'}@"
  }
  if command -v dpkg >/dev/null; then
    audit=${'$'}(dpkg --audit 2>&1) || { say dependency 1; exit 1; }
    test -z "${'$'}audit" || { say dependency 1; exit 1; }
  fi
  if test "${'$'}#" = 0; then exit 0; fi
  if command -v dpkg-query >/dev/null; then
    missing=0
    for pkg in "${'$'}@"; do
      test "${'$'}(dpkg-query -W -f='${'$'}{db:Status-Status}' "${'$'}pkg" 2>/dev/null)" = installed || missing=1
    done
    if test "${'$'}missing" = 0; then say done 0; exit 0; fi
  fi
  # Hold a separate advisory lock across update, download and apply. APT's
  # own fcntl locks still protect against external package managers.
  if command -v flock >/dev/null && test -d /var/lib/dpkg; then
    exec 9</var/lib/dpkg || { say locked 1; exit 1; }
    flock -n 9 || { say locked 1; exit 1; }
  fi
  if fetch "${'$'}@"; then :; else
    first=${'$'}?
    if test "${'$'}{reason:-failed}" != network || test "${'$'}src" != environment || ! shipped; then exit "${'$'}first"; fi
    download_limit=480
    say switching "${'$'}first"
    select_source deb.debian.org || exit "${'$'}first"
    fetch "${'$'}@" || exit ${'$'}?
  fi
  phase apply --no-download -y --no-install-recommends install "${'$'}@" || exit ${'$'}?
  say done 0
)
export -f floe_packages
""".trim()

    data class Progress(val stage: String, val value: Int, val switched: Boolean = false)
    fun progress(output: CharSequence, nonce: String): Progress? {
        if (!nonce.matches(Regex("[a-f0-9]{32}"))) return null
        val match = Regex("(?m)^FLOE_APT:$nonce:(index|download|apply|switching|network|locked|verify|space|missing|dependency|failed|source|done):([0-9]{1,7})\\r?\\n")
            .findAll(output).lastOrNull() ?: return null
        // The switch and the next stage can arrive in a single PTY read.
        return Progress(match.groupValues[1], match.groupValues[2].toInt(),
            output.contains("FLOE_APT:$nonce:switching:"))
    }
}
