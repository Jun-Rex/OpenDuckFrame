#!/bin/bash
# Movies that leave out part of their color description, or give it with a number CoreVideo has no name for.
# --cpu only inspects them. The full run exports each one and needs Metal and both encoders.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
PROBE="$(bash "$ROOT/Scripts/build_offline_probe.sh" "$WORK/color-probe" | tail -1)"
xcrun clang++ -std=c++20 -fobjc-arc -mmacosx-version-min=14.0 -Wno-deprecated-declarations "$ROOT/Modules/VideoEnhancement/Tests/SPOfflineJoinedFixture.mm" \
  -framework Foundation -framework CoreMedia -framework AVFoundation -o "$WORK/join"
cd "$WORK"
python3 - "$PROBE" "$@" <<'PY'
import json, subprocess, sys
from concurrent.futures import ThreadPoolExecutor
from statistics import median

probe, cpu = sys.argv[1], sys.argv[2:] == ["--cpu"]
# Strong colors, because a wrong matrix barely moves a gray.
PATCHES = [(192, 32, 32), (32, 192, 32), (32, 32, 192), (192, 192, 32)]

def movie(*args):
    subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-y", *args], check=True)

def run(*args, error=None):
    result = subprocess.run([probe, *args], stdout=subprocess.PIPE, text=True)
    data = json.loads(result.stdout)
    assert result.returncode == int(error is not None) and data.get("error") == error, (args, data)
    return data

def fixture(name, primaries, transfer, matrix, size=(1280, 720), pixels="bt709"):
    w, h = size
    graph = ";".join(f"color=0x{r:02x}{g:02x}{b:02x}:s={w//4}x{h}:r=24:d=0.5,format=gbrp[{i}]" for i, (r, g, b) in enumerate(PATCHES))
    graph += (";[0][1][2][3]hstack=4,scale=out_color_matrix=" + pixels + ":out_range=tv,format=yuv420p,"
              f"setparams=range=tv:color_primaries={primaries}:color_trc={transfer}:colorspace={matrix}")
    movie("-f", "lavfi", "-i", graph, "-c:v", "libx264", "-qp", "4", name)

def verify(path):
    """Checks what a player shows, going by the tags in the file: the middle of each patch in the first and last picture."""
    stream = json.loads(subprocess.check_output(["ffprobe", "-v", "error", "-select_streams", "v", "-show_streams", "-of", "json", path]))["streams"][0]
    tags = [stream.get(k) for k in ("color_primaries", "color_transfer", "color_space")]
    assert None not in tags and U not in tags, (path, tags)
    w, h = stream["width"], stream["height"]
    raw = subprocess.check_output(["ffmpeg", "-v", "error", "-i", path, "-vf", "scale=out_range=pc,format=rgb24", "-f", "rawvideo", "-"])
    pictures = [raw[i:i+w*h*3] for i in range(0, len(raw), w*h*3)]
    for picture in (pictures[0], pictures[-1]):
        for i, color in enumerate(PATCHES):
            at = [3 * (h//2*w + (2*i+1)*w//8 + x) for x in range(-8, 8)]
            shown = [median(picture[p+c] for p in at) for c in range(3)]
            assert all(abs(a - b) <= 6 for a, b in zip(color, shown)), (path, tags, color, shown)

HD, SD = (1280, 720), (720, 576)
B, U = "bt709", "unknown"
R709, NTSC, PAL = "ITU_R_709_2", "SMPTE_C", "EBU_3213"
R601, R240 = "ITU_R_601_4", "SMPTE_240M_1995"
# name: tags in the file, size, matrix of the pixels, what the export has to understand
cases = {
    "all": (B, B, B, HD, "bt709", [R709, R709, R709]),
    "no-primaries": (U, B, B, HD, "bt709", [R709, R709, R709]),
    "no-transfer": (B, U, B, HD, "bt709", [R709, R709, R709]),
    "no-matrix": (B, B, U, HD, "bt709", [R709, R709, R709]),
    "only-primaries": (B, U, U, HD, "bt709", [R709, R709, R709]),
    "only-transfer": (U, B, U, HD, "bt709", [R709, R709, R709]),
    "only-matrix": (U, U, B, HD, "bt709", [R709, R709, R709]),
    "only-ntsc-primaries": ("smpte170m", U, U, HD, "bt709", [NTSC, R709, R709]),
    "none": (U, U, U, HD, "bt709", [R709, R709, R709]),
    "none-sd": (U, U, U, SD, "bt601", [NTSC, R709, R601]),
    "none-wide-sd": (U, U, U, (1024, 576), "bt601", [NTSC, R709, R601]),
    "none-small": (U, U, U, (640, 480), "bt601", [NTSC, R709, R601]),
    # Browsers record HD video like this. 5 and 6 are the same matrix, and only 6 has a CoreVideo name.
    "only-pal-matrix": (U, U, "bt470bg", HD, "bt601", [R709, R709, R601]),
    "pal-matrix-primaries": (B, U, "bt470bg", HD, "bt601", [R709, R709, R601]),
    "pal-matrix-transfer": (U, B, "bt470bg", HD, "bt601", [R709, R709, R601]),
    "pal": ("bt470bg", B, "bt470bg", SD, "bt601", [PAL, R709, R601]),
    "pal-gamma28": ("bt470bg", "bt470bg", "bt470bg", SD, "bt601", [PAL, R709, R601]),
    "only-ntsc-matrix": (U, U, "smpte170m", HD, "bt601", [R709, R709, R601]),
    "240m": ("smpte240m", "smpte240m", "smpte240m", HD, "smpte240m", [NTSC, R240, R240]),
}
def check(name):
    primaries, transfer, matrix, size, pixels, expected = cases[name]
    source = name + ".mp4"
    fixture(source, primaries, transfer, matrix, size, pixels)
    info = run("--info", source)
    assert info["dynamic_range"] == "sdr" and info["colors"] == expected, (name, info["colors"], expected)
    if cpu: return
    # With and without checkpoints, in both formats, and with pictures the encoder gets as they were decoded.
    for out, args in [("-plain.mp4", ["--height", "1440"]), ("-kept.mp4", ["--height", "1440", "--keep-progress"]),
                      (".mov", ["--height", "1440", "--codec", "prores"]), ("-clean.mp4", ["--decompress"])]:
        # VideoToolbox has no conversion to 240M, which ProRes needs.
        refused = 20 if name == "240m" and out == ".mov" else None
        run("--in", source, "--out", name + out, *args, error=refused)
        if not refused: verify(name + out)

# Core ML keeps its compiled models by program name. Let one export fill that cache before others read it.
check("all")
with ThreadPoolExecutor(4) as pool:
    list(pool.map(check, cases))

# The same numbers in a Matroska file mean the same.
movie("-i", "only-pal-matrix.mp4", "-c", "copy", "pal.mkv")
assert run("--info", "pal.mkv")["colors"] == [R709, R709, R601]

# A matrix without an equivalent can be inspected but not encoded, and the folder is not to blame.
for matrix in ["ycgco", "bt2020c"]:
    fixture(matrix + ".mp4", B, B, matrix)
    run("--info", matrix + ".mp4")
    if not cpu:
        for name, args in [("refused.mp4", []), ("refused.mp4", ["--keep-progress"]), ("refused.mov", ["--codec", "prores"])]:
            run("--in", matrix + ".mp4", "--out", name, "--height", "1440", *args, error=20)

# Each part of a joined movie is read by its own matrix, also when the system would guess another.
for first, second in [("only-pal-matrix", "all"), ("all", "only-pal-matrix"), ("only-transfer", "all"), ("all", "only-transfer")]:
    path = f"{first}+{second}.mov"
    subprocess.run(["./join", first+".mp4", path, "0", "0.25", f"+{second}.mp4", "0", "0.25"], check=True)
    run("--info", path)
    if not cpu:
        run("--in", path, "--out", path+".mp4", "--height", "1440")
        verify(path+".mp4")
print(f"Offline color descriptions passed: {len(cases)} {'inspected' if cpu else 'exported in four ways'}.")
PY
