#!/usr/bin/env python3
"""shrink.py: re-encode video to smaller HEVC. One file, or a folder largest first.

  shrink.py <video>                 540p at about 10% of the size (name.540p.10pct.mp4)
  shrink.py <video> --size 1080     short side 1080 (name.1080p.10pct.mp4)
  shrink.py <video> --percent 20    about 20% of the original's size (name.540p.20pct.mp4)
  shrink.py <video> --crf 24        quality mode, no size target (name.540p.mp4)
  shrink.py <video> --bitrate 150   video at about 150 kbps (name.150k.mp4)
  shrink.py a.mp4 b.mp4 c.mp4 --join out.mp4 [--size N | --percent P | --bitrate K]
  shrink.py <folder> --out <dir> [--after keep|evict] [--limit N] [--dry-run]

- Originals are only read. Nothing is changed, moved or deleted.
- Same speed and frame rate as the source. Short side is scaled down to --size
  (default 540), never up. Audio is copied when the mp4 container allows it.
- --percent P (default 10) targets P% of each file's size with a two-pass encode. Audio becomes mono AAC 32 kbps there, so speech stays and size is
  predictable. Aim, don't promise: still screen content
  usually lands under the target (a 20% target gave 17% on a screen recording) and tiny sources
  over it, because video never goes below 30 kbps. Very low targets look soft.
- --join OUT joins the listed videos in the order you give. Alone, it copies without re-encoding
  when the files match (the 540 and 10% defaults don't apply to joins); add --size, --percent or --bitrate to
  re-encode smaller. Mixed files are fitted to the first one's frame (bars if the shape differs) at
  a constant frame rate, with silence for clips that have no audio. --percent counts the inputs' total size.
  Never overwrites: OUT must not exist.
- If the destination volume is too full to be sure the result fits, the encode
  runs on the local disk first and is moved over only if there is room.
- Files that live in iCloud only are downloaded one at a time. With
  --after evict, each local download is released again once its smaller copy
  has been checked (macOS can refuse; the script then says so).
- Safe to stop (Ctrl-C, or create a file named STOP in <out>) and run again:
  finished files are skipped.
- Folder mode prints sizes and counts only. File names go to
  <out>/shrink_log.jsonl, which stays on this Mac.
"""
import argparse, json, os, re, shutil, subprocess, sys, time
from pathlib import Path

for _keg in ("/opt/homebrew/opt/ffmpeg-full/bin", "/usr/local/opt/ffmpeg-full/bin"):
    if Path(_keg, "ffmpeg").exists():
        # A brew upgrade of a library (x265, say) can leave ffmpeg-full unable to start: use plain ffmpeg
        if subprocess.run([str(Path(_keg, "ffmpeg")), "-version"], capture_output=True).returncode != 0:
            print("note: ffmpeg-full is broken, using the regular ffmpeg. fix: brew upgrade ffmpeg-full",
                  file=sys.stderr)
        else:
            os.environ["PATH"] = _keg + os.pathsep + os.environ.get("PATH", "")
        break

VIDEO_EXTS = {".mp4", ".mov", ".m4v", ".mkv", ".avi", ".webm", ".wmv", ".flv", ".ts", ".mts", ".mpg", ".mpeg", ".3gp"}
MP4_AUDIO_OK = {"aac", "ac3", "eac3", "mp3", "alac"}
SF_DATALESS = 0x40000000   # file is an iCloud placeholder: content not on disk
SMALL_MBPS = 2.5           # CRF mode, at or under the size and under this bitrate: leave alone
AUDIO_KBPS = 32            # --percent mode audio (mono AAC)
MIN_GAIN = 0.9             # discard a result that isn't at least 10% smaller
DISK_MARGIN = 10e9         # keep this much disk free beyond the file being fetched
LOCAL_WORK = Path.home() / "Movies" / "shrink_tmp"   # local, outside iCloud


def run(cmd):
    return subprocess.run(cmd, capture_output=True, text=True)

def free(p):
    return shutil.disk_usage(p).free

def is_dataless(p):
    return bool(p.stat().st_flags & SF_DATALESS)

EVICT_JXA = """function run(argv) {
  ObjC.import("Foundation");
  var err = $();
  return $.NSFileManager.defaultManager.evictUbiquitousItemAtURLError(
    $.NSURL.fileURLWithPath(argv[0]), err) ? "ok" : "refused";
}"""

def evict(p):
    """Ask macOS to drop the local copy of an iCloud file (the cloud copy stays).
    macOS can refuse, e.g. while the file is open. Returns True if it is gone."""
    run(["osascript", "-l", "JavaScript", "-e", EVICT_JXA, str(p)])
    time.sleep(1)
    return is_dataless(p)

def probe(p):
    d = json.loads(run(["ffprobe", "-v", "error", "-show_entries",
                        "stream=codec_type,codec_name,width,height,pix_fmt,avg_frame_rate,sample_rate,channels,color_transfer,"
                        "color_primaries,color_space,bit_rate:stream_side_data=rotation:"
                        "format=duration,bit_rate", "-of", "json", str(p)]).stdout or "{}")
    v = next((s for s in d.get("streams", []) if s.get("codec_type") == "video"), None)
    if not v:
        return None
    rot = 0
    for sd in v.get("side_data_list", []):
        rot = int(float(sd.get("rotation", 0) or 0))
    w, h = int(v["width"]), int(v["height"])
    if abs(rot) in (90, 270):          # ffmpeg applies rotation before filters
        w, h = h, w
    fmt = d.get("format", {})
    a0 = next((s for s in d["streams"] if s.get("codec_type") == "audio"), {})
    try:
        n, dn = v.get("avg_frame_rate", "0/1").split("/"); fps = float(n) / float(dn)
    except (ValueError, ZeroDivisionError):
        fps = 0.0
    return {"vcodec": v.get("codec_name"), "fps": fps, "arate": a0.get("sample_rate"), "ach": a0.get("channels"),
            "w": w, "h": h, "pix_fmt": v.get("pix_fmt", ""), "trc": v.get("color_transfer"),
            "prim": v.get("color_primaries"), "matrix": v.get("color_space"),
            "dur": float(fmt.get("duration") or 0),
            "mbps": float(v.get("bit_rate") or fmt.get("bit_rate") or 0) / 1e6,
            "audio": [s["codec_name"] for s in d["streams"] if s.get("codec_type") == "audio"]}

def join_input(srcs, infos, work, force_filter=False):
    """Input for joining srcs in the order given.
    Same codec, size and audio layout everywhere (frame rate may differ): ffmpeg's concat demuxer (exact, can copy).
    Otherwise a concat filter graph: every clip fitted into the first clip's frame (bars if the shape
    differs), constant frame rate of the first clip, audio resampled to 48 kHz stereo, silence where a
    clip has none. Returns {"args", "fc", "fc_v", "copy_ok"}."""
    key = lambda i: (i["vcodec"], i["w"], i["h"], i["pix_fmt"], tuple(i["audio"]), i["arate"], i["ach"])   # not fps: screen recordings vary
    if not force_filter and all(key(i) == key(infos[0]) for i in infos):
        lst = work / "shrink_join_list.txt"
        lst.write_text("".join("file '" + str(x).replace("'", "'\\''") + "'\n" for x in srcs))
        return {"args": ["-f", "concat", "-safe", "0", "-i", str(lst)], "fc": None, "fc_v": None,
                "copy_ok": True, "list": lst}
    f = infos[0]
    W, H, fps = f["w"] // 2 * 2, f["h"] // 2 * 2, min(60, max(1, round(f["fps"] or 30, 3)))
    args, vparts, aparts, k = [], [], [], len(srcs)
    for i, x in enumerate(srcs):
        args += ["-i", str(x)]
    any_audio = any(i["audio"] for i in infos)
    for i, inf in enumerate(infos):
        vparts.append(f"[{i}:v:0]scale={W}:{H}:force_original_aspect_ratio=decrease:flags=lanczos,"
                      f"pad={W}:{H}:(ow-iw)/2:(oh-ih)/2,setsar=1,fps={fps}[v{i}]")
        if any_audio:
            if inf["audio"]:
                aparts.append(f"[{i}:a:0]aresample=48000,aformat=channel_layouts=stereo[a{i}]")
            else:
                args += ["-f", "lavfi", "-t", f"{inf['dur']:.3f}", "-i", "anullsrc=r=48000:cl=stereo"]
                aparts.append(f"[{k}:a:0]aformat=channel_layouts=stereo[a{i}]"); k += 1
    n = len(srcs)
    pairs_v = "".join(f"[v{i}]" for i in range(n))
    pairs_av = "".join(f"[v{i}]" + (f"[a{i}]" if any_audio else "") for i in range(n))
    fc = ";".join(vparts + aparts) + f";{pairs_av}concat=n={n}:v=1:a={1 if any_audio else 0}[vj]" + ("[aj]" if any_audio else "")
    fc_v = ";".join(vparts) + f";{pairs_v}concat=n={n}:v=1:a=0[vj]"
    return {"args": args, "fc": fc, "fc_v": fc_v, "copy_ok": False, "any_audio": any_audio}


def encode_cmds(job, dest, info, crf, preset, progress, short, vkbps, stats, copy=False):
    """ffmpeg commands for one output: copy, CRF, or two-pass at vkbps (video kbps).
    job = {"args": input args, "fc": filter graph ending [vj][aj] or None, "fc_v": same without audio}."""
    inp, fc = job["args"], job.get("fc")
    head = ["ffmpeg", "-hide_banner", "-nostdin", "-v", "error", "-nostats", "-progress", str(progress)]
    if copy:
        return [[*head, "-n", *inp, "-map", "0:v:0", "-map", "0:a?", "-c", "copy",
                 "-map_metadata", "0", "-movflags", "+faststart", "-f", "mp4", str(dest)]]
    sc = ""
    if short and min(info["w"], info["h"]) > short:
        sc = f"scale=-2:{short}:flags=lanczos" if info["w"] >= info["h"] else f"scale={short}:-2:flags=lanczos"
    def video_args(graph):      # input-side video wiring: filter graph or a plain -vf
        if graph:
            return ["-filter_complex", graph + (f";[vj]{sc}[v]" if sc else ""), "-map", "[v]" if sc else "[vj]"]
        return ["-map", "0:v:0", *(["-vf", sc] if sc else [])]
    ten_bit = "10" in info["pix_fmt"]
    color = []
    for flag, key in (("-color_primaries", "prim"), ("-color_trc", "trc"), ("-colorspace", "matrix")):
        if info[key] and info[key] != "unknown":
            color += [flag, info[key]]     # keeps HDR (HLG/PQ) sources HDR
    vcodec = ["-c:v", "libx265", "-preset", preset, "-pix_fmt", "yuv420p10le" if ten_bit else "yuv420p",
              *color, "-tag:v", "hvc1"]
    has_audio = bool(info["audio"]) if not fc else bool(job.get("any_audio"))
    amap = ["-map", "[aj]"] if fc else ["-map", "0:a?"]
    if not vkbps:
        audio = (["-c:a", "copy"] if (not fc and set(info["audio"]) <= MP4_AUDIO_OK)
                 else ["-c:a", "aac", "-b:a", "160k"])
        return [[*head, "-n", *inp, *video_args(fc), *(amap if (has_audio or not fc) else []), *vcodec,
                 "-crf", str(crf), "-x265-params", "log-level=error", *audio, "-map_metadata", "0",
                 "-movflags", "+faststart", "-f", "mp4", str(dest)]]
    xp = lambda n: f"log-level=error:bitrate={vkbps:.0f}:keyint=300:pass={n}:stats={stats}"
    return [[*head, "-y", *inp, *video_args(job.get("fc_v") if fc else None), *vcodec, "-an",
             "-x265-params", xp(1), "-f", "null", "/dev/null"],
            [*head, "-n", *inp, *video_args(fc), *(amap if (has_audio or not fc) else []), *vcodec,
             "-x265-params", xp(2),
             *(["-c:a", "aac", "-b:a", f"{AUDIO_KBPS}k", "-ac", "1"] if has_audio else ["-an"]),
             "-map_metadata", "0", "-movflags", "+faststart", "-f", "mp4", str(dest)]]

def check(out, info):
    """Return an error string, or None if the output looks right."""
    o = probe(out)
    if not o:
        return "output has no video stream"
    if abs(o["dur"] - info["dur"]) > max(0.5, info["dur"] * 0.005):
        return f"length differs: {o['dur']:.1f}s vs {info['dur']:.1f}s"
    r = run(["ffmpeg", "-v", "error", "-sseof", "-10", "-i", str(out), "-f", "null", "-"])
    if r.returncode or r.stderr.strip():
        return "end of output does not decode cleanly"
    return None


def do_join(a, two_pass):
    """Join a.source (in the order given) into a.join. Copies when possible and no resize/bitrate was asked."""
    srcs = [x.expanduser().resolve() for x in a.source]
    if len(srcs) < 2:
        sys.exit("--join needs two or more videos")
    bad = [i + 1 for i, x in enumerate(srcs) if not x.is_file()]
    if bad:
        sys.exit(f"not found: input number {', '.join(map(str, bad))}")
    out = a.join.expanduser().resolve()
    if out.exists():
        sys.exit("--join target already exists; pick another name (originals and old results are never overwritten)")
    if out in srcs:
        sys.exit("--join target is one of the inputs")
    out.parent.mkdir(parents=True, exist_ok=True)
    for x in srcs:
        if is_dataless(x):
            print("downloading from iCloud...", flush=True)
            with x.open("rb") as f:
                f.read(1)
    infos = [probe(x) for x in srcs]
    if not all(infos) or not all(i["dur"] for i in infos):
        sys.exit(f"unreadable input: number {[n + 1 for n, i in enumerate(infos) if not i or not i['dur']][0]}")
    total_dur = sum(i["dur"] for i in infos)
    total_bytes = sum(x.stat().st_size for x in srcs)
    work = out.parent
    part, prog = work / (out.name + ".partial"), work / (out.name + ".progress")
    stats = work / (out.name + ".x265stats")
    job = join_input(srcs, infos, work)
    info = {**infos[0], "dur": total_dur, "audio": sorted({c for i in infos for c in i["audio"]})}
    short = a.size                      # no default resize when joining
    copy = job["copy_ok"] and not short and not two_pass
    vkbps = a.bitrate or (max(30, total_bytes * 8 / 1000 / total_dur * a.percent / 100 - AUDIO_KBPS)
                          if a.percent else None)
    how = ("copying (no re-encode)" if copy else
           f"re-encoding at {vkbps:.0f} kbps video" if vkbps else f"re-encoding at CRF {a.crf}")
    print(f"joining {len(srcs)} videos, {total_dur / 60:.1f} min, {total_bytes / 1e6:.1f} MB: {how}"
          + ("" if job["copy_ok"] else "; formats differ, so clips are fitted to the first one's frame"), flush=True)
    try:
        part.unlink(missing_ok=True)
        t0 = time.time()
        # plan: copy (if allowed) -> re-encode through the demuxer -> re-encode through the filter graph
        plans = ([("copy", job, True)] if copy else []) + ([("demuxer re-encode", job, False)] if job["copy_ok"] else []) \
                + [("filter re-encode", None, False)]
        if not job["copy_ok"]:
            plans = [("filter re-encode", job, False)] if not copy else plans
        err = None
        for n, (name, jb, cp) in enumerate(plans):
            if jb is None:
                jb = join_input(srcs, infos, work, force_filter=True)
            err = None
            for cmd in encode_cmds(jb, part, info, a.crf, a.preset, prog, short, vkbps, stats, copy=cp):
                r = run(["caffeinate", "-i", *cmd])
                if r.returncode:
                    err = r.stderr.strip()[-300:] or "ffmpeg failed"; break
            err = err or check(part, info)
            if not err:
                break
            part.unlink(missing_ok=True)
            if n + 1 < len(plans):
                print(f"{name} didn't check out ({err}); trying {plans[n + 1][0]}...", flush=True)
        if err:
            part.unlink(missing_ok=True)
            sys.exit(f"FAILED ({err})")
        shutil.move(str(part), str(out))
        new = out.stat().st_size
        print(f"{total_bytes / 1e6:.1f} MB -> {new / 1e6:.1f} MB ({100 * new / total_bytes:.1f}% of the inputs), "
              f"{total_dur / 60:.1f} min, took {(time.time() - t0) / 60:.1f} min. wrote {out}")
    except KeyboardInterrupt:
        part.unlink(missing_ok=True); print("\ninterrupted. nothing written.")
    finally:
        prog.unlink(missing_ok=True)
        for f in work.glob(out.name + ".x265stats*"):
            f.unlink(missing_ok=True)
        if job.get("list"):
            job["list"].unlink(missing_ok=True)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("source", type=Path, nargs="+", help="one video, or a folder of videos; several videos with --join")
    ap.add_argument("--join", type=Path, metavar="OUT", help="join the listed videos, in the order given, into OUT")
    ap.add_argument("--out", type=Path, help="where the smaller files go. Needed for a folder (must be outside it); "
                                             "for one video the default is the video's own folder")
    ap.add_argument("--after", choices=("keep", "evict"), default="keep",
                    help="evict: release the local download of an iCloud original once its copy is checked")
    ap.add_argument("--limit", type=int, help="only the N largest videos")
    ap.add_argument("--size", type=int, help="short side in pixels, never up (default 540; no resize with --join unless given)")
    ap.add_argument("--percent", "--p", "-p", type=float, help="target this %% of each file's size, two-pass, mono 32 kbps audio (default 10; off with --join)")
    ap.add_argument("--bitrate", type=int, metavar="KBPS", help="target this video bitrate in kbps (two-pass, mono 32 kbps audio)")
    ap.add_argument("--crf", type=int, help="quality mode instead of a size target (joins use 24)")
    ap.add_argument("--preset", default="medium")
    ap.add_argument("--dry-run", action="store_true", help="list totals; download and encode nothing")
    a = ap.parse_args()
    if a.size is not None and a.size < 100:
        sys.exit("--size is the short side in pixels, e.g. 540")
    if a.percent is not None and not 1 <= a.percent <= 95:
        sys.exit("--percent must be between 1 and 95")
    if a.bitrate is not None and a.bitrate < 30:
        sys.exit("--bitrate is the video bitrate in kbps, at least 30")
    if a.percent and a.bitrate:
        sys.exit("use --percent or --bitrate, not both")
    if a.crf is not None and (a.percent or a.bitrate):
        sys.exit("--crf is quality mode; drop --percent or --bitrate")
    if not a.join and a.crf is None and not a.bitrate:
        a.percent = a.percent or 10        # default target for single files and folders
    if a.crf is None:
        a.crf = 24
    two_pass = bool(a.percent or a.bitrate)
    if a.join:
        return do_join(a, two_pass)
    if len(a.source) > 1:
        sys.exit("several videos need --join OUT; for many files, give a folder and --out")
    short = a.size or 540
    tag_ = ".".join(([f"{short}p"] if short else []) + ([f"{a.percent:g}pct"] if a.percent else [])
                    + ([f"{a.bitrate}k"] if a.bitrate else []))
    done_re = re.compile(r"\.(\d+p|\d+pct|\d+k)(\.\d+(p|pct|k))*\.")   # our own outputs: never shrink them again

    target = a.source[0].resolve()
    single = target.is_file()
    if single:
        src_root, vids = target.parent, [target]
        out_root = (a.out or target.parent).resolve()
    elif target.is_dir():
        if not a.out:
            sys.exit("--out is needed for a folder")
        src_root, out_root = target, a.out.resolve()
        if out_root == src_root or src_root in out_root.parents:
            sys.exit("--out must be outside the source folder")
        vids = sorted((p for p in src_root.rglob("*") if p.is_file() and not p.name.startswith(".")
                       and p.suffix.lower() in VIDEO_EXTS and not done_re.search(p.name)),
                      key=lambda p: -p.stat().st_size)[: a.limit]
    else:
        sys.exit(f"not found: {target}")

    # output path per source; two sources that differ only by extension keep theirs in the name
    dests = {p: (out_root / p.relative_to(src_root)).with_suffix(f".{tag_}.mp4") for p in vids}
    clash = {d for d in dests.values() if list(dests.values()).count(d) > 1}
    dests = {p: (p_out if p_out not in clash else p_out.with_name(p.name + f".{tag_}.mp4"))
             for p, p_out in dests.items()}
    total = sum(p.stat().st_size for p in vids)
    cloud = sum(is_dataless(p) for p in vids)
    print(f"{len(vids)} video(s), {total / 1e9:.1f} GB ({cloud} in iCloud only) -> {out_root}", flush=True)
    if a.dry_run:
        done = sum(d.exists() for d in dests.values())
        print(f"already converted: {done}. free disk: {free(Path.home()) / 1e9:.0f} GB. dry run, nothing done.")
        return

    out_root.mkdir(parents=True, exist_ok=True)
    log_path = None if single else out_root / "shrink_log.jsonl"
    stop = out_root / "STOP"
    saved = 0.0
    def log(rec):
        if log_path:
            with log_path.open("a") as f:
                f.write(json.dumps({"time": time.strftime("%Y-%m-%d %H:%M:%S %Z"), **rec}) + "\n")

    for n, src in enumerate(vids, 1):
        tag = f"[{n}/{len(vids)}]"
        if stop.exists():
            print("STOP file found, stopping."); break
        size = src.stat().st_size
        dest = dests[src]
        if dest.exists():
            print(f"{tag} {size / 1e9:.2f} GB: already converted, skipped"); continue
        was_cloud = is_dataless(src)
        if was_cloud and free(Path.home()) < size + DISK_MARGIN:
            print(f"{tag} {size / 1e9:.2f} GB: not enough free disk to download it. stopping."); break
        dest.parent.mkdir(parents=True, exist_ok=True)
        # destination too full to be sure the result fits: encode on the local disk, move it after
        tight = free(dest.parent) < size
        work = LOCAL_WORK if tight else dest.parent
        work.mkdir(parents=True, exist_ok=True)
        part, prog = work / (dest.name + ".partial"), work / (dest.name + ".progress")
        try:
            t0 = time.time()
            if was_cloud:
                print(f"{tag} {size / 1e9:.2f} GB: downloading from iCloud...", flush=True)
                with src.open("rb") as f:   # first read blocks until macOS has fetched the file
                    f.read(1)
            t_dl = time.time() - t0
            info = probe(src)
            if not info or not info["dur"]:
                print(f"{tag} unreadable, skipped"); log({"src": str(src), "status": "unreadable"}); continue
            if not two_pass and min(info["w"], info["h"]) <= short and 0 < info["mbps"] <= SMALL_MBPS:
                print(f"{tag} {size / 1e9:.2f} GB: already small ({info['mbps']:.1f} Mbps), left alone")
                log({"src": str(src), "status": "already small"}); continue
            part.unlink(missing_ok=True)
            print(f"{tag} {size / 1e9:.2f} GB, {info['w']}x{info['h']}, {info['dur'] / 60:.1f} min: encoding"
                  + (" on the local disk (destination is nearly full)" if tight else "") + "...", flush=True)
            t1 = time.time()
            stats = work / (dest.name + ".x265stats")
            vkbps = a.bitrate or (max(30, size * 8 / 1000 / info["dur"] * a.percent / 100 - AUDIO_KBPS)
                                  if a.percent else None)
            job = {"args": ["-i", str(src)], "fc": None}
            for cmd in encode_cmds(job, part, info, a.crf, a.preset, prog, short, vkbps, stats):
                r = run(["caffeinate", "-i", *cmd])
                if r.returncode:
                    break
            for f in work.glob(stats.name + "*"):
                f.unlink(missing_ok=True)
            t_enc = time.time() - t1
            err = (r.stderr.strip()[-300:] or "ffmpeg failed") if r.returncode else check(part, info)
            new = part.stat().st_size if part.exists() else 0
            if not err and new > size * MIN_GAIN:
                err = "no real saving, original kept as is"
            if err:
                part.unlink(missing_ok=True)
                print(f"{tag} {size / 1e9:.2f} GB: FAILED ({err})")
                log({"src": str(src), "status": "failed", "error": err}); continue
            st = src.stat(); os.utime(part, (st.st_atime, st.st_mtime))   # keep the original's date
            if tight and free(dest.parent) < new + 0.5e9:
                final = work / dest.name       # no room on the destination: leave the result local
                part.rename(final)
                where = f" (no room on the destination, left in {work})"
            else:
                final = dest
                shutil.move(str(part), str(dest))
                where = ""
            saved += size - new
            print(f"{tag} {size / 1e9:.2f} GB -> {new / 1e9:.2f} GB ({100 * new / size:.1f}%), "
                  f"download {t_dl / 60:.0f} min, encode {t_enc / 60:.0f} min{where}. "
                  f"saved so far {saved / 1e9:.1f} GB", flush=True)
            log({"src": str(src), "out": str(final), "status": "ok", "bytes_in": size, "bytes_out": new,
                 "download_s": round(t_dl), "encode_s": round(t_enc)})
        except KeyboardInterrupt:
            part.unlink(missing_ok=True)
            print("\ninterrupted. the file in progress was dropped; run again to resume."); break
        finally:
            prog.unlink(missing_ok=True)
            # release only what this run downloaded; a file that was local stays local
            if a.after == "evict" and was_cloud and not is_dataless(src) and not evict(src):
                print(f"{tag} note: macOS would not release the local copy of the original")
    print(f"done. saved {saved / 1e9:.1f} GB." + (f" log: {log_path}" if log_path else ""))


if __name__ == "__main__":
    main()
