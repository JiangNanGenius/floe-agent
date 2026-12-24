# Floe 主题包 v1

[English](THEMES.md) · [极夜星湾完整示例](examples/starlit/floe-theme.json) · [纯配色](examples/floe-theme.json) · [海港横幅](examples/harbor.floeTheme) · [灯塔微光与四层动效](examples/beacon.floeTheme) · [共用测试向量](theme-vectors.json) · [雪夜星湾](examples/snowfall/floe-theme.json) · [氛围测试向量](ambient-vectors.json)

将纯配色样例另存为 `floe-theme.json`，换成自己的唯一 ID、名称和颜色。也可以保存为 `.floeTheme`。要分享主题，把这个文件放在公开 GitHub 仓库默认分支的根目录即可。主题是单个 UTF-8 JSON 对象，包含图片在内最多 **262144 字节**。不使用 ZIP。所有文本都按纯文本展示，不执行代码，不加载外部资源，不授予模型、文件或系统权限。

## 字段

| 字段 | 规则 |
| --- | --- |
| format、version | 必填，分别为字符串 `floe-theme` 和整数 `1` |
| id | 必填，最多 64 个 ASCII 字符，完整匹配 `[a-z][a-z0-9_-]*(\.[a-z][a-z0-9_-]*)+`，保留前缀 `floe.`、`builtin.` 不可用 |
| name、nameEn、author | name 必填，其余可选。每项去除首尾空格后非空，最多 96 个 UTF-8 字节。禁止控制字符、双向文本控制符、HTML、脚本和 URL |
| light、dark、primary、secondary | 四项必填，格式均为 `#RRGGBB`，大小写均可。light 与白色、dark 与 `#14161A` 的对比度均须达到 4.5:1。primary 和 secondary 仅用于装饰 |
| ribbonPNG、badgePNG、texturePNG | 可选，分别为 480×72 的横幅、128×128 的欢迎角饰和 256×256 的外壳纹理 |
| wash | 0–12 的整数，外壳渐变百分比，默认 6 |
| surface、corners | 分别为 `soft` 或 `outline`、`round` 或 `compact`，默认各取前者。选中项和输入外框可用柔和底色或描边、圆角或小圆角。控件尺寸不变 |
| motion、durationMs | `none`、`sway`、`pulse`、`drift`，默认 none。角饰与场景共用一次播放的总时长，800–2400 毫秒整数，默认 1600 |
| interaction | `none` 或 `glow`，默认 none。glow 仅在发送区输入获焦时添加轻微光晕 |
| layers | 0–8 个图层对象，默认空数组。有图层时 motion 必须显式指定为非 none |
| ambient | 持续效果，默认 `none`。另可选 `snow` 飘雪、`petals` 花瓣、`leaves` 落叶、`fireflies` 流萤、`confetti` 彩纸、`fireworks` 烟花、`meteors` 流星或 `hearts` 爱心 |
| density, speed, wind | 密度 1–3，默认 2。速度百分比 50–150，默认 100。风力 −100–100，默认 15。三项均为整数，可分别省略 |

拒绝重复键、未知字段、类型不符、内置节日索引或越界值。整数用无小数点的 JSON 整数字面量，不能用布尔值。只有 layers 允许嵌套。匿名作者直接省略 author。无图时用纯配色。每张图使用标准单行 Base64，无前缀、换行或 URL。先检查容量、PNG 头和尺寸，要求 RGBA8、非隔行、单帧，拒绝 APNG。完整解码成功后才允许预览。纹理只可低透明度用于外壳，避开正文、用户素材、画布、图纸、预览、警告和权限界面。

## 图层

每层必须恰有以下八项。坐标以 480×72 横幅左上角为原点，按同一比例缩放、裁切。将关键元素放在两侧，为中间标题留白。

```json
{"kind":"spark","x":68,"y":32,"dx":2,"dy":-8,"size":14,"delay":20,"color":"#FFCE61"}
```

kind 取 `spark` 四角星、`glow` 柔光、`snow` 雪点或 `cloud` 薄云。color 为六位十六进制颜色并带 #。其余均为整数，x 取 0–480，y 取 0–72，dx 取 −80–80，dy 取 −36–36，size 取 2–64，delay 取 0–70。delay 是总时长百分比。每层从对应时刻起淡入、缓动至 (x+dx, y+dy) 后淡出，均在总时长结束前归静。入场播放一次，允许点击预览或欢迎图标重播。禁止循环。减少动态时只保留静态底图。

## 氛围特效

四个字段互相独立。只添加 `"ambient":"snow"` 即可持续飘雪，即使 motion 为 none。durationMs 只限定一次性入场，layers 中的 snow 仍是单个雪点。预览按包内参数展示。应用后保留参数，离线重开时读取。效果由客户端绘制，主题不能提供脚本、循环指令或二次下载。

在设置 → 主题 → 氛围特效中，本机可选「随主题」（默认）、「关闭」或任一具体效果。关闭只停氛围特效，优先于节日。其余情况下，自动节日当天使用节日效果，离开当天或关闭节日后恢复本机选择。随主题时使用当前日常主题的 ambient。清明主题及系统减少动态时全部静止。隐藏或关闭即停绘并释放资源。限制粒子数量，建议每秒最多 30 帧，避开文字、图片、输入框和权限提示，不拦截操作。

内置节日按槽 0–24 顺序对应如下。Floe 及 25–28 默认 none。

```text
fireworks,snow,fireworks,fireworks,fireflies,hearts,petals,none,petals,confetti,petals,confetti,confetti,fireflies,meteors,fireflies,fireworks,leaves,fireflies,leaves,snow,snow,snow,fireworks,petals
```

## 导入与应用

- 用户主动选择本地文件，或输入公开 GitHub 地址。仓库地址 `https://github.com/owner/repo` 可带一个尾随斜杠，读取 `https://raw.githubusercontent.com/owner/repo/HEAD/floe-theme.json`。也可输入 `https://github.com/owner/repo/blob/ref/path/name.floeTheme` 或 `https://raw.githubusercontent.com/owner/repo/ref/path/name.json`，两种文件地址均接受两种扩展名。
- 校验原始字符串，再转换地址。仅接受上述精确 HTTPS 主机。owner、repo、ref 和每个路径段均完整匹配 `[A-Za-z0-9._-]+`，禁止空段、单点、双点、转义、反斜线、显式端口、凭据、查询和片段。ref 仅一段。仅向 raw 主机匿名请求，不带 Cookie，不跟随重定向，只收 HTTP 200。限制超时及读取字节数，允许取消。无私库、后台轮询、系统时钟修改或二次下载。
- 先在本机验证，预览来源、名称、配色、纹理与动效。点「应用」才原子保存离线副本，同 ID 要明确「替换并应用」。取消、失败或迟到的结果都保留原选择。移除用户主题不删除原文件，移除当前日常主题后回到 Floe。内置主题不可移除。无需重启。此处描述客户端约定，各平台可用性以对应版本为准。配对后的本地 WebUI 仅允许本页临时文件导入。
- 独立管理目录、持久选择、当地公历解析和渲染。持久键为 `floe`、`ocean`、`pine`、`amber`、`iris` 或 `user:<id>`。坏主题或未知键回到 Floe。只在节日开关开启且日期命中时临时覆盖日常主题，关闭或跨日后立即恢复。节日不能手选。槽号只用于裁图，不作为用户标识。主题目录可增加本地来源，视图按字段绘制。

在仓库根目录运行以下离线检查。向量中 packages 的 text 为原始 JSON 字符串，直接按 UTF-8 传入，不要重序列化。urls 的 raw 为空值时必须拒绝。校验 URL 不会发起请求。

```sh
python3 -B docs/holidays/theme_v1.py --file docs/holidays/examples/beacon.floeTheme
python3 -B docs/holidays/check_vectors.py
```
