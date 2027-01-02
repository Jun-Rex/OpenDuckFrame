#!/bin/bash
# --cpu exercises inspection and decoder admission without Metal or a hardware encoder.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
PROBE="$(bash "$ROOT/Scripts/build_offline_probe.sh" "$WORK/probe" | tail -1)"
xcrun clang++ -std=c++20 -fobjc-arc -mmacosx-version-min=14.0 "$ROOT/Modules/VideoEnhancement/Tests/SPOfflineResumeFixture.mm" \
  -framework Foundation -framework CoreMedia -o "$WORK/fixture"
xcrun clang++ -std=c++20 -fobjc-arc -mmacosx-version-min=14.0 -Wno-deprecated-declarations "$ROOT/Modules/VideoEnhancement/Tests/SPOfflineJoinedFixture.mm" \
  -framework Foundation -framework CoreMedia -framework AVFoundation -o "$WORK/join"
if [[ "${1:-}" != --cpu ]]; then
  xcrun clang++ -std=c++20 -fobjc-arc -mmacosx-version-min=15.4 -Wall -Wextra \
    "$ROOT/Modules/VideoEnhancement/Tests/SPOfflineHDRFRCTests.mm" -framework Foundation -framework VideoToolbox \
    -framework CoreVideo -framework CoreMedia -o "$WORK/frc"
  "$WORK/frc"
fi
export SVT_LOG=1
cd "$WORK"
python3 - "$PROBE" "$@" <<'PY'
import json, struct, subprocess, sys
from pathlib import Path
from statistics import median
from fractions import Fraction

probe = sys.argv[1]
cpu = sys.argv[2:] == ["--cpu"]
def movie(*args):
    subprocess.run(["ffmpeg", "-nostdin", "-v", "error", *args], check=True)

def run(*args, error=None):
    result = subprocess.run([probe, *args], stdout=subprocess.PIPE, text=True)
    data = json.loads(result.stdout)
    print(*args, data.get("message", data.get("dynamic_range", "ok")), flush=True)
    assert result.returncode == int(error is not None) and data.get("error") == error, data
    return data

def fixture(name, transfer, depth=10, tags=None, nits=1000, display="G(13250,34500)B(7500,3000)R(34000,16000)"):
    # Six constant patches, a full-width ramp and a moving bar in the lower half.
    levels = [64, 152, 328, 509, 723, 940]
    y = str(levels[-1])
    for i in range(5, 0, -1):
        y = f"if(lt(X,{i}*W/6),{levels[i-1]},{y})"
    y = f"if(lt(Y,H/2),{y},if(lt(Y,3*H/4),64+876*X/W,if(lt(abs(X-100-N*24),48),810,180)))"
    tags = tags or f"setparams=range=tv:color_primaries=bt2020:color_trc={transfer}:colorspace=bt2020nc"
    graph = ("nullsrc=s=1280x720:r=30,format=yuv420p10le,"
             f"geq=lum='{y}':cb='if(between(X,W/3,W/2),600,512)':cr='if(between(X,W/3,W/2),400,512)',"
             + ("format=yuv420p," if depth == 8 else "") + tags)
    options = "log-level=error:lossless=1"
    if name not in ("hlg", "linear", "eight"):
        options += f":master-display={display}WP(15635,16450)L({nits}0000,50):max-cll=1000,400"
    movie("-f", "lavfi", "-i", graph, "-frames:v", "12", "-c:v", "libx265", "-preset", "ultrafast",
          "-x265-params", options, "-tag:v", "hvc1", name+".mp4")
    movie("-i", name+".mp4", "-c", "copy", name+".mkv")

for name, transfer in [("hdr10", "smpte2084"), ("hlg", "arib-std-b67"), ("hlgstatic", "arib-std-b67")]:
    fixture(name, transfer)
    for ext in [".mp4", ".mkv"]:
        data = run("--info", name+ext)
        assert data["dynamic_range"] == ("hdr10" if name == "hdr10" else "hlg") and not data["drops_dynamic_metadata"]
        assert data["supports_decompress"] and not data["assumes_pq"]
        assert data["mastering_display"] == ("" if name == "hlg" else "33c286c41d4c0bb884d03e803d1340420098968000000032")
        assert data["content_light"] == ("" if name == "hlg" else "03e80190")
        pictures = run("--decode-hdr", name+ext)["pictures"]
        assert len(pictures) == 12
        for i, picture in enumerate(pictures):
            assert picture["codes"] == [64, 152, 328, 509, 723, 940, 600, 400], picture
            assert abs(picture["pts"] - i/30) < 1e-6, picture
# HDR10 metadata without a transfer function is HDR10. The same metadata proves nothing when the movie names
# another transfer function, has eight bits or was graded on a dim or BT.709 display.
bare = "setparams=range=tv"
bt709 = "G(15000,30000)B(7500,3000)R(32000,16500)"
for name, depth, tags, nits, pq in [("bare", 10, bare, 1000, True), ("bare2020", 10, bare+":color_primaries=bt2020:colorspace=bt2020nc", 1000, True),
                                    ("named", 10, bare+":color_primaries=bt709:color_trc=bt709:colorspace=bt709", 1000, False),
                                    ("bare8", 8, bare, 1000, False), ("dim", 10, bare, 300, False), ("narrow", 10, bare, 1000, False)]:
    fixture(name, None, depth, tags, nits, **({"display": bt709} if name == "narrow" else {}))
    for ext in [".mp4", ".mkv"]:
        data = run("--info", name+ext)
        assert data["assumes_pq"] == pq and data["dynamic_range"] == ("hdr10" if pq else "sdr"), data
        if pq:
            assert data["mastering_display"] == "33c286c41d4c0bb884d03e803d1340420098968000000032" and data["content_light"] == "03e80190"
            assert [p["codes"] for p in run("--decode-hdr", name+ext)["pictures"]] == [[64, 152, 328, 509, 723, 940, 600, 400]] * 12
# A joined movie is not taken for PQ when another part names colors of its own. The container tells, or else
# the parameter sets, which only AVFoundation reads for every part.
fixture("narrowed", None, 10, bare+":color_primaries=bt709:colorspace=bt709")
for other in ["bare", "named", "narrowed"]:
    Path("parts.mov").unlink(missing_ok=True)
    subprocess.run(["./join", "bare.mp4", "parts.mov", "0", "0.2", f"+{other}.mp4", "0", "0.2"], check=True)
    assert run("--info", "parts.mov")["assumes_pq"] == (other == "bare"), other
    Path("untold.mov").write_bytes(Path("parts.mov").read_bytes().replace(b"colr", b"free"))
    info = run("--info", "untold.mov", error=None if other == "bare" else 19)
    assert other != "bare" or info["assumes_pq"], info
for name, transfer, depth, code in [("linear", "linear", 10, 16), ("eight", "smpte2084", 8, 17)]:
    fixture(name, transfer, depth)
    for ext in [".mp4", ".mkv"]:
        run("--info", name+ext, error=code)

movie("-f", "lavfi", "-i", "nullsrc=s=320x180:r=24,format=yuv420p10le,"
      "geq=lum='if(lt(X,W/3),0,if(lt(X,2*W/3),512,1023))':cb=0:cr=1023,"
      "setparams=range=full:color_primaries=bt2020:color_trc=smpte2084:colorspace=bt2020nc",
      "-c:v", "libx265", "-x265-params", "log-level=error:lossless=1", "-tag:v", "hvc1", "-frames:v", "2", "full.mp4")
movie("-i", "full.mp4", "-c", "copy", "full.mkv")
for path in ["full.mp4", "full.mkv"]:
    assert run("--decode-hdr", path)["pictures"][0]["codes"] == [64, 64, 502, 502, 940, 940, 64, 960]

# Configuration records only. No Dolby Vision reconstruction or RPU generation.
for name, profile, base in [("hdr10", 4, 2), ("hdr10", 7, 6), ("hdr10", 5, 0), ("hdr10", 8, 1), ("hlg", 8, 4)]:
    data = bytearray(Path(name+".mp4").read_bytes())
    end = data.index(b"hvcC")
    record = struct.pack(">I4sBBHB19x", 32, b"dvcC" if profile < 8 else b"dvvC",
                         1, 0, (profile << 9) | (6 << 3) | (7 if profile in (4, 7) else 5), base << 4)
    for tag in [b"moov", b"trak", b"mdia", b"minf", b"stbl", b"stsd", b"hvc1"]:
        pos = data.rindex(tag, 0, end) - 4
        n = int.from_bytes(data[pos:pos+4], "big")
        data[pos:pos+4] = (n + len(record)).to_bytes(4, "big")
    data[pos+n:pos+n] = record
    stem = f"dv{profile}{base}"
    Path(stem+".mp4").write_bytes(data)
    movie("-i", stem+".mp4", "-strict", "unofficial", "-c", "copy", stem+".mkv")
    for ext in [".mp4", ".mkv"]:
        if profile != 8:  # A P5 configuration alone has no matrix for reconstruction.
            run("--info", stem+ext, error=15)
        else:
            info = run("--info", stem+ext)
            assert not info["drops_dynamic_metadata"] and info["dynamic_range"] == name
            assert not info["dolby_vision"] and not info["drops_prores"]

# Replace x265's unregistered SEI with a single-window ST 2094-40 message and filler.
data = bytearray(Path("hdr10.mp4").read_bytes())
pos = data.index(b"\x4e\x01\x05\xff\xff")
size = int.from_bytes(data[pos-4:pos], "big")
payload = bytes.fromhex("b5003c0001040144c4b4003e801f400fa001f4001400")
sei = bytes([78, 1, 4, len(payload)]) + payload
room = size - len(sei) - 1
padding = room - 2 - (room-2)//256
sei += bytes([3]) + b"\xff"*(padding//255) + bytes([padding%255]) + b"\xff"*padding + b"\x80"
assert len(sei) == size
data[pos:pos+size] = sei
Path("plus.mp4").write_bytes(data)
movie("-i", "plus.mp4", "-c", "copy", "plus.mkv")
for path in ["plus.mp4", "plus.mkv"]:
    info = run("--info", path)
    assert info["hdr10_plus"] and info["drops_prores"] and not info["drops_dynamic_metadata"]

# Static metadata that changes, or dynamic metadata that starts late, must not end an export halfway.
later = Path("hdr10.mp4").read_bytes()
light = bytes([0x90, 4]) + struct.pack(">HH", 1000, 400)
assert later.count(light) >= 1
Path("brighter.mp4").write_bytes(later.replace(light, bytes([0x90, 4]) + struct.pack(">HH", 4000, 900)))
for name in ["brighter", "plus"]:
    Path("list.txt").write_text(f"file 'hdr10.mp4'\nfile '{name}.mp4'\n")
    movie("-f", "concat", "-i", "list.txt", "-c", "copy", "-tag:v", "hvc1", "late.mp4", "-y")
    info = run("--info", "late.mp4")
    assert info["content_light"] == "03e80190" and not info["drops_dynamic_metadata"], info
    assert len(run("--decode-hdr", "late.mp4")["pictures"]) == 24

# Wherever a movie with open GOPs is entered, the first picture is the one asked for.
movie("-f", "lavfi", "-i", "nullsrc=s=320x180:r=30,format=yuv420p10le,geq=lum='64+4*N':cb=512:cr=512,"
      "setparams=range=tv:color_primaries=bt2020:color_trc=smpte2084:colorspace=bt2020nc", "-frames:v", "96", "-c:v", "libx265",
      "-x265-params", "log-level=error:lossless=1:open-gop=1:keyint=24:min-keyint=24:scenecut=0:bframes=4:b-adapt=0", "-tag:v", "hvc1", "open.mp4")
movie("-i", "open.mp4", "-c", "copy", "open.mkv")
for path in ["open.mp4", "open.mkv"]:
    for i in range(40, 76):
        pictures = json.loads(subprocess.check_output([probe, "--decode-hdr", path, str(i/30)]))["pictures"]
        assert [round(p["pts"]*30) for p in pictures] == list(range(i, 96)), (path, i, pictures[0])
        assert pictures[0]["codes"][0] == 64 + 4*i, (path, i, pictures[0])

for codec, options, ext in [("libsvtav1", ["-preset", "12"], ".webm"),
                            ("libvpx-vp9", ["-speed", "6"], ".webm"),
                            ("prores_ks", ["-profile:v", "3"], ".mov")]:
    fmt = "yuv422p10le" if ext == ".mov" else "yuv420p10le"
    movie("-i", "hlg.mp4", "-vf", f"scale=320:180,format={fmt},setparams=range=tv:color_primaries=bt2020:color_trc=arib-std-b67:colorspace=bt2020nc",
          "-frames:v", "3", "-c:v", codec, *options, codec+ext)
    other = ".mkv" if ext == ".mov" else ".mp4"
    movie("-i", codec+ext, "-c", "copy", codec+other)
    for path in [codec+ext, codec+other]:
        assert run("--info", path)["dynamic_range"] == "hlg"
        assert len(run("--decode-hdr", path)["pictures"]) == 3

movie("-i", "hlg.mp4", "-vf", "format=yuv420p,setparams=color_primaries=bt709:color_trc=bt709:colorspace=bt709",
      "-c:v", "libx264", "-crf", "10", "sdr.mp4")
info = run("--info", "sdr.mp4")
assert info["dynamic_range"] == "sdr" and not info["drops_dynamic_metadata"]
# A picture this decoder can't read says nothing about HDR unless the container does.
for name, error in [("hlg", 17), ("sdr", None)]:
    if name == "sdr":
        movie("-i", "sdr.mp4", "-c:v", "libx265", "-x265-params", "log-level=error", "-tag:v", "hvc1", "hevc.mp4")
    data = bytearray(Path("hevc.mp4" if name == "sdr" else "hlg.mp4").read_bytes())
    start = data.index(b"mdat") + 4
    end = start - 8 + int.from_bytes(data[start-8:start-4], "big")
    data[start:end] = bytes(end - start)
    Path("broken.mp4").write_bytes(data)
    info = run("--info", "broken.mp4", error=error)
    assert error or info["dynamic_range"] == "sdr", info

def inspect(path):
    result = json.loads(subprocess.check_output(["ffprobe", "-v", "error", "-show_streams", "-show_frames",
                                                 "-select_streams", "v:0", "-of", "json", path]))
    stream, frames = result["streams"][0], result["frames"]
    metadata = {}
    for item in [stream, *frames]:
        for side in item.get("side_data_list", []):
            kind = side["side_data_type"]
            if kind in ("Mastering display metadata", "Content light level metadata"):
                values = {k: Fraction(v) for k, v in side.items() if k != "side_data_type"}
                assert metadata.setdefault(kind, values) == values, (path, side)
            assert "DOVI" not in kind and "HDR10+" not in kind, (path, side)
    return stream, [int(f["pts"])*Fraction(stream["time_base"]) for f in frames], metadata

# An ordinary 10-bit SDR movie with audio first and a leading empty edit.
# Track zero must not be used for video just because inspection succeeded.
movie("-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=25:duration=1",
      "-pix_fmt", "yuv420p10le", "-color_primaries", "bt709", "-color_trc", "bt709", "-colorspace", "bt709",
      "-c:v", "libx265", "-preset", "ultrafast", "-x265-params", "log-level=error", "-tag:v", "hvc1",
      "-video_track_timescale", "90000", "plain.mp4")
movie("-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo:d=1.042", "-itsoffset", "0.042", "-i", "plain.mp4",
      "-map", "0:a", "-map", "1:v", "-c:a", "aac", "-c:v", "copy", "-video_track_timescale", "90000",
      "-tag:v", "hev1", "offset.mp4")
assert not run("--info", "plain.mp4")["hev1_video"]
info = run("--info", "offset.mp4")
assert info["hev1_video"] and info["audio_tracks"] == 1 and info["dynamic_range"] == "sdr"
video, source_pts, _ = inspect("offset.mp4")
assert video["index"] == 1 and source_pts[0] == Fraction(42, 1000)

# Exercise the production mux and pre-publication checks without a hardware encoder.
movie("-stream_loop", "9", "-i", "hdr10.mp4", "-c", "copy", "-tag:v", "hvc1", "long.mp4")
for name in ["hdr10", "hlg"]:
    movie("-stream_loop", "4", "-i", name+".mp4", "-c", "copy", "-tag:v", "hvc1", "part-"+name+".mov")
    target = Path("recovered-"+name+".mp4").absolute()
    segment = "part-"+name+".mov"
    subprocess.run(["./fixture", Path("long.mp4").absolute(), target, segment, segment], check=True)
    stats = run("--in", str(Path("long.mp4").absolute()), "--out", str(target), "--seconds", "4",
                "--keep-progress", error=19 if name == "hlg" else None)
    assert stats["input_frames"] == 0
    if name == "hlg":
        assert not target.exists()
    else:
        stream, pts, tags = inspect(target)
        assert tags == inspect("hdr10.mp4")[2] and len(tags) == 2
        assert pts == [Fraction(i, 30) for i in range(120)]
movie("-i", "part-hdr10.mov", "-c:v", "prores_ks", "-profile:v", "3", "-pix_fmt", "yuv422p10le", "part-prores.mov")
target = Path("recovered-prores.mov").absolute()
subprocess.run(["./fixture", Path("long.mp4").absolute(), target, "part-prores.mov", "part-prores.mov"], check=True)
run("--in", str(Path("long.mp4").absolute()), "--out", str(target), "--seconds", "4", "--codec", "prores", "--keep-progress")
stream, pts, tags = inspect(target)
assert tags == inspect("hdr10.mp4")[2] and pts == [Fraction(i, 30) for i in range(120)]
print("Offline HDR inspection, P010 decode and mux recovery passed.")
if cpu:
    sys.exit(0)

# Both sides of Try 10 Seconds must be playable. Keep AAC at time zero,
# the original video delay and the first eligible tick of the 60 Hz grid.
for name, extras, pts in [("compare", [], [t for t in source_pts if t < 1]),
                          ("dual", ["--height", "1440", "--fps", "60"], [Fraction(i, 60) for i in range(3, 60)])]:
    path = name + ".mp4"
    stats = run("--in", "offset.mp4", "--out", path, "--seconds", "1", *extras)
    out, shown, _ = inspect(path)
    assert shown == pts and stats["output_frames"] == len(pts), (name, shown)
    assert out["codec_tag_string"] == "hvc1" and out["pix_fmt"] == "yuv420p10le" and out["color_space"] == "bt709"
    assert out["height"] == (1440 if extras else 720) and bool(stats["generated_frames"]) == bool(extras)
    audio = json.loads(subprocess.check_output(["ffprobe", "-v", "error", "-select_streams", "a",
        "-show_streams", "-of", "json", path]))["streams"]
    assert len(audio) == 1 and audio[0]["codec_name"] == "aac" and float(audio[0]["start_time"]) == 0
    assert abs(float(audio[0]["duration"])-1) < .025

def patches(path, width, height):
    # Decode without RGB conversion. Sample the interior of each patch on every plane.
    # swscale repeats high bits when it widens 8-bit codes (235 becomes 943, not 940), so widen them here.
    eight = path.startswith("sdr")
    cmd = ["ffmpeg", "-v", "error", "-xerror", "-i", path, "-pix_fmt", "yuv420p" if eight else "yuv420p10le", "-f", "rawvideo", "-"]
    size = width*height*3//(2 if eight else 1)
    with subprocess.Popen(cmd, stdout=subprocess.PIPE) as child:
        while raw := child.stdout.read(size):
            assert len(raw) == size
            planes = [4*v for v in raw] if eight else memoryview(raw).cast("H")
            values = []
            for offset, w, h in [(0, width, height), (width*height, width//2, height//2),
                                 (5*width*height//4, width//2, height//2)]:
                for i in range(6):
                    start = offset + h//4*w + (2*i+1)*w//12
                    values.append([planes[start+y*w+x] for y in range(-8, 8) for x in range(-8, 8)])
            yield values
        assert child.wait() == 0

def verify(source, path, fps, height, slow=1):
    original, _, meta = inspect(source)
    output, pts, tags = inspect(path)
    assert output["pix_fmt"] == ("yuv422p10le" if path.endswith(".mov") else "yuv420p10le"), output
    assert output["codec_name"] == ("prores" if path.endswith(".mov") else "hevc")
    if path.endswith(".mov"):
        assert output["profile"] == "HQ"
    assert output["height"] == height and output["width"] == height*16//9
    for key in ["color_primaries", "color_transfer", "color_space", "color_range"]:
        assert output[key] == original[key], (path, key, output[key], original[key])
    assert tags == meta, (path, tags, meta)
    assert pts == [Fraction(i, fps) for i in range(12*slow*fps//30)], (path, pts)
    reference = list(patches(source, 1280, 720))
    assert len(reference) == 12
    if not source.startswith("sdr"):
        assert [median(v) for v in reference[0][:6]] == [64, 152, 328, 509, 723, 940]
    count = 0
    for i, actual in enumerate(patches(path, output["width"], height)):
        count += 1
        source_index = i*30//(fps*slow)
        generated = i*30 % (fps*slow) != 0
        for j, (a, b) in enumerate(zip(reference[source_index], actual)):
            error = median(abs(x-y) for x, y in zip(a, b))
            # The export widens 8-bit codes the way VideoToolbox does, up to four 10-bit codes away.
            assert error <= (4 if source.startswith("sdr") else 2), (path, i, "generated" if generated else "original", j, error)
        if not source.startswith("sdr"):
            assert median(actual[5]) >= median(reference[source_index][5]), (path, i, "peak", median(actual[5]))
    assert count == len(pts)

for name in ["hdr10", "hlg", "hlgstatic"]:
    for ext in [".mp4", ".mkv"]:
        src = name+ext
        for mode, fps, height, args in [("scale", 30, 1440, ["--height", "1440"])] if name == "hlgstatic" else [
            ("frc", 60, 720, ["--fps", "60"]),
            ("scale", 30, 1440, ["--height", "1440"]),
            ("both", 120, 2160, ["--height", "2160", "--fps", "120", "--keep-progress"]),
            ("prores", 60, 1440, ["--codec", "prores", "--height", "1440", "--fps2x", "--keep-progress"]),
            ("slow", 30, 720, ["--slow", "2"])]:
            path = src+"-"+mode+(".mov" if mode == "prores" else ".mp4")
            stats = run("--in", src, "--out", path, *args)
            if mode != "scale":
                assert stats["generated_frames"] > 0 and stats["scene_cuts"] == 0, stats
            verify(src, path, fps, height, 2 if mode == "slow" else 1)
# Both cleanups keep HDR levels, colors and metadata. An untagged movie comes out like its tagged twin.
for src, base in [("hdr10.mp4", "hdr10.mp4"), ("hlg.mkv", "hlg.mkv"), ("bare.mp4", "hdr10.mp4"), ("bare.mkv", "hdr10.mkv")]:
    for flag in ["--decompress"] + ["--denoise"] * run("--info", src)["supports_denoise"]:
        path = "clean-"+src+flag+".mp4"
        run("--in", src, "--out", path, flag, "--fps", "60", "--keep-progress")
        verify(base, path, 60, 720)
for src, base in [("dv81.mp4", "hdr10.mp4"), ("dv84.mkv", "hlg.mkv"), ("plus.mp4", "hdr10.mp4")]:
    path = "base-"+src+".mp4"
    run("--in", src, "--out", path, "--fps2x")
    verify(base, path, 60, 720)
# Movies joined from several parts keep every picture once and in order, whole or from any point.
def positions(path):
    # Where the moving bar is says which picture of the source this was.
    raw = subprocess.check_output(["ffmpeg", "-v", "error", "-i", path, "-vf", "crop=1280:2:0:630", "-pix_fmt", "gray10le", "-f", "rawvideo", "-"])
    rows = memoryview(raw).cast("H")
    found = []
    for start in range(0, len(rows), 2560):
        bright = [x for x in range(1280) if rows[start+x] > 500]
        found.append(round((sum(bright)/len(bright) - 100) / 24))
    return found
movie("-stream_loop", "2", "-i", "hdr10.mp4", "-c", "copy", "-tag:v", "hvc1", "whole.mp4")
for source, parts in [("whole.mp4", [(3, 9), (14, 20), (25, 31)]), ("hlg.mp4", [(2, 7), (1, 10)]), ("bare.mp4", [(2, 7), (1, 10)]),
                      ("plus.mp4", [(0, 7), (0, 10)])]:  # Both parts start with the picture that has HDR10+ data.
    Path("joined.mov").unlink(missing_ok=True)
    subprocess.run(["./join", source, "joined.mov"] + [f"{t/30}" for part in parts for t in part], check=True)
    expected = [i % 12 for a, b in parts for i in range(a, b)]
    for skip in [0, 2, len(expected) - 4]:
        for keep in [[], ["--keep-progress"]]:
            Path("joined.mp4").unlink(missing_ok=True)
            run("--in", "joined.mov", "--out", "joined.mp4", "--start", str(skip/30), "--seconds", "10", *keep)
            assert positions("joined.mp4") == expected[skip:], (source, skip, keep, positions("joined.mp4"), expected[skip:])
    run("--in", "joined.mov", "--out", "joined-2x.mp4", "--fps2x")
    assert len(positions("joined-2x.mp4")) == 2 * len(expected)
    if source == "bare.mp4":
        assert inspect("joined-2x.mp4")[0]["color_transfer"] == "smpte2084"
        for picture in patches("joined-2x.mp4", 1280, 720):
            assert all(abs(median(a) - b) <= 2 for a, b in zip(picture[:6], [64, 152, 328, 509, 723, 940])), [median(v) for v in picture]
run("--in", "sdr.mp4", "--out", "ordinary.mp4", "--fps2x")
verify("sdr.mp4", "ordinary.mp4", 60, 720)
movie("-stream_loop", "29", "-i", "hdr10.mp4", "-c", "copy", "-tag:v", "hvc1", "trial.mp4")
args = ["--in", "trial.mp4", "--out", "resumed.mp4", "--start", "1", "--seconds", "10", "--fps", "60", "--keep-progress"]
stopped = run(*args, "--suspend-at", "0.3", error=12)
assert stopped["output_frames"] > 0 and not Path("resumed.mp4").exists()
resumed = run(*args)
assert stopped["output_frames"] + resumed["output_frames"] == 600
stream, pts, tags = inspect("resumed.mp4")
assert pts == [Fraction(i, 60) for i in range(600)] and tags == inspect("hdr10.mp4")[2]
print("Offline HDR export, timing, static metadata and 10-bit patch checks passed.")
PY
