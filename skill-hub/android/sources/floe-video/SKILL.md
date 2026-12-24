---
name: floe-video
display_name: Video Studio
description: Inspect and convert media in the task Linux environment and check availability before generating video.
---

For existing files, use `exec.shell` in the resolved task Linux environment. Check for ffprobe and ffmpeg before inspecting streams, codecs, duration and dimensions. Preserve the original and write a distinct workspace output. Reopen the result and report only confirmed properties. Do not promise lossless remuxing when the target container cannot carry the streams.

For a separate authorized generation request check `video.models`, read the available model options and use `video.generate` only when configured and approved. Track the returned ID with `video.status`; use `video.cancel` only for an owned job. A completed request alone cannot demonstrate playback quality or audio synchronization.
