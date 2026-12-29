#!/bin/bash
# A prohibited-activation process and a layer without a window; no user GUI or audio.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
PRODUCTS="${ODF_TEST_FRAMEWORKS_DIR:-$ROOT/.build/Build/Products/Debug}"
TEST_DIR="$(mktemp -d)"
trap 'rm -rf "$TEST_DIR"' EXIT
FFMPEG="$(command -v ffmpeg)"
VIDEO_SIZE="320x192"
if [[ "${ODF_TEST_APPLE_SR:-0}" == 1 || "${ODF_TEST_REAL_FILE_LOW_LATENCY:-0}" == 1 || "${ODF_TEST_REAL_FILE_DISTIL:-0}" == 1 || "${ODF_TEST_FILE_METALFX:-0}" == 1 ]]; then VIDEO_SIZE="1280x720"; fi
if [[ -n "${ODF_TEST_ANIMATION_ENGINE:-}" ]]; then VIDEO_SIZE="160x96"; fi
if [[ -n "${ODF_LOW_TEST_SIZE:-}" ]]; then VIDEO_SIZE="$ODF_LOW_TEST_SIZE"; fi
if [[ "${ODF_TEST_FILE_VIDEO_SR:-0}" == 1 ]]; then VIDEO_SIZE="480x270"; fi
DURATION=3
if [[ "${ODF_TEST_SPATIAL_CAP:-0}" == 1 ]]; then VIDEO_SIZE="3840x2160"; DURATION=2; fi
GOP_ARGS=(-g 12)
X265_PARAMS=pools=2:log-level=error:colorprim=bt709:transfer=bt709:colormatrix=bt709
TAG=hvc1
REPLAY="${ODF_TEST_SCAN_REPLAY:-0}"
WAIT="${ODF_TEST_SCAN_WAIT:-0}"
if [[ "$REPLAY" == 1 && "$WAIT" == 1 ]]; then
  echo "Select only one of ODF_TEST_SCAN_REPLAY and ODF_TEST_SCAN_WAIT." >&2
  exit 2
fi
if [[ "$WAIT" == 1 && "${ODF_TEST_MAIN10_SDR:-0}" != 1 ]]; then
  # avc3 permits in-band config changes, so the avc1 history cannot apply.
  DURATION=8
  GOP_ARGS=(-g 250 -tag:v avc3 -sc_threshold 0)
elif [[ "$REPLAY" == 1 || "$WAIT" == 1 ]]; then
  # First IDR at 0, next at 10 seconds. Exercise coded-order B frames.
  DURATION=12
  GOP_ARGS=(-g 240 -bf 2 -maxrate 1200k -bufsize 1200k)
  if [[ "${ODF_TEST_MAIN10_SDR:-0}" == 1 ]]; then
    # hev1 replay requires matching in-band VPS/SPS/PPS at the IDR.
    # Omit them for the wait case. hvc1 stores the sets in hvcC only.
    TAG="${ODF_TEST_HEVC_TAG:-hev1}"
    case "$TAG:$WAIT" in
      hev1:0) REPEAT=1 ;;
      hev1:1|hvc1:0) REPEAT=0 ;;
      *) echo "Expected hev1 for wait, hev1 or hvc1 for replay." >&2; exit 2 ;;
    esac
    X265_PARAMS+=":scenecut=0:open-gop=0:info=0:repeat-headers=$REPEAT"
  else
    TAG=avc1
    GOP_ARGS+=(-tag:v "$TAG" -sc_threshold 0)
  fi
fi
if [[ "${ODF_TEST_MAIN10_SDR:-0}" == 1 ]]; then
  "$FFMPEG" -v error -f lavfi -i "testsrc2=size=${VIDEO_SIZE}:rate=24" -t "$DURATION" -c:v libx265 -preset ultrafast \
    -pix_fmt yuv420p10le -tag:v "$TAG" -color_primaries bt709 -color_trc bt709 -colorspace bt709 \
    "${GOP_ARGS[@]}" -x265-params "$X265_PARAMS" -an "$TEST_DIR/source.mp4"
else
  "$FFMPEG" -v error -f lavfi -i "testsrc2=size=${VIDEO_SIZE}:rate=24" -t "$DURATION" -c:v libx264 -preset ultrafast \
    "${GOP_ARGS[@]}" -pix_fmt yuv420p -color_primaries bt709 -color_trc bt709 -colorspace bt709 -an "$TEST_DIR/source.mp4"
fi
if [[ "$REPLAY" == 1 || ( "$WAIT" == 1 && "$TAG" == hev1 ) ]]; then
  # Verify the fixture independently of decoder admission. Even the full
  # 192-packet history must fit in 2 MiB, including larger SR input sizes.
  ffprobe -v error -select_streams v:0 -of default=nw=1 \
    -show_entries packet=pts_time,size,flags:stream=codec_tag_string,nal_length_size,has_b_frames,profile,pix_fmt,color_transfer \
    "$TEST_DIR/source.mp4" | awk -F= -v expected="$TAG" '
      $1=="codec_tag_string" { tag=$2 }
      $1=="nal_length_size" { nal=$2 }
      $1=="has_b_frames" { reordered=$2 }
      $1=="profile" { profile=$2 }
      $1=="pix_fmt" { format=$2 }
      $1=="color_transfer" { transfer=$2 }
      # Count the AV_INPUT_BUFFER_PADDING_SIZE bytes used by each demuxed packet.
      $1=="size" && ++packets<=192 { bytes+=$2+64 }
      $1=="pts_time" { if (pts>$2) sawReorder=1; pts=$2 }
      $1=="flags" && $2~/K/ { key[++keys]=pts }
      END {
        valid=(tag=="avc1" ? nal==4 : profile=="Main 10" && format=="yuv420p10le" && transfer=="bt709")
        if (tag!=expected || !valid || reordered<1 || !sawReorder || keys!=2 || key[1]!=0 || key[2]!=10 ||
            packets!=288 || bytes<=0 || bytes>2097152) {
          print "Unexpected " expected " long-GOP fixture or packet budget" > "/dev/stderr"
          exit 1
        }
      }'
fi
xcrun clang++ -std=c++17 -fobjc-arc -Wno-nullability-completeness -I "$ROOT/Modules/MediaCore/Bridge" -I "$ROOT/Modules/VideoEnhancement" -I "$ROOT/Apps/Mac/Capture" \
  "$ROOT/Modules/VideoEnhancement/Tests/SPFileCoreHeadlessTests.mm" -F "$PRODUCTS" \
  -framework OpenDuckFrameMediaCore -framework Foundation -framework AppKit -framework CoreVideo -framework QuartzCore \
  -Wl,-rpath,"$PRODUCTS" -o "$TEST_DIR/test"
if [[ "${ODF_TEST_SEEK_CLOCK:-0}" == 1 ]]; then
  "$TEST_DIR/test" "$TEST_DIR/source.mp4" seek-clock
elif [[ "${ODF_TEST_SPATIAL_CAP:-0}" == 1 ]]; then
  "$TEST_DIR/test" "$TEST_DIR/source.mp4" spatial-cap
elif [[ -n "${ODF_TEST_ANIMATION_ENGINE:-}" ]]; then
  "$TEST_DIR/test" "$TEST_DIR/source.mp4" "$ODF_TEST_ANIMATION_ENGINE" "${ODF_TEST_RESOURCE_APP:?resource app required}"
elif [[ "${ODF_TEST_FILE_VIDEO_SR:-0}" == 1 ]]; then
  "$TEST_DIR/test" "$TEST_DIR/source.mp4" videosr
  "$FFMPEG" -v error -f lavfi -i "testsrc2=size=1280x720:rate=24" -t 1 -c:v libx264 -preset ultrafast -pix_fmt yuv420p \
    -color_primaries bt709 -color_trc bt709 -colorspace bt709 -an "$TEST_DIR/large.mp4"
  "$TEST_DIR/test" "$TEST_DIR/large.mp4" videosr-auto
elif [[ "${ODF_TEST_FILE_METALFX:-0}" == 1 ]]; then
  "$TEST_DIR/test" "$TEST_DIR/source.mp4" metalfx
elif [[ "${ODF_TEST_APPLE_SR:-0}" == 1 ]]; then
  "$TEST_DIR/test" "$TEST_DIR/source.mp4" apple
else
  "$TEST_DIR/test" "$TEST_DIR/source.mp4"
fi
