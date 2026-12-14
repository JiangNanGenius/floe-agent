<!-- docs-updated: 2026-12-14 -->
# Video editing · Synchronize a twelve-second timeline

[简体中文](MEDIA_WORKSHOP.zh-CN.md) · [Download the workshop files](https://www.floe-agent.com/docs/workshop.zip) · [All workshops](WORKSHOP.md)

Unzip the workshop files. `cuts.mp4` is silent with three four-second colours. `tones.m4a` changes pitch every four seconds. `cues.srt` contains three captions. Each track gives you a separate timing reference. Start at low volume for the continuous tones.

## 1. Build a timeline you can check by frame

Create a project in Space → Overview → Video. Import `cuts.mp4` once from the top toolbar. Keep normal speed and hard cuts. Select the main clip and open Clip and timing on the right or in the inspector on narrow screens.

| Section | Picture and sound | Time in seconds | Zero-based frames | Caption |
| --- | --- | --- | --- | --- |
| A | Teal, 440 Hz | 0 to 4 | 0–119 | 0.5 to 3.5 |
| B | Orange, 660 Hz | 4 to 8 | 120–239 | 4.5 to 7.5 |
| C | Purple, 880 Hz | 8 to 12 | 240–359 | 8.5 to 11.5 |

Place the playhead at four seconds, select the clip and split. Select the remaining right segment and split again at project time eight seconds. Inspect both cuts for gaps, black frames and repeated colours. Segment B should start at four seconds with source in 4 and source length 4. Section C starts at 8 × 30 = frame 240. Frame 239 still belongs to B.

![Select the main clip, split and inspect the boundaries.](assets/guide/ipad-video-split.png)

## 2. Distinguish the three timing fields

- **Timeline start** sets the clip's position in the finished edit.
- **Source in** sets the starting point within the source. A value of 3.5 for B would bring in half a second of teal.
- **Source length** determines how much material to take. Four source seconds play for two seconds at double speed.

In a copy, shorten B to three seconds. Turn off Ripple this track, apply the clip range and inspect the gap and C's position. Undo, enable ripple and repeat. Check whether later clips on that track move earlier. Restore the three four-second segments. Check other tracks independently.

## 3. Zoom in and out on the middle clip

Select the orange segment. In Keyframes → Property → Scale choose Linear. Enter each local time and value and choose Add/update keyframe each time.

| Project time | Local time | Scale |
| --- | ---: | ---: |
| 4 s | 0 | 1 |
| 6 s | 2 | 1.25 |
| Just before 8 s | 3.9 | 1 |

At project second six, Use playhead time should yield local second two. The white frame grows and then shrinks. Purple remains unchanged. Hold keeps the previous value until the next keyframe, producing a jump. Try Ease in or Ease out for a softer change. Select an existing time in the list before editing to avoid adding a nearby point.

## 4. Mix audio and align captions

Import `tones.m4a` on an independent track. Select the audio clip, set Start/sync position to zero and unmute both track and clip. Check the pitch changes against both colour changes before adding effects. Try clip gain 0.5 and fades of 0.2 seconds at each end. Track gain and clip gain both affect loudness. Adjust one at a time.

Use Import plain-text SRT/VTT in Captions to load `cues.srt`. At 4.25 seconds expect orange without text. At 4.75 seconds expect B. Each cue intentionally starts half a second after the colour change.

| Symptom | Check | Adjust |
| --- | --- | --- |
| Every cue is another half-second late | Compare first and last starts | Apply a shift of -0.5 seconds once and recheck both ends |
| Only B appears early | A and C are correct | Select B, set start 4.5 and duration 3, then apply |
| Alignment drifts over time | Compare speeds and actual lengths | Restore speed and duration before correcting fixed offsets |
| Audio and picture disagree after a ripple trim | Compare C's cut and the separate track | Undo the trim or retime audio and captions for the revised timeline |

## 5. Deliver three kinds of files

1. Save and reopen the project. Check clips, keyframes and independent audio. Export a complete project package for further editing.
2. Export MP4 at H.264 and 30 fps for the first pass. In a separate player check about 12 seconds of playback, especially 3.5–4.75 and 7.5–8.75 seconds. Check audio and actual caption presentation.
3. Export SRT or VTT and share the caption file. Open it in a text editor to verify all three cues. For doubled captions, disable the external track to see whether text is already present in the picture.

For stutter, play the original video, audio and exported file independently. If only the editing preview stutters, keep the project and record the time and active effects. If the same defect appears in the source and export, inspect the source first.
