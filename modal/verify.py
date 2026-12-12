#!/usr/bin/env python3
"""Verifies modal/dispatch.py's orb lifecycle and failure handling on Modal, in an app of its own.

  MODAL_ENVIRONMENT=dev-sandbox python modal/verify.py [case...]    cases: see CASES; none runs them all

Runs dispatch.py as amp orb provider would, as provider "verify" (app amp-orbs-verify, Volume
amp-orbs-verify-state), with a fake token and `sleep infinity` as the bootstrap, since a fake token
can't connect to Amp. Checks each job's exit status, its log, the record, and the orb itself: a marker
process for memory, a marker file for disk. Cases run in order and build on each other. At the end it
terminates every sandbox in the app, deletes every image the records name, and deletes the Volume.
Small sandboxes for a few minutes: a few cents of Modal credit.
"""
import json
import os
import subprocess
import sys
import tempfile
import time
import urllib.request
from pathlib import Path

os.environ.setdefault("MODAL_IMAGE_BUILDER_VERSION", "2025.06")
os.environ["ORBS_PROVIDER"] = "verify"
import modal  # noqa: E402

sys.path.insert(0, str(Path(__file__).resolve().parent))
import dispatch  # noqa: E402

DISPATCH = Path(__file__).resolve().parent / "dispatch.py"
ORB, ORB2, ORB3, ORB4 = "amp-verify-orb", "amp-verify-orb2", "amp-verify-orb3", "amp-verify-orb4"
SNAP, SNAP2, SNAP3 = "verify-snap", "verify-snap2", "verify-snap3"
LOCKS = tempfile.mkdtemp(prefix="amp-orbs-verify-")
out, rc = "", 0
failed = []


def fetch_tini():
    """The static tini that modal/app.py's image installs, from an image built the same way."""
    image = modal.Image.debian_slim(python_version="3.13").apt_install("tini")
    sb = modal.Sandbox.create("sleep", "120", app=dispatch.app(), image=image, timeout=120)
    p = sb.exec("cat", "/usr/bin/tini-static", text=False)
    data = p.stdout.read()
    p.wait()
    sb.terminate()
    path = Path(LOCKS) / "tini-static"
    path.write_bytes(data)
    return str(path)


def run(op, orb=ORB, **env):
    """Runs one job; sets out (its log) and rc."""
    global out, rc
    e = dict(os.environ, ORB_OPERATION=op, ORB_ID=orb, ORB_TOKEN="verify-fake-token", ORB_TYPE="small",
             ORBS_BOOTSTRAP="sh -c '(sleep 1 &); exec sleep infinity'", ORBS_LOCKS=LOCKS, ORBS_TINI=TINI)
    e.update({k: str(v) for k, v in env.items()})
    e = {k: v for k, v in e.items() if v != "UNSET"}
    p = subprocess.run([sys.executable, "-I", str(DISPATCH)], env=e, capture_output=True, text=True, timeout=600)
    out, rc = p.stdout + p.stderr, p.returncode
    print("      " + out.strip().replace("\n", "\n      "))


def check(what, ok):
    print(f"    {'ok' if ok else 'FAILED'}: {what}")
    if not ok:
        failed.append(f"{case_name}: {what}")


def logs(text):
    return text in out


def record(orb=ORB):
    return dispatch.read(dispatch.orb_path(orb)) or {}


def put_record(rec, orb=ORB):
    dispatch.write(dispatch.orb_path(orb), rec)


def sb(orb=ORB):
    return dispatch.running(orb)


def in_orb(cmd, orb=ORB):
    s = sb(orb)
    if not s:
        return 1, "(not running)"
    return dispatch.sh(s, cmd, timeout=120)


# The last line adds the block Amp's orb agent writes to /etc/hosts for its portal hairpin, in its form.
MARKERS = ("setsid sleep 4242 </dev/null >/dev/null 2>&1 & echo kept > /home/user/marker; "
           "grep -q verify-portal /etc/hosts || printf '# amp-orb-portal-hairpin begin\\n127.77.0.1\\tverify-portal.example\\n# amp-orb-portal-hairpin end\\n' >>/etc/hosts")
has_process = "pgrep -f '[s]leep 4242' >/dev/null"  # [s]: not this shell's own command line
has_file = "test \"$(cat /home/user/marker)\" = kept"
ZOMBIES = "for f in $(grep -l '^State:.Z' /proc/[0-9]*/status); do awk '/^(Name|PPid)/{printf \"%s \", $2}' $f; done"


def parent_pid(pid):
    return f"$(awk '/^PPid/{{print $2}}' /proc/{pid}/status)"


def parent(pid):
    """A command that prints the name of the parent of the process pid (a shell expression)."""
    return f"cat /proc/{parent_pid(pid)}/comm"


has_hairpin = "[ $(grep -c -e '^127.77.0.1.verify-portal.example$' -e '^# amp-orb-portal-hairpin end$' /etc/hosts) = 2 ]"


def base_maintain(**base):
    """Sets base.json's current entry (fields to change), then runs a maintain pass that checks it."""
    state = dispatch.read("base.json")
    state.update(checked=0, current=dict(state["current"], **base))
    dispatch.write("base.json", state)
    run("maintain", orb="maintain")
    return dispatch.read("base.json")


def case_base():
    dispatch.remove("base.json")
    run("maintain", orb="maintain", ORBS_BASE_CHECK_EVERY=0)
    real = dispatch.read("base.json") or {}
    cur = real.get("current") or {}
    check("exit 0, Amp's image pinned by digest", rc == 0 and logs("none is pinned yet") and "@sha256:" in cur.get("ref", ""))
    run("maintain", orb="maintain")
    check("within 6 hours a pass doesn't check again", dispatch.read("base.json")["checked"] == real["checked"])
    # A stand-in for an older pin: a small image of its own, since replaced images get deleted.
    stand_in = modal.Image.from_registry("alpine:3.20").build(dispatch.app()).object_id
    now = time.time()
    st = base_maintain(ref="stand-in", image=stand_in, pinned=now - 8 * 86400)
    check("an 8-day-old pin is replaced, though the runtime is the same",
          logs("7 days old") and st["current"]["image"] == cur["image"] and st["replaced"][0]["image"] == stand_in)
    st = base_maintain(ref="stand-in-2", image=stand_in, runtime="older")
    check("a pin of an older runtime is replaced", logs("Amp changed its orb runtime") and st["current"]["ref"] == cur["ref"])
    st["replaced"] = [dict(r, replaced=now - 9 * 86400) for r in st["replaced"]]
    dispatch.write("base.json", st)
    st = base_maintain()
    try:  # Modal can't look an image up; a deleted one fails a sandbox's first command
        sb = modal.Sandbox.create("sleep", "60", app=dispatch.app(), image=modal.Image.from_id(stand_in), timeout=60)
        sb.exec("true").wait()
        sb.terminate()
        gone = False
    except modal.exception.NotFoundError:
        gone = True
    check("replaced images are deleted after 8 days", logs("deleting replaced base image") and st["replaced"] == [] and gone)


def case_fresh_spawn():
    run("spawn")
    check("exit 0", rc == 0)
    check("created from the pinned base image", logs("created from") and logs("@sha256:"))
    check("bootstrap runs as user", in_orb("pgrep -u user -fx 'sleep infinity' >/dev/null")[0] == 0)
    check("hostname is the orb's", in_orb("hostname")[1] == ORB)
    check("/run/lock exists and sudo resolves the hostname",
          in_orb("test -d /run/lock && setpriv --reuid=user --regid=user --init-groups -- sudo -n true 2>&1 | grep -c 'unable to resolve' | grep -qx 0")[0] == 0)
    check("record says running", record().get("state") == "running")
    code, text = in_orb("for i in $(seq 30); do [ -w /var/run/docker.sock ] && break; sleep 1; done; "
                        "setpriv --reuid=user --regid=user --init-groups -- docker run --rm hello-world 2>&1 | grep -m1 Hello")
    check(f"user runs Docker containers ({text[-120:]})", code == 0)
    zombies = in_orb(ZOMBIES)[1]
    check(f"no zombie processes, though the bootstrap and Docker leave orphans ({zombies or 'none'})", not zombies)
    check("the bootstrap and dockerd run under tini",
          in_orb(parent("$(pgrep -u user -fx 'sleep infinity')"))[1] == "tini" and
          in_orb(parent(parent_pid("$(pgrep -x dockerd)")))[1] == "tini")
    in_orb(MARKERS)


def case_idempotent():
    before = sb().object_id
    run("spawn")
    check("exit 0 and already running", rc == 0 and logs("already running"))
    check("same sandbox", sb().object_id == before)


def case_pause():
    run("pause")
    check("exit 0, memory and disk saved", rc == 0 and logs("saved its memory and disk"))
    rec = record()
    check("no sandbox runs", sb() is None)
    check("record has state paused, a disk and a memory snapshot",
          rec.get("state") == "paused" and rec.get("disk") and rec.get("memory") and rec.get("chain_start"))
    run("pause")
    check("a second pause is a no-op", rc == 0 and logs("already paused"))


def case_resume_memory():
    run("spawn")
    check("exit 0, resumed from memory", rc == 0 and logs("resumed from saved memory"))
    check("the marker process survived", in_orb(has_process)[0] == 0)
    check("the marker file survived", in_orb(has_file)[0] == 0)
    check("the bootstrap restarted", in_orb("[ $(pgrep -u user -fxc 'sleep infinity') -ge 1 ]")[0] == 0)
    check("/etc/hosts keeps Amp's portal hairpin, once", in_orb(has_hairpin)[0] == 0)
    check("the memory snapshot is used up", record().get("memory") is None and record().get("chain_start"))


def case_unknown_type():
    run("spawn", orb=ORB2, ORB_TYPE="huge")
    check("exit 3, naming the types", rc == 3 and logs("medium"))


def case_capacity():
    run("spawn", orb=ORB2, MAX_RUNNING_ORBS=1)
    check("exit 3 at the cost cap", rc == 3 and logs("MAX_RUNNING_ORBS=1"))
    check("no sandbox was made", sb(ORB2) is None)


def case_maintain():
    disk = record().get("disk")
    run("maintain", orb="maintain")
    check("exit 0", rc == 0)
    rec = record()
    check("a new disk image was saved", rec.get("disk") and rec.get("disk") != disk)
    check("the orb kept running", sb() is not None and in_orb(has_process)[0] == 0)


def case_crash():
    in_orb("echo after-checkpoint > /home/user/late; sync")
    run("maintain", orb="maintain")
    sb().terminate(wait=True)
    run("spawn", ORBS_TINI="/nonexistent/tini-static")
    check("exit 0, booted from its newest disk", rc == 0 and logs("booted from its saved disk"))
    check("a spawn that can't copy tini in warns and starts the orb anyway",
          logs("tini wasn't copied") and in_orb("pgrep -u user -fx 'sleep infinity' >/dev/null")[0] == 0)
    check("the newest file is there", in_orb("cat /home/user/late")[1] == "after-checkpoint")
    check("processes are gone (no memory after a crash)", in_orb(has_process)[0] != 0)
    check("/etc/hosts keeps Amp's portal hairpin, once", in_orb(has_hairpin)[0] == 0)
    in_orb(MARKERS)


SECRET = "verify-credential-never-in-a-snapshot"


def case_resume_after_disk_boot():
    run("pause")
    run("spawn")
    check("exit 0, resumed from memory", rc == 0 and logs("resumed from saved memory"))
    check("the marker process survived", in_orb(has_process)[0] == 0)


def case_snapshot_pause():
    in_orb(f"install -d -o user -g user /home/user/.config/amp; echo {SECRET} > /home/user/.config/amp/headless.env; "
           f"echo {SECRET} >> /home/user/.amp-bootstrap.log")
    run("pause", ORB_SNAPSHOT_ID=SNAP)
    check("exit 0, project snapshot saved", rc == 0 and logs(f"saved project snapshot {SNAP}"))
    check("the pool has it", dispatch.read(dispatch.pool_path(SNAP)) is not None)
    run("pause", ORB_SNAPSHOT_ID=SNAP)
    check("again: already saved", rc == 0 and logs("already saved"))


def case_snapshot_spawn():
    run("spawn", orb=ORB2, ORB_SNAPSHOT_ID=SNAP)
    check("exit 0, created from the project snapshot", rc == 0 and logs(f"created from project snapshot {SNAP}"))
    check("the project's file is there", in_orb(has_file, ORB2)[0] == 0)
    check("the source thread's credentials were scrubbed",
          in_orb(f"! grep -qr {SECRET} /home/user/.config/amp /home/user/.amp-bootstrap.log", ORB2)[0] == 0)
    check("SSH host keys were made afresh", in_orb("test -f /etc/ssh/ssh_host_ed25519_key", ORB2)[0] == 0)
    check("the source orb's /etc/hosts lines stayed behind", in_orb(f"! grep -q -e verify-portal -e '[[:space:]]{ORB}$' /etc/hosts", ORB2)[0] == 0)


def case_missing_snapshot():
    run("delete", orb=ORB2)
    run("spawn", orb=ORB2, ORB_SNAPSHOT_ID="verify-nope")
    check("exit 0, from the base image, saying so", rc == 0 and logs("isn't in this provider's pool"))
    run("delete", orb=ORB2)


def case_memory_expired():
    rec = record()  # paused, with memory, since snapshot_pause
    put_record(dict(rec, chain_start=time.time() - 7 * 24 * 3600 + 600))
    run("spawn")
    check("exit 0, boots from disk, saying the memory expires", rc == 0 and logs("expires in") and logs("booted from its saved disk"))
    check("the file survived", in_orb(has_file)[0] == 0)
    check("a new memory chain starts", record().get("chain_start") is None)
    in_orb(MARKERS)


def case_disk_gone():
    run("pause")
    rec = record()
    dispatch.delete_image(rec["disk"])
    put_record(dict(rec, memory=None, chain_start=None))
    run("spawn")
    check("exit 0, starts afresh, saying so", rc == 0 and logs("is gone, so it starts afresh"))
    check("the file is gone with the disk", in_orb(has_file)[0] != 0)
    in_orb(MARKERS)


def case_orphan():
    put_record(dict(record(), state="paused"))
    run("maintain", orb="maintain")
    check("maintain stops a sandbox its record calls paused", sb() is None)
    check("its disk was kept", record().get("disk") and record().get("state") == "paused")
    run("spawn")
    check("it spawns again from that disk", rc == 0 and in_orb(has_file)[0] == 0)
    in_orb(MARKERS)


def case_rotate():
    before = sb().object_id
    run("maintain", orb="maintain", ORBS_ROTATE_AFTER=0)
    after = sb()
    check("a new sandbox", after is not None and after.object_id != before)
    check("its processes moved with it", in_orb(has_process)[0] == 0)
    check("/etc/hosts keeps Amp's portal hairpin, once", in_orb(has_hairpin)[0] == 0)
    check("the record follows it", record().get("sandbox") == after.object_id and record().get("state") == "running")


def older_amp_image():
    """The oldest build of Amp's image its registry lists, by digest: a base image no provider has pinned."""
    host, _, path = dispatch.DEFAULT_IMAGE.partition("/")
    repo = path.rpartition(":")[0]
    token = json.load(urllib.request.urlopen(f"https://{host}/v2/token?scope=repository:{repo}:pull&service={host}"))["token"]
    req = urllib.request.Request(f"https://{host}/v2/{repo}/tags/list", headers={"Authorization": f"Bearer {token}"})
    manifests = json.load(urllib.request.urlopen(req, timeout=60))["manifest"].values()
    builds = sorted((int(m["timeUploadedMs"]), t) for m in manifests for t in m.get("tag", []) if t.startswith("amd64-"))
    tag = builds[0][1]
    latest, dispatch.DEFAULT_IMAGE = dispatch.DEFAULT_IMAGE, f"{host}/{repo}:{tag}"
    try:
        return dispatch.amp_image({})[0]
    finally:
        dispatch.DEFAULT_IMAGE = latest


def case_base_deleted():
    """Why maintain may delete a replaced base image: an orb's disk and a project snapshot made from it
    still boot. On a base of its own, since another provider in this environment may share the current pin."""
    saved = dispatch.read("base.json") or {}
    ref = older_amp_image()
    image = modal.Image.from_registry(ref).build(dispatch.app()).object_id
    dispatch.write("base.json", dict(saved, current={"ref": ref, "image": image, "runtime": "-", "pinned": time.time()}))
    try:
        run("spawn", orb=ORB3)
        check("an orb created from a base of its own", rc == 0 and logs(f"created from {ref}"))
        in_orb(MARKERS, ORB3)
        run("pause", orb=ORB3, ORB_SNAPSHOT_ID=SNAP3)
        check("paused, with a project snapshot", rc == 0 and logs(f"saved project snapshot {SNAP3}"))
        dispatch.delete_image(image)
        run("spawn", orb=ORB3)
        check("after its base image is deleted, the orb spawns from its disk",
              rc == 0 and logs("booted from its saved disk") and in_orb(has_file, ORB3)[0] == 0)
        run("spawn", orb=ORB4, ORB_SNAPSHOT_ID=SNAP3)
        check("and a new orb starts from the project snapshot",
              rc == 0 and logs(f"created from project snapshot {SNAP3}") and in_orb(has_file, ORB4)[0] == 0)
    finally:
        dispatch.write("base.json", saved)
        for orb in (ORB3, ORB4):
            run("delete", orb=orb)
        dispatch.delete_image(image)


def case_prune():
    run("spawn", orb=ORB2)
    run("pause", orb=ORB2, ORB_SNAPSHOT_ID=SNAP2, KEEP_SNAPSHOTS=1)
    check("exit 0, the older snapshot pruned", rc == 0 and logs(f"pruning least recently used project snapshot {SNAP}"))
    check("the pool holds only the new one",
          dispatch.read(dispatch.pool_path(SNAP)) is None and dispatch.read(dispatch.pool_path(SNAP2)) is not None)
    run("delete", orb=ORB2)


def case_delete():
    run("delete")
    check("exit 0, deleted", rc == 0 and logs("deleted"))
    check("no sandbox, no record", sb() is None and dispatch.read(dispatch.orb_path(ORB)) is None)
    run("delete")
    check("again: already gone", rc == 0 and logs("already gone"))


CASES = ["base", "fresh_spawn", "idempotent", "pause", "resume_memory", "unknown_type", "capacity", "maintain", "crash",
         "resume_after_disk_boot",
         "snapshot_pause", "snapshot_spawn", "missing_snapshot", "memory_expired", "disk_gone", "orphan", "rotate",
         "prune", "base_deleted", "delete"]


def cleanup():
    app = dispatch.app()
    for s in modal.Sandbox.list(app_id=app.app_id):
        s.terminate()
    images = []
    for folder in ("orbs", "snapshots"):
        try:
            for e in dispatch.volume().listdir(folder):
                rec = dispatch.read(e.path) or {}
                images += [rec.get("disk"), rec.get("image")] + rec.get("trash", [])
        except Exception:
            pass
    for i in filter(None, images):
        dispatch.delete_image(i)
    modal.Volume.objects.delete("amp-orbs-verify-state", allow_missing=True)


if __name__ == "__main__":
    TINI = fetch_tini()
    cases = sys.argv[1:] or CASES
    started = time.time()
    try:
        for case_name in cases:
            print(f"  {case_name}")
            globals()[f"case_{case_name}"]()
    finally:
        cleanup()
    print(json.dumps({"cases": len(cases), "failed": failed, "seconds": round(time.time() - started)}, indent=1))
    sys.exit(1 if failed else 0)
