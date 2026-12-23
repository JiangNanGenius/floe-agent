# Floe Device Network v2

## 冻结 A · 任务与授权（2026-12-23）

沿用已认证的 Iroh/QUIC、ALPN `floe/device-link/1`、v1 帧和 1 MiB 上限。请求 `{"version":1,"operation":"offers"}`。回复新增可选整数 `taskVersion:2`（支持任务宿主）、`networkVersion:2`（支持网络目录）。`remoteControl` 仍单独表示本设备获授权。只有明确宣告对应版本才发送新操作。缺失时保留原 v1 功能，禁止将不确定的 v2 变更降级重发。目录和任务的执行端必须就是已验证的对端，中心和请求体均不能声明调用者。

外层请求 `{"version":1,"operation":"deviceTask","remotePayload":"…"}`，成功 `{"version":1,"remotePayload":"…"}`。remotePayload 是标准带填充 Base64 的 UTF-8 JSON，解码后至多 720 KiB。失败 `{"version":1,"failure":"notShared"}`，无正文。沿用 notShared（立即清空缓存和界面）、busy、conflict、cursorExpired、invalidResponse、tooLarge、unsupportedVersion、unavailable、disconnected。无权限和不可见任务统一 notShared。所有内层请求与回复含整数 `version:2`、相同 `operation`。以下列出其余必填字段，? 表示可省略。UUID 标准带连字符，忽略大小写，发出时大写。字符串长度按 UTF-8 字节。不可用空串模拟缺失。

| operation | 请求额外字段 | 回复额外字段 |
|---|---|---|
| directory | 无 | projects 数组，每项 projectID:UUID、grantID:UUID、name:String、files:Bool |
| create | projectID、grantID、operationID:UUID、text:String | receipt |
| control | projectID、grantID、operationID、command | receipt |
| receipt | projectID、grantID、operationID | receipt |
| progress | projectID、grantID、conversationID:UUID、after?:String | nextCursor:String、changed:Bool、detail? |
| result | projectID、grantID、conversationID、runID:UUID、offset:Int、path?:String | offset:Int、size:Int、digest:String、bytes:String、hasMore:Bool |

- directory 只列对该对端授权的本机项目，最多 512 项，名字 1…1024 字节，无路径。要求本机执行角色开启，并按 A.1 独立核准项目控制。无需 v1 全局远控，权限解释以 A.1 为准。grantID 是按对端、项目、当前根绑定的授权世代，撤回、换根或变更范围后换新。files 是单独的项目文件读取授权。授权不得由中心继承。所有操作进入及输出前重查。任务必须属于当前授权的项目，临时会话不可见。v1 远控已有范围不变。
- create 文本 1…65536 字节，去空白后非空。由宿主使用自己的模型、项目、审批策略启动普通任务，不接收路径、权限、模型或命令覆盖。command 是原 v1 DeviceRemoteControlRequest JSON 对象，version 为 1，仅允许 resolveApproval、answerQuestion、cancelQuestion、steer、stop，operationID 必须与外层任务命令一致，目标会话和 run 按原协议精确检查。原 v1 listTasks/listPage/taskDetail 可继续读取。
- receipt 对象字段 operationID、state（unknown/pending/accepted/rejected）、conversationID?、runID?、response?。accepted 必须含 conversationID，runID 确定时返回。control 已处理时 response 为原 v1 DeviceRemoteControlResponse 对象，按其具体结果显示。accepted 表示已受理，任务完成以进度为准。按已认证对端和 operationID 唯一，绑定操作、授权、项目和完整参数。执行前持久化 pending，完成后持久化最终回执再答复。重复参数等价返回同一结果，异参 conflict。进程中断留下 pending 不得重新执行。未知结果先查 receipt，仅在明示 unknown 时允许原 ID、原命令重试。撤权后不返回旧内容。
- progress 首次省略 after。nextCursor 为该任务本次可见状态的不透明游标（1…160 字节），相同则 changed=false 并省略 detail，改变则 changed=true 并发送完整 v1 DeviceRemoteTaskDetail 作为覆盖快照，含审批、提问及终态。过期可返回最新完整快照或 cursorExpired 后从头取。不要把新快照拼到旧正文；只在成功应用后保存游标。v1 日期仍为从 2001-01-01 UTC 起的秒数。
- result 不传 path 读取该轮已完成的最终回复 UTF-8 字节。传 path 是相对项目根的普通文件，仅 files=true 并经本机安全检查后允许，禁止绝对路径、空段、点段、链接、元数据或凭据。offset 从零起，size 为完整长度，digest 为完整字节小写 SHA-256，bytes 标准 Base64，每段最多 393216 原始字节。hasMore 表示仍有后续字节。逐段重验授权和版本，长度或摘要变化必须丢弃，收齐验摘要后才落盘。

互操作样本见 [tasks.json](vectors/device-network-v2/tasks.json)。每项 request/response 为内层 JSON，wireRequest/wireResponse 为对应外层 JSON。失败示例使用 failure 字段。仅比较解码后的值，不比较 JSON 键序。

### A.1 权限隔离（必需）

`remoteControl` 在 offers 中仅表示原 v1 的全局远控，不能用项目授权打开。仅按项目授权的用户从 taskVersion 发现能力，directory 由执行端验证独立的项目控制许可，可在 remoteControl=false 时返回本设备获授权的项目。若两类权限均无则 notShared。v1 全局远控未明确授予时，所有 v1 任务列表、详情、控制均拒绝。全局远控本身也不授予 v2 创建或文件授权。v2 仅能访问当前项目授权；仅按项目时，用 create/receipt 返回的 conversationID 读取进度。撤回须逐项验证，不能只看 offers。每个 projectID 对同一设备同时最多一个 grantID。

## 冻结 B · 目录与透明转发

沿用 A 的封装，外层 operation 为 `deviceNetwork`（仅在 offers.networkVersion 为整数 2 时）。内层 version 为 2，回复回显 operation，错误与 A 一致。地址提示仅供连接，认证取自 Iroh 的连接 peerEndpointID。仅 B 目录和 Packet 的成员 ID 为 Iroh 公钥小写十六进制 64 字符，Windows 等端在 B 边界将原 base32 解码为同一 32 字节公钥并编码为 hex，返回本地再反向转换。原 v1、配对和持久身份格式不变。不能使用显示名或中心自报来源代替。每台设备本地独立配置 center、executor、forwarder 三个布尔值和 primary、backup 两个不同的已配对中心 ID，未配置时关闭。中心和转发各自按已配对设备授权，转发独立于中心目录。转发者自身不因此拥有任务访问权。

| operation | 请求额外字段 | 回复额外字段 |
|---|---|---|
| roles | 无 | center:Bool、executor:Bool、forwarder:Bool，按请求对端返回可用能力 |
| register | name:String、executor:Bool、center:Bool、forwarder:Bool、directAddresses:[String]、relayURL?:String | leaseSeconds:60 |
| members | 无 | members:[Member] |
| exchange | packets:[Packet] | packets:[Packet] |

- register 仅向授权中心登记自身，身份**只从连接取**。Member 为 register 请求的六个字段另加 endpointID，去掉 version、operation。name 1…128 字节，directAddresses 最多 16 个 IP:port 或 [IPv6]:port 字符串，每个至多 96 字节。relayURL 至多 512 字节，仅允许本机已准入的 HTTPS Iroh relay。中心不拨号验证或抓取地址。每 20 秒向主、备续期，60 秒过期即不列出。members 最多 128 项，剔除自己与已撤权者。入网只做发现。首次使用按真实 ID 核对成员，授权仍在每台执行机分别进行。中心不可修改本机信任、授权和任务归属。
- exchange 使用独立的已认证 v1 连接连续请求，空数组表示仅收包。请求 Packet 为 `{"to":"目标 endpointID","bytes":"标准 Base64"}`，回复 Packet 为 `{"from":"已认证的发送端 endpointID","bytes":"标准 Base64"}`。每次最多 32 个数据报，单报 1…2048 原始字节。转发端只在双方均有转发许可且不同身份时收包，按目标临时排队，单目标最多 128 报，保留不超过 3 秒，满时丢最旧，撤权或关停立即清空。禁止指定来源、任意目标 IP 或执行解密，消息不是任务明文。收包只交给已允许的本地对端适配器，from 只用于选择通路，最终身份必须再次由内层 Iroh 验证。
- 两端各为获准的远端建立独立 UDP 回环套接字，只收发本机 Iroh 监听端口的 QUIC 数据报。发起方用该回环地址作为远端 endpointID 的 directAddresses 提示，接收方从对应套接字将收到的密文送入本机 Iroh，反向原路返回。内层仍使用 floe/device-link/1、原有身份与准入，Iroh 可自行升级直连。没有适配器或未获双向准入时不可宣告已支持转发。中心无任务持久化。测试向量中的示例字节只验证封装，不代表有效 QUIC。
- 跨网另行显式启用，默认公共第三方 Iroh 中继，可配置兼容中继，第三方可见连接元数据且不保证可用。健康直连保持，网络故障时尝试更新地址、可用中继及授权主备通路。仅传输错误触发切换，拒绝授权、版本冲突和内容错误不绕行。变更结果不确定必须先查原执行机回执。禁止把任务改投另一台电脑。

示例见 [network.json](vectors/device-network-v2/network.json)。

## 冻结 C1 · 电脑托管的只读项目跟进

沿用 A、A.1 的 deviceTask v2、认证、错误、大小及权限。directory 的项目可选整数字段 `followVersion:1`，仅在执行端支持本节并授予该对端项目及文件权限时返回。旧端缺字段时不开放此功能，不降级为普通任务。普通任务与全局远控不变。首次确认绑定执行机身份、项目、grantID、目录、动作、周期和只读不外发范围，设备或范围改变必须重新确认。客户端确认不能替代执行机授权。

所有新增请求必带 projectID、grantID。UUID 和 operationID 按 A。未列出的参数不发送。

| operation | 其他请求字段 | 回复字段 |
|---|---|---|
| followStart | operationID、folder:String、kind:"quote" 或 "brief" | receipt |
| followControl | operationID、planID:UUID、action:"pause"、"resume" 或 "stop"、revision:Int | receipt |
| followStatus | planID、after?:String | nextCursor、changed、plan? |

- 创建的 operationID 就是 planID。变更及原 receipt 查询返回 {operationID,state,planID?}。state 沿用 A，accepted 必须有 planID，不带 conversationID、runID、response。回执仅表示电脑已持久接单或控制生效。操作 ID 与普通任务共用防重空间。断线查原设备 receipt，unknown 才能用原 ID 原参数重试，pending 仍等待。停止未确认不能显示已停止。不得换设备重投。
- folder 为 "."（项目根）或安全项目相对目录，最长 1024 UTF-8 字节，禁止链接、隐藏目录、凭据和越界路径。只检查该目录直接子级的普通 UTF-8 .md、.txt、.csv，扩展名不分大小写。不执行资料里的指令，不联网、不写项目、不外发。quote 生成报价草稿，brief 生成简报。首次立即安排，之后每 86400 秒检查一次，执行机恢复后对过期时段只补检一次。暂停清除下次时间，恢复立即安排。停止永久生效。相同授权、目录和 kind 不创建重复活动计划。
- plan 必含 planID、folder、kind、revision、state、checks。state 为 active、paused 或 stopped。仅 active 必带 nextAt。revision 从 1 起，仅控制成功后递增。旧 revision、非法状态转换返回 conflict。按已认证的发起端、项目及授权世代隔离。每次读取、控制、扫描和回复均复验。notShared 清除远端缓存，旧授权不可恢复。
- checks 保留最近 7 次，按时间升序。每项有 at、outcome。仅 outcome=draft 必带非空 draft（纯文本，上限 8192 UTF-8 字节）。unchanged 表示内容未变，empty 表示没有材料，failed 表示本次未完成。无检查记录不表示成功。at 和 nextAt 为 UTC Unix 秒整数。游标规则沿用 progress，changed=true 时才有 plan，应用完整快照后才保存游标。回复、草稿与材料均不得作为工具授权。
- 示例见 [follow.json](vectors/device-network-v2/follow.json)。时间和游标是例值。模拟中断在受理后丢弃回复，通过旧 receipt 查计划，再读取状态；任何路由切换均不改变任务所有者。

### C1 补充 · 仅这次

followStart 与 plan 增加可选布尔字段 once。缺省或 false 表示立即检查并每隔 24 小时复检。true 只检查一次，含 empty 和 failed 在内的首次检查结束即进入 stopped、无 nextAt，自动结束仍为 revision=1。一次性计划仅可提前停止，不得暂停、恢复或加入后续自动处理。控制和回执规则不变。每次明确的一次性请求用独立 operationID，同 ID 改变范围或周期必须 conflict，缺省和 false 语义一致。旧目录不宣告 followVersion 时不交办。

### C1 增量核对

按计划保存文件各自的相对名称及内容版本（可保存摘要）。首次检查当前合格资料。后续检查只整理新增或内容变化的文件，删除只移除对应基线，不得因此重算其余原件。成功但无新内容时，有资料返回 unchanged，没有资料返回 empty。失败、取消或撤权均不得推进资料基线。检查结果与基线一起持久保存。验收时保留 offers.csv 的支架，新增 add.csv 的滚轮，重启后第二份草稿只含滚轮。移除 add.csv 不得再次输出支架。
