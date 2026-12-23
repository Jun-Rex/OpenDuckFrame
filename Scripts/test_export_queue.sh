#!/bin/bash
# Exercises the actual detached worker without a GPU, a server or a mounted share.
set -euo pipefail
ODF="${1:?usage: test_export_queue.sh ODF MOVIE}"
MOVIE="${2:?usage: test_export_queue.sh ODF MOVIE}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
HOME="$WORK" CFFIXED_USER_HOME="$WORK" python3 - "$ODF" "$MOVIE" "$WORK" <<'PY'
import fcntl, json, os, pathlib, signal, subprocess, sys, time, uuid

odf, movie, home = sys.argv[1:]
root = pathlib.Path(home)
jobs = root / "Library/Application Support/OpenDuckFrame/Jobs"
missing = root / "missing.mp4"
absent = pathlib.Path("/Volumes") / ("odf-test-" + str(uuid.uuid4()))

def run(*args, status=0):
    result = subprocess.run([odf, *args, "--json"], capture_output=True, text=True, timeout=20)
    assert result.returncode == status, (args, result)
    return [json.loads(line) for line in result.stdout.splitlines()]

for args in [("--fps", "90"), ("--slow", "3"), ("--start", "nan"), ("--duration", "inf"),
             ("--duration", "-1"), ("--load", "9"), ("--load", "101"), ("--threads", "0"), ("--wait-for-destination", "-1")]:
    run("export", movie, *args, status=2)
for url in ["file:///tmp/movie.mp4", "ftp://example.org/a.mp4"]:
    run("export", url, status=2)
assert "original" in run("info", movie)[0]["available_fps"]
opts = ["--fps", "original", "--size", "original"]
assert run("export", movie, *opts, "--load", "low", "--threads", "1",
           "--pause-on-battery", "--pause-when-hot")[0]["reason"] == "nothing_to_do"
assert run("export", movie, "--fps", "original", "--out", absent / "a.mp4",
           "--wait-for-destination", "0", status=1)[0]["error"] == "destination_unavailable"
a, b = run("add", movie, missing, *opts)
assert a["id"] != b["id"] and a["event"] == b["event"] == "added"
assert jobs.is_dir()
args = json.loads((jobs / (a["id"] + ".json")).read_text())["arguments"]
assert args[args.index("--load") + 1] == "60"
assert run("jobs", a["id"], "--wait")[0]["state"] == "completed"
assert run("jobs", b["id"], "--wait", status=1)[0]["error"] == "not_found"
assert run("retry", b["id"])[0]["state"] == "queued"
assert run("jobs", b["id"], "--wait", status=1)[0]["error"] == "not_found"
active = run("add", movie, "--fps", "original", "--out-dir", absent / "videos", "--load", "30")[0]["id"]
for _ in range(50):
    if run("jobs", active)[0]["phase"] == "waiting":
        break
    time.sleep(.1)
else:
    raise AssertionError("Worker did not enter the destination wait")
pending = run("add", missing)[0]["id"]
assert run("jobs", pending)[0]["state"] == "queued"
assert len(run("clear")) == 2
assert len(run("jobs")) == 2
run("cancel", pending, active)
for job in [pending, active]:
    assert run("jobs", job, "--wait", status=130)[0]["error"] == "stopped"
assert not absent.exists()
assert len(run("clear")) == 2 and not run("jobs")
# Keep the worker locked so the URL never reaches the network.
with (jobs / ".worker").open("r+") as lock:
    fcntl.flock(lock, fcntl.LOCK_EX)
    for fps in ("60", "120", "2x", "original"):
        extra = ["--fps", fps, "--slow", "4", "--start", "2.25", "--duration", "8.5"]
        jid = run("add", movie, *extra)[0]["id"]
        args = json.loads((jobs / (jid + ".json")).read_text())["arguments"]
        for flag, value in zip(extra[::2], extra[1::2]):
            assert args[args.index(flag) + 1] == value
        run("cancel", jid)
        assert len(run("clear")) == 1
    link = run("add", "https://example.org/movie.mp4?test=private", "--keep-download")[0]
    assert link["input"] == "https://example.org/movie.mp4"
    assert "test=private" not in (jobs / (link["id"] + ".json")).read_text()
    assert run("cancel", link["id"])[0]["error"] == "stopped"
    assert len(run("clear")) == 1
    assert not list(jobs.glob("*.source"))
# Kill only the worker serving this temporary queue, then use --version to trigger recovery.
def crash(name, runs, boot=None):
    job = run("add", movie, "--fps", "original", "--out-dir", absent / name)[0]["id"]
    path = jobs / (job + ".json")
    seen = set()
    for attempt in range(runs):
        for _ in range(100):
            waiting = [json.loads(line) for line in (jobs / "worker.log").read_text().splitlines()
                       if job in line and '"waiting"' in line]
            if waiting and waiting[-1]["pid"] not in seen:
                break
            time.sleep(.1)
        else:
            raise AssertionError("Worker did not restart")
        pid = waiting[-1]["pid"]
        seen.add(pid)
        record = json.loads(path.read_text())
        assert record["restarts"] == attempt and record["state"] == "running"
        assert record.get("eased", False) == (boot is not None and attempt > 0)
        os.kill(pid, signal.SIGKILL)
        for _ in range(100):
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                break
            time.sleep(.05)
        if boot:
            path.write_text(json.dumps(record | {"boot": boot}))
        subprocess.run([odf, "--version"], check=True, capture_output=True)
    return run("jobs", job, "--wait", status=1)[0]["error"]

assert crash("crash", 3) == "processing"
# A job from another start of the Mac was cut off by the restart. Twice is enough.
assert crash("restart", 2, boot="earlier") == "mac_restarted"
assert pathlib.Path(movie).is_file()
print("Export queue passed.")
PY
