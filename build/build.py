#!/usr/bin/env python3
"""
Assemble the finished video from generated assets.

    python3 build/build.py                 # build from whatever assets exist
    python3 build/build.py --placeholders  # generate stand-in art first, then build

Expected asset layout (all optional -- anything missing falls back to a
placeholder card so the cut can always be previewed end to end):

    build/keyframes/<shot_id>.png     still frame, >=1536x864, 16:9
    build/clips/<shot_id>.mp4         Wan 2.2 clip, for shots with source=wan
    build/vo/<shot_id>.wav            narration for that shot
    build/music.mp3                   optional music bed, ducked under the VO

Design notes
------------
Every shot carries motion. Stills get a Ken Burns move, Wan clips get retimed.
Shots are joined with a short crossfade rather than a hard cut, so the picture
never sits still and there are no dead frames between beats.
"""

import argparse
import json
import shutil
import subprocess
import sys
from pathlib import Path

import imageio_ffmpeg

FFMPEG = imageio_ffmpeg.get_ffmpeg_exe()
ROOT = Path(__file__).resolve().parent
CUTLIST = ROOT / "cutlist.json"
XFADE = 0.35  # seconds of crossfade between shots


def run(args, **kw):
    r = subprocess.run([FFMPEG, "-hide_banner", "-loglevel", "error", "-y", *args],
                       capture_output=True, text=True, **kw)
    if r.returncode != 0:
        sys.exit(f"ffmpeg failed:\n{' '.join(str(a) for a in args)}\n{r.stderr[-2000:]}")
    return r


def ken_burns(move, frames):
    """Return a zoompan filter implementing the named camera move."""
    base = f"scale=3840:-2,setsar=1,"
    end = f":d={frames}:s={W}x{H}:fps={FPS}"
    centre = "x='iw/2-(iw/zoom/2)':y='ih/2-(ih/zoom/2)'"
    moves = {
        "push_in":      f"zoompan=z='1.0+0.18*on/{frames}':{centre}{end}",
        "push_in_slow": f"zoompan=z='1.0+0.10*on/{frames}':{centre}{end}",
        "push_in_fast": f"zoompan=z='1.0+0.30*on/{frames}':{centre}{end}",
        "push_in_low":  f"zoompan=z='1.05+0.17*on/{frames}':x='iw/2-(iw/zoom/2)':"
                        f"y='ih*0.62-(ih/zoom/2)'{end}",
        "pan_right":    f"zoompan=z='1.16':x='(iw-iw/zoom)*(on/{frames})':"
                        f"y='ih/2-(ih/zoom/2)'{end}",
        "pan_left":     f"zoompan=z='1.16':x='(iw-iw/zoom)*(1-on/{frames})':"
                        f"y='ih/2-(ih/zoom/2)'{end}",
        "shake_out":    f"zoompan=z='1.28-0.22*on/{frames}':{centre}{end}",
        "none":         f"zoompan=z='1.0+0.06*on/{frames}':{centre}{end}",
    }
    return base + moves.get(move, moves["push_in"])


def placeholder_card(shot, path):
    """Stand-in art so the pipeline can be tested without generated assets."""
    from PIL import Image, ImageDraw
    import colorsys
    idx = int(shot["id"][:2])
    r, g, b = colorsys.hsv_to_rgb((idx * 0.077) % 1.0, 0.28, 0.93)
    img = Image.new("RGB", (1536, 864), (int(r * 255), int(g * 255), int(b * 255)))
    d = ImageDraw.Draw(img)
    d.rectangle([60, 60, 1476, 804], outline=(255, 255, 255), width=6)
    d.text((90, 96), f"{shot['id']}   [{shot['source']}/{shot['move']}]",
           fill=(60, 60, 60))
    d.text((90, 140), (shot.get("vo") or "(no narration)")[:78], fill=(60, 60, 60))
    # corner blocks give the Ken Burns move something to visibly travel across
    for cx, cy in ((150, 700), (1380, 700), (1380, 170), (150, 170)):
        d.ellipse([cx - 55, cy - 55, cx + 55, cy + 55], fill=(255, 255, 255))
    img.save(path)


def build_shot(shot, work):
    """Render one shot to a normalised silent 1920x1080 clip."""
    out = work / f"{shot['id']}.mp4"
    dur = float(shot["dur"])
    clip = ROOT / "clips" / f"{shot['id']}.mp4"

    if shot["source"] == "wan" and clip.exists():
        # Retime the generated motion, then fit to frame and hold the duration.
        speed = float(shot.get("retime", 1.0))
        vf = (f"setpts=PTS/{speed},scale={W}:{H}:force_original_aspect_ratio=increase,"
              f"crop={W}:{H},fps={FPS},setsar=1")
        run(["-i", str(clip), "-vf", vf, "-t", f"{dur}",
             "-c:v", "libx264", "-preset", "veryfast", "-crf", "18",
             "-pix_fmt", "yuv420p", "-an", str(out)])
        return out

    still = ROOT / "keyframes" / f"{shot['id']}.png"
    if not still.exists():
        still = work / f"ph_{shot['id']}.png"
        placeholder_card(shot, still)

    frames = max(2, int(round(dur * FPS)))
    run(["-loop", "1", "-i", str(still), "-vf", ken_burns(shot["move"], frames),
         "-frames:v", str(frames),
         "-c:v", "libx264", "-preset", "veryfast", "-crf", "18",
         "-pix_fmt", "yuv420p", "-an", str(out)])
    return out


def concat_with_xfade(clips, durs, out):
    """Chain the shots together with crossfades so the picture never sits still."""
    if len(clips) == 1:
        shutil.copy(clips[0], out)
        return
    inputs = []
    for c in clips:
        inputs += ["-i", str(c)]
    parts, prev, elapsed = [], "0:v", durs[0]
    for i in range(1, len(clips)):
        label = f"v{i}"
        offset = elapsed - XFADE
        parts.append(f"[{prev}][{i}:v]xfade=transition=fade:duration={XFADE}:"
                     f"offset={offset:.3f}[{label}]")
        prev = label
        elapsed = offset + durs[i]  # each xfade overlaps the previous shot by XFADE
    run([*inputs, "-filter_complex", ";".join(parts), "-map", f"[{prev}]",
         "-c:v", "libx264", "-preset", "veryfast", "-crf", "18",
         "-pix_fmt", "yuv420p", "-r", str(FPS), str(out)])


def build_audio(shots, starts, total, out):
    """Lay each narration line at its shot's start time, music ducked underneath."""
    inputs, filters, labels = [], [], []
    n = 0
    for shot, start in zip(shots, starts):
        wav = ROOT / "vo" / f"{shot['id']}.wav"
        if not shot.get("vo") or not wav.exists():
            continue
        inputs += ["-i", str(wav)]
        filters.append(f"[{n}:a]aresample=48000,adelay={int(start*1000)}|"
                       f"{int(start*1000)},apad[a{n}]")
        labels.append(f"[a{n}]")
        n += 1

    music = ROOT / "music.mp3"
    if music.exists():
        inputs += ["-i", str(music)]
        filters.append(f"[{n}:a]aresample=48000,volume=0.18,apad[m]")
        labels.append("[m]")
        n += 1

    if n == 0:
        return None
    filters.append(f"{''.join(labels)}amix=inputs={n}:normalize=0:"
                   f"dropout_transition=0[mix]")
    run([*inputs, "-filter_complex", ";".join(filters), "-map", "[mix]",
         "-t", f"{total}", "-c:a", "aac", "-b:a", "192k", str(out)])
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--placeholders", action="store_true",
                    help="write stand-in keyframes for shots with no art yet")
    args = ap.parse_args()

    cut = json.loads(CUTLIST.read_text())
    global W, H, FPS
    W, H, FPS = cut["width"], cut["height"], cut["fps"]
    shots = cut["shots"]

    work = ROOT / "out" / "_work"
    work.mkdir(parents=True, exist_ok=True)

    if args.placeholders:
        (ROOT / "keyframes").mkdir(exist_ok=True)
        for s in shots:
            p = ROOT / "keyframes" / f"{s['id']}.png"
            if not p.exists():
                placeholder_card(s, p)

    clips, durs = [], []
    for s in shots:
        have = "art" if (ROOT / "keyframes" / f"{s['id']}.png").exists() else "placeholder"
        if s["source"] == "wan":
            have = "wan clip" if (ROOT / "clips" / f"{s['id']}.mp4").exists() else have
        print(f"  {s['id']:<18} {s['dur']:>4.1f}s  {s['move']:<12} [{have}]")
        clips.append(build_shot(s, work))
        durs.append(float(s["dur"]))

    # Crossfades overlap the shots, so the timeline is shorter than the sum.
    starts, t = [], 0.0
    for d in durs:
        starts.append(t)
        t += d - XFADE
    total = sum(durs) - XFADE * (len(durs) - 1)

    silent = work / "silent.mp4"
    concat_with_xfade(clips, durs, silent)

    audio = build_audio(shots, starts, total, work / "mix.m4a")
    final = ROOT / "out" / "tailor_and_elephant_60s.mp4"
    if audio:
        run(["-i", str(silent), "-i", str(audio), "-map", "0:v", "-map", "1:a",
             "-c:v", "copy", "-c:a", "aac", "-shortest", str(final)])
    else:
        shutil.copy(silent, final)

    print(f"\n  -> {final}  ({total:.1f}s, {W}x{H} @ {FPS}fps)")


if __name__ == "__main__":
    main()
