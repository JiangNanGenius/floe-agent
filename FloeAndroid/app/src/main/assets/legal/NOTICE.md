# Android dependency notices

Floe-owned source remains MPL-2.0 under the repository license. The shared
`TaskPolicy.swift` source link retains the original implementation and license.

The Android application uses the following upstream runtime components. Exact resolved
versions and checksums belong to the Gradle locks, verification metadata and
`toolchains.lock.json`; this file is an inventory, not a replacement for upstream
license texts or the final distribution source/notice obligations.

| Component | Source | License |
| --- | --- | --- |
| Kotlin standard library | https://github.com/JetBrains/kotlin | Apache-2.0 |
| AndroidX Activity/Core/Compose/Material/icons and transitive AndroidX runtime | https://android.googlesource.com/platform/frameworks/support/ | Apache-2.0; preserve individual file notices |
| AndroidX Ink 1.0.0 (`ink-authoring`, `ink-brush`, `ink-geometry`, `ink-nativeloader`, `ink-rendering`, `ink-storage`, `ink-strokes`), graphics-core 1.0.4 and espresso-idling-resource 3.5.0 (upstream runtime dependency) | https://android.googlesource.com/platform/frameworks/support/ | Apache-2.0; license and pinned provenance in `core/notesmedia/licenses/ink/` |
| OkHttp 4.12.0 and Okio JVM 3.6.0 | https://github.com/square/okhttp and https://github.com/square/okio | Apache-2.0; Public Suffix List MPL-2.0; full texts and attribution in `assets/legal/okhttp/` |
| ZXing Core 3.6.0 | https://github.com/zxing/zxing/tree/zxing-3.6.0/core | Apache-2.0, license and attribution in `assets/legal/zxing-core/` |
| kotlinx.coroutines | https://github.com/Kotlin/kotlinx.coroutines | Apache-2.0 |
| Iroh FFI 1.2.0 Android | https://github.com/n0-computer/iroh-ffi/tree/v1.2.0 | MIT or Apache-2.0, texts in `assets/legal/device-sync/` |
| JNA 5.17.0 Android AAR | https://github.com/java-native-access/jna/tree/5.17.0 | Apache-2.0 selected from the upstream dual license, with the libffi notice in `assets/legal/device-sync/` |
| Compose Cupertino 3.3.1 (selected for the G01 UI foundation) | https://github.com/RobinPcrd/compose-cupertino/tree/3.3.1 | Apache-2.0; retain upstream NOTICE and contributor lineage |
| Cupertino Icons font 2.0.0 — source-derived vector glyph data only (generated ImageVector paths; the font binary is not shipped and is not a runtime dependency) | https://github.com/flutter/packages/tree/main/third_party/packages/cupertino_icons | MIT; copyright per the shipped license ("Copyright (c) 2016 Vladimir Kharlampidi"), full text bundled at `assets/legal/cupertino-icons/LICENSE`; pinned inputs and hashes in `FloeAndroid/licenses/cupertino-icons/PROVENANCE.json` |
| commonmark-java 0.30.1 (`org.commonmark:commonmark`, `commonmark-ext-gfm-tables`, `commonmark-ext-gfm-strikethrough`) — pure-JVM Markdown parse adapter for the conversation rich-body projection | https://github.com/atlassian/commonmark-java | BSD-2-Clause; copyright per the shipped license ("Copyright (c) 2015, Atlassian Pty Ltd"), full text preserved at `FloeAndroid/licenses/commonmark/LICENSE.txt` (extracted from the pinned jar's `META-INF/LICENSE.txt`) |
| Sora Editor 0.24.4 (`io.github.rosemoe:editor`) | https://github.com/Rosemoe/sora-editor/tree/0.24.4 | LGPL-2.1; retain per-file version notices. Exact text and source provenance are preserved at `FloeAndroid/licenses/sora-editor/`. |
| Swift standard libraries and Foundation | https://github.com/swiftlang/swift and https://github.com/swiftlang/swift-foundation | Apache-2.0 with Runtime Library Exception where specified; preserve bundled ICU/third-party notices |
| NDK libc++ shared runtime | https://github.com/llvm/llvm-project | Apache-2.0 with LLVM exceptions |

The commonmark-java artifacts are UI rendering infrastructure for the conversation
rich-body projection only (typed block mapping behind the async parse seam; no
HTML/JS rendering, no network, no execution). Their authoritative license is the
BSD-2-Clause text shipped inside each pinned jar (`META-INF/LICENSE.txt`,
copyright "Atlassian Pty Ltd"); the earlier lane handoff's attribution naming is
superseded by the shipped notice preserved verbatim at
`FloeAndroid/licenses/commonmark/LICENSE.txt`.

JUnit/AndroidX Test and the Android instrumentation runner are test dependencies,
not product functionality. Gradle, the JDK, SDK tools, NDK compilers and the
cross-compilation Swift host toolchain are development tools and are not copied
into the APK. G01 does not bundle Termux, LibreOffice, CAD kernels, root managers
or any local LLM. Future goals must add the corresponding exact upstream notices
and source obligations when they integrate those components.

The Cupertino selection excludes `cupertino-icons-extended`: its original README
separately identifies the SF Symbols artwork as copyrighted. Floe ships none of that
artwork: the shared icon family is generated from the MIT-licensed Cupertino
Icons font below (plus a few Floe-owned hand-drawn roles), and the selected
widget code is distinct from that optional icon collection. See the upstream `LICENSE.txt` and
`NOTICE.txt` at the pinned revision; final distribution notices must also cover
the exact resolved transitive graph.

### Shared icon family (Cupertino Icons derived vectors)

The `FloeGlyphs.kt` outlines are generated at development time from
`CupertinoIcons.ttf` in the pinned Flutter third_party package
`cupertino_icons` 2.0.0, which is handcrafted to preserve the SF Symbols
style. Converter: `FloeAndroid/tools/icons/generate_floe_glyphs.py` with
`roles.json` (input hashes enforced by the script itself). Only the
resulting path strings are compiled into the app; the font binary, Flutter
engine and Flutter SDK are not shipped and no Gradle dependency was added.
Roles with no glyph in the licensed family keep Floe-owned hand-drawn
geometry. MIT text bundled at `assets/legal/cupertino-icons/LICENSE`;
archive/font/codepoint-source hashes, the transform constants and the
per-glyph map are recorded in `licenses/cupertino-icons/PROVENANCE.json`.
The pinned codepoint-name table (`licenses/cupertino-icons/upstream/flutter-3.35.0-icons.dart`)
is a separate upstream artifact under BSD-3-Clause (The Flutter Authors); its
license text is bundled next to it at `licenses/cupertino-icons/upstream/Flutter-BSD-LICENSE`.

### G04 native archive, network and source-control components

The native graph now includes the pinned source dependencies below. Their full
license texts are retained in `licenses/native-g04/` and bundled under
`assets/legal/native-g04/`. Exact upstream pins and patch manifests remain in
`shared/Vendor/` and `planning/SHARED_SOURCE_PINS.json`; individual file notices
remain controlling.

| Component | License |
| --- | --- |
| bzip2 1.0.8 | bzip2 BSD-style license |
| xz/liblzma 5.8.1 (selected library sources) | 0BSD; retain individual file notices |
| libarchive 3.8.9 | BSD-2-Clause plus per-file terms recorded in COPYING |
| BitByteData 2.1.0 and SWCompression 4.9.1 | MIT |
| SMBClient 0.2.1 | MIT; documented Android transport/crypto patches retained |
| SwiftGitX 0.4.0 | MIT |
| libgit2 1.9.2 | GPL-2.0-only with the upstream linking exception |
| Mbed TLS 3.6.7 | Apache-2.0 selected from the upstream dual license |

ZIPFoundation 0.9.20 remains MIT; its full existing license is preserved under
`shared/licenses/ZIPFoundation-LICENSE.txt`. Source-control and archive services
use these source-built libraries; this inventory does not claim App or device
qualification. Release packaging must retain the exact source, patch and build
materials required by the applicable licenses.

## Embedded terminal

The selected terminal-emulator sources and TerminalRenderer from termux/termux-app v0.118.3 (5b657c6adf4304e5198951ce815fe0205dcac29c) use the upstream terminal-library Apache-2.0 exception. Full license texts and lineage are in `licenses/terminal` and packaged under `assets/legal/terminal`. Only the documented parser/buffer/renderer subset is reused; Floe owns the execution lifecycle. Source hashes and the two documented patches are recorded in `feature/terminal/PROVENANCE-TERMUX.md`.

### AndroidX WorkManager scheduling

AndroidX WorkManager Runtime is pinned to 2.12.0 for Android schedule wake-up and
work dispatch. It is published by the Android Open Source Project under the
Apache License, Version 2.0. Exact resolved transitive dependencies remain
recorded in the Gradle dependency lockfiles; their upstream notices remain
controlling. The Gradle coordinate is `androidx.work:work-runtime:2.12.0`.

## AndroidSVG 1.4

Copyright 2013 Paul LeBeau, Apache License 2.0. Unmodified pinned Maven Central dependency `com.caverock:androidsvg-aar:1.4`, used for bounded offline static SVG preview. Full licence and artifact record: `androidsvg/`.
