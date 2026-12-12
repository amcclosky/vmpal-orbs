"""The Modal app that runs one Amp orb provider on Modal (docs/modal.md).

  ORBS_PROVIDER=<name> modal deploy -e <environment> modal/app.py    deploy, or redeploy
  ORBS_PROVIDER=<name> python modal/app.py status|restart             (Modal credentials on this machine)

The app amp-orbs-<name> holds:
  provider   runs `amp orb provider modal/dispatch.py` with the token from Secret amp-orbs-<name>-token
             (key AMP_ORB_PROVIDER_TOKEN), one container at most, for up to 24 hours, Modal's limit.
             Every 15 minutes it runs dispatch.py's maintain pass, under the same per-orb locks as its jobs.
             It is preemptible, at a third of the non-preemptible price: Modal restarts a preempted call,
             and every job is safe to retry.
  keepalive  a cron every 5 minutes that starts provider when no call of it is running or queued:
             after the 24 hours, a crash, or `restart`.
Orbs are sandboxes in the same app (dispatch.py). A redeploy doesn't restart a running provider; `restart`
does, within 5 minutes.
"""
import os
import re
import signal
import subprocess
import sys
import time
from pathlib import Path

os.environ.setdefault("MODAL_IMAGE_BUILDER_VERSION", "2025.06")
import modal  # noqa: E402

NAME = os.environ.get("ORBS_PROVIDER", "")
if not re.fullmatch(r"[a-z0-9-]{1,40}", NAME):
    sys.exit("modal/app.py: set ORBS_PROVIDER to the provider's name (lowercase letters, digits, -), such as almostprod")

HERE = Path(__file__).resolve().parent
DISPATCH = "/opt/amp-orbs/dispatch.py"
RUN_FOR = 23 * 3600 + 50 * 60  # then exit cleanly, so Amp sees the provider stop; keepalive starts the next
MAINTAIN_EVERY = 15 * 60

app = modal.App(f"amp-orbs-{NAME}")
image = (
    modal.Image.debian_slim(python_version="3.13")
    .apt_install("curl", "ca-certificates", "tini")  # dispatch.py copies /usr/bin/tini-static into orbs
    .pip_install("modal==1.7.0")
    # amp orb provider keeps amp up to date itself.
    .run_commands("curl -fsSL https://ampcode.com/install.sh | bash")
    .env({"PATH": "/root/.amp/bin:/root/.local/bin:/usr/local/bin:/usr/bin:/bin"})
    .add_local_dir(HERE, "/opt/amp-orbs", ignore=["__pycache__"])
)
state = modal.Dict.from_name(f"amp-orbs-{NAME}-provider", create_if_missing=True)


@app.function(image=image, env={"ORBS_PROVIDER": NAME}, secrets=[modal.Secret.from_name(f"amp-orbs-{NAME}-token")],
              max_containers=1, timeout=24 * 3600, cpu=0.125, memory=512)
def provider():
    proc = subprocess.Popen(["amp", "orb", "provider", DISPATCH])
    end, next_maintain = time.time() + RUN_FOR, time.time() + MAINTAIN_EVERY
    try:
        while proc.poll() is None and time.time() < end:
            time.sleep(10)
            if time.time() >= next_maintain:
                next_maintain = time.time() + MAINTAIN_EVERY
                env = dict(os.environ, ORB_OPERATION="maintain", ORB_ID="maintain")
                env.pop("AMP_ORB_PROVIDER_TOKEN", None)  # dispatch.py never needs it
                subprocess.run([sys.executable, DISPATCH], env=env, timeout=MAINTAIN_EVERY)
    finally:
        # Also on cancellation: Modal keeps the container, and a left-over provider would hold the token's
        # connection, so the next call's provider would wait for it forever.
        if proc.poll() is None:
            proc.send_signal(signal.SIGINT)
            try:
                proc.wait(60)
            except subprocess.TimeoutExpired:
                proc.kill()
    return proc.wait()


def current_call():
    """The provider call that is running or queued, or None."""
    call_id = state.get("call")
    if not call_id:
        return None
    call = modal.FunctionCall.from_id(call_id)
    try:
        call.get(timeout=0)
    except (TimeoutError, modal.exception.TimeoutError):
        return call
    except Exception:
        pass  # it finished: it failed, or its output expired
    return None


@app.function(image=image, env={"ORBS_PROVIDER": NAME}, schedule=modal.Period(minutes=5), timeout=120)
def keepalive():
    if current_call() is None:
        call = provider.spawn()
        state["call"] = call.object_id
        print(f"started the provider: call {call.object_id}")


if __name__ == "__main__":
    command = sys.argv[1] if len(sys.argv) > 1 else "status"
    call = current_call()
    if command == "status":
        print(f"amp-orbs-{NAME}: provider call {call.object_id} running or queued" if call else
              f"amp-orbs-{NAME}: no provider call running; keepalive starts one within 5 minutes once deployed")
    elif command == "restart":
        if call:
            call.cancel(terminate_containers=True)  # the next call then runs the latest deploy
            print(f"cancelled provider call {call.object_id}; keepalive starts a new one within 5 minutes")
        else:
            print("no provider call running; keepalive starts one within 5 minutes once deployed")
    else:
        sys.exit("usage: ORBS_PROVIDER=<name> python modal/app.py status|restart")
