# vidpipe

Agentic video editing with ffmpeg. Claude looks at your footage through contact sheets and transcripts, writes an edit list, and `vidpipe.py` renders it. Works with video clips and still photos (JPG, PNG, HEIC, camera RAW).

No Resolve, no cloud uploads, no GPU needed. Runs on any Mac.

## Install (macOS)

```zsh
brew install ffmpeg-full                    # not plain ffmpeg: that build has no drawtext/subtitles
uv tool install --python 3.14 mlx-whisper   # optional: transcription for talking footage

# Install as a Claude Code skill (folder is self-contained)
cp -R skill/vidpipe ~/.claude/skills/
```

`ffmpeg-full` is keg-only, so Homebrew leaves it off your `PATH`. vidpipe finds it without any setup. Contact sheets need its `drawtext` filter and burned captions need `subtitles`; the default `ffmpeg` formula has neither. Homebrew's Python refuses a system-wide `pip3 install` (PEP 668), which is why whisper goes in with `uv tool install`.

## Use

From Claude Code, in a folder that has your footage:

> Make a 30-second 9:16 reel from the drone clips in ./footage, warm LUT from ./luts, music from ./music/track.mp3. Draft first.

Claude probes the clips, reads contact sheets, asks you what it can't know (format, length, sound, on-screen text, speed changes), and shows you a shot list. Nothing renders until you approve that plan. Then it renders a draft, checks it, and shows you before the final render.

## Commands

| Command | Does |
|---|---|
| `probe <dir>` | List clips (duration, resolution, fps, audio) and photos (size) → `media.json` |
| `scenes <clip>` | Shot boundaries → `<clip>.scenes.json` |
| `sheet <clip>` | Timestamped contact-sheet image (how Claude "sees" footage) |
| `sheet <photo folder>` | Photo contact sheets, 16 per sheet, labelled by filename |
| `transcribe <clip>` | Timed transcript via mlx-whisper / whisper |
| `plan <edit.json>` | Check an edit list and print it as a shot list to approve. Flags speed changes. Renders nothing |
| `render <edit.json> [--draft]` | Render an edit list: trims, reframes, speed, LUT, captions, music, fades, photos held still or with Ken Burns zoom and pan |

Edit list schema: see `skill/vidpipe/SKILL.md`.

## Limits

- No zoom or pan on video clips, no transitions beyond fades, no titles. Use Resolve or Remotion for those.
- Grading is LUT-only.
- Photos are held still or moved with a straight-line zoom and pan (Ken Burns). Camera RAW needs macOS (`sips`) and gets Apple's default rendering.
- Every source is converted to standard HD color (BT.709). HDR (HLG, PQ) is tone-mapped with fixed settings that were tuned on test patterns, not graded per clip.
- `scenes` is brightness-based and can miss cuts between similar-looking shots. The skill has Claude check contact sheets instead of relying on it.

## Other tools in this repo

| Tool | Does |
|---|---|
| `shrink.py <video>` | HEVC copy beside the original: short side 540 (never up), two-pass aimed at 10% of the size, audio mono 32 kbps (name.540p.10pct.mp4) |
| `shrink.py <video> --size 1080` | The same at another short side (name.1080p.10pct.mp4) |
| `shrink.py <video> --percent 20` | Another size target (name.540p.20pct.mp4). Lands near the target, usually under for still screen content |
| `shrink.py <video> --crf 24` | Quality mode with no size target, audio copied (name.540p.mp4) |
| `shrink.py <video> --bitrate 150` | Two-pass encode at about 150 kbps video, audio mono 32 kbps (name.150k.mp4) |
| `shrink.py a.mp4 b.mp4 c.mp4 --join out.mp4` | Join videos in the order listed. Copies without re-encoding when they match; add `--size`, `--percent` or `--bitrate` to shrink. Mixed formats are fitted to the first clip's frame |
| `shrink.py <folder> --out <dir>` | The same for a whole folder, largest first. Safe to stop and rerun, handles iCloud-only files, never touches originals. `--dry-run` shows totals |
| [`screenrec/`](screenrec/) | Swift tools: `screenrec` records a window, area or screen with system audio; `screencrop` crops a recording by dragging a box |

## Where to run it

Run it on the machine where the footage lives. Rendering 4K is CPU-heavy, so prefer a Mac with free RAM and disk over a busy agent server.

MIT License.
