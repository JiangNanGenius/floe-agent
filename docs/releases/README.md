# Floe 发布档案 / Release archive

逐版原始记录按用途存放。历史条目说明的是对应源码、构建和当时的核验范围；当前可安装状态以 [文档入口](../README.md) 和实时 Apple／CI 核验为准。保留失败构建与未发布候选的记录，以便追溯，不把它们写成已交付版本。

| 目录 / Directory | 内容 / Contents |
| --- | --- |
| [notes/](notes/) | 双语发布说明与逐 Build 改动 / Bilingual release notes |
| [testflight/](testflight/) | TestFlight 交付记录及中英文测试说明 / Delivery evidence and beta copy |
| [verification/](verification/) | 历史发布核验与代码审计 / Historical verification and audits |
| [beta/](beta/) | 早期 1.7 beta 候选记录 / Earlier beta candidates |
| [builds/](builds/) | 专项构建与交付记录 / Build-specific records |
| [repairs/](repairs/) | 修复、反馈及发布恢复约束 / Repairs, feedback and recovery |
| [android/](android/) | Android 专项发布记录 / Android release records |

渠道版本与核实日期统一见 [CURRENT_STATUS](../CURRENT_STATUS.md)，按所选版本查找对应说明和交付记录。本索引不复制“最近交付”版本号或文件数量；旧记录中的内部可用、外部待审或未交付均保留当时含义。 / Use CURRENT_STATUS for dated channel snapshots and follow the selected build's evidence. Historical availability and review states retain their original dates.

[历史版本导览](HISTORY.md)保留此前文档索引中的逐版状态与原始结论。`docs/evidence/`、`docs/qualification/` 和 `docs/validation/` 继续保存对应证据，不与说明文件混放。

## 更新日志怎么写 / Writing release highlights

先挑出这次最值得打开 Floe 试一试的功能。第一句写一个具体场景，让人读完就知道自己能做什么。把最重要的变化放在每种语言的前三条，每条只讲一件事。必要的 Beta 标记和使用条件跟着功能写，便于读者判断自己能否使用。

> 只改了第 8 页原理图？现在可以单独导出这一页，SVG 仍保留原页码。

商店说明从用户能下载的上一正式版算起，合并中间测试版的成果。官网和 GitHub 对照各自上一个公开版。TestFlight 聚焦这次新包值得试的操作和预期结果。修复写清原来在哪一步遇到什么问题、现在能怎样继续。只写当前构建已验证的行为，保留旧版原文，把构建编号、验证过程和已知限制的技术细节留在交付记录。

Lead with the most useful thing someone can try in Floe. Give the first three highlights in each language to the most important changes. Give each one a concrete example and mention any beta or access requirements alongside it.

> Only changed sheet 8? Export just that schematic as SVG and keep its original sheet number.

Compare each public release with the previous version available on that channel. For the App Store, include highlights from intervening betas. For TestFlight, say what to try in this build and what to expect. Describe fixes in terms of the step that used to fail and what now works. Check every claim against the actual build. Keep earlier notes intact and put build and test details in the delivery record.

## 发布资料 / Release files

新版本的发布说明写入 `notes/`，TestFlight 中英文说明写入 `testflight/`。当前发布预检按这两个路径校验；较早的冻结标签仍按标签内原有的 `docs/` 路径运行。不要移动已有标签或用新文档替代旧构建的证据。

TestFlight 更新先按用户当轮授权及 [AGENTS.md](../../AGENTS.md) 确认渠道范围；在允许公开测试且内部组确认可安装后，继续现有外部组 `publictest1` 送审：为该构建准备双语 What to Test、Beta 描述和最终审核备注，明确传入该构建的资料路径，先运行只读 `public-testflight.yml` 检查，再提交现有外部组并独立读回 Apple 审核状态。工作流不再默认引用 Build 241 资料。若 API 无写入权限，沿 App Store Connect 网页完成同一提交，保留 API 失败及网页操作证据。审核提交、审核通过与外部可安装分别记录；不据此发布正式 App Store 版本。每个版本的资料和状态放在 `docs/public-beta/buildNNN/` 及对应交付记录。
