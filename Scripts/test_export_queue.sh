#!/bin/bash
# Exercises the actual detached worker without a GPU, a server or a mounted share.
set -euo pipefail
# With the odf of an earlier release it also checks what happens to its worker after an update.
ODF="${1:?usage: test_export_queue.sh ODF MOVIE [EARLIER_ODF]}"
MOVIE="${2:?usage: test_export_queue.sh ODF MOVIE [EARLIER_ODF]}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
HOME="$WORK" CFFIXED_USER_HOME="$WORK" python3 - "$ODF" "$MOVIE" "$WORK" "${3:-}" <<'PY'
import fcntl, http.server, json, os, pathlib, signal, subprocess, sys, threading, time, uuid

odf, movie, home, earlier = sys.argv[1:]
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

def wait_for_phase(jid, phase):
    for _ in range(60):
        row = run("jobs", jid)[0]
        if row["phase"] == phase:
            return row
        time.sleep(.05)
    raise AssertionError((phase, row))

# Hold an active job and a queued one. The remaining movie must finish even
# when the two earlier records are still present and no share was mounted.
active = run("add", movie, "--fps", "original", "--out-dir", absent / "pause")[0]["id"]
wait_for_phase(active, "waiting")
pending, later = [row["id"] for row in run("add", missing, movie, *opts)]
row = run("pause", pending)[0]
assert (row["state"], row["phase"], row["reason"], row["pause_requested"]) == ("queued", "paused", "user", True)
assert run("pause", pending)[0]["pause_requested"]
assert run("pause", active)[0]["pause_requested"]
row = wait_for_phase(active, "paused")
assert row["state"] == "queued" and row["reason"] == "user" and not row["error"]
assert run("jobs", later, "--wait")[0]["state"] == "completed"
assert not run("clear")  # The later movie is in the same batch as a held job.
subprocess.run([odf, "--version"], check=True, capture_output=True)
assert run("jobs", pending)[0]["phase"] == "paused"
assert run("jobs", active)[0]["phase"] == "paused"
run("pause", later, status=2)
run("resume", active, later, status=2)
assert run("jobs", active)[0]["phase"] == "paused"
assert not run("resume", active)[0]["pause_requested"]
wait_for_phase(active, "waiting")
run("pause", active)
wait_for_phase(active, "paused")
assert run("cancel", active)[0]["error"] == "stopped"
assert not run("resume", pending)[0]["pause_requested"]
assert run("jobs", pending, "--wait", status=1)[0]["error"] == "not_found"
assert not absent.exists()
assert len(run("clear")) == 3 and not run("jobs")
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
    local = run("add", movie, *opts)[0]["id"]
    run("pause", local, link["id"], status=2)
    assert not run("jobs", local)[0]["pause_requested"]
    run("resume", link["id"], status=2)
    # An earlier worker finishing a download cannot honor manual holds.
    link_path = jobs / (link["id"] + ".json")
    old = link_path.read_bytes()
    link_path.write_text(json.dumps(json.loads(old) | {"state": "running", "build": -1}))
    run("pause", local, status=2)
    link_path.write_bytes(old)
    run("pause", local)
    assert run("cancel", local)[0]["error"] == "stopped"
    assert run("cancel", link["id"])[0]["error"] == "stopped"
    assert len(run("clear")) == 2
    assert not list(jobs.glob("*.source"))

# A different queued movie must not claim a paused target. Even before
# publication, opening that output with a different recipe invalidates parts.
target = absent / "reserved.mp4"
with (jobs / ".worker").open("r+") as lock:
    fcntl.flock(lock, fcntl.LOCK_EX)
    first, sibling = run("add", missing, movie, "--fps", "original", "--out-dir", absent, "--wait-for-destination", "0")
    held_path = jobs / (first["id"] + ".json")
    held_path.write_text(json.dumps(json.loads(held_path.read_text()) | {"output": str(target)}))
    run("pause", first["id"])
    sibling_path = jobs / (sibling["id"] + ".json")
    data = json.loads(sibling_path.read_text())
    data["arguments"] = ["--fps", "original", "--out", str(target), "--wait-for-destination", "0"]
    sibling_path.write_text(json.dumps(data))
other = run("add", movie, "--fps", "original", "--out", target, "--wait-for-destination", "0")[0]
for other_id in [sibling["id"], other["id"]]:
    assert run("jobs", other_id, "--wait", status=1)[0]["error"] == "name_taken"
for extra in ([], ["--overwrite"]):
    conflict = run("export", movie, "--fps", "original", "--out", target,
                   "--wait-for-destination", "0", *extra, status=1)[0]
    assert conflict["error"] == "name_taken" and "paused" in conflict["message"], conflict
# An old subtitle also must not divert a new export onto a held output.
with (jobs / ".worker").open("r+") as lock:
    fcntl.flock(lock, fcntl.LOCK_EX)
    held = root.resolve() / "protected 2.mp4"
    held_path.write_text(json.dumps(json.loads(held_path.read_text()) | {"checkpointTarget": str(held)}))
    (root / "protected.zh.srt").write_text("original subtitle")
    for extra in ([], ["--overwrite"]):
        conflict = run("export", movie, *opts, "--duration", "0.2", "--out", held.with_name("protected.mp4"),
                       *extra, status=1)[0]
        assert conflict["error"] == "name_taken" and "paused" in conflict["message"], conflict
        assert not held.exists()
    mixed_case = root / "PROTECTED 2.mp4"
    mixed_case.write_text("existing movie")
    if held.exists():  # Case-insensitive volume
        third = held.with_name("protected 3.mp4")
        held_path.write_text(json.dumps(json.loads(held_path.read_text()) | {"checkpointTarget": str(third)}))
        conflict = run("export", movie, *opts, "--duration", "0.2", "--out", held.with_name("protected.mp4"), status=1)[0]
        assert conflict["error"] == "name_taken" and "paused" in conflict["message"], conflict
        assert mixed_case.read_text() == "existing movie" and not third.exists()
run("cancel", first["id"])
later = run("add", movie, "--fps", "original", "--out", target, "--wait-for-destination", "0")[0]
assert run("jobs", later["id"], "--wait", status=1)[0]["error"] == "destination_unavailable"
assert len(run("clear")) == 4

# A changed input must not silently take over an existing checkpoint.
with (jobs / ".worker").open("r+") as lock:
    fcntl.flock(lock, fcntl.LOCK_EX)
    jid = run("add", movie, *opts)[0]["id"]
    path = jobs / (jid + ".json")
    path.write_text(json.dumps(json.loads(path.read_text()) | {"checkpointFingerprint": "0"*64}))
    run("pause", jid)
run("resume", jid)
assert run("jobs", jid, "--wait", status=1)[0]["error"] == "source_changed"
run("retry", jid)
assert run("jobs", jid, "--wait")[0]["state"] == "completed"
assert len(run("clear")) == 1

def record(job):
    return json.loads((jobs / (job + ".json")).read_text())

def worker(job, seen=()):
    for _ in range(100):
        waiting = [json.loads(line) for line in (jobs / "worker.log").read_text().splitlines()
                   if job in line and '"waiting"' in line]
        if waiting and waiting[-1]["pid"] not in seen:
            return waiting[-1]["pid"]
        time.sleep(.1)
    raise AssertionError("Worker did not start")

def gone(pid):
    for _ in range(100):
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return
        time.sleep(.05)
    raise AssertionError("Worker still runs")

# A worker exit while acknowledging a pause must not restart that job.
jid = run("add", movie, "--fps", "original", "--out-dir", absent / "interrupted")[0]["id"]
pid = worker(jid)
os.kill(pid, signal.SIGKILL)
gone(pid)
path = jobs / (jid + ".json")
path.write_text(json.dumps(record(jid) | {"pauseRequested": True, "fraction": 0.4}))
row = wait_for_phase(jid, "paused")
assert row["fraction"] == .4 and row["state"] == "queued" and record(jid)["restarts"] == 0
assert run("cancel", jid)[0]["error"] == "stopped" and len(run("clear")) == 1

# Kill only the worker serving this temporary queue, then use --version to trigger recovery.
# A record from before this start of the Mac was cut off by the restart, unless the job only waited.
def crash(name, runs, restarted=None, reason=None):
    job = run("add", movie, "--fps", "original", "--out-dir", absent / name)[0]["id"]
    path = jobs / (job + ".json")
    seen = set()
    for attempt in range(runs):
        pid = worker(job, seen)
        seen.add(pid)
        state = record(job)
        assert state["restarts"] == attempt and state["state"] == "running"
        assert state.get("eased", False) == (restarted == "progress" and attempt > 0)
        os.kill(pid, signal.SIGKILL)
        gone(pid)
        if restarted:
            path.write_text(json.dumps(state | {"phase": restarted, "reason": reason}))
            os.utime(path, (1, 1))
        subprocess.run([odf, "--version"], check=True, capture_output=True)
    return run("jobs", job, "--wait", status=1)[0]["error"]

assert crash("crash", 3) == "processing"
assert crash("waiting", 3, restarted="waiting") == "processing"
assert crash("battery", 3, restarted="paused", reason="battery") == "processing"
assert crash("restart", 2, restarted="progress") == "mac_restarted"
if earlier:
    # The worker of an earlier release goes on after an update. The new version takes over all of its work.
    first = json.loads(subprocess.run([earlier, "add", movie, "--fps", "original", "--out-dir", absent / "update", "--json"],
                                      check=True, capture_output=True, text=True).stdout)["id"]
    old = worker(first)
    second = run("add", movie, "--fps", "original", "--size", "original")[0]["id"]
    gone(old)
    new = worker(first, {old})
    state = record(first)
    assert state["build"] > 0 and state["restarts"] == 0 and not state.get("eased"), state
    assert run("jobs", second)[0]["state"] == "queued"
    run("jobs")
    os.kill(new, 0)  # The same version leaves it alone.
    run("cancel", first)
    assert run("jobs", second, "--wait")[0]["state"] == "completed"
    # A link would have to be downloaded again, so the earlier version keeps that one until the new version adds a job.
    class Slow(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            self.send_response(200)
            self.send_header("Content-Type", "video/mp4")
            self.send_header("Content-Length", "1000000")
            self.end_headers()
            self.wfile.write(bytes(1000))
            time.sleep(30)
        def log_message(self, *args): pass
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Slow)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    link = json.loads(subprocess.run([earlier, "add", f"http://127.0.0.1:{server.server_port}/movie.mp4", "--json"],
                                     check=True, capture_output=True, text=True).stdout)["id"]
    for _ in range(100):
        if record(link).get("phase") == "downloading":
            break
        time.sleep(.1)
    old = next(json.loads(line)["pid"] for line in (jobs / "worker.log").read_text().splitlines() if link in line)
    run("jobs")
    os.kill(old, 0)
    assert record(link)["state"] == "running" and not record(link).get("build")
    third = run("add", movie, "--fps", "original", "--size", "original", "--content", "animation")[0]["id"]
    gone(old)
    for _ in range(100):
        if record(link).get("build") and record(link).get("phase") == "downloading":
            break
        time.sleep(.1)
    else:
        raise AssertionError(record(link))
    run("cancel", link)
    assert run("jobs", third, "--wait")[0]["state"] == "completed"
assert pathlib.Path(movie).is_file()
print("Export queue passed.")
PY
