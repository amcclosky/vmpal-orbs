#!/usr/bin/env python3
"""Amp self-hosted orb provider dispatch program for Modal Sandboxes (docs/modal.md).

  ORBS_PROVIDER=<provider> amp orb provider modal/dispatch.py     (modal/app.py runs it on Modal)

Contract (https://ampcode.com/docs/orbs/self-hosted): one run per job, the job in env vars:
  ORB_OPERATION spawn|pause|delete, ORB_ID, ORB_IMAGE, ORB_SNAPSHOT_ID, ORB_TYPE, ORB_TOKEN, AMP_URL
Every operation is idempotent and holds a per-orb lock, and finishes well inside Amp's limits (5 min,
10 min for a pause that saves a project snapshot).

Mapping onto Modal, all in app amp-orbs-<provider> of the current Modal environment:
  orb              -> while it runs, a VM-runtime Sandbox named ORB_ID with memory snapshots enabled
  record           -> orbs/<ORB_ID>.json on Volume amp-orbs-<provider>-state: the orb's newest disk image,
                      the image its sandbox booted from, its memory snapshot and when that snapshot's
                      chain began, and images to delete. A memory snapshot restores only while the image
                      its sandbox booted from exists, so that image is kept as long as the chain is.
  pause            -> a filesystem snapshot (the disk, kept until delete), then a memory snapshot (its
                      processes, valid 7 days from the first snapshot in a chain), which ends the sandbox
  spawn, paused    -> restore the memory snapshot while it has an hour left, else boot the disk image
  ORB_SNAPSHOT_ID  -> snapshots/<id>.json: the orb's disk, booted once without processes and scrubbed of
                      credentials; each provider keeps its KEEP_SNAPSHOTS most recently used
  ORB_TYPE         -> CPU cores and memory from modal/orb-types: the type is the limit, half of it the
                      request. A spawn past MAX_RUNNING_ORBS running orbs fails with exit 3.
  delete           -> terminate, delete the orb's images and its record

Modal sandboxes run no systemd: spawn points Docker at the cgroupfs driver and starts the bootstrap
itself, detached and as `user`. What the provider can't fix fails the job with
"error: <what went wrong>. <what to do>".
"""
import contextlib
import fcntl
import functools
import io
import json
import os
import re
import sys
import tempfile
import time
from pathlib import Path

# Modal workspaces made before 2025 default to image builder 2023.12, which the current SDK refuses.
os.environ.setdefault("MODAL_IMAGE_BUILDER_VERSION", "2025.06")
import modal  # noqa: E402
from modal.exception import AlreadyExistsError, NotFoundError  # noqa: E402

HERE = Path(__file__).resolve().parent
# Not AMP_*: amp orb provider passes its own AMP_* variables to no dispatch program.
NAME = os.environ.get("ORBS_PROVIDER", "")
ORB_TYPES = Path(os.environ.get("ORBS_TYPES", HERE / "orb-types"))
DEFAULT_TYPE = "medium"
DEFAULT_IMAGE = "us-central1-docker.pkg.dev/amp-prod-0/amp-orb/amp-orb:latest"
# Running orbs this provider allows at once: a cost cap, as this Mac's CPU and memory limit is for vmpal-mini.
MAX_RUNNING_ORBS = int(os.environ.get("MAX_RUNNING_ORBS", "10"))
# Project snapshots each provider keeps, least recently used first out.
KEEP_SNAPSHOTS = int(os.environ.get("KEEP_SNAPSHOTS", "25"))
SANDBOX_TIMEOUT = 24 * 3600  # Modal's maximum
MEMORY_SNAPSHOT_LIFE = 7 * 24 * 3600  # from the first snapshot in a chain; re-snapshots inherit it
MEMORY_SNAPSHOT_MARGIN = 3600  # restore only with this much left, so the restored orb can pause again
# What spawn starts in the orb. modal/verify.py replaces it, since its fake token can't connect.
BOOTSTRAP = os.environ.get("ORBS_BOOTSTRAP", "amp orb bootstrap")
# A sandbox ends at Modal's 24-hour limit: maintain moves an orb running this long into a new one.
ROTATE_AFTER = int(os.environ.get("ORBS_ROTATE_AFTER", 23 * 3600))
LOCK_DIR = Path(os.environ.get("ORBS_LOCKS", Path(tempfile.gettempdir()) / f"amp-orbs-{NAME}"))

OPERATION = os.environ.get("ORB_OPERATION", "")
ORB_ID = os.environ.get("ORB_ID", "")


def log(msg):
    print(f"[amp-orbs {OPERATION or '?'} {ORB_ID or '?'}] {msg}", file=sys.stderr, flush=True)


class Fail(Exception):
    def __init__(self, msg, code=1):
        super().__init__(msg)
        self.code = code


def fail(msg, code=1):
    raise Fail(msg, code)


@functools.cache
def app():
    return modal.App.lookup(app_name(), create_if_missing=True)


@functools.cache
def volume():
    return modal.Volume.from_name(f"amp-orbs-{NAME}-state", create_if_missing=True)


def app_name():
    return f"amp-orbs-{NAME}"


# Records: small JSON files on the provider's Volume, readable from anywhere with the workspace's credentials.
def read(path):
    try:
        return json.loads(b"".join(volume().read_file(path)))
    except (FileNotFoundError, NotFoundError):
        return None


def write(path, data):
    with volume().batch_upload(force=True) as batch:
        batch.put_file(io.BytesIO(json.dumps(data, indent=1).encode()), path)


def remove(path):
    with contextlib.suppress(FileNotFoundError, NotFoundError):
        volume().remove_file(path)


def orb_path(orb_id):
    return f"orbs/{orb_id}.json"


def pool_path(snapshot_id):
    return f"snapshots/{snapshot_id}.json"


@contextlib.contextmanager
def lock(name, timeout, why):
    """One holder at a time, among this machine's jobs: the provider runs every job in one container."""
    LOCK_DIR.mkdir(parents=True, exist_ok=True)
    with open(LOCK_DIR / f"{name}.lock", "w") as f:
        deadline = time.time() + timeout
        while True:
            try:
                fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if time.time() > deadline:
                    fail(f"another job held the {why} lock for {timeout} s. Look for a stuck dispatch.py in the provider's log; Amp retries the job.")
                time.sleep(0.5)
        yield


def delete_image(image_id):
    try:
        modal.Image.objects.delete(image_id)
    except NotFoundError:
        pass


def sh(sb, script, *, env=None, timeout=60):
    """Run a bash script as root in the sandbox: (exit status, output)."""
    p = sb.exec("bash", "-c", script, env=env, timeout=timeout)
    out = p.stdout.read() + p.stderr.read()
    p.wait()
    return p.returncode, out.strip()


def running(orb_id):
    """The orb's running sandbox, or None. Only a running sandbox answers to its name."""
    try:
        sb = modal.Sandbox.from_name(app_name(), orb_id)
    except NotFoundError:
        return None
    return sb if sb.poll() is None else None


def responsive(sb):
    try:
        return sh(sb, "true", timeout=30)[0] == 0
    except Exception:
        return False


def type_spec(name):
    """(cores, memory GiB) for an orb type, or None."""
    for line in ORB_TYPES.read_text().splitlines():
        f = line.split()
        if f and not f[0].startswith("#") and f[0] == name:
            return float(f[1]), int(f[2])
    return None


def type_names():
    return [line.split()[0] for line in ORB_TYPES.read_text().splitlines() if line.split() and not line.startswith("#")]


def sandbox_args(spec):
    cores, gib = spec
    return dict(app=app(), runtime="vm", timeout=SANDBOX_TIMEOUT, cpu=(cores / 2, cores),
                memory=(gib * 1024 // 2, gib * 1024), _experimental_enable_snapshot=True)


def tags(orb_id):
    return {"provider": NAME, "orb": orb_id}


# Run as root in every spawned orb. Modal sandboxes have no systemd: Amp's image configures Docker for
# systemd's cgroup driver, which fails without it, and nothing would start dockerd. Agent commands run
# with sudo's groups, so the socket is opened to everyone, as on vmpal-mini (user has passwordless root).
PREPARE = r"""
hostname "$ORB_ID" 2>/dev/null || true
# Modal's /run is a bare tmpfs: no /run/lock (Amp's Desktop setup locks there), and /etc/hosts doesn't
# name the orb, so sudo warns on every call.
install -d -m 1777 /run/lock
# Modal rewrites /etc/hosts when it restores memory or boots a disk, which drops what Amp's orb agent added
# (its portal hairpin). Add back the saved lines whose names Modal's file doesn't already have.
if [ -f /var/lib/amp-orbs/hosts ]; then
  add=$(awk 'NR == FNR { seen[$0] = 1; if ($1 !~ /^#/) for (i = 2; i <= NF; i++) name[$i] = 1; next }
             NF == 0 || seen[$0] { next }
             $1 !~ /^#/ { for (i = 2; i <= NF; i++) if (name[$i]) next }
             { print }' /etc/hosts /var/lib/amp-orbs/hosts)
  [ -z "$add" ] || printf '%s\n' "$add" >>/etc/hosts
fi
grep -q "[[:space:]]$ORB_ID\$" /etc/hosts 2>/dev/null || echo "127.0.1.1 $ORB_ID" >>/etc/hosts
[ -f /etc/ssh/ssh_host_ed25519_key ] || ssh-keygen -A >/dev/null 2>&1 || true
if [ -f /etc/docker/daemon.json ] && grep -q systemd /etc/docker/daemon.json; then
  printf '{\n\t"exec-opts": ["native.cgroupdriver=cgroupfs"]\n}\n' >/etc/docker/daemon.json
fi
# PID 1 is Modal's runch-agent, which doesn't reap orphans: Chrome alone leaves dozens of zombies a day.
# So dockerd and the bootstrap start under this subreaper, which adopts their orphans and reaps them.
install -d /usr/local/lib/amp-orbs
cat >/usr/local/lib/amp-orbs/reaper.py <<'REAPER'
import ctypes, os, signal, sys
ctypes.CDLL(None).prctl(36, 1, 0, 0, 0)  # PR_SET_CHILD_SUBREAPER
child = os.fork()
if child == 0:
    os.execvp(sys.argv[1], sys.argv[1:])
for s in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP, signal.SIGQUIT, signal.SIGUSR1, signal.SIGUSR2):
    signal.signal(s, lambda n, _: os.kill(child, n))
while True:
    pid, status = os.wait()
    if pid == child:
        sys.exit(os.waitstatus_to_exitcode(status) % 256)
REAPER
reaper=$(command -v python3 >/dev/null && echo /usr/local/lib/amp-orbs/reaper.py || true)
if command -v dockerd >/dev/null && ! pgrep -x dockerd >/dev/null; then
  # The launcher waits on dockerd rather than exit, since an exiting orphan stays a zombie under PID 1.
  setsid ${reaper:+python3 "$reaper"} sh -c 'dockerd >>/var/log/dockerd.log 2>&1 &
    for i in $(seq 60); do [ -S /var/run/docker.sock ] && chmod 666 /var/run/docker.sock && break; sleep 1; done
    wait' \
    </dev/null >/dev/null 2>&1 &
fi
true
"""

# Starts the bootstrap detached, as user, with ORB_TOKEN and AMP_URL from the exec's environment: they
# never appear on a command line. Detached, because Modal refuses a memory snapshot while an exec runs.
START_BOOTSTRAP = r"""
set -e
[ -n "${AMP_URL:-}" ] || unset AMP_URL
f=/home/user/.amp-bootstrap.log
[ -f "$f" ] || install -m 600 -o user -g user /dev/null "$f"
cd /home/user
reaper=$(command -v python3 >/dev/null && echo /usr/local/lib/amp-orbs/reaper.py || true)  # see PREPARE
setsid ${reaper:+python3 "$reaper"} setpriv --reuid=user --regid=user --init-groups -- \
  env HOME=/home/user USER=user LOGNAME=user SHELL=/bin/bash bash -lc "exec $ORBS_BOOTSTRAP" \
  </dev/null >>"$f" 2>&1 &
echo "$!"
"""

# Before a project snapshot, in a sandbox booted from the orb's disk (so no process of the thread runs):
# remove what belongs to the source thread, as golden/ansible/files/seal-identity does on vmpal-mini.
SCRUB = r"""
set -e
for f in /home/user/.config/amp/headless-bootstrap.env /home/user/.config/amp/headless.env; do
  [ ! -f "$f" ] || : >"$f"
done
rm -f /run/amp-headless-env.applied.sha256 /home/user/.amp-bootstrap.log /var/lib/amp-orbs/hosts
rm -f /etc/ssh/ssh_host_* /var/lib/docker/engine-id
sync
echo SCRUBBED
"""


def base_image():
    return modal.Image.from_registry(os.environ.get("ORB_IMAGE") or DEFAULT_IMAGE)


def running_count():
    return sum(1 for _ in modal.Sandbox.list(app_id=app().app_id, tags={"provider": NAME}))


def create(image, spec):
    """Create the orb's sandbox from an image: (sandbox, made it). Adopts a running one of the same name."""
    try:
        sb = modal.Sandbox.create("sleep", "infinity", image=image, name=ORB_ID, tags=tags(ORB_ID), **sandbox_args(spec))
    except AlreadyExistsError:
        return modal.Sandbox.from_name(app_name(), ORB_ID), False
    except getattr(modal.exception, "ResourceExhaustedError", ()) as e:
        fail(f"Modal couldn't schedule a sandbox of this orb's type: {e}. Pick a smaller orb type; Amp retries the spawn.", 3)
    # An image that has gone (deleted, expired) only fails at the first command.
    try:
        sh(sb, "true", timeout=60)
    except NotFoundError:
        sb.terminate()
        raise
    return sb, True


def restore_memory(rec):
    """The orb's sandbox restored from its memory snapshot, or None when that can't be done."""
    mem, chain = rec.get("memory"), rec.get("chain_start")
    if not mem or not chain:
        return None
    left = chain + MEMORY_SNAPSHOT_LIFE - time.time()
    if left < MEMORY_SNAPSHOT_MARGIN:
        log(f"the orb's saved memory expires in {max(0, int(left // 60))} min, so it boots from its disk: processes are gone; Amp runs .agents/resume")
        return None
    try:
        sb = restore(mem, ORB_ID)
    except AlreadyExistsError:
        return modal.Sandbox.from_name(app_name(), ORB_ID)
    except Exception as e:
        log(f"the orb's saved memory didn't restore, so it boots from its disk: processes are gone; Amp runs .agents/resume. Modal: {type(e).__name__}: {e}")
        return None
    log("resumed from saved memory: its processes kept running")
    return sb


def restore(mem, orb_id):
    """A running sandbox restored from a memory snapshot, or an exception."""
    sb = modal.Sandbox._experimental_from_snapshot(modal.SandboxSnapshot.from_id(mem))
    try:
        sb.set_tags(tags(orb_id))  # a restored sandbox keeps its name, not its tags
        if responsive(sb):
            return sb
    except Exception:
        pass
    with contextlib.suppress(Exception):
        sb.terminate()
    raise RuntimeError(f"the restored sandbox {sb.object_id} exited at once (exit {sb.poll()})")


def project_image(snap_id):
    """The pool's image for a project snapshot, marked as used now, or None. Call under the snapshots lock."""
    if not snap_id:
        return None
    rec = read(pool_path(snap_id))
    if not rec:
        log(f"project snapshot {snap_id} isn't in this provider's pool; Amp runs .agents/setup again")
        return None
    rec["used"] = time.time()
    write(pool_path(snap_id), rec)
    return rec["image"]


def do_spawn():
    if not os.environ.get("ORB_TOKEN"):
        fail("spawn needs ORB_TOKEN, which Amp sets. Run dispatch.py only from amp orb provider.", 2)
    orb_type = os.environ.get("ORB_TYPE") or DEFAULT_TYPE
    spec = type_spec(orb_type)
    if not spec:
        fail(f"orb type {orb_type} doesn't run on this provider; it runs: {' '.join(type_names())}", 3)
    rec = read(orb_path(ORB_ID)) or {}
    sb, made = running(ORB_ID), False
    if sb and not responsive(sb):
        log("it runs but can't run commands; saving its disk and starting it again")
        with contextlib.suppress(Exception):
            rec = save_disk(ORB_ID, sb, rec, timeout=120)
        sb.terminate(wait=True)
        sb = None
    if sb:
        log("already running")
    else:
        with lock(".capacity", 240, "capacity"):
            n = running_count()
            if n >= MAX_RUNNING_ORBS:
                fail(f"this provider already runs {n} orbs, its limit (MAX_RUNNING_ORBS={MAX_RUNNING_ORBS}). Archive threads you're done with so their orbs pause; Amp retries the spawn.", 3)
            sb = restore_memory(rec)
            if sb:
                made = True
            else:
                sb, made, rec = boot_from_disk(rec, spec)
    try:
        code, out = sh(sb, PREPARE, env={"ORB_ID": ORB_ID}, timeout=60)
        if code:
            log(f"warning: preparing the orb failed: {out[-300:]}")
        env = {"ORB_TOKEN": os.environ["ORB_TOKEN"], "AMP_URL": os.environ.get("AMP_URL", ""), "ORBS_BOOTSTRAP": BOOTSTRAP}
        code, out = sh(sb, START_BOOTSTRAP, env=env, timeout=60)
        if code:
            fail(f"Amp's bootstrap didn't start in the orb: {out[-300:]}. Amp retries the spawn.")
    except BaseException:
        if made:
            log("stopping the sandbox this failed spawn started; the orb's saved disk and memory are kept")
            with contextlib.suppress(Exception):
                sb.terminate()
        raise
    # The memory snapshot is used up: after a crash the orb boots from its newest disk, not old memory.
    # chain_start stays when it was restored from memory, since its next snapshot inherits that expiry.
    if made or not rec.get("started"):
        rec["started"] = time.time()
    rec.update(state="running", sandbox=sb.object_id, type=orb_type, memory=None)
    write(orb_path(ORB_ID), rec)
    log("bootstrap started")


def boot_from_disk(rec, spec):
    """Create the orb from its own disk image, else the project snapshot, else the base image."""
    if rec.get("disk"):
        try:
            sb, made = create(modal.Image.from_id(rec["disk"]), spec)
            log("booted from its saved disk")
            return sb, made, new_chain(rec, rec["disk"])
        except NotFoundError:
            log(f"the orb's saved disk {rec['disk']} is gone, so it starts afresh; Amp sets the repository up again")
            rec = dict(rec, disk=None)
    with lock(".snapshots", 120, "project snapshots"):
        image_id = project_image(os.environ.get("ORB_SNAPSHOT_ID"))
        if image_id:
            try:
                sb, made = create(modal.Image.from_id(image_id), spec)
                log(f"created from project snapshot {os.environ['ORB_SNAPSHOT_ID']}")
                return sb, made, new_chain(rec, None)  # the pool owns that image
            except NotFoundError:
                log(f"project snapshot {os.environ['ORB_SNAPSHOT_ID']}'s image is gone; dropping it from the pool, and Amp runs .agents/setup again")
                remove(pool_path(os.environ["ORB_SNAPSHOT_ID"]))
    sb, made = create(base_image(), spec)
    log(f"created from {os.environ.get('ORB_IMAGE') or DEFAULT_IMAGE}")
    return sb, made, new_chain(rec, None)


def new_chain(rec, boot):
    """The record of an orb booted from an image (its own boot image, or None): no memory chain yet, and
    the previous boot image, which only the old chain needed, goes to trash."""
    old = rec.get("boot")
    trash = rec.get("trash", []) + ([old] if old and old not in (boot, rec.get("disk")) else [])
    return dict(rec, boot=boot, memory=None, chain_start=None, trash=trash)


def save_disk(orb_id, sb, rec, timeout):
    """Save the running orb's disk as its newest image and record it; the old one goes to trash."""
    with contextlib.suppress(Exception):  # PREPARE adds these lines back after Modal rewrites the file
        sh(sb, "install -d /var/lib/amp-orbs && cp /etc/hosts /var/lib/amp-orbs/hosts", timeout=20)
    image_id = sb.snapshot_filesystem(timeout=timeout, ttl=None).object_id
    old = rec.get("disk")
    trash = rec.get("trash", []) + ([old] if old and old != rec.get("boot") else [])
    rec = dict(rec, disk=image_id, trash=trash)
    write(orb_path(orb_id), rec)  # before anything ends the sandbox: the disk is never lost
    return rec


def empty_trash(orb_id, rec):
    for image_id in rec.get("trash", []):
        delete_image(image_id)
    rec = dict(rec, trash=[])
    write(orb_path(orb_id), rec)
    return rec


def do_pause():
    snap_id = os.environ.get("ORB_SNAPSHOT_ID")
    rec = read(orb_path(ORB_ID))
    sb = running(ORB_ID)
    if not sb and rec is None:
        log("no such orb; nothing to pause")
        return
    rec = rec or {}
    if sb:
        try:
            rec = save_disk(ORB_ID, sb, rec, timeout=480 if snap_id else 240)
        except Exception as e:
            fail(f"saving the orb's disk failed, so it keeps running: {type(e).__name__}: {e}. Amp retries the pause.")
        try:
            mem = sb._experimental_snapshot().object_id
            rec = dict(rec, memory=mem, chain_start=rec.get("chain_start") or time.time())
            sb.wait(raise_on_termination=False)  # a memory snapshot ends the sandbox
            log("saved its memory and disk: its processes keep running when it wakes")
        except Exception as e:
            rec = dict(rec, memory=None, chain_start=None)
            log(f"saving its memory failed, so it stops with its disk kept; Amp runs .agents/resume when it wakes. Modal: {type(e).__name__}: {e}")
            sb.terminate(wait=True)
        rec = dict(rec, state="paused", sandbox=None)
        write(orb_path(ORB_ID), rec)
        rec = empty_trash(ORB_ID, rec)
    else:
        log(f"already {rec.get('state', 'stopped')}")
    if snap_id:
        if not rec.get("disk"):
            fail(f"no project snapshot {snap_id} was saved: the orb has no saved disk. Amp runs .agents/setup again for new threads.")
        save_project_snapshot(snap_id, rec["disk"])


def save_project_snapshot(snap_id, disk_id):
    with lock(".snapshots", 120, "project snapshots"):
        if read(pool_path(snap_id)):
            log(f"project snapshot {snap_id} already saved")
            return
    sb = modal.Sandbox.create("sleep", "infinity", app=app(), image=modal.Image.from_id(disk_id), runtime="vm",
                              timeout=900, cpu=(0.5, 1), memory=(2048, 4096), tags={"seal-for": ORB_ID})
    try:
        code, out = sh(sb, SCRUB, timeout=120)
        if code:
            fail(f"scrubbing credentials for project snapshot {snap_id} failed, so none was saved (it would carry this thread's credentials): {out[-300:]}. Amp retries the pause.")
        image_id = sb.snapshot_filesystem(timeout=420, ttl=None).object_id
    finally:
        sb.terminate()
    with lock(".snapshots", 120, "project snapshots"):
        now = time.time()
        write(pool_path(snap_id), {"image": image_id, "orb": ORB_ID, "saved": now, "used": now})
        log(f"saved project snapshot {snap_id}")
        prune_snapshots()


def prune_snapshots():
    """Keep the pool's KEEP_SNAPSHOTS most recently used (saved, or spawned from). Under the snapshots lock."""
    try:
        entries = [e for e in volume().listdir("snapshots") if e.path.endswith(".json")]
    except (FileNotFoundError, NotFoundError):
        return
    entries.sort(key=lambda e: e.mtime)
    for e in entries[:-KEEP_SNAPSHOTS] if len(entries) > KEEP_SNAPSHOTS else []:
        rec = read(e.path) or {}
        log(f"pruning least recently used project snapshot {Path(e.path).stem}")
        if rec.get("image"):
            delete_image(rec["image"])
        remove(e.path)


def do_delete():
    rec = read(orb_path(ORB_ID))
    sb = running(ORB_ID)
    if not sb and rec is None:
        log("already gone")
        return
    if sb:
        sb.terminate(wait=True)
    rec = rec or {}
    # Memory snapshots can't be deleted through Modal's API; they expire 7 days after their chain began.
    for image_id in set(rec.get("trash", []) + [rec.get("disk"), rec.get("boot")]) - {None}:
        delete_image(image_id)
    remove(orb_path(ORB_ID))
    log("deleted")


def do_maintain():
    """Not an Amp job: modal/app.py's provider runs it every 15 minutes, beside its jobs and their locks.

    Memory snapshots rule out Modal's exit snapshots, so this saves every running orb's disk (about a
    second; the orb keeps running), and a crashed orb loses at most this interval of file changes. It
    stops sandboxes no record claims, and moves an orb near Modal's 24-hour limit into a new sandbox.
    """
    for sb in list(modal.Sandbox.list(app_id=app().app_id, tags={"provider": NAME})):
        orb = sb.get_tags().get("orb", "")
        if not re.fullmatch(r"[A-Za-z0-9._-]{1,63}", orb):
            continue
        try:
            with lock(orb, 0, "orb"):  # a job holds it: that job is looking after the orb
                maintain_orb(orb, sb)
        except Fail:
            pass
        except Exception as e:
            log(f"warning: maintaining {orb} failed: {type(e).__name__}: {e}")


def maintain_orb(orb, sb):
    if sb.poll() is not None:
        return
    rec = read(orb_path(orb))
    if rec is None:
        log(f"{orb} runs with no record (deleted in Amp); stopping it")
        sb.terminate()
        return
    rec = save_disk(orb, sb, rec, timeout=240)
    if rec.get("state") != "running" or rec.get("sandbox") != sb.object_id:
        log(f"{orb} runs while its record says {rec.get('state')}; stopping it with its disk kept")
        sb.terminate(wait=True)
        empty_trash(orb, new_chain(dict(rec, state="paused", sandbox=None), rec.get("disk")))
        return
    rec = empty_trash(orb, rec)
    if time.time() - rec.get("started", time.time()) < ROTATE_AFTER:
        return
    # A restored sandbox gets a new 24-hour limit; open connections close and reconnect.
    log(f"{orb} has run {ROTATE_AFTER // 3600} hours; moving it into a new sandbox with its memory")
    mem = sb._experimental_snapshot().object_id
    sb.wait(raise_on_termination=False)
    rec = dict(rec, state="paused", sandbox=None, memory=mem, chain_start=rec.get("chain_start") or time.time())
    write(orb_path(orb), rec)
    try:
        new = restore(mem, orb)
    except Exception as e:
        # It stays paused with its memory; Amp sees the orb disconnect, and its next spawn tries again.
        log(f"warning: {orb} didn't restore into a new sandbox, so it stays paused with its memory and disk: {e}")
        return
    code, out = sh(new, PREPARE, env={"ORB_ID": orb}, timeout=60)
    if code:
        log(f"warning: preparing {orb} after the move failed: {out[-300:]}")
    write(orb_path(orb), dict(rec, state="running", sandbox=new.object_id, memory=None, started=time.time()))


def main():
    ops = {"spawn": do_spawn, "pause": do_pause, "delete": do_delete}
    if OPERATION == "maintain" and re.fullmatch(r"[a-z0-9-]{1,40}", NAME):
        do_maintain()
        return 0
    if OPERATION not in ops:
        log("unknown operation")
        return 2
    # Modal sandbox names: letters, digits, . _ -, shorter than 64.
    if not re.fullmatch(r"[A-Za-z0-9._-]{1,63}", ORB_ID):
        log("refusing odd ORB_ID")
        return 2
    if not re.fullmatch(r"[a-z0-9-]{1,40}", NAME):
        log("error: ORBS_PROVIDER must name this provider (lowercase letters, digits, -). modal/app.py sets it.")
        return 2
    snap_id = os.environ.get("ORB_SNAPSHOT_ID")
    if snap_id and not re.fullmatch(r"[A-Za-z0-9._-]{1,128}", snap_id):
        log("refusing odd ORB_SNAPSHOT_ID")
        return 2
    started = time.time()
    try:
        with lock(ORB_ID, 600, "orb"):  # one job per orb at a time; Amp can retry while a slow one runs
            ops[OPERATION]()
    except Fail as e:
        log(f"error: {e}")
        return e.code
    log(f"done in {time.time() - started:.0f}s")
    return 0


if __name__ == "__main__":
    sys.exit(main())
