#!/bin/bash
# Real Mac: VT frame rate conversion, HEVC Main10, ProRes HQ and ArtCNN.
# ODF_BARS_BASE_PROBE can point to a prebuilt probe from the revision below.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
BASE=a9d379c9212ae3fa758da7d25ecdd56b3e635971
OLD="${ODF_BARS_BASE_PROBE:-}"
if [[ -z "$OLD" ]]; then
  mkdir "$WORK/base"
  git -C "$ROOT" archive "$BASE" Modules/VideoEnhancement Modules/MediaCore Scripts/build_offline_probe.sh \
    Scripts/compile_detail_model.sh Scripts/lib/offline_sources.sh | tar -xf - -C "$WORK/base"
  ln -s "$ROOT/ThirdParty" "$ROOT/Apps" "$WORK/base/"
  OLD="$WORK/base/probe"
  bash "$WORK/base/Scripts/build_offline_probe.sh" "$OLD" &
  build=$!
else
  OLD="$(cd "$(dirname "$OLD")" && pwd -P)/$(basename "$OLD")"
fi
PROBE="$WORK/probe"
bash "$ROOT/Scripts/build_offline_probe.sh" "$PROBE"
if [[ -n "${build:-}" ]]; then wait "$build"; fi
cd "$WORK"
# Put a real closed ProRes prefix in a checkpoint. The next tick (8/60) is mid-pair.
xcrun clang++ -x objective-c++ -std=c++20 -fobjc-arc -I"$ROOT/Modules/VideoEnhancement/Offline" \
  -framework Foundation -framework CoreMedia -o seed - <<'CPP'
#import "SPOfflineProgress.hpp"
#include <cassert>
using namespace sp::offline;
int main() {
    @autoreleasepool {
        auto file = [](NSString *name) { return [NSURL fileURLWithPath:name]; };
        NSURL *target = file(@"resumed.mov");
        Checkpoints saved;
        assert(saved.openFor(target, recipe(file(@"side.mp4"), target, SPOfflineRate60, 1, 0, 0,
                                            SPOfflineUpscaleNone, SPOfflineCodecProRes422HQ)));
        assert([NSFileManager.defaultManager moveItemAtURL:file(@"prefix.mov") toURL:saved.segment(0) error:nil]);
        assert(saved.commit(kCMTimeZero, CMTimeMake(8,60), kCMTimeZero, false));
    }
}
CPP
python3 - "$PROBE" "$OLD" <<'PY'
import json, subprocess, sys

probe, old = sys.argv[1:]
W, H, N = 1280, 720, 8
fps = 24
ticks = N*60//fps
# Only genuine intermediate ticks: exclude exact originals and the final hold.
between = [k for k in range(ticks) if k*fps % 60 and k*fps < (N-1)*60]

def ff(*args):
    return subprocess.check_output(["ffmpeg", "-nostdin", "-v", "error", *args])

def make(name, filters, frames=N):
    # Translate by 64 pixels and rotate by about 5 degrees per source frame.
    scene = ("color=0x383838:s=2048x1536:r=24,drawgrid=w=77:h=53:t=10:c=0xeeeeee,"
             "drawgrid=w=173:h=129:t=6:c=0x888888,rotate=0.09*n:c=0x383838,"
             "crop=1280:720:80+64*n:380-24*n")
    ff("-f", "lavfi", "-i", scene + filters + ",format=yuv420p10le,"
       "setparams=range=tv:color_primaries=bt709:color_trc=bt709:colorspace=bt709", "-frames:v", str(frames),
       "-c:v", "libx265", "-preset", "fast", "-crf", "18", "-x265-params", "log-level=error:bframes=0",
       "-color_range", "tv", "-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "bt709",
       "-tag:v", "hvc1", "-movie_timescale", "60000", name+".mp4")

def box(x, y, w, h, color="black", enable="1"):
    return f",drawbox=x={x}:y={y}:w={w}:h={h}:c={color}:t=fill:enable='{enable}'"

def letter(enable="1"):
    return box(0,0,W,96,enable=enable) + box(0,H-96,W,96,enable=enable)

# Burn in HI only on frames 2..4. The changes straddle both early and late phases.
caption = "".join(box(x,y,w,h,"white","between(n,2,4)") for x,y,w,h in
                  [(576,640,16,48),(608,640,16,48),(592,656,16,16),(656,640,16,48),
                   (640,640,48,16),(640,672,48,16)])
make("wide", letter())
make("text", letter()+caption)
make("side", box(0,0,160,H)+box(W-160,0,160,H))
make("switch", letter("lt(n,4)"))
make("full", "")
# Preserve the exact decoded pixels of the lossy sources for the crop-only controls.
for name, rect in [("wide","1280:528:0:96"), ("side","960:720:160:0")]:
    ff("-i", name+".mp4", "-vf", "crop="+rect, "-c:v", "libx265", "-preset", "ultrafast",
       "-x265-params", "lossless=1:log-level=error:bframes=0", "-tag:v", "hvc1",
       "-movie_timescale", "60000", name+"-ref.mp4")

# A moving light near the top of a dark shot, between a fade-in and a bright pan.
# Hold the dark shot for longer than the crop confirmation time.
night_frames = 72
make("night", letter()+",fade=in:s=0:n=7"+box(0,0,W,H,enable="between(n,8,41)")+
     "[bg];color=0xeeeeee:s=80x32:r=24,drawgrid=w=16:h=16:t=4:c=0x777777[light];"
     "[bg][light]overlay=x=60+20*n:y=120:enable='between(n,8,41)'", night_frames)

def render(name, codec="hevc", scale=1, binary=probe, tag=""):
    path = f"{name}-{scale}{tag}." + ("mov" if codec == "prores" else "mp4")
    args = [binary, "--in", name+".mp4", "--out", path, "--fps", "60", "--codec", codec]
    if scale == 2:
        args += ["--height", "1440"]
    data = json.loads(subprocess.check_output(args, text=True))
    frames = night_frames if name == "night" else N
    assert data["input_frames"] == frames and data["output_frames"] == frames*60//fps, (name, data)
    if name == "night":
        assert 1 <= data["interpolation_areas"] <= 2, data
        return path
    if binary == probe:
        assert data["interpolation_areas"] == (2 if name == "switch" else 1), (name, data)
    expected = len(between)
    if name == "switch" and data["scene_cuts"] == 1:
        expected -= sum(k*fps//60 == 3 for k in between)
    assert data["generated_frames"] == expected, (name, data)
    return path

def hashes(path):
    rows = ff("-i", path, "-map", "0:v", "-f", "framemd5", "-").splitlines()
    return [r for r in rows if not r.startswith(b"#")]

def luma(path, width, height, count, side=False):
    # Transpose pillarboxes so the same checks cover every column of both sides.
    raw = ff("-i", path, "-vf", "extractplanes=y" + (",transpose=1" if side else ""),
             "-pix_fmt", "gray10le", "-fps_mode", "passthrough", "-f", "rawvideo", "-")
    pixels = memoryview(raw).cast("H")
    size = width*height
    assert len(pixels) == size*count, (path, len(pixels), size, count)
    return [pixels[i:i+size] for i in range(0,len(pixels),size)]

def edges(actual, ref, width, label):
    # A new 4x4 black patch where the crop-only export has visible texture is a failure.
    for end in (False, True):
        strip = width*32
        a, b = (actual[-strip:], ref[-strip:]) if end else (actual[:strip], ref[:strip])
        runs = [0]*width
        for row in range(32):
            across = 0
            for x in range(width):
                i = row*width+x
                runs[x] = runs[x]+1 if a[i] <= 80 and b[i] >= 160 else 0
                across = across+1 if runs[x] >= 4 else 0
                assert across < 4, (label, "black block", end, x, row)

def check(name, path, reference, scale=1):
    side = name == "side"
    w, h, pad = (H,W,160) if side else (W,H,96)
    src = luma(name+".mp4", w, h, N, side)
    out = luma(path, w*scale, h*scale, ticks, side)
    ref = luma(reference, w*scale, (h-2*pad)*scale, ticks, side)
    size, border = w*pad, w*pad*scale*scale
    if name == "wide":
        assert any(max(f[size-16*w:size]) > 68 or max(f[-size:-size+16*w]) > 68 for f in src), "No ringing in fixture"
    peak, checked = 0, 0
    # HEVC can ring next to the edge. ProRes checks the whole band, right up to the picture.
    margin = 16 if path.endswith(".mp4") else 0
    src_end = size - w*(margin//scale)
    dst_end = border - w*scale*margin
    for k in between:
        a, phase = divmod(k*fps,60)
        if name == "switch" and a >= 3:
            continue  # The transition pair and full-frame pairs have no common bars.
        nearest = src[a + (phase > 30)]
        for source, result in [(nearest[:src_end],out[k][:dst_end]), (nearest[-src_end:],out[k][-dst_end:])]:
            if name == "text" and max(source) > 512:
                # Compare every glyph pixel, including disappearance, without ignoring a subtitle box.
                assert all((v > 512) == (u > 512) for u,v in zip(source,result)), (name,k,"caption mask")
                lit = [abs(v-u) for u,v in zip(source,result) if u > 512]
                assert sum(lit) <= 4*len(lit), (name,k,"caption brightness")
                limit = max(u for u in source if u <= 512)+4
                value = max(v for u,v in zip(source,result) if u <= 512)
            else:
                limit, value = max(source)+4, max(result)
            assert value <= limit, (path,k,"bar peak",value,limit)
            peak = max(peak,value)
        edges(out[k][border:-border],ref[k],w*scale,(path,k))
        checked += 1
    assert checked
    if name == "switch":
        full = luma(full_path,W,H,ticks)
        for k in between:
            if k*fps//60 >= 4:
                edges(out[k],full[k],W,(name,k))
                for band in (out[k][:size],out[k][-size:]):
                    assert min(band) > 80 or sum(v > 160 for v in band) > size//2, (name,k,"missing full picture")
    print(path, "checked", checked, "interpolated pairs of bars, peak", peak, flush=True)

def check_motion(path):
    # Compare the light's centroid to both originals. Copying the nearer black band
    # would freeze the light on an endpoint instead of showing the intermediate positions.
    def centers(movie, count):
        raw = ff("-i", movie, "-vf", "crop=1280:48:0:112,extractplanes=y", "-pix_fmt", "gray10le",
                 "-fps_mode", "passthrough", "-f", "rawvideo", "-")
        values = memoryview(raw).cast("H")
        size = W*48
        assert len(values) == size*count
        def center(i):
            lit = [j%W for j,v in enumerate(values[i*size:(i+1)*size]) if v > 512]
            assert lit, (movie,i,"missing light")
            return sum(lit)/len(lit)
        return center
    src = centers("night.mp4", night_frames)
    dst = centers(path, night_frames*60//fps)
    # Check separately after one second, when an erroneous shrink would start copying the light.
    for start, end in [(9,33), (33,41)]:
        moving = total = 0
        for k in range(night_frames*60//fps):
            i, phase = divmod(k*fps,60)
            if not (start <= i < end and phase):
                continue
            left, right, made = src(i), src(i+1), dst(k)
            assert abs(right-left-20) < 1, (i,left,right)
            moving += left+2 < made < right-2
            total += 1
        assert moving*2 > total, (path,"dark motion",start,moving,total)
        print(path, "dark shot from frame", start, "intermediate positions", moving, "/", total, flush=True)

full_path = render("full")
before = hashes(render("full", binary=old, tag="-before"))
assert len(before) == ticks and before == hashes(full_path), "Unbarred frame hashes changed"
wide = render("wide-ref")
for name in ("wide", "text", "switch"):
    check(name, render(name), wide)
check("wide", render("wide","prores"), render("wide-ref","prores"))
side, cropped = render("side","prores"), render("side-ref","prores")
check("side", side, cropped)
ff("-i", side, "-frames:v", "8", "-c:v", "copy", "prefix.mov")
subprocess.run(["./seed"], check=True)
resumed = json.loads(subprocess.check_output([probe,"--in","side.mp4","--out","resumed.mov",
                                              "--codec","prores","--fps","60","--keep-progress"]))
assert resumed["interpolation_areas"] == 1, resumed
assert resumed["output_frames"] == ticks-8 and resumed["generated_frames"] == sum(k >= 8 for k in between), resumed
check("side", "resumed.mov", cropped)
check("wide", render("wide",scale=2), render("wide-ref",scale=2), 2)
check_motion(render("night"))
print("Offline bars passed, including", ticks, "unchanged unbarred frames.")
PY
