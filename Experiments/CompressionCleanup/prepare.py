#!/usr/bin/env python3
"""Cut training pairs out of films: three compressed pictures and the clean one in the middle, as 128-pixel luma patches.

usage: prepare.py OUTPUT_DIR NAME=FILM[:HELD_OUT_CLIP,...] ...

Six seconds before and after every held-out clip of up to two seconds are left out, so the clips can be used to compare results.
"""
import os, random, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor
import numpy as np

HEVC = "-c:v libx265 -preset fast -x265-params log-level=error -crf "
DAMAGE = {
    960: ["-c:v libx264 -preset medium -crf 14", "-c:v libx264 -preset medium -crf 26", "-c:v libx264 -preset veryfast -crf 30",
          "-c:v libx264 -preset faster -crf 34", "-c:v libx264 -preset medium -crf 38", HEVC + "30", HEVC + "35",
          "-c:v libx264 -preset medium -b:v 400k -maxrate 600k -bufsize 1200k", "-c:v mpeg4 -q:v 7",
          "-c:v mpeg4 -b:v 700k -maxrate 1200k -bufsize 1200k", "-c:v libsvtav1 -preset 8 -crf 45"],
    1920: ["-c:v libx264 -preset fast -crf 27", "-c:v libx264 -preset veryfast -crf 33", HEVC + "33",
           "-c:v libx264 -preset fast -b:v 1500k -maxrate 2500k -bufsize 4000k", "-c:v mpeg4 -q:v 9"]}
PATCH, PER_CODEC = 128, 1100
out = sys.argv[1]
os.makedirs(out, exist_ok=True)
rng = random.Random(11)


def frames(path, scale, w, h):
    # The clean side takes the encoder's route to 8-bit luma. A direct conversion is 1.5 levels darker for some movies.
    vf = (scale + ",format=yuv420p," if scale else "") + "format=gray"
    p = subprocess.Popen(["ffmpeg", "-v", "error", "-i", path, "-vf", vf, "-fps_mode", "passthrough", "-f", "rawvideo", "-"],
                         stdout=subprocess.PIPE, bufsize=w*h*4)
    while len(b := p.stdout.read(w*h)) == w*h:
        yield np.frombuffer(b, np.uint8).reshape(h, w)
    p.wait()


def thumb(f):
    return f[::40, ::40].astype(np.float32)


for item in sys.argv[2:]:
    name, rest = item.split("=", 1)
    film, _, clips = rest.partition(":")
    looks = np.stack([thumb(f) for f in frames(film, "scale=1920:800:flags=bicubic", 1920, 800)])
    held = np.zeros(len(looks), bool)
    for clip in filter(None, clips.split(",")):
        first = thumb(next(frames(clip, "scale=1920:800", 1920, 800)))
        k = int(np.abs(looks - first).mean((1, 2)).argmin())
        held[max(0, k - 144):k + 192] = True
    cut = np.r_[True, np.abs(np.diff(looks, axis=0)).mean((1, 2)) > 18]
    good = [i for i in range(1, len(looks) - 1)
            if not held[i-1:i+2].any() and not cut[i:i+2].any() and looks[i].mean() >= 6]
    for w, codecs in DAMAGE.items():
        h = w*5//12
        scale = f"scale={w}:{h}:flags=bicubic"
        plan, count = [{} for _ in codecs], 0
        for per in plan:
            for _ in range(PER_CODEC):
                per.setdefault(rng.choice(good), []).append((rng.randrange(0, (w-PATCH)//2)*2, rng.randrange(0, (h-PATCH)//2)*2, count))
                count += 1
        clean = np.lib.format.open_memmap(f"{out}/{name}{w}-y.npy", "w+", np.uint8, (count, PATCH, PATCH))
        damaged = np.lib.format.open_memmap(f"{out}/{name}{w}-x.npy", "w+", np.uint8, (count, 3, PATCH, PATCH))
        for i, f in enumerate(frames(film, scale, w, h)):
            for per in plan:
                for x, y, j in per.get(i, ()):
                    clean[j] = f[y:y+PATCH, x:x+PATCH]

        def compress(d):
            path = f"{scratch}/{d}.mkv"
            subprocess.run(["ffmpeg", "-v", "error", "-y", "-i", film, "-vf", scale + ",format=yuv420p", *codecs[d].split(),
                            "-an", "-fps_mode", "passthrough", path], check=True)
            for i, f in enumerate(frames(path, "", w, h)):
                for t in range(3):
                    for x, y, j in plan[d].get(i - t + 1, ()):
                        damaged[j, t] = f[y:y+PATCH, x:x+PATCH]
            os.remove(path)

        with tempfile.TemporaryDirectory(dir=out) as scratch, ThreadPoolExecutor(2) as pool:
            list(pool.map(compress, range(len(codecs))))
        clean.flush()
        damaged.flush()
        print(name, w, count, flush=True)
