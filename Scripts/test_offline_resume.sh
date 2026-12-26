#!/bin/bash
# bash Scripts/test_offline_resume.sh MOVIE [hevc|prores] [60|120]
# bash Scripts/test_offline_resume.sh --mux-only  # CPU, synthetic HEVC with B frames and ProRes
# Use an SDR movie over 120 seconds with audio, e.g. a 24 fps film. Requires ffmpeg and ffprobe.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
MOVIE="${1:?usage: test_offline_resume.sh MOVIE [hevc|prores] [60|120]}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
if [[ "$MOVIE" == --mux-only ]]; then
  SRC="$ROOT/Modules/VideoEnhancement"
  xcrun clang++ -std=c++20 -fobjc-arc -mmacosx-version-min=14.0 "$SRC/Tests/SPOfflineResumeFixture.mm" \
    -framework Foundation -framework CoreMedia -o "$WORK/fixture"
  ffmpeg -v error -f lavfi -i testsrc2=size=320x240:rate=24 -f lavfi -i sine -t 4 \
    -c:v libx264 -c:a aac "$WORK/source.mp4"
  for i in 0 1; do
    ffmpeg -v error -ss "$((i*2))" -i "$WORK/source.mp4" -an -t 2 -c:v libx265 -preset ultrafast \
      -pix_fmt yuv420p10le -x265-params log-level=error -tag:v hvc1 "$WORK/hevc$i.mov"
    ffmpeg -v error -ss "$((i*2))" -i "$WORK/source.mp4" -an -t 2 -c:v prores_ks -profile:v 3 "$WORK/prores$i.mov"
  done
fi
PROBE="$(bash "$ROOT/Scripts/build_offline_probe.sh" "$WORK/probe" | tail -1)"
python3 - "$PROBE" "$MOVIE" "$WORK" "${2:-hevc}" "${3:-60}" <<'PY'
import json, pathlib, plistlib, signal, subprocess, sys, time
from fractions import Fraction

probe, movie, folder, codec, fps = sys.argv[1:]
root = pathlib.Path(folder)
suffix = ".mp4" if codec == "hevc" else ".mov"
direct, reference, recovered = [root / (name + suffix) for name in ("direct", "full", "resumed")]

def command(path):
    return [probe, "--in", movie, "--out", str(path), "--fps", fps, "--codec", codec] + (
        [] if path == direct else ["--keep-progress"])

def working_bytes():
    total = 0
    for item in root.glob(".odf-*.progress/*"):
        try:
            total += item.stat().st_size
        except FileNotFoundError:
            # The writer atomically publishes the movie and checkpoint index.
            pass
    return total

peaks = {path: 0 for path in (direct, reference, recovered)}
def sample(path):
    peaks[path] = max(peaks[path], working_bytes())

def run(path):
    with subprocess.Popen(command(path), stdout=subprocess.PIPE, text=True) as child:
        while child.poll() is None:
            sample(path)
            time.sleep(.01)
        output = child.stdout.read()
        print(path.name, output.strip(), flush=True)
        assert child.returncode == 0, child.returncode
        return json.loads(output)

def inspect(path):
    return json.loads(subprocess.check_output(["ffprobe", "-v", "error", "-show_streams", "-of", "json", path]))["streams"]

def times(path):
    video = next(s for s in inspect(path) if s["codec_type"] == "video")
    unit = Fraction(video["time_base"])
    frames = json.loads(subprocess.check_output(["ffprobe", "-v", "error", "-select_streams", "v:0",
        "-show_frames", "-show_entries", "frame=pts", "-of", "json", path]))["frames"]
    return [int(f["pts"]) * unit for f in frames]

def audio(path):
    tracks = [s for s in inspect(path) if s["codec_type"] == "audio"]
    return [(s["start_time"], s["duration"], subprocess.check_output(["ffmpeg", "-v", "error", "-xerror",
        "-i", path, "-map", f"0:a:{i}", "-c:a", "pcm_s32le", "-f", "hash", "-"])) for i, s in enumerate(tracks)]

def psnr(path, count):
    subprocess.run(["ffmpeg", "-v", "error", "-xerror", "-i", direct, "-i", path, "-filter_complex",
        "[0:v][1:v]psnr=stats_file=psnr.log", "-an", "-f", "null", "-"], cwd=root, check=True)
    frames = [dict(item.split(":") for item in row.split()) for row in (root / "psnr.log").read_text().splitlines()]
    assert len(frames) == count, (len(frames), count)
    values = [float(row["psnr_avg"]) for row in frames]
    print(path.name, "minimum PSNR", min(values), "dB at frame", values.index(min(values)), flush=True)
    return min(values), sum(float(row["mse_avg"]) for row in frames) / count

if movie == "--mux-only":
    movie = str(root / "source.mp4")
    for name, ext in [("hevc", ".mp4"), ("prores", ".mov")]:
        target = root / ("mux" + ext)
        segments = [root / f"{name}{i}.mov" for i in range(2)]
        subprocess.run([root / "fixture", movie, target, *segments], check=True)
        result = json.loads(subprocess.check_output([probe, "--in", movie, "--out", target,
            "--seconds", "4", "--codec", name, "--keep-progress"]))
        assert result["input_frames"] == 0 and not list(root.glob(".odf-*.progress")), result
        assert times(target) == times(movie) and audio(target) == audio(movie)
        def hashes(path):
            output = subprocess.check_output(["ffmpeg", "-v", "error", "-xerror", "-i", path,
                "-map", "0:v", "-f", "framemd5", "-"], text=True)
            return [line.split(",")[-1] for line in output.splitlines() if not line.startswith("#")]
        assert hashes(target) == hashes(segments[0]) + hashes(segments[1])
        print(name, "finishing recovery passed.")
        target = root / ("damaged" + ext)
        subprocess.run([root / "fixture", movie, target, *segments], check=True)
        folder = next(root.glob(".odf-*.progress"))
        broken = folder / "1.mov"
        broken.write_bytes(bytes(broken.stat().st_size))
        failed = subprocess.run([probe, "--in", movie, "--out", target, "--seconds", "4", "--codec", name,
                                 "--keep-progress"], capture_output=True)
        assert failed.returncode == 1 and not target.exists(), failed
        assert (folder / "0.mov").exists() and not broken.exists()
        assert len(plistlib.loads((folder / "progress.plist").read_bytes())["parts"]) == 1
        import shutil
        shutil.rmtree(folder)
    sys.exit(0)

info = json.loads(subprocess.check_output([probe, "--info", movie]))
assert info["has_audio"] and info["duration"] > 120, info
base = run(direct)
expected = times(direct)
sound = audio(direct)
assert expected and sound and len(sound) == info["audio_tracks"]
full = run(reference)
assert times(reference) == expected and audio(reference) == sound
# The encoder starts anew with every segment, so an export nobody stopped shows how much that changes.
jitter = psnr(reference, len(expected))

# Kill only our own child, twice after new checkpoints and once inside final assembly.
saved = []
for attempt in range(3):
    child = subprocess.Popen(command(recovered), stdout=subprocess.PIPE, text=True)
    try:
        while child.poll() is None:
            sample(recovered)
            records = list(root.glob(".odf-*.progress/progress.plist"))
            if records:
                assert len(records) == 1
                parts = plistlib.loads(records[0].read_bytes())["parts"]
                if len(parts) > len(saved) and parts[-1]["complete"] == (attempt == 2):
                    files = [records[0].parent / f"{i}.mov" for i in range(len(parts))]
                    ids = [(p.stat().st_ino, p.stat().st_mtime_ns) for p in files]
                    assert ids[:len(saved)] == saved
                    saved = ids
                    child.kill()
                    assert child.wait() == -signal.SIGKILL and not recovered.exists()
                    print("SIGKILL", attempt + 1, "sealed segments", len(saved), flush=True)
                    break
            time.sleep(.01)
        else:
            raise AssertionError(("missed checkpoint", attempt, child.stdout.read()))
    finally:
        if child.poll() is None:
            child.kill()
            child.wait()
final = run(recovered)
assert final["input_frames"] == 0, "Finishing recovery rendered the movie again"
assert not list(root.glob(".odf-*.progress"))
assert times(recovered) == expected
assert audio(recovered) == sound
quality = psnr(recovered, len(expected))
# Separate encodes can have different byte lengths. Check each observed peak
# against the movie that produced it, including all attempts at recovery.
space = [(path.name, peaks[path], path.stat().st_size) for path in (direct, reference, recovered)]
direct.unlink()
print("frames", len(expected), "audio tracks", len(sound), "uninterrupted vs resumed (min PSNR, mean MSE)", jitter, quality)
ratio = full["total_seconds"] / base["total_seconds"]
print("uninterrupted time ratio", ratio, "peak work bytes", peaks[recovered], "output bytes", recovered.stat().st_size)
for name, peak, size in space:
    print(name, "peak work bytes", peak, "output bytes", size)
assert quality[0] >= jitter[0] - 2 and quality[1] <= 1.5 * jitter[1], "Difference exceeds measured encoder variation"
assert ratio <= 1.03, ratio
for name, peak, size in space:
    assert peak <= 2 * size, (name, peak, size)
# Check a nonzero source range and a silent slow-motion render through the same public request.
for slow in (1, 2):
    clip = root / ("clip" + str(slow) + suffix)
    args = command(clip) + ["--start", "1.25", "--seconds", "4"]
    if slow > 1:
        args += ["--slow", str(slow)]
    stats = json.loads(subprocess.check_output(args))
    streams = inspect(clip)
    assert stats["estimated_bytes"] > 0
    assert abs(float(streams[0]["duration"]) - 4 * slow) < 1 / int(fps), streams
    if slow > 1:
        assert [s["codec_type"] for s in streams] == ["video"], streams
    else:
        assert len(audio(clip)) == len(sound)
    clip.unlink()
print("Offline resume passed.")
PY
