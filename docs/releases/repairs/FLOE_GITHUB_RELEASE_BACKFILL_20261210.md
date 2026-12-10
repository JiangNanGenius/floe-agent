# GitHub Release 和 Feather 补发 / GitHub Release and Feather backfill

2026-12-10（UTC）核查了构建 383 至 417 的 iOS 分发记录。多次云端交付完成了 TestFlight 上传，之后的 GitHub Release 和 Feather 发布流程没有运行。 / The December 10, 2026 (UTC) audit covered iOS builds 383 through 417. Several cloud workflows completed TestFlight upload and left the GitHub Release and Feather steps pending.

补发从原始 arm64 iPhoneOS 设备构建打包，沿用每个版本原有的冻结标签。发布后核对了 GitHub 资产大小、SHA-256、来源证明及在线 Feather 条目。417 成为稳定最新版，历史版本写入版本列表。 / Backfilled IPAs were packaged from the original arm64 iPhoneOS builds at their frozen tags. The published asset size, SHA-256, provenance and live Feather entry were verified for each. Build 417 is the stable latest release, and earlier builds appear in the version history. [GitHub Latest](https://github.com/JiangNanGenius/floe-agent/releases/latest) · [在线 Feather / Live Feather feed](https://raw.githubusercontent.com/JiangNanGenius/floe-agent/main/feather.json)

| GitHub Release | 构建 / Build | 无签名 IPA SHA-256 / Unsigned IPA SHA-256 | 发布与回读 / Publication and readback |
| --- | ---: | --- | --- |
| [1.8.96](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.8.96) | 417 | `8365942ee837faa93bc6c6938e9c54ff3dba62db34b3c2e6a9cd03668eb129f1` | [Actions](https://github.com/JiangNanGenius/floe-agent/actions/runs/48651540289) |
| [1.8.95](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.8.95) | 416 | `de0f2322c20c2c169e71139342777f44d1bab225d5820f1f6c29bf1d3c3d78e9` | [Actions](https://github.com/JiangNanGenius/floe-agent/actions/runs/48653854468) |
| [1.8.94](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.8.94) | 415 | `ad4de3d21f0337d126644e782590845daaaf04a81acf2a1d48e9f0d9084d0691` | [Actions](https://github.com/JiangNanGenius/floe-agent/actions/runs/48655277282) |
| [1.8.93](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.8.93) | 414 | `25bea17bce9ccea35f4d01459996fe4bb467e70afbbdb9312e76b5f937b6fb7f` | [Actions](https://github.com/JiangNanGenius/floe-agent/actions/runs/48657049335) |
| [1.8.92](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.8.92) | 413 | `f546af3a52bf54bae957650f4df24f8afb61bab9e6df532dcd7224b950718653` | [Actions](https://github.com/JiangNanGenius/floe-agent/actions/runs/48660005430) |
| [1.8.91](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.8.91) | 412 | `ca2da5eda13b15f5f5f35df0fd54de3873a196014c874e7a0bd1fd63e630a4c8` | [Actions](https://github.com/JiangNanGenius/floe-agent/actions/runs/48661413245) |
| [1.8.88](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.8.88) | 409 | `d491e0265964c12d0b87f1f71a1996402bfda1eb210662108870bdf4df65add9` | [Actions](https://github.com/JiangNanGenius/floe-agent/actions/runs/48662810733) |

## 等待原始设备归档 / Original device archives still needed

394、395、397、398 有 TestFlight 交付记录。当前工作区、保留的 Actions 产物以及 GitHub 草稿均未找到这四个版本的原始无签名设备归档。补发需要找回各版本的原始归档并核对当时记录的摘要。 / Builds 394, 395, 397, and 398 have TestFlight delivery receipts. A search of the current workspace, retained Actions artifacts, and GitHub drafts found no original unsigned device archive for these builds. Backfill requires the original archives and verification against the recorded digests. [归档核查 / Archive inventory](https://github.com/JiangNanGenius/floe-agent/actions/runs/48661666856)

396 和 402 至 408 没有已完成的 TestFlight 交付记录。 / Builds 396 and 402 through 408 have no completed TestFlight delivery receipt.
