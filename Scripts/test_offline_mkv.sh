#!/bin/bash
# --native also compares AVAssetReader, encodes AAC and runs the complete VT export.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
SRC="$ROOT/Modules/VideoEnhancement"
source "$ROOT/Scripts/lib/offline_sources.sh"
export SVT_LOG=1
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
cd "$WORK"
movie() { /opt/homebrew/bin/ffmpeg -nostdin -loglevel error "$@"; }
printf '1\n00:00:00,100 --> 00:00:00,800\nHello\n\n2\n00:00:01,100 --> 00:00:01,800\nGoodbye\n' > words.srt
movie -i words.srt styled.ass
movie -f lavfi -i testsrc2=size=320x192:rate=24000/1001 -frames:v 48 -g 12 -c:v libx264 -pix_fmt yuv420p source.mp4
movie -i source.mp4 -c copy same.mkv
movie -i source.mp4 -f lavfi -i sine=500:r=48000:d=2 -c:v copy -c:a truehd -ac 2 -strict -2 truehd.mkv
movie -i source.mp4 -pix_fmt p010le -f rawvideo mp4.p010
movie -i source.mp4 -f lavfi -i sine=440:r=48000:d=2 -f lavfi -i sine=880:r=48000:d=2 \
  -i words.srt -i styled.ass -map 0:v -map 1:a -map 2:a -map 3:s -map 4:s \
  -c copy -c:a:0 aac -ac:a:0 2 -c:a:1 dca -strict -2 -ac:a:1 6 -avoid_negative_ts disabled \
  -metadata:s:a:0 language=eng -metadata:s:a:0 title=Original -metadata:s:a:1 language=jpn \
  -disposition:a:0 0 -disposition:a:1 default -metadata:s:s:0 language=fra \
  -metadata:s:s:1 language=zho -metadata:s:s:1 title=Styled tracks.mkv
python3 - <<'PYHEADER'
from pathlib import Path
data = Path("tracks.mkv").read_bytes()
cluster = data.index(bytes.fromhex("1f43b675"))
Path("header.mkv").write_bytes(data[:cluster+12])
PYHEADER
movie -i tracks.mkv -map 0:v -map 0:a -map 0:s -c:v copy -c:a aac -c:s mov_text tracks.mp4
movie -i tracks.mkv -i tracks.mp4 -map 0:v -map 1:a -map 0:s -c copy -metadata:s:a:0 title=Original -avoid_negative_ts disabled copy.mkv
movie -i source.mp4 -c:v libx265 -pix_fmt yuv420p10le -x265-params log-level=error hevc.mkv
movie -i source.mp4 -f lavfi -i sine=440:r=48000:d=2 -i words.srt -c:v libvpx-vp9 -speed 6 \
  -c:a vorbis -ac 2 -strict -2 -c:s webvtt vp9.webm
movie -i source.mp4 -c:v libsvtav1 -preset 12 av1.webm
movie -i source.mp4 -vf "select='not(eq(n,5))'" -fps_mode vfr -c:v libx264 vfr.mkv
movie -i source.mp4 -c:v libx264 -flags +ildct+ilme -x264-params tff=1 fields.mkv
movie -i source.mp4 -vf setparams=color_primaries=bt2020:color_trc=smpte2084:colorspace=bt2020nc -c:v libx264 hdr.mkv
movie -i source.mp4 -vf setsar=4/3,setparams=color_primaries=bt709:color_trc=bt709:colorspace=bt709 -c:v libx264 color.mkv
# A PGS presentation composition with no objects followed by an END segment.
printf 'PG\000\000\043\050\000\000\000\000\026\000\013\001\100\000\300\020\000\000\200\000\000\000PG\000\000\043\050\000\000\000\000\200\000\000' > image.sup
movie -i source.mp4 -f sup -i image.sup -map 0:v -map 1:s -c copy picture.mkv
for codec in ac3 eac3 alac flac mp3 opus; do
  encoder="$codec"
  if [[ "$codec" == opus ]]; then encoder=libopus; fi
  if [[ "$codec" == mp3 ]]; then encoder=libmp3lame; fi
  movie -i source.mp4 -f lavfi -i sine=400:r=48000:d=2 -c:v copy -c:a "$encoder" "$codec.mkv"
done
movie -i source.mp4 -f lavfi -i sine=d=4 -c:v copy -c:a aac short-video.mkv
printf '1\n00:00:00,480 --> 00:00:00,800\nLate\n' > late.srt
movie -i source.mp4 -i late.srt -c copy late.mkv
movie -stream_loop 3 -i same.mkv -c copy extended.mkv
printf '1\n00:00:00,500 --> 00:00:14,000\nStays after the picture ends\n' > outlast.srt
movie -i extended.mkv -i outlast.srt -c copy outlast.mkv
movie -i extended.mkv -i late.srt -c copy cut.mkv
movie -f lavfi -i testsrc2=size=160x96:rate=24 -frames:v 308 -c:v libx264 -g 500 -bf 3 \
  -x264-params b-adapt=0:scenecut=0 long-gop.mkv
movie -f lavfi -i testsrc2=size=160x96:rate=24 -frames:v 308 -c:v libx264 -g 96 -bf 0 change.mkv
movie -f lavfi -i testsrc2=size=96x64:rate=24:d=16 -f lavfi -i anullsrc=r=48000:cl=stereo:d=16 \
  -c:v libx264 -g 24 -bf 0 -c:a aac -shortest cadence.mp4
movie -i cadence.mp4 -map 0 -c copy cadence.mkv
printf '1\n00:00:00,100 --> 00:00:49,000\nOld\n\n2\n00:00:39,000 --> 00:00:42,000\nKeep\n\n3\n00:00:48,000 --> 00:00:49,000\nBeyond\n' > window.srt
movie -f lavfi -i testsrc2=size=64x64:rate=1:d=50 -i window.srt -c:v libx264 -g 1 -c:s copy window.mkv
python3 - <<'PYFIX'
from pathlib import Path
import json, subprocess

data = Path("same.mkv").read_bytes()
Path("stale.mkv").write_bytes(data.replace(b"00:00:02.002000000", b"00:00:59.000000000"))
# Only the index is short. All video frames are present.
Path("short.mkv").write_bytes(data[:-1])
long_audio = Path("short-video.mkv").read_bytes()
Path("untagged.mkv").write_bytes(long_audio.replace(b"DURATION", b"XXXXXXXX"))
# The 48-frame original loses less than two seconds. Repeat it to test a larger gap.
for name in ("same", "extended", "cut"):
    data = Path(name + ".mkv").read_bytes()
    half = len(data) // 2
    Path(name + "-zero.mkv").write_bytes(data[:half] + bytes(len(data) - half))
cluster = bytes.fromhex("1f43b675")
cut = data.index(cluster, data.index(cluster) + 4)
segment = data.index(bytes.fromhex("18538067")) + 4
assert data[segment] == 1
Path("early-eof.mkv").write_bytes(data[:segment] + bytes.fromhex("01ffffffffffffff") + data[segment+8:cut])
# Change Block timestamps without changing the declared frame rate or the first 300 frames.
def shift_blocks(name, selector, start, shifts):
    data = bytearray(Path(name).read_bytes())
    packets = json.loads(subprocess.check_output(["/opt/homebrew/bin/ffprobe", "-v", "error", "-select_streams", selector,
        "-show_entries", "packet=pos", "-of", "json", name]))["packets"]
    for packet, shift in zip(packets[start:], shifts, strict=True):
        i = int(packet["pos"]) + 1
        delta = int.from_bytes(data[i:i+2], "big", signed=True) + shift
        data[i:i+2] = delta.to_bytes(2, "big", signed=True)
    Path(name).write_bytes(data)

shift_blocks("change.mkv", "v", 300, [1, 6, 10, 14, 18, 22, 26, 30])
# One irregular timestamp before a regular tail and a later restart point.
shift_blocks("cadence.mkv", "v", 300, [8] + [0] * 83)
# A cue physically after the scan window but timestamped inside the clip.
shift_blocks("window.mkv", "s", 2, [-8000])
data = Path("copy.mkv").read_bytes()
Path("drop.mkv").write_bytes(data.replace(b"S_TEXT/UTF8", b"S_TEXT/USF "))
data = bytearray(Path("eac3.mkv").read_bytes())
packets = json.loads(subprocess.check_output(["/opt/homebrew/bin/ffprobe", "-v", "error", "-select_streams", "a",
    "-show_entries", "packet=pos", "-of", "json", "eac3.mkv"]))["packets"]
for packet, code in zip(packets, range(4)):
    offset = data.index(b"\x0b\x77", int(packet["pos"])) + 4
    data[offset] = (data[offset] & 0xcf) | (code << 4)
Path("blocks.mkv").write_bytes(data)
PYFIX
xcrun clang++ -std=c++20 -fobjc-arc -mmacosx-version-min=14.0 -Wall -Wextra \
  "$SRC/Tests/SPOfflineMKVTests.mm" "${OFFLINE_SOURCES[@]}" \
  -framework Foundation -framework AVFoundation -framework CoreVideo -framework CoreGraphics -framework CoreMedia -o test
./test "$@"
if [[ "${1:-}" == --native ]]; then
  bash "$ROOT/Scripts/build_offline_probe.sh" "$WORK/probe"
  # Remux an exact two-second picture track with AAC priming. The MKV's
  # container duration exceeds the picture track by about 21 milliseconds.
  movie -f lavfi -i testsrc2=size=320x192:rate=24:d=2 -f lavfi -i anullsrc=r=48000:cl=stereo:d=2 \
    -c:v libx264 -c:a aac -shortest priming.mp4
  movie -i priming.mp4 -map 0 -c copy priming.mkv
  ./probe --in "$WORK/priming.mkv" --out "$WORK/grid.mp4" --fps2x
  printf ';FFMETADATA1\n[CHAPTER]\nTIMEBASE=1/1000\nSTART=0\nEND=700\ntitle=Opening\n[CHAPTER]\nTIMEBASE=1/1000\nSTART=700\nEND=2000\ntitle=第二章\n' > chapters.txt
  movie -i tracks.mkv -i chapters.txt -map 0 -map_chapters 1 -c copy -avoid_negative_ts disabled chapters.mkv
  ./probe --in "$WORK/chapters.mkv" --out "$WORK/export.mp4" --fps2x --start 0.5 --seconds 1
  ./probe --in "$WORK/chapters.mkv" --out "$WORK/export.mov" --fps2x --codec prores
  test -s export.zh.ass
  test -s 'export 2.zh.ass'
fi
python3 - "$@" <<'PY'
from pathlib import Path
import json
import subprocess
import sys

def probe(path, *args):
    return json.loads(subprocess.check_output([
        "/opt/homebrew/bin/ffprobe", "-v", "error", "-of", "json", *args, path]))

def packets(path, selector):
    return probe(path, "-select_streams", selector, "-show_packets", "-show_data_hash", "sha256",
                 "-show_entries", "packet=pts,data_hash")["packets"]

def captions(path, index):
    return subprocess.check_output(["/opt/homebrew/bin/ffmpeg", "-v", "error", "-i", path,
                                    "-map", f"0:s:{index}", "-f", "srt", "-"]).decode()

video = probe("source.mp4", "-show_streams", "-show_frames", "-show_entries", "stream=time_base:frame=pts")
assert video["streams"][0]["time_base"] == "1/24000"
assert [frame["pts"] for frame in video["frames"]] == [n*1001 for n in range(48)]
assert packets("picture.mkv", "s") == packets("1.mks", "s") != []
assert probe("1.mks", "-show_streams")["streams"][0]["codec_name"] == "hdmv_pgs_subtitle"
for codec in ["ac3", "eac3", "alac", "opus", "flac", "mp3"]:
    path = Path(codec + ".mp4")
    if path.exists():
        stream = probe(path, "-show_streams")["streams"][0]
        assert stream["codec_name"] in (codec, "aac") and stream["channels"] == 1
        subprocess.run(["/opt/homebrew/bin/ffmpeg", "-xerror", "-v", "error", "-i", path, "-f", "null", "-"], check=True)

files = ["native.mp4", "aac.mp4", "clip.mp4"]
if "--native" in sys.argv:
    files += ["aux.mp4", "export.mp4", "export 2.mov"]
    assert "Goodbye" in captions("web.mp4", 0)
    assert float(probe("priming.mkv", "-show_format")["format"]["duration"]) > 2.01
    frames = probe("grid.mp4", "-select_streams", "v", "-show_entries", "packet=pts_time,duration_time")["packets"]
    ticks = sorted(float(p["pts_time"]) for p in frames)
    assert len(ticks) == 96 and max(abs(t - i / 48) for i, t in enumerate(ticks)) < 0.00001, ticks[-3:]
    assert [p["data_hash"] for p in packets("priming.mkv", "a")] == [p["data_hash"] for p in packets("grid.mp4", "a")] != []
    for path, second in [("export.mp4", 0.2), ("export 2.mov", 0.7)]:
        chapters = [(c["tags"]["title"], round(float(c["start_time"]), 2)) for c in probe(path, "-show_chapters")["chapters"]]
        assert chapters == [("Opening", 0), ("第二章", second)], (path, chapters)
        tracks = json.loads(subprocess.check_output(["./probe", "--info", path]))["tracks"]
        kinds = [track["type"] for track in tracks]
        assert kinds.count("chapters") == 1 and kinds.count("subtitle") == 2, (path, kinds)
for path in files:
    streams = probe(path, "-show_streams")["streams"]
    audio = [s for s in streams if s["codec_type"] == "audio"]
    subs = [s for s in streams if s["codec_type"] == "subtitle"]
    assert [s["tags"]["language"] for s in audio] == ["eng", "jpn"], path
    assert [s["channels"] for s in audio] == [2, 6], path
    assert [s["disposition"]["default"] for s in audio] == [0, 1], path
    assert [s["tags"]["language"] for s in subs] == ["fra", "zho"], path
    for i in range(2):
        text = captions(path, i)
        assert text.count("-->") == 2 and "Hello" in text and "Goodbye" in text, path
        if path == "clip.mp4":
            assert "00:00:00,000 --> 00:00:00,300" in text and "00:00:00,600 --> 00:00:01,000" in text
for i in range(2):
    hashes = lambda path: [p["data_hash"] for p in packets(path, f"a:{i}")]
    assert hashes("copy.mkv") == hashes("aac.mp4")
assert "Style: Default" in Path("result 2.zh.ass").read_text()
assert "Dialogue: 0,0:00:00.00,0:00:00.30" in Path("4.ass").read_text()
print("Offline MKV/WebM frame, timing, audio, subtitle and sidecar checks passed.")
PY
