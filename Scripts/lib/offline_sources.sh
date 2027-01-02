# Shared by the standalone render probe and the CPU source tests.
DEPS="$ROOT/ThirdParty"
OFFLINE_SOURCES=(
  "$SRC/Offline/SPOfflineDynamic.mm" "$SRC/../MediaCore/Bridge/SPDoviRPU.cpp" -framework Metal
  "$SRC/Offline/SPOfflineSubtitles.mm"
  "$SRC/Offline/SPOfflineAudio.mm" "$SRC/Offline/SPOfflineTracks.mm"
  "$SRC/Offline/SPOfflineMedia.mm" "$SRC/Offline/SPOfflineHDR.mm" "$SRC/Offline/SPOfflineMatroska.mm"
  -I"$DEPS/ffmpeg-min/include" -I"$DEPS/dav1d-min/include"
  -L"$DEPS/ffmpeg-min/lib" -L"$DEPS/dav1d-min/lib" -L"$DEPS/speex-min/lib"
  -lavformat -lavcodec -lavutil -lswscale -lswresample -ldav1d -lspeex -lz -lbz2
  -framework AudioToolbox
)
