# Official Skill Hub / 官方技能中心

Only `JiangNanGenius/floe-agent/skill-hub` may update the four reserved official
IDs: `floe-pdf`, `floe-office`, `floe-network`, `floe-video`. Other guides remain app-owned.
四个官方 ID 仅从本目录更新；其他系统指南随 App 发布。
Fresh installs seed the bundled official copies offline. App upgrades also
advance older, unmodified official installs to the app-bundled version, preserving
disabled state and explicit uninstall choices. Newer installed versions are never
downgraded. Running tasks retain their pinned snapshots. These reserved IDs cannot
be edited or replaced by file imports; online updates still require the reviewed
signed catalog, and explicit rollback remains a separate action.
Custom instructions must use a distinct nonreserved skill ID.

## Platform catalogs / 平台目录

iOS keeps `skill-hub/catalog.json` and `catalog.sig`. Android uses
`skill-hub/android/catalog.json` and `catalog.sig`, with a separate immutable
`android/packages/` namespace. Both use the pinned Ed25519 trust root; the
catalog signature authenticates each ZIP's digest. Existing iOS archives and
signatures are never rewritten to add Android support.

`android/guides.json` explicitly authors Android variants of the four
script-free guides. The Android-specific text, tool lists and release notes live in
`android/sources/`. The manifests declare
`android` and generic `linux`, without declaring iOS support. This is not
evidence that a native tool, model or binary runs on every architecture.
Scripted packages need separately authored and qualified runtime metadata.
The client must retain actual tool-availability checks. An unbound trusted
Android App version remains unavailable rather than using an invented value.

`python3 skill-hub/build_android.py --check-staged` validates sources and any
released Android feed without writing. `build_android.py` signs with the
existing Actions secret; `--check` requires the actual signed candidate and
archive bytes to match. The existing publication workflows build and verify
both channels, then commit their artifacts together. A new endpoint becomes
usable only after that signed commit is published and independently read back.

iOS 与 Android 使用各自目录和不可变安装包路径。四份 Android 指南的正文、工具和更新说明由 `android/sources/` 独立维护，平台声明
分别维护；依赖脚本或二进制的内容不能仅靠改平台名称就标记为兼容。新增渠道
必须完成签名、发布和回读，未发布的目录不算用户已经可用。

`sources/` is the source of truth. Each skill has `SKILL.md`, `floe.json`, and
publication-only `release.json` (name, description, minimumAppVersion, bilingual
releaseNotes). `release.json` is not included in the installable ZIP.

Two read-only verification gates share the same generator and require Python 3
with `cryptography`; neither one needs a private key.

* `python3 skill-hub/build.py --check-staged` is the push/PR gate. It validates
  the staged `sources/`, the model contract and the generated app-bundled seed,
  then independently verifies the checked-in **released** feed: the pinned trust
  root, `catalog.sig` over the exact `catalog.json` bytes, and every referenced
  archive's path/version/size/sha256/contentDigest. A staged version newer than
  the released feed is reported as unpublished and does not fail this gate; it
  never certifies that candidate as published or any pending model as ready.
* `python3 skill-hub/build.py --check` is the strict publish gate. It rebuilds
  the candidate, requires the checked-in signature to cover it, and requires
  every checked-in artifact to match. Run it only after the publication
  dispatch has legitimately signed the candidate; it fails while staged sources
  are newer than the last signed feed.

`sources/` tracks the next app-bundled copies, while `catalog.json`,
`catalog.sig` and `packages/` describe the last remotely released feed. The
generated `OfficialBundledSkills.generated.swift` seed follows `sources/`, so a
staged source change also updates that seed without re-signing the feed.

Change a skill version before changing published content: a released version's
bytes and metadata are immutable, a staged source may never be older than the
released version (rollback is an explicit release decision, not silent drift),
and `--check-staged` rejects same-version byte or metadata changes. ZIPs contain
files only (no directory/link entries), sorted, timestamped 1980, stored without
host-dependent compression. Never overwrite a published version.

Publication requires the `FLOE_SKILL_HUB_SIGNING_KEY` GitHub Actions secret. It is
an Ed25519 private key and must never enter source, artifacts, logs, or a skill.
The builder validates it against `public-key.json`. The app pins that public key;
the catalog cannot supply or rotate trust roots. New roots require an app release.

After pushing reviewed source changes to a trusted branch, dispatch the existing
CI workflow on that branch with `publish_skill_hub=true` (or the Skill and Content
Hubs workflow with `publish=true`). The publisher signs and commits only
generated catalog/ZIP/Swift artifacts on the selected branch. Ordinary pushes
and pull requests only run the read-only `--check-staged`/released-feed gates and
never sign, publish or rewrite the feed. After a publisher run, run normal CI on
the resulting commit; a publisher run is NOT app/release CI.

发布需要 GitHub Actions 签名 Secret；更新审核只授予明确列出的权限。
Skill 包不能分发原生库、运行时或动态安装 App 功能。最低 App 版本不满足时
拒绝安装，先通过 TestFlight/App Store 更新应用。

The publisher/catalog fields reserve a future marketplace boundary. This is
not a third-party marketplace, payment system or native plugin loader.

## 1.7 media catalog integration

`floe-video` and the media model catalog are under integration. Their source descriptions are not proof that the App has connected every runner, model download or background-job path. The 33 model records include three exclusions (AMT, E2FGVI and GPEN); all remaining candidates still require resource, license and device qualification; see [compatibility](../docs/FLOE_1_7_COMPATIBILITY.md).

Skill content changes require a version increment and brief bilingual change notes, then regeneration and signature verification through this hub's publication workflow. Do not hand-edit signed archives/catalogs or advertise unconnected tools as available.

### Android-only publication / 仅发布 Android 目录

Run the `skill-hub.yml` workflow with `publish_android=true` to sign and publish only `skill-hub/android/`. `publish=true` retains the full iOS/content publication route and also publishes Android. The Android-only route verifies that its commit does not change the legacy iOS or content feeds.

在 `skill-hub.yml` 中选择 `publish_android=true`，只签名发布 `skill-hub/android/`。`publish=true` 继续完整发布 iOS／内容目录，并同时发布 Android。仅 Android 的流程会校验提交未修改旧 iOS 和内容目录。
