#!/bin/sh
# SPDX-License-Identifier: MPL-2.0
# stdin is the base64 package from the app. This runs inside one project guest.
set -eu
PATH=/usr/sbin:/usr/bin:/sbin:/bin
# dpkg-deb needs Linux ownership semantics for its temporary control files.
# The environment's ordinary package cache may be a host-backed share.
TMPDIR=/tmp
export PATH TMPDIR
if [ "$(uname -s)" != Linux ] || ! command -v dpkg >/dev/null || [ "$(dpkg --print-architecture)" != arm64 ]; then
    echo 'The offline package needs a Debian arm64 Linux environment.' >&2
    exit 2
fi
if [ "$(id -u)" != 0 ]; then
    echo 'Installing tools requires the package manager in this Linux environment.' >&2
    exit 2
fi
# The signed app asks once per managed guest boot. Avoid moving the package
# over the console when the installed tools are already current.
name=floe-acceleration-tools
if [ "${1:-}" = --needs-update ]; then
    test ! -e /etc/floe/disable-tool-updates || exit 0
    current=$(dpkg-query -W -f='${Version}' "$name" 2>/dev/null || :)
    if [ -n "$current" ] && dpkg --compare-versions "$current" gt 1.0-5; then exit 0; fi
    if [ "$current" = 1.0-5 ] &&
        [ "$(dpkg-query -W -f='${Status}' "$name")" = 'install ok installed' ] &&
        [ -x /usr/local/bin/floe-accel ] && [ -x /usr/local/bin/floe-codec ] &&
        [ -x /usr/local/bin/floe-vk-probe ] && [ -x /usr/local/bin/floe-video-probe ] &&
        [ -x /usr/local/bin/floe-blas-probe ]; then
        exit 0
    fi
    # A held package or another package's binary belongs to the user.
    case "$(dpkg-query -W -f='${Status}' "$name" 2>/dev/null || :)" in hold*) exit 0 ;; esac
    for binary in floe-codec floe-accel floe-vk-probe floe-video-probe floe-blas-probe; do
        file=/usr/local/bin/$binary
        if [ -L "$file" ]; then exit 0; fi
        if [ -e "$file" ]; then
            test -f "$file" || exit 0
            owner=$(dpkg-query -S "$file" 2>/dev/null || :)
            case "$owner" in "$name: "*) ;; ?*) exit 0 ;; esac
        fi
    done
    exit 20
fi
umask 077
stage=$(mktemp -d)
trap 'rm -rf -- "$stage"' EXIT
trap 'exit 1' HUP INT TERM
package="$stage/tools.deb"
base64 -d > "$package"
printf '%s  %s\n' "$1" "$package" | sha256sum --check --status
name=floe-acceleration-tools
[ "$(dpkg-deb -f "$package" Package)" = "$name" ]
[ "$(dpkg-deb -f "$package" Architecture)" = arm64 ]
version=$(dpkg-deb -f "$package" Version)
installed=$(dpkg-query -W -f='${Status}' "$name" 2>/dev/null || :)
if [ "$installed" = 'install ok installed' ]; then
    current=$(dpkg-query -W -f='${Version}' "$name")
    if dpkg --compare-versions "$current" gt "$version"; then
        echo "A newer version ($current) is already installed."
        exit 0
    fi
    dpkg-deb --ctrl-tarfile "$package" | tar -xOf - ./md5sums > "$stage/checksums"
    if [ "$current" = "$version" ] && (cd / && md5sum --status -c "$stage/checksums"); then
        echo "Acceleration tools $version are ready."
        exit 0
    fi
fi
if [ "${2:-}" = --managed ]; then
    [ "$version" = 1.0-5 ]
    # Legacy base images supplied loose helpers. Preserve their original
    # bytes before letting dpkg take ownership, including on a partial retry.
    backup=/var/backups/floe-acceleration/pre-1.0-5
    for binary in floe-codec floe-accel floe-vk-probe floe-video-probe floe-blas-probe; do
        file=/usr/local/bin/$binary
        test ! -L "$file" || exit 0
        test -e "$file" || continue
        test -f "$file" || exit 0
        owner=$(dpkg-query -S "$file" 2>/dev/null || :)
        case "$owner" in "$name: "*) continue ;; ?*) exit 0 ;; esac
        mkdir -p "$backup"
        if [ ! -e "$backup/$binary" ]; then
            cp -p "$file" "$backup/.$binary.tmp"
            mv "$backup/.$binary.tmp" "$backup/$binary"
        fi
    done
fi
dpkg --install "$package"
[ "$(dpkg-query -W -f='${Status}' "$name")" = 'install ok installed' ]
PATH=/usr/local/sbin:/usr/local/bin:$PATH /usr/local/bin/floe-accel status --json
