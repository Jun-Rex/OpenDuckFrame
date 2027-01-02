#!/bin/bash
# Real Mac: portrait and rotated movies get the size and the picture of the same movie lying down.
set -euo pipefail
ODF="${1:?usage: test_offline_portrait.sh ODF}"
ODF="$(cd "$(dirname "$ODF")" && pwd -P)/$(basename "$ODF")"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
export HOME="$WORK" CFFIXED_USER_HOME="$WORK"
cd "$WORK"
python3 - "$ODF" <<'PY'
import json, re, subprocess, sys

odf = sys.argv[1]

def ff(*args):
    return subprocess.run(["ffmpeg", "-nostdin", "-hide_banner", "-y", *args], check=True, capture_output=True, text=True).stderr

def call(*args, status=0):
    done = subprocess.run([odf, *args, "--json"], capture_output=True, text=True)
    assert done.returncode == status, (args, done.returncode, done.stdout, done.stderr)
    return [json.loads(line) for line in done.stdout.splitlines()][-1]

def shape(movie):
    out = json.loads(subprocess.check_output(["ffprobe", "-v", "error", "-count_packets", "-show_entries",
        "stream=codec_type,width,height,nb_read_packets,avg_frame_rate:stream_side_data=rotation", "-of", "json", movie]))
    video = next(s for s in out["streams"] if s["codec_type"] == "video")
    turn = next((abs(d["rotation"]) for d in video.get("side_data_list", []) if "rotation" in d), 0)
    size = (video["width"], video["height"])
    return (size[::-1] if turn == 90 else size, turn, int(video["nb_read_packets"]), video["avg_frame_rate"],
            sum(s["codec_type"] == "audio" for s in out["streams"]))

def psnr(movie, filters, reference):
    log = ff("-i", movie, "-i", reference, "-lavfi", f"[0:v]{filters},format=yuv420p10le[a];[1:v]format=yuv420p10le[b];[a][b]psnr", "-f", "null", "-")
    return [float(x) for x in re.search(r"PSNR y:(\S+) u:(\S+) v:(\S+)", log).groups()]

x264 = ["-c:v", "libx264", "-crf", "8", "-pix_fmt", "yuv420p", "-color_primaries", "bt709", "-color_trc", "bt709", "-colorspace", "bt709"]
for w, h, size, big in ((1920, 1080, "4k", (3840, 2160)), (1440, 1080, "4k", (2880, 2160)), (960, 540, "4k", (3840, 2160)),
                        (1280, 720, "1440p", (2560, 1440))):
    name = f"{w}x{h}"
    ff("-f", "lavfi", "-i", f"testsrc2=s={w}x{h}:r=24:d=0.5", "-f", "lavfi", "-i", "sine=d=0.5", *x264, "-c:a", "aac", f"{name}.mp4")
    # The same pixels turned upright, and the original with only a rotation written in the file.
    ff("-i", f"{name}.mp4", "-vf", "transpose=1", *x264, "-c:a", "copy", f"{name}-upright.mp4")
    ff("-display_rotation", "-90", "-i", f"{name}.mp4", "-c", "copy", f"{name}-phone.mp4")
    for movie in (name, f"{name}-upright"):
        ff("-i", f"{movie}.mp4", "-c", "copy", f"{movie}.mkv")
    for kind in ("mp4", "mkv"):
        call("export", f"{name}.{kind}", "--size", size, "--fps", "original", "--out", f"{name}-{kind}-big.mp4")
        assert shape(f"{name}-{kind}-big.mp4")[0] == big
    for kind in ("upright.mp4", "phone.mp4", "upright.mkv"):
        source, out = f"{name}-{kind}", f"{name}-{kind.replace('.', '-')}-big.mp4"
        assert call("info", source)["upscaled_sizes"][size] == list(big[::-1]), source
        call("export", source, "--size", size, "--fps", "original", "--out", out)
        seen = shape(out)
        assert seen[0] == big[::-1] and seen[1] == (90 if kind == "phone.mp4" else 0) and seen[2] == 12 and seen[4] == 1, (source, seen)
        # ffmpeg applies the rotation by itself, so both kinds reach the filter upright.
        luma, *chroma = psnr(out, "transpose=2", f"{name}-{kind[-3:]}-big.mp4")
        print(f"{source} {size}: {seen[0][0]}x{seen[0][1]}, luma {luma:.1f}, chroma {min(chroma):.1f} dB from the export lying down")
        # The system reader smooths the chroma of an MP4 along its rows, so turning the movie changes its colors a little.
        assert luma > 40 and min(chroma) > (40 if kind == "upright.mkv" else 30), source

# New pictures keep the brightness of the source pictures between them, also upright. A difference shows as flicker.
def levels(movie):
    return [float(x) for x in re.findall(r"YAVG=(\S+)", ff("-i", movie, "-vf", "signalstats,metadata=print", "-an", "-f", "null", "-"))]

# A white square moves across a ramp, which keeps the average the same. A picture that repeats gets no new ones.
ramp = "color=s={}:r=24:d=0.5,format=yuv420p,geq=lum='if(lt(abs(X-200-8*N),40)*lt(abs(Y-H/2),40),235,16+219*Y/H)':cb=128:cr=128"
pq = ["-c:v", "libx265", "-crf", "8", "-pix_fmt", "yuv420p10le", "-tag:v", "hvc1", "-x265-params",
      "log-level=error:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:range=limited"]
for size in ("1280x720", "720x1280"):
    for kind, codec in (("sdr", x264), ("pq", pq)):
        ff("-f", "lavfi", "-i", ramp.format(size), *codec, "ramp.mp4")
        call("export", "ramp.mp4", "--size", "original", "--fps", "60", "--out", "ramp-60.mp4", "--overwrite")
        seen = levels("ramp-60.mp4")
        # In steps of a ten-bit picture.
        print(f"{size} {kind}: brightness of {len(seen)} pictures within {max(seen) - min(seen):.2f}")
        assert len(seen) == 30 and max(seen) - min(seen) < 2, (size, kind, seen)

# New frames, sharpening and cleanup along with the size.
call("export", "1440x1080-upright.mp4", "--size", "4k", "--fps", "60", "--sharpen", "30", "--clean", "compression", "--out", "all.mp4")
assert shape("all.mp4") == ((2160, 2880), 0, 30, "60/1", 1), shape("all.mp4")
# A portrait movie that fills the size is left alone, and one too large for the model says so.
assert call("export", "1920x1080-upright-mp4-big.mp4", "--size", "4k", "--fps", "original")["reason"] == "nothing_to_do"
assert call("export", "1280x720-upright-mp4-big.mp4", "--size", "4k", status=1)["error"] == "unsupported_size"
print("Portrait exports passed.")
PY
