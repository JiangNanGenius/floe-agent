# Floe 节日日历 · Holiday calendar

[Theme pack v1](THEMES.md) · [主题包开发标准](THEMES.zh-CN.md)

[中英节名与图块索引 / Names and tile IDs](names.csv) · [逐年日期 / Annual dates](annual.csv) · [全部候选 / Test vectors](vectors.csv) · [冲突 / Collisions](conflicts.csv) · [跳过的闰月日期 / Skipped leap months](leap-skips.csv)

用设备当地时区的**公历年月日**查询。2025–2050 年只查 `dates.csv`，没有记录就不显示。其他年份只查 `fixed.csv`，不猜农历、节气或可移动节日。跨午夜、恢复前台或切换时区后按新日期重新查询。不要将本地午夜先换算到 UTC。图块从 0 开始按行排列，0 是元旦。

Use the device’s local Gregorian day. For 2025–2050, look up only `dates.csv`. An absent day has no ornament. Outside this range use only `fixed.csv`. Recheck after local midnight, resume or a time zone change. Tile 0 is New Year’s Day. IDs are zero-based in row-major order.

| 文件 / File | 格式 / Format | 约定 / Meaning |
| --- | --- | --- |
| dates.csv | YYYYMMDD,index | 690 个日期，每日最多一个图块 / One tile at most per day |
| fixed.csv | MMDD,index | 11 个固定公历日，仅范围外使用 / Fixed dates outside coverage |
| ornaments.png | 25 tiles | 节日挂件 / Holiday ornaments |
| colors.csv | 29 rows | [主题与颜色规则 / Theme rules](THEMES.md) |
| ribbons.png | 480 × 2088 | 29 幅横向场景 / Horizontal scenes |

两表用无 BOM 的 UTF-8、LF、十进制索引，日期递增，无表头、空格或空行。仅上表五件进入运行包。CSV files are sorted, headerless UTF-8 with LF, decimal indices and no spaces or BOM. Only the five runtime assets belong in the package.

## 日期规则 · Rules

- 采用[香港天文台逐日公农历表](https://www.hko.gov.hk/tc/gts/time/conversion1_text.htm)（[年表 PDF](https://www.hko.gov.hk/tc/gts/time/conversion.htm)）。由 2024 年末衔接 2025 年初。清明、冬至取节气栏的公历日期，全球按同一月日显示。闰月不重复农历节日。除夕取正月初一前一日，春节覆盖初一至初三。腊八按腊月初八归入所在公历年，2041 年有 1 月 10 日和 12 月 30 日两次，2042 年没有。另以[香港政府开放数据](https://data.gov.hk/tc-data/dataset/hk-hko-rss-gregorian-lunar-calendar-conversion-table)核对 2025–2028 的农历月日。
- Western Easter follows the [Gregorian ecclesiastical rules](https://aa.usno.navy.mil/faq/easter), checked against [USNO’s annual tables](https://aa.usno.navy.mil/data/christian_observances). Use the second Sunday in May for [Mother’s Day](https://uscode.house.gov/us/usc/t36/s117/), third Sunday in June for [Father’s Day](https://uscode.house.gov/us/usc/t36/s109/) and fourth Thursday in November for [US Thanksgiving](https://uscode.house.gov/us/usc/t5/s6103/).
- [劳动节、儿童节和国庆节](https://xzfg.moj.gov.cn/front/law/detail?LawID=1737)分别只取 5 月 1 日、6 月 1 日和 10 月 1 日。[中国教师节](https://www.moe.gov.cn/jyb_sjzl/sjzl_zcfg/zcfg_jyfl/tnull_1314.html?xxgkhide=1)取 9 月 10 日。其余固定日期见 fixed.csv。彩蛋使用节日本日，不跟随调休。Use festival dates without substitute holidays. Chinese New Year covers days 1–3. The preceding evening has its own tile. Skip repeated lunar dates in leap months. Qingming and the winter solstice use the Observatory’s calendar dates.
- 清明优先，其次为除夕、春节及其他传统节日（含冬至），再其次为其余日期。同级取较小索引。702 个候选经 12 次冲突合并得到 690 行。Qingming comes first, followed by other Chinese traditional observances, then the remaining holidays. Lower IDs win ties. Fixed days still participate in collisions inside the range.

## 五端核验 · Cross-platform checks

| 日期 / Day | 索引 / Expected | 场景 / Reason |
| --- | --- | --- |
| 20260216, 20270205 | 2 | 腊月廿九 / Lunar month ends on day 29 |
| 20260217–19, 20270206–08 | 3 | 春节三天 / First three days |
| 20260405 | 7 | 清明优先于复活节 / Qingming wins over Easter |
| 20280528, 20280627 | 12, none | 五月初五与闰五月初五 / Regular and leap fifth months |
| 20310101, 20311001 | 1, 15 | 腊八与中秋分别优先 / Laba and Mid-Autumn win |
| 20410110, 20411230 | 1, 1 | 两次腊八 / Two Laba dates |
| 20510101, 20510215 | 0, none | 范围外仅查固定日期 / Fixed dates only |

在仓库根目录用 Python 3.9+ 运行。首条命令离线验证三份 CSV、对比度、两幅 PNG 摘要与图块索引。可选的镜像校验要求双方目录均只有五件成品，逐字节比对，支持重复指定目录。Run from the repository root. Offline checks require only Python 3.9+. Repeat `--mirror` for additional packaged copies. Image checks establish byte identity with the approved source. They do not evaluate artwork.

```sh
python3 docs/holidays/verify.py
python3 docs/holidays/verify.py --mirror FloeAndroid/app/src/main/assets/holidays
```

## 复现 · Reproduce

在独立临时目录下载和重建。仅下载步骤需要 curl 和网络。天文台文本与 CSV 由 inputs.sha256 固定，USNO 页面核对年份和日期。生成器逐日读取农历并计算复活节。独立复核程序从非闰月月首推算日期，直接读取 USNO 复活节表。年度表的腊八可留空或用竖线分隔两项。若官方修订未来日期，先核对差异再同步各端。

Rebuild in scratch space. Only the fetch step needs curl and network access. The generator walks daily lunar rows and computes Easter. The independent check derives dates from month starts and reads Easter from USNO. Review any source revision before replacing the assets.

```sh
set -eu
d=docs/holidays
work="$(mktemp -d)"
mkdir -p "$work"
python3 "$d/fetch.py" "$work/sources"
python3 "$d/reference.py" "$work/sources" "$work/annual.csv"
cmp "$work/annual.csv" "$d/annual.csv"
python3 "$d/generate.py" --sources "$work/sources" --out "$work/out"
python3 "$d/verify.py" --source "$work/out"
for f in dates.csv fixed.csv; do cmp "$work/out/$f" "FloeHolidays/$f"; done
for f in conflicts.csv vectors.csv leap-skips.csv; do cmp "$work/out/$f" "$d/$f"; done
```

## 图集 · Artwork

[矢量源 / SVG](art/ornaments.svg) · [图块边界和成品摘要 / Tile map and digest](art/index.json)

图集按 5 × 5 排列，单格 128 × 128 像素。索引 i 的左上角为 `(128 × (i % 5), 128 × floor(i / 5))`。编辑时保留每个 SVG 组的编号、渐变和局部变换。每格独立按 4 倍分辨率渲染至透明画布，预乘透明度后用 Lanczos 缩小，转回 RGBA，再原样拼接。每侧至少保留 6 像素透明边。不同渲染器可能产生不同字节，审核新图后同步更新索引、摘要及各端副本。

The atlas is 640 × 640 RGBA. Keep the SVG definitions and each tile’s inner transform. Rasterize each tile independently at 512 × 512, downsample to 128 × 128 with premultiplied alpha and Lanczos, and assemble in row-major order. Preserve at least six transparent pixels on every side. Review the result before updating the tile metadata, SHA-256 and packaged copies. Distribute the approved PNG bytes unchanged.

## 内置主题 · Built-in themes

`colors.csv` 使用 UTF-8、LF、无表头，每行九列 `slot,key,light,dark,primary,secondary,motion,中文名,English name`。颜色为无 # 的六位大写 RGB。前 25 行与日期索引一致，仅限当日。后四行为日常主题。Floe 默认外观使用键 `floe`，没有图块。按稳定 key 保存选择。上沿横幅从 (0, slot × 72) 裁取 480 × 72，等比显示，不平铺。按[定位说明](art/ANCHORS.md)对齐光点和图案。

The first 25 rows in `colors.csv` match calendar slots. The remaining four rows are daily themes. Persist a stable key, including `floe` for the original appearance with no artwork. Each unprefixed RGB value uses six uppercase hexadecimal digits. Crop one row at y = slot × 72. Preserve the aspect ratio, transparent center and title area.

[SVG source](art/ribbons.svg) · [Row bounds](art/ribbons-bounds.json) · [Renderer](art/render_ribbons.py)

仅重绘插画需要 CairoSVG 和 Pillow。使用 CairoSVG 2.8.2、Pillow 11.3.0 在独立目录重建后得到与批准 PNG 相同的 SHA-256。请为下方命令选择不存在的输出文件。Only artwork regeneration requires these packages. Render to a fresh file and compare the digest before updating the approved artwork.

```sh
python3 -B docs/holidays/art/render_ribbons.py review-ribbons.png
```
