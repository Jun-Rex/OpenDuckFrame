#!/bin/bash
# Exports animation drawn on twos and threes with the real frame rate converter. Needs macOS 15.4 on a real Mac.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
# --cpu checks just the P010 drawing detector, including crops and partial tiles.
xcrun clang++ -std=c++20 -O2 -fobjc-arc -Wall -Wextra \
  "$ROOT/Modules/VideoEnhancement/Tests/SPOfflineDrawingTests.mm" \
  -framework Foundation -framework CoreVideo -framework CoreGraphics -o "$WORK/drawings"
"$WORK/drawings"
if [[ "${1:-}" == --cpu ]]; then exit 0; fi
PROBE="$(bash "$ROOT/Scripts/build_offline_probe.sh" "$WORK/probe" | tail -1)"
cd "$WORK"
python3 - "$PROBE" <<'PY'
import json, subprocess, sys
W, H = 640, 360

def movie(name, positions, crf):
    # A textured card slides over a still background. Each entry is the card's left edge in one 24 fps picture.
    with subprocess.Popen(["ffmpeg", "-nostdin", "-v", "error", "-y", "-f", "rawvideo", "-pix_fmt", "gray", "-s", f"{W}x{H}", "-r", "24", "-i", "-",
                           "-c:v", "libx264", "-crf", str(crf), "-pix_fmt", "yuv420p", "-colorspace", "bt709", "-color_primaries", "bt709",
                           "-color_trc", "bt709", name], stdin=subprocess.PIPE) as p:
        back = [bytes(60 + (x//40 + y//40) % 2*24 for x in range(W)) for y in range(H)]
        # Blobs of different sizes. A repeating pattern would match itself at the wrong distance.
        spots = [(18, 22, 9), (50, 14, 6), (80, 30, 12), (30, 56, 14), (66, 62, 8), (88, 82, 7), (14, 86, 10), (48, 88, 5)]
        card = [bytes(170 if any((i-a)**2 + (j-b)**2 < r*r for a, b, r in spots) else 230 for i in range(100)) for j in range(100)]
        for x in positions:
            p.stdin.write(b"".join(row[:x] + card[y-130] + row[x+100:] if 130 <= y < 230 else row for y, row in enumerate(back)))
        p.stdin.close()
        assert p.wait() == 0

def centres(name):
    raw = subprocess.run(["ffmpeg", "-v", "error", "-i", name, "-pix_fmt", "gray", "-f", "rawvideo", "-"], check=True, capture_output=True).stdout
    found = []
    for at in range(0, len(raw), W*H):
        row = raw[at + 180*W: at + 181*W]
        bright = [x for x, v in enumerate(row) if v > 150]
        found.append((bright[0] + bright[-1]) / 2 if bright else None)
    return found

def export(source, *args, track_card=True):
    out = "out.mp4"
    result = subprocess.run([sys.argv[1], "--in", source, "--out", out, *args], stdout=subprocess.PIPE, text=True)
    assert result.returncode == 0, result.stdout
    frames = centres(out)
    if track_card:
        missing = [i for i, value in enumerate(frames) if value is None]
        assert not missing, (source, args, "missing card at output frames", missing)
    return frames, json.loads(result.stdout)

for hold, crf in [(2, 12), (3, 12), (2, 30)]:
    drawings = [60 + 12*hold*i for i in range(24 // hold)]
    movie("drawn.mp4", [x for x in drawings for _ in range(hold)], crf)
    plain, _ = export("drawn.mp4", "--fps2x")
    smooth, stats = export("drawn.mp4", "--fps2x", "--animation")
    assert len(plain) == len(smooth) == 48, (len(plain), len(smooth))
    steps = lambda c: [round(b - a, 1) for a, b in zip(c, c[1:2*(24 - hold) + 1])]
    still = sum(s < 1 for s in steps(plain))
    print(f"held {hold}, crf {crf}: steps before {steps(plain)[:8]} after {steps(smooth)[:8]}")
    # 24 pixels per drawing over 2*hold output pictures is 6 each. Nothing may stop or jump on the way.
    assert still > len(steps(plain)) / 3, "The fixture must stutter without the option"
    assert all(3 <= s <= 9 for s in steps(smooth)), steps(smooth)
    fixed, _ = export("drawn.mp4", "--fps", "60", "--animation")
    assert len(fixed) == 60 and all(b >= a - 1 for a, b in zip(fixed, fixed[1:])), fixed

# A pose held for half a second rests until the source moves, instead of creeping towards the next one.
movie("pose.mp4", [60]*12 + [100]*12, 12)
rest, _ = export("pose.mp4", "--fps2x", "--animation")
assert all(abs(c - rest[0]) < 1 for c in rest[:23]) and all(abs(c - rest[-1]) < 1 for c in rest[24:]), rest
# A one-frame orange flash on a gray background with exactly the same luma.
# At 2x, source frame 1 still needs to be orange in output frame 2.
flash = "eq(N,1)*between(X,136,183)*between(Y,66,113)"
pattern = (f"nullsrc=s={W}x{H}:r=24:d=0.5,format=yuv420p,"
           f"geq=lum=128:cb='if({flash},88,128)':cr='if({flash},188,128)'")
subprocess.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", pattern, "-c:v", "libx264", "-qp", "0",
                "-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "bt709", "flash.mp4"], check=True)
export("flash.mp4", "--fps2x", "--animation", track_card=False)
rgb = subprocess.check_output(["ffmpeg", "-v", "error", "-i", "out.mp4", "-vf", "crop=32:32,scale=1:1:flags=area",
                               "-pix_fmt", "rgb24", "-fps_mode", "passthrough", "-f", "rawvideo", "-"])
assert len(rgb) == 24*3 and rgb[6] - rgb[8] > 100 and abs(rgb[0] - rgb[2]) < 10, rgb[:15]
print("Offline animation export passed.")
PY
