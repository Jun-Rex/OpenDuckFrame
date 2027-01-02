#!/bin/bash
# Checks the odf command: exit codes, JSON, real exports, skips and files that must survive.
# Needs a built app on a Mac that can double the frame rate, and a short movie below 1440p at 30 fps or less.
set -euo pipefail
ODF="${1:?usage: test_export_command.sh ODF MOVIE}"
MOVIE="${2:?usage: test_export_command.sh ODF MOVIE}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
# Keep the queue and the work folder of whoever runs this out of the test.
export HOME="$WORK" CFFIXED_USER_HOME="$WORK"
fail() { echo "$1" >&2; cat "$WORK/out" "$WORK/err" >&2; exit 1; }
# expect STATUS EVENTS ARGUMENT...: runs odf --json and compares "event" or "event:reason" for every line.
expect() {
  local status="$1" events="$2" code=0 seen
  shift 2
  "$ODF" "$@" --json > "$WORK/out" 2> "$WORK/err" || code=$?
  [[ $code -eq $status ]] || fail "odf $* exited with $code, expected $status:"
  seen="$(python3 -c '
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1])]
assert all(row["input"].startswith("/") for row in rows)
print(" ".join(":".join(filter(None, (row["event"], row.get("error") or row.get("reason")))) for row in rows if row["event"] != "progress"))
' "$WORK/out")" || fail "odf $* printed something that is not the documented JSON:"
  [[ "$seen" == "$events" ]] || fail "odf $* reported '$seen', expected '$events':"
}
count() { find "$1" -type f | wc -l | tr -d ' '; }

[[ "$("$ODF" --version)" =~ ^[0-9.]+\ \([0-9]+\)$ ]] || fail "Unexpected version"
for arguments in "" "$MOVIE|--size|8k" "$MOVIE|--out-dir" "$MOVIE|$MOVIE|--out|$WORK/one.mp4" "$MOVIE|--out|$MOVIE|--overwrite" "$MOVIE|--out|$WORK/one.mkv" \
                 "$MOVIE|--out|$WORK/one.mp4|--format|prores"; do
  IFS='|' read -r -a list <<< "$arguments"
  expect 2 "" export ${list[@]+"${list[@]}"}
done
expect 2 "" info "$MOVIE" --overwrite
expect 0 "info" info "$MOVIE"
bash "$(dirname "$0")/test_export_queue.sh" "$ODF" "$MOVIE"

# A stale subtitle reserves the name, even for another language or an
# untagged video. The second run must verify the actual numbered result.
mkdir "$WORK/captions"
printf 'old' > "$WORK/captions/Trip.zh.forced.ass"
mkdir "$WORK/captions/Trip 2【简中】.mkv"
printf 'older' > "$WORK/captions/Trip 2【简中】.srt"
printf 'oldest' > "$WORK/captions/Trip 3.vtt"
cp "$MOVIE" "$WORK/captions/Trip 4.mp4.mkv"
printf 'stale' > "$WORK/captions/Trip 4.mp4.ai.zh.srt"
cp "$MOVIE" "$WORK/captions/Trip 5 Extended.mkv"
printf 'other cut' > "$WORK/captions/Trip 5 Extended.zh.srt"
cp "$MOVIE" "$WORK/captions/Trip 5.mkv"
printf 'source only' > "$WORK/captions/Trip 5.mkv.ai.zh.srt"
printf 'different owner' > "$WORK/captions/Trip 5.mov.ai.en.srt"
caption_args=("$MOVIE" --size original --fps 2x --out "$WORK/captions/Trip.mp4")
expect 0 "started done" export "${caption_args[@]}"
[[ -s "$WORK/captions/Trip 5.mp4" && ! -e "$WORK/captions/Trip.mp4" ]] || fail "Wrong subtitle owner"
expect 0 "skipped:exists" export "${caption_args[@]}"
python3 - "$WORK/out" "$WORK/captions/Trip 5.mp4" <<'PY'
import json, os, sys
row, = map(json.loads, open(sys.argv[1]))
assert os.path.samefile(row["output"], sys.argv[2])
PY
if [[ -f "$WORK/captions/TRIP 5.MP4" ]]; then
    mv "$WORK/captions/Trip 5.mp4" "$WORK/captions/rename.tmp"
    mv "$WORK/captions/rename.tmp" "$WORK/captions/TRIP 5.MP4"
    expect 0 "skipped:exists" export "${caption_args[@]}"
fi
printf 'changed' >> "$WORK/captions/Trip 5.mp4"
expect 1 "failed:result_changed" export "${caption_args[@]}"
[[ "$(cat "$WORK/captions/Trip.zh.forced.ass")" == old && ! -e "$WORK/captions/Trip 6.mp4" ]] || fail "Unexpected replacement"

echo "not a movie" > "$WORK/bad.mp4"
expect 1 "failed:not_found failed:unreadable started done" \
  export "$WORK/missing.mp4" "$WORK/bad.mp4" "$MOVIE" --size original --fps 2x --out-dir "$WORK/new/folder"
python3 - "$WORK/out" "$MOVIE" <<'PY'
import hashlib, json, sys
done = next(row for row in map(json.loads, open(sys.argv[1])) if row["event"] == "done")
digest = hashlib.sha256()
with open(sys.argv[2], "rb") as movie:
    for chunk in iter(lambda: movie.read(1024 * 1024), b""):
        digest.update(chunk)
assert done["source_sha256"] == digest.hexdigest()
PY
expect 0 "skipped:exists" export "$MOVIE" --size original --fps 2x --out-dir "$WORK/new/folder"

# A name that belongs to another movie is an error, never a skip. Other settings count as another result.
saved="$(find "$WORK/new/folder" -type f)"
mkdir "$WORK/other"
twin="$WORK/other/$(basename "$MOVIE")"
cp "$MOVIE" "$twin"
expect 0 "skipped:exists" export "$twin" --size original --fps 2x --out-dir "$WORK/new/folder"
printf '\0\0\0\010free' >> "$twin"  # an empty box: the same picture, another file
expect 1 "failed:name_taken" export "$twin" --size original --fps 2x --out-dir "$WORK/new/folder"
expect 1 "skipped:exists failed:name_taken" export "$MOVIE" "$twin" --size original --fps 2x --out-dir "$WORK/new/folder"
expect 1 "failed:name_taken" export "$MOVIE" --size 1440p --fps original --out "$saved"
expect 1 "started done failed:name_taken" export "$twin" "$MOVIE" --size original --fps 2x --out-dir "$WORK/new/folder" --overwrite
expect 0 "skipped:exists" export "$twin" --size original --fps 2x --out-dir "$WORK/new/folder"
# Change the empty box without changing the source's path, inode, byte count or modification time.
python3 - "$twin" <<'PY'
import os, sys
movie = sys.argv[1]
old = os.stat(movie)
with open(movie, "r+b") as stream:
    stream.seek(-4, os.SEEK_END)
    stream.write(b"skip")
os.utime(movie, ns=(old.st_atime_ns, old.st_mtime_ns))
PY
expect 1 "failed:name_taken" export "$twin" --size original --fps 2x --out-dir "$WORK/new/folder"
# A pre-fingerprint export must remain protected even if every field in the old record matches.
key=app.openduckframe.origin
recipe="$(xattr -p "$key" "$saved" | python3 -c 'import json,sys; print(json.load(sys.stdin)["recipe"].split(" ",2)[2])')"
xattr -w "$key" "$recipe" "$saved"
expect 1 "failed:name_taken" export "$twin" --size original --fps 2x --out-dir "$WORK/new/folder"
expect 0 "started done" export "$MOVIE" --size original --fps 2x --out-dir "$WORK/new/folder" --overwrite
[[ "$(count "$WORK/new/folder")" -eq 1 ]] || fail "Expected one saved movie:"

# An in-place edit can retain the origin attribute even if the result no longer opens.
python3 -c 'import os,sys; os.truncate(sys.argv[1],128)' "$saved"
expect 1 "failed:result_changed" export "$MOVIE" --size original --fps 2x --out-dir "$WORK/new/folder"
[[ "$(stat -f %z "$saved")" == 128 ]] || fail "The damaged result was overwritten:"
expect 0 "started done" export "$MOVIE" --size original --fps 2x --out-dir "$WORK/new/folder" --overwrite
expect 0 "skipped:exists" export "$MOVIE" --size original --fps 2x --out-dir "$WORK/new/folder"

# --overwrite must not replace a movie named in the same command.
named="$WORK/other/$(basename "$saved")"
cp "$MOVIE" "$named"
expect 1 "failed:name_taken started done" export "$twin" "$named" --size original --fps 2x --overwrite
cmp -s "$MOVIE" "$named" || fail "--overwrite replaced a movie named in the command:"

# A file saved under the same name while the export runs stays as it is, also with --overwrite.
"$ODF" export "$MOVIE" --size original --fps 2x --out "$WORK/late.mp4" --overwrite --json > "$WORK/out" 2> "$WORK/err" &
until grep -q '"started"' "$WORK/out"; do kill -0 $! || fail "The export never started:"; done
echo "someone else" > "$WORK/late.mp4"
wait $! || fail "The export failed:"
[[ "$(cat "$WORK/late.mp4")" == "someone else" && -s "$WORK/late 2.mp4" ]] || fail "A file saved during the export was replaced:"

# 1440p is already reached, while 4K is out of reach for a source this large.
expect 0 "started done" export "$MOVIE" --size 1440p --fps original --out "$WORK/large.mp4"
expect 0 "skipped:nothing_to_do" export "$WORK/large.mp4" --size 1440p --fps original
expect 1 "failed:unsupported_size" export "$WORK/large.mp4" --size 4k

# "trip" and "trip 1440p" both become "trip 1440p 48fps" at 24 fps.
mkdir "$WORK/pair"
cp "$MOVIE" "$WORK/pair/trip.mp4"
cp "$WORK/large.mp4" "$WORK/pair/trip 1440p.mp4"
expect 1 "started done failed:name_taken" export "$WORK/pair/trip 1440p.mp4" "$WORK/pair/trip.mp4" --size 1440p --out-dir "$WORK/pair/out"
expect 1 "failed:name_taken" export "$WORK/pair/trip.mp4" --size 1440p --out-dir "$WORK/pair/out"
# Sharpness and data rate make another result, also when a name is given.
expect 0 "started done" export "$MOVIE" --size original --fps 2x --sharpen 30 --bitrate low --duration 1 --out "$WORK/small.mp4"
expect 0 "skipped:exists" export "$MOVIE" --size original --fps 2x --sharpen 30 --bitrate low --duration 1 --out "$WORK/small.mp4"
expect 1 "failed:name_taken" export "$MOVIE" --size original --fps 2x --sharpen 30 --duration 1 --out "$WORK/small.mp4"
expect 1 "failed:name_taken" export "$MOVIE" --size original --fps 2x --bitrate low --duration 1 --out "$WORK/small.mp4"
expect 0 "started done" export "$MOVIE" --size original --fps 2x --load medium --threads 1 --out "$WORK/throttled.mp4"
expect 0 "skipped:exists" export "$MOVIE" --size original --fps 2x --load 10 --out "$WORK/throttled.mp4"
echo "Export command passed."
