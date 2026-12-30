# screenrec and screencrop

Two small macOS command-line tools in Swift.

- `screenrec` records a window, an area or a whole screen, with the sound the Mac plays (no BlackHole needed) and optionally the microphone.
- `screencrop` crops a finished recording by dragging a box over one of its frames.

Requires macOS 15 or later (built and used on macOS 26) and Xcode's Swift compiler. `screencrop` also needs ffmpeg (`brew install ffmpeg`).

## Build

```zsh
swiftc -O -swift-version 5 -o ~/.local/bin/screenrec  screenrec.swift
swiftc -O -swift-version 5 -o ~/.local/bin/screencrop screencrop.swift
```

The terminal you run them from needs Screen Recording permission, plus Microphone for `-m` (System Settings → Privacy & Security). You may have to quit and reopen the terminal before a new permission takes effect.

## screenrec

```
screenrec              # pick: hover highlights a window, click it; or drag an area;
                       #   Return = whole screen under the cursor, Esc = cancel
screenrec -d           # whole main screen, no picker
screenrec -m           # also record the microphone (its own audio track)
screenrec -A           # an area records every app's sound (default: only the app under the area)
screenrec -s 1080      # output short side in pixels (default 540, never upscales)
screenrec -b 1500      # video bitrate in kbps (default 600)
screenrec -f 60        # frame rate (default 30)
screenrec -o x.mp4     # output file (default ~/Movies/screenrec_<date>.mp4)
```

Ctrl-C stops it. It also stops by itself if the window being recorded closes.

Sound follows what you pick. A window records only its app's sound, and an area records only the app whose window is under the middle of the area (`-A` records every app instead). The whole screen records everything. macOS keeps sound apart by app, not by window, so another window of the same app playing at the same time is recorded too. A picture-in-picture window belongs to a macOS process (PIPAgent) that makes no sound, so for PiP it records the apps playing sound when you start, with browser helper processes counted as their browser. If nothing is playing yet, it records every app.

| | Default |
|---|---|
| Size | Short side 540 px, same shape as the source (960×540 for a 16:9 screen) |
| Video | HEVC (`hvc1`), 600 kbps cap (about 10% of what QuickTime's screen recorder writes) |
| Audio | System sound: AAC stereo 96 kbps. Mic with `-m`: a second track, AAC mono 64 kbps |
| File | MP4, written in 10-second fragments |

It uses ScreenCaptureKit to capture frames, system audio and the mic, and AVAssetWriter to encode them at the size and bitrate you choose. A recorded window is captured even when other windows cover it. Frames only arrive when the screen changes, so files are variable frame rate.

To shrink a recording without cropping, use `shrink.py` in the repo root: `shrink.py rec.mp4` (540p, about 10%), or add `--size 360` or `--percent 20`.

## screencrop

```
screencrop in.mp4              # writes in.crop.mp4 beside it
screencrop in.mp4 -o out.mp4
screencrop in.mp4 -b 1500      # video bitrate in kbps (default: the source's)
screencrop in.mp4 -s 360       # (or --size 360) also scale the crop down to a 360 short side (never up)
screencrop in.mp4 --box 100,50,800,400   # crop that box (video pixels), no window
```

A window shows a frame from the middle of the video. Drag to draw the box, or drag inside it to move it. ←/→ steps through the video in 10% jumps, Return crops and Esc cancels. With `-s` the default bitrate shrinks with the pixel count (never below 150 kbps); `-b` overrides it. Audio is copied unchanged, so at very small sizes it can be most of the file. The video is re-encoded to HEVC on the hardware encoder. The original is never modified.

## screenrec-ffmpeg

The first version, a zsh script. It records the whole screen and a mic with ffmpeg's `avfoundation` input, at full resolution. It can't record system audio without a loopback device such as BlackHole, which is why the Swift version replaced it.
