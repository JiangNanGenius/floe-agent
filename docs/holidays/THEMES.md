# Floe theme format v1

[简体中文](THEMES.zh-CN.md) · [Starlit Cove · full example](examples/starlit/floe-theme.json) · [Color-only starter](examples/floe-theme.json) · [Harbor ribbon](examples/harbor.floeTheme) · [Beacon with four animation layers](examples/beacon.floeTheme) · [Test vectors](theme-vectors.json) · [Snowfall Cove](examples/snowfall/floe-theme.json) · [Ambient test vectors](ambient-vectors.json)

Download the starter, choose your own unique ID, edit the name and colors, then save it as `floe-theme.json` or a `.floeTheme` file. To share it by repository address, place `floe-theme.json` at the root of the default branch of a public GitHub repository.

A pack is one UTF-8 JSON object of at most **262,144 bytes**, including embedded images. ZIP archives, duplicate or unknown keys, incorrect types, holiday indices, executable code and external references are invalid. Only layers may contain nested data. Themes have no permission to access content, models, files or system services.

## Fields

| Field | Contract |
| --- | --- |
| format, version | Required. The string `floe-theme` and the integer `1` |
| id | Required. Match `[a-z][a-z0-9_-]*(\.[a-z][a-z0-9_-]*)+` in full, up to 64 ASCII characters. Prefixes `floe.` and `builtin.` are reserved |
| name, nameEn, author | Only name is required. Trim surrounding spaces. Each value must be nonempty plain text, up to 96 UTF-8 bytes. Reject control characters, bidirectional controls, markup, scripts and URLs |
| light, dark, primary, secondary | All required. Use `#RRGGBB` in either case. Minimum contrast is 4.5:1 for light against white and dark against `#14161A`. Use primary and secondary for decoration only |
| ribbonPNG, badgePNG, texturePNG | Optional 480×72 header, 128×128 welcome badge and 256×256 shell texture, respectively |
| wash | Shell gradient strength in percent, integer 0–12, default 6 |
| surface, corners | Use `soft` or `outline` and `round` or `compact`. Defaults are soft and round. Affects selection and composer borders and fills without resizing controls |
| motion, durationMs | `none` (default), `sway`, `pulse` or `drift` for the scene and badge. Total duration in milliseconds is an integer from 800 to 2400, default 1600 |
| ambient | Continuous effect. One of `none` (default), `snow`, `petals`, `leaves`, `fireflies`, `confetti`, `fireworks`, `meteors` or `hearts` |
| density, speed, wind | Independently optional integers. Density 1–3 (default 2), speed 50–150 percent (default 100), wind −100–100 (default 15) |
| interaction | `none` (default) or `glow`. Add a subtle glow only while the composer has input focus |
| layers | Optional array of 0–8 layer objects, empty by default. A nonempty array requires motion other than none |

Use JSON integers without decimal points or boolean substitutions. Omit optional fields when absent. Each image must be standard single-line Base64 without a prefix. Check size and header before decoding. Require a fully decodable, non-interlaced, single-frame RGBA8 PNG of exactly the specified size. Reject APNG. Colors alone are sufficient when no image is supplied. Use low-opacity texture only on the outer interface. Keep text, user content, artwork, drawings, previews, warnings and permission prompts unchanged.

## Animation layers

Each layer requires exactly eight fields. Coordinates start at the top left of a 480×72 canvas. Scale proportionally and clip to the frame. Keep the center clear for the title.

```json
{"kind":"spark","x":68,"y":32,"dx":2,"dy":-8,"size":14,"delay":20,"color":"#FFCE61"}
```

Use `spark` for a four-point star, `glow` for a soft light, `snow` for a snowflake or `cloud` for a wisp of cloud. Use `#RRGGBB` for color. Integer ranges are 0–480 for x, 0–72 for y, −80–80 for dx, −36–36 for dy, 2–64 for size and 0–70 for delay. Delay is a percentage of total duration. Fade in after the delay, ease toward (x+dx, y+dy), then fade out within the original deadline. Play once on entry. A tap on the preview or welcome icon may replay the scene. Never loop. Reduced motion keeps the static artwork and stops all animation.

## Ambient effects

All four fields are independent. Adding just `"ambient":"snow"` gives continuous snowfall even with motion set to none. The duration limit applies to the one-shot entrance only. A snow layer remains a single flake. Preview the pack’s own settings and retain them for offline use after applying. Only the client draws particles. Scripts, loop instructions and secondary downloads are forbidden.

In Settings → Themes → Ambient effects, store Follow theme (default), Off or a specific effect locally. Off stops only the ambient effect and overrides holidays. Otherwise an active holiday temporarily takes precedence. Restore the saved choice after the holiday or when automatic holidays are disabled. Follow theme uses the daily pack’s ambient value. Keep Qingming and reduced motion entirely static. Stop drawing and release resources while hidden or disabled. Cap particles, aim for at most 30 fps, avoid text, images, inputs and permission prompts, and never intercept interaction.

Built-in holiday slots 0–24 use this order. Floe and slots 25–28 default to none.

```text
fireworks,snow,fireworks,fireworks,fireflies,hearts,petals,none,petals,confetti,petals,confetti,confetti,fireflies,meteors,fireflies,fireworks,leaves,fireflies,leaves,snow,snow,snow,fireworks,petals
```

## Import and application

1. Accept a user-selected file or an explicitly entered public GitHub address. Map `https://github.com/owner/repo` with an optional trailing slash to `https://raw.githubusercontent.com/owner/repo/HEAD/floe-theme.json`. Also accept `https://github.com/owner/repo/blob/ref/path/name.floeTheme` or `https://raw.githubusercontent.com/owner/repo/ref/path/name.json`. Both file forms accept either extension.
2. Check the original text before URL normalization. Require the exact HTTPS hosts shown. Each owner, repository, ref and path segment must match `[A-Za-z0-9._-]+` in full. Reject empty segments, single or double dots, escapes, backslashes, explicit ports, credentials, queries and fragments. Use a single segment for ref. Fetch only from the raw host, anonymously, without cookies or redirects. Require HTTP 200, a timeout, cancellation and a streaming size limit. No private repositories, polling, clock changes or secondary downloads.
3. Validate locally and preview the source, name, colors, artwork and motion. Save an offline copy atomically only after **Apply**. For an existing ID require **Replace and apply**. Cancellation, failure or stale completion leaves the current theme intact. Removing the active custom theme restores Floe without deleting the original. Built-ins cannot be removed. Changes take effect without a restart. These are client requirements, with availability depending on the release. Paired local WebUI imports are temporary and file-only.
4. Separate the catalog, saved daily choice, local calendar resolution and rendering. Persist `floe`, `ocean`, `pine`, `amber`, `iris` or `user:<id>`. Fall back to Floe for unknown or corrupt choices. Holiday themes apply only on the corresponding local day when enabled. They cannot be selected manually. Restore the daily choice when disabled or the day ends. Slots locate artwork only. Render catalog entries by their fields so new local sources can be added.

Run these checks offline from the repository root. Pass the original UTF-8 text from each packages entry without reserializing it. A null raw URL means rejection. The URL checker performs no network access.

```sh
python3 -B docs/holidays/theme_v1.py --file docs/holidays/examples/beacon.floeTheme
python3 -B docs/holidays/check_vectors.py
```
