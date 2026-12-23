# Floe 本机助理与聊天文件恢复

此 SwiftPM 库使用 GRDB 7.8.0。宿主负责模型、文件访问、设置及通知。工作区的访问权限始终由宿主重新核对。

## 跟进资料

主动助理默认为关闭。用户开启后，在本地项目内选择一份 Markdown 或文本资料。启用时把未勾选事项的摘要作为起点。保存、同步及进入前台时重新核对原件。新增事项进入待处理列表，排版和重复提交不会额外创建卡片。停用后再恢复，从当时的版本重新开始。

- 选择「仅这一次」仅创建一个任务。「本次及以后自动处理」只对同一项目、同一份资料和同一类操作有效。宿主还要检查模型与服务地址。
- 确认前重新读取内容与修订。授权撤销后，旧建议不能提交。项目资料和输出在 IDE 内改名或移动后，按相对路径更新绑定。复制不继承自动跟进。
- 生成前登记请求。运行中断且结果不明时需要用户决定是否继续。拿到完整结果后暂存草稿，再以独立文件写入并回读。目标文件存在其他修改时保留原件。停用会停止未提交的生成任务并清除暂存正文，项目内已有文件不变。
- 每日草稿调用量默认为不限。用量按调用记录，重复的累计帧只取各维度的最大值。未收到用量的调用单独显示。连续异常变化会暂停该来源的生成。
- 今日日历只在宿主获得日历权限且用户单独开启后显示。日程标题和日期仅用于当前界面，不进入资料跟进数据库或模型。

## 助理管理与电脑跟进

在设置中打开「主动助理」，进入「助理管理」，也可以点助理对话右上角的头像。

- 「记忆与偏好」仅供助理使用。偏好、目标、项目背景和待办可单独暂停、改正或忘记。暂停记忆时停止读取和新增，免打扰时段仍然有效。遗忘记忆不会删除聊天或撤销授权。
- 「项目与设备」使用已配对的电脑。先在执行电脑上开放相应项目和文件权限。对助理说“每天检查报价项目新资料，整理一份草稿，不外发”，或从「在电脑上跟进」进入同一范围确认。检查电脑、项目和目录后选立即检查并每 24 小时跟进，或仅这次。相同的持续请求沿用原计划，暂停的计划需恢复。电脑或范围变更需要重新确认。
- 电脑只检查所选目录本层的 UTF-8 文本、Markdown 和 CSV，生成报价草稿或简报，不改原件、不外发。接单后由原电脑运行。断开手机不停止计划。电脑休眠错过多轮时恢复后只补一次。
- 「持续任务」中可查看最近七次检查及草稿。等待确认表示还没有回执。关闭助理会请求停止跟进，原电脑确认之前仍可能运行。重新连接可继续核对。已断开配对时请在原电脑撤销权限。
- 其他整项任务需要另行确认交办内容，从「远程任务」答题、审批和取回结果。普通会话仍使用原有运行位置。

### Assistant management

Enable Proactive assistant in Settings. Open Assistant management there or tap the avatar in the assistant chat. You can correct, pause or forget assistant notes separately from ordinary chats. Pausing recall keeps quiet hours in effect. Forgetting a note leaves permissions, tasks and chat history unchanged.

Grant project and file access on the paired computer. Ask for a recurring quote draft or choose Follow on computer. Check the computer, project and folder, then choose one check or an immediate check followed by checks every 24 hours. An existing schedule for the same scope is reused. Changing the computer or scope requires confirmation.

The computer reads only UTF-8 Markdown, text and CSV files directly in the selected folder. Drafts stay there on the computer without changing source files or sending them externally. The computer runs accepted plans even when the phone disconnects and catches up once after sleep. Review the last seven checks in Ongoing tasks. A pending stop is not final until confirmed. Reconnect to check, or revoke access on the computer if unpaired. Other remote tasks require separate confirmation. Use Remote tasks for questions, approvals and results.

## 聊天成果

聊天文件导入与主动助理开关相互独立。宿主重新验证原始回执、任务和目标项目后，才可以使用 ProjectOutputJournal 查询历史。写入前记录暂存文件的设备和文件编号，写入后核对目标身份和内容摘要。恢复丢失的回执时，另一份内容相同的文件不能冒充原来的导入。已确认导入的文件允许用户继续编辑，重新执行导入不能覆盖该版本。

## 本地测试

在仓库根目录运行以下命令，使用独立的 SwiftPM 缓存目录。

```sh
swift test --package-path FloeAgent/Modules/FloeAssistantKit --scratch-path "$SCRATCH"
```

测试使用合成资料、固定生成器与临时 SQLite 数据库。宿主入口、供应商请求、设备接续和系统权限需要单独验收。
