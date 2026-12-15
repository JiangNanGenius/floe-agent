# Floe iOS 下一版计划 · 余额与额度

2026-12-16 · 接续 [1.8.104（425）](releases/builds/FLOE_1.8.104_BUILD425_DELIVERY.md) · 按[发布依据](RELEASE_VERSION_AUTHORITY.zh-CN.md)选用 1.8.105（426）。

[离线交互稿](prototypes/FloeBalance.html)　[39 条查询方式与来源](FLOE_PROVIDER_BALANCE_METHODS_20261216.csv)

## 426 实现范围

本版通过用量统计中的独立入口打开余额页。已保存的配置可选择匹配模板并启用测试，关闭查询后删除该配置的缓存。首批十种方法使用本地样例与隔离网络响应验证，实际返回值取决于供应商与账户权限。其余查询方法保留为调研记录。

对话支持流式重连、查看待答问题、同工作区转移兼容草稿和复用已完成任务文字创建定时任务。文件撤销只覆盖有完整前后版本、仍匹配且没有冲突的本地文本编辑。作品引用支持 Office 当前画面、3D CAD 选区和视频片段。Word 精确文本选区、常驻参考窗和跨设备端到端验收仍需跟进。

## 原始规划与验收目标

| 事项 | 目标 |
| --- | --- |
| 余额与额度 | 首批接入下表 10 条查询方法，在供应商、用量统计和模型选择器复用同一份结果。 |
| 对话与多任务 | 验证并修正快照与流式增量交叠，集中处理待答问题，优化工具折叠和阅读位置。保留 Linux 启动阶段与异常提示，支持安全转移草稿及附件。 |
| 工程与作品助手 | 逐文件查看差异与安全撤销，支持引用选区和返回原对象，优先 Word、CAD、媒体时间线。iPad 可保留只读参考资料。 |
| 重复任务和执行环境 | 从已有任务复用步骤，核对聊天、终端、编辑器的工作目录和跨设备文件获取。模型缓存读写按供应商分别核算。 |

## 用户要看到什么

[用量统计](../FloeAgent/FloeApp/Settings/UsageStatisticsView.swift)已有本地任务、Token、缓存和速度统计。新增“余额与额度”只显示供应商返回的账户、密钥或套餐数据。每项都要能看出属于哪个配置、什么时候查到、还能用多少。不能根据本机调用量、模型定价或联网错误推测钱包。

| 入口 | 交互 |
| --- | --- |
| 设置 → 用量统计 → 余额与额度 | 顶部切换“本机用量”和“余额与额度”。按账户余额、密钥额度、套餐分区。提供全部刷新和隐藏金额。iPad 宽屏左列选账户、右侧看详情，窄屏点入详情，返回时保留位置。 |
| 设置 → [模型与供应商](../FloeAgent/FloeApp/Providers/ProviderListView.swift) | 配置名下显示一条摘要，点开看余额明细、来源、更新时间和查询设置。相同品牌的工作和个人配置分别显示。 |
| [供应商编辑](../FloeAgent/FloeApp/Providers/ProviderEditorView.swift) | 提供关闭、自动匹配、指定模板。显示请求目标、查询范围及凭据来源，允许单独“测试查询”。已有配置默认不发新请求，用户第一次选择查询后再按该配置刷新。 |
| [模型选择器](../FloeAgent/FloeApp/Providers/ModelPickerView.swift)及[聊天模型菜单](../FloeAgent/FloeApp/Chat/ThreadComposerModelMenu.swift) | 在供应商标题旁显示一行缓存摘要，同一账户下的模型不重复展示。仅关联到特定模型组的套餐才随选择更新。不等待网络、不自动换模型、不阻止调用。 |

详情中账户余额显示原币种及分项。密钥限额显示当前周期、剩余和上限。套餐按实际返回的窗口分别显示剩余比例和本地重置时间。多窗口优先展示当前模型受限最明显的一项，展开看到其余窗口。仅有金额且没有上限时不画百分比条。不同币种、账号、站点点数和套餐不合计。统一隐藏开关同时遮住摘要、数额、进度条及辅助功能读值。

**示例**　DeepSeek 个人账户余额 ¥128.40，其中充值 ¥108.40、赠送 ¥20.00。OpenRouter 项目 A 密钥本月剩 $3.70，账户积分未配置。Kimi Code 五小时剩 12%，本周剩 68%。这些数字均为样稿数据。

## 首批查询范围

| 查询方法 | 读取口径 | 最需要验证的情况 |
| --- | --- | --- |
| DeepSeek、Moonshot、阶跃星辰、小米 MiMo 按量 | 各自钱包可用额 | 多币种、赠金和冻结款。不可将可用余额再加一次明细。 |
| OpenRouter 普通 Key、New API Key | 当前密钥限额 | 无限额、周期重置、账户与密钥权限不同。站点换算比例不明时只显示原始点数。 |
| Sub2API | 按返回模式选择钱包、密钥或订阅 | 保留部署子路径，避免重复 /v1。订阅的 −1 仅表示该窗口不限量。 |
| Kimi Code、智谱个人 Coding Plan、MiniMax Token Plan | 多窗口剩余、重置和模型组 | 已用与剩余方向相反。校验业务状态、秒与毫秒、缺失窗口及零额度。 |

以上 10 条是计划目标，尚未通过真实账号验证。清单另收录 12 条候选、6 条需独立授权、4 条需登录适配、4 条待核、1 条停用、2 条桌面参考。每行包括适用口径、请求、鉴权、提取字段、换算、来源提交及行号。行数不代表供应商数量。清单用于工程调研，不直接加载为 App 的网络配置。

- [DeepSeek 官方接口](https://api-docs.deepseek.com/api/get-user-balance/)按钱包返回币种与额度。即使余额不足，也不能据此判断密钥无效。
- [OpenRouter 账户积分](https://openrouter.ai/docs/api/api-reference/credits/get-credits)要求管理密钥。[当前密钥限额](https://openrouter.ai/docs/api/api-reference/api-keys/get-current-key)单独读取。首批只查当前密钥，账户积分可跳控制台，不要求用户提供高权限凭据。
- [硅基流动国内站停服公告](https://docs.siliconflow.cn/docs/release-notes/overview?release=api-service-adjustment-userinfo-endpoint-deprecation)已明确停止旧查询接口。国内站关闭旧模板，仅提供官网入口。国际站独立核对。
- MiniMax 的 Token Plan 和 Coding Plan、智谱的按量和订阅、New API 的账户和密钥为不同模板。智谱钱包两处参考实现使用不同鉴权方式，未核对前不轮流试密钥。公开资料只有说明、没有可核实请求结构的项目保留待核状态。

## 请求、缓存与隐私

1. 在现有 FloeProviders 内按服务类型、精确主机、端口、地区和产品路径匹配适配器。只信任审核过的固定路径或用户明确选择的同源模板。自建站不按模型名称猜测上游，不扫描候选接口。禁止跨域重定向携带凭据。新增外部目标必须单独配置凭据和授权。
2. 沿用[供应商编辑流程](../FloeAgent/FloeApp/Providers/ProviderEditorViewModel.swift)和 Keychain。独立查询令牌不能回退到模型 Key。只存凭据引用，查询模板不可执行脚本、注入任意请求头或访问其他密钥。发起查询只需账户标识和指定认证，不传对话、工程内容或模型提示词。原始响应、余额和凭据不进日志、助手上下文、共享配置或分析事件。
3. 由应用级服务持有查询和可取消任务。按供应商配置 ID、查询来源、凭据版本、账户或团队、模板区分缓存。单次结果可包含多币种、多个额度池及时间窗，保留来源、单位、已用或剩余方向、更新时间和过期状态。金额使用十进制。更换账号、密钥、地址或删除配置立即清理旧值并拒收旧请求结果。
4. 建议默认前台可见且启用时每 10 分钟至多自动刷新一次，同账户合并并发。手动刷新间隔 30 秒，遵守服务端 Retry-After。批量最多 3 路并发，跳过未授权、停用和冷却中的项，逐项更新结果。退到后台停止轮询。视图打开先读本地缓存，不能拖慢发消息。
5. 有明确上限且剩余低于 20% 时显示文字提醒。钱包金额阈值可按币种单设，默认关闭。旧缓存不触发新告警。没有可用数据时显示原因，绝不自动购买、禁用供应商或改动路由。

| 状态 | 界面表现 |
| --- | --- |
| 明确为零、欠费、无限额 | 分别显示原值和对应状态。只有明确定义的特殊值才解释为无限额。 |
| 首次失败、字段缺失、接口变化 | “暂时查不到”或“接口暂不可用”，可重试或打开已核验的控制台。没有金额时不显示 0。 |
| 断网、超时、429 | 保留同一账户最后成功值并标注时间和过期状态。限流显示下次可查时间。 |
| 401、403 | 指明查询凭据失效或缺少查询权限。隐藏历史敏感值，模型调用按原配置继续。 |
| 批量部分成功 | 显示成功、失败及跳过数量。只重试可重试项，其他行保留结果。 |

## 验收与参考

- [ ] 每条首批方法至少覆盖一份脱敏成功回包、一份业务失败或缺字段回包。验证多币种、负数、小额精度、无上限、到期重置、窗口方向。不可将字段缺失解释为 0 或 100%。
- [ ] 通过隔离服务验证请求路径、鉴权选取、跨域跳转阻断、缓存失效、超时、429 及多账户乱序回包。普通模型调用和测试连接不依赖查余额成功。
- [ ] 在仓库固定的 iPad 模拟器验收设置、列表、详情及模型选择器。核对窄宽度、大字号、深色、VoiceOver、隐藏金额和中英文文案。第三方真实账户结果按实际覆盖单列。
- [ ] 发布说明仅列出已接入并验证的范围，明确需额外授权、仅可官网查看及未验证的站点。

设计参考 [OpenMinis iOS 查询适配](https://github.com/OpenMinis/OpenMinis/blob/91901db77349579890c2449d607a19e93caf5274/src/ios/Providers/Quota/QuotaAdapters.swift)、[刷新策略](https://github.com/OpenMinis/OpenMinis/blob/91901db77349579890c2449d607a19e93caf5274/src/ios/Providers/Quota/QuotaStore.swift)、[Android 附加供应商](https://github.com/OpenMinis/OpenMinis/blob/91901db77349579890c2449d607a19e93caf5274/src/android/app/src/main/java/com/openminis/app/quota/QuotaVendorAdapters.kt)，以及 CC Switch 的[钱包](https://github.com/farion1231/cc-switch/blob/b19e77be57ea66fde41bfd6b03aac584118f56b1/src-tauri/src/services/balance.rs)、[套餐](https://github.com/farion1231/cc-switch/blob/b19e77be57ea66fde41bfd6b03aac584118f56b1/src-tauri/src/services/coding_plan.rs)、[订阅](https://github.com/farion1231/cc-switch/blob/b19e77be57ea66fde41bfd6b03aac584118f56b1/src-tauri/src/services/subscription.rs)和[自定义模板](https://github.com/farion1231/cc-switch/blob/b19e77be57ea66fde41bfd6b03aac584118f56b1/src/components/UsageScriptModal.tsx)。仅记录接口契约与设计取舍，未引入上游代码。
