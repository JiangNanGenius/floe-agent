# Floe WebUI

Windows、macOS 和 Linux 共用的本机浏览器工作台。直接将 `public/` 随桌面程序打包，无构建步骤、外部依赖或第三方请求。有图形界面的桌面设置中，WebUI 开关默认关闭。无屏幕的 Linux 服务默认开启 WebUI，仍仅监听本机回环。显式配置由宿主保存。启用后由桌面打开本机入口；网页没有启用监听、批准任务、改变授权或管理电脑的接口。

普通浏览器只接受顶层 HTTP 回环来源，拒绝 file、自定义协议、其他主机和内嵌页面。

侧栏底部的「设置」打开「通用」。外观和语言只在当前页面生效，刷新后跟随系统。关闭设置保留草稿和任务。断开会话会清除页面数据、丢弃本页凭据并停止轮询，不停止电脑上的任务。当前契约不含注销接口，服务端会话由宿主过期或撤销。

## 宿主契约

仅绑定 `127.0.0.1` 随机端口。校验 Host（含实际端口），Origin 若存在须完全同源。不要返回 CORS 许可。仅允许下列静态 GET、接口及方法，拒绝路径穿越、重复解码和未知路由。给响应加 `Cache-Control: no-store`、`Referrer-Policy: no-referrer`、`X-Content-Type-Options: nosniff`，推荐附加 `Content-Security-Policy: default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self'; connect-src 'self'; base-uri 'none'; object-src 'none'; frame-ancestors 'none'; form-action 'none'`。

| 路径 | 响应 |
| --- | --- |
| `/`、`/index.html` | `public/index.html`，text/html，UTF-8 |
| `/app.css` | text/css，UTF-8 |
| `/app.js` | text/javascript，UTF-8 |
| `/brand.png` | image/png，仓库 FloeWindows/App/FloeBrand.png 同字节副本 |

首次从桌面打开 `http://127.0.0.1:<port>/#<一次性票据>`。仅片段，建议高熵 base64url。也可从桌面复制票据手动输入。网页立即从历史记录替换掉片段，仅在内存中保存会话。禁止记录票据、授权头或请求正文。重载需重新配对。关闭开关立即撤销全部票据和会话、停止监听，保留原机上的运行任务。重新开启不得复用凭据。

所有 POST 仅接受 application/json，限制正文、字段长度和响应大小。成功 2xx JSON，失败 4xx/5xx 及 `{"error":"简短安全说明"}`。会话过期或撤销返回 401，授权拒绝返回 403。除 pair 外，所有请求都必须校验 `Authorization: Bearer <token>`、原机及当前权限。宿主按操作 ID 防重，不能因断开浏览器而重复启动任务。

| 方法和路径 | 请求 JSON | 返回 JSON |
| --- | --- | --- |
| POST /api/pair | `{"ticket":"…"}` | `{"token":"…"}`，原子消费一次，短期可撤销 |
| GET /api/state | — | `{"device":"显示名","platform":"windows 或 macos 或 linux","projects":[{"id":"不透明ID","name":"…"}],"tasks":[]}`，可另有字符串 notice |
| POST /api/tasks | `{"projectID":"…","operationID":"UUID","text":"…"}` | Task |
| GET /api/tasks/&lt;id&gt; | — | Task |
| POST /api/tasks/&lt;id&gt;/stop | `{"operationID":"UUID"}` | Task |

Task 包含字符串 id（单个安全路径段）、projectID、title、status、prompt、answer，以及布尔 canStop。列表可略 prompt 和 answer，可加字符串 notice。status 取 queued、running、waiting、completed、failed、interrupted 或 cancelled。不支持停止时返回 canStop=false。网页只轮询 GET，不自动重发变更。等待审批或答复时引导用户回到桌面。

只列出已授权项目及本次 Web 任务。宿主对每次读取、创建和停止重新核验范围；项目和文件权限、任务审批、对外发送及敏感动作继续沿用桌面规则。不得以开启网页为由扩大访问范围、允许任意路径或原始命令。浏览器断连时清空界面和会话。各端须另验真实开关、监听、配对、防重、撤权、关闭后原任务继续和重新开启后旧凭据失效。
