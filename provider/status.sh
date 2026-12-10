#!/bin/bash
# This Mac's health as an orb provider, at a glance. Only reads: it starts, stops or changes nothing.
#
#   provider/status.sh [--check-upstream]
#
# Shows each provider's launchd agent (provider/providers.sh) and netproxy's, netproxy's socket, what
# running VMs use against MAX_ORB_CPUS and MAX_ORB_MEMORY_GB, free disk against MIN_FREE_DISK_GB, how
# many orbs are running or suspended, how many project snapshots there are, and the latest errors in
# each provider's log and netproxy's.
# --check-upstream also runs golden/fetch-upstream.py --check: has Amp changed its orb runtime since
# the golden was built?
#
# Exits 0 when all is well and 1 when anything needs a look (each such line says PROBLEM). Reads the
# same limits as dispatch.sh, from the environment or its defaults.
set -uo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd)
VMPAL=${VMPAL:-"/Applications/VMPal.app/Contents/Helpers/VMPalMachine.app/Contents/MacOS/VMPalMachine"}
MAX_ORB_CPUS=${MAX_ORB_CPUS:-12}
MAX_ORB_MEMORY_GB=${MAX_ORB_MEMORY_GB:-24}
MIN_FREE_DISK_GB=${MIN_FREE_DISK_GB:-20}
LOG_DIR=${VMPAL_ORBS_LOGS:-"$HOME/Library/Logs/vmpal-orbs"}
NETPROXY_SOCKET=${NETPROXY_SOCKET:-"$HOME/.local/state/vmpal-orbs/net.sock"}
KEEP_SNAPSHOTS=${KEEP_SNAPSHOTS:-25}
ERROR_LINES=${ERROR_LINES:-5}
. "$repo/provider/providers.sh"
providers=$(provider_names)

check_upstream=
case "${1:-}" in
  "") ;;
  --check-upstream) check_upstream=1 ;;
  *) echo "usage: $0 [--check-upstream]" >&2; exit 2 ;;
esac

problems=0
ok() { printf '  ok       %s\n' "$*"; }
bad() { printf '  PROBLEM  %s\n' "$*"; problems=$((problems + 1)); }

echo "launchd"
netproxy_pid=
[ -n "$providers" ] || bad "no provider token in $PROVIDERS_CONF (provider-token or providers/<name>.token)"
for agent in $providers netproxy; do
  if [ "$agent" = netproxy ]; then
    label=com.amcclosky.vmpal-orbs.netproxy; install=netproxy
  else
    label=$(provider_label "$agent"); install=provider:$agent
  fi
  if ! info=$(launchctl print "gui/$(id -u)/$label" 2>/dev/null); then
    bad "$agent: not loaded. Install it: launchd/install.sh $install"
    continue
  fi
  state=$(awk '/^\tstate = / {print $3; exit}' <<<"$info")
  pid=$(awk '/^\tpid = / {print $3; exit}' <<<"$info")
  runs=$(awk '/^\truns = / {print $3; exit}' <<<"$info")
  last=$(awk -F' = ' '/^\tlast exit code = / {print $2; exit}' <<<"$info")
  if [ "$state" = running ]; then
    ok "$agent: running, pid $pid ($runs starts, last exit ${last:-none})"
    [ "$agent" = netproxy ] && netproxy_pid=$pid
  else
    bad "$agent: ${state:-unknown state} (last exit ${last:-none}). Start it: launchctl kickstart gui/$(id -u)/$label"
  fi
done

if [ ! -S "$NETPROXY_SOCKET" ]; then
  bad "netproxy socket: $NETPROXY_SOCKET is missing. Orbs get no network."
elif [ -n "$netproxy_pid" ] && /usr/sbin/lsof -a -p "$netproxy_pid" -U 2>/dev/null | grep -qF "$NETPROXY_SOCKET"; then
  ok "netproxy socket: $NETPROXY_SOCKET, held by netproxy"
else
  bad "netproxy socket: $NETPROXY_SOCKET exists, but no running netproxy holds it"
fi

echo
echo "VMs"
if ! vms=$("$VMPAL" --cli list --json 2>&1); then
  bad "VMPal: can't list VMs: $(head -1 <<<"$vms")"
else
  # One line per finding: "<ok|bad> <text>".
  while read -r kind text; do
    if [ "$kind" = ok ]; then ok "$text"; else bad "$text"; fi
  done < <(/usr/bin/python3 -c '
import json, math, sys
max_cpus, max_mem, keep = int(sys.argv[1]), int(sys.argv[2]), sys.argv[3]
pools = [a.split("=", 1) for a in sys.argv[4:]]  # name=snapshot prefix, one per provider
vms = [v for v in json.loads(sys.stdin.read())["vms"] if v.get("kind") != "computer"]  # VMPal lists remote computers too
running = [v for v in vms if v["state"] not in ("stopped", "suspended")]
cpus = sum(v["cpuCount"] for v in running)
mem = math.ceil(sum(v["memoryGB"] for v in running))
over = cpus > max_cpus or mem > max_mem
others = ", ".join(v["name"] for v in running if not v["name"].startswith("amp-"))
print("bad" if over else "ok", "running VMs use %d of %d CPUs and %d of %d GB" % (cpus, max_cpus, mem, max_mem)
      + (" (not orbs: %s)" % others if others else ""))
orbs = [v for v in vms if v["name"].startswith("amp-")]
n = {s: sum(v["state"] == s for v in orbs) for s in ("running", "suspended", "stopped")}
other = len(orbs) - sum(n.values())
print("ok", "orbs: %d running, %d suspended, %d shut down" % (n["running"], n["suspended"], n["stopped"])
      + (", %d starting or stopping" % other if other else ""))
print("ok", "project snapshots: " + (", ".join("%s %d" % (n, sum(v["name"].startswith(p) for v in vms)) for n, p in pools) or "none")
      + " (each keeps " + keep + ")")
for v in vms:
    if v.get("problem"):
        print("bad", "%s: %s" % (v["name"], v["problem"]))
' "$MAX_ORB_CPUS" "$MAX_ORB_MEMORY_GB" "$KEEP_SNAPSHOTS" $(for p in $providers; do echo "$p=$(provider_snap_prefix "$p")"; done) <<<"$vms")
fi

echo
echo "disk"
free=$(df -Pk "$HOME" | awk 'NR==2 {print int($4 / 1048576)}')
if [ "$free" -ge "$MIN_FREE_DISK_GB" ]; then
  ok "$free GB free (keeps $MIN_FREE_DISK_GB)"
else
  bad "$free GB free, under the $MIN_FREE_DISK_GB GB it keeps: no new orb starts. Delete orbs of finished threads, or old orb-snap* VMs"
fi

echo
echo "recent errors (newest last)"
# A provider's log: amp's warn and error lines, and dispatch.sh's "error:" lines.
# netproxy.log: lines that aren't an orb's (a crash or restart, such as a failed accept), and an
# orb's network that couldn't be made. "refused" lines are netproxy doing its job.
for log in $(for p in $providers; do provider_log "$p"; done) netproxy.log; do
  f="$LOG_DIR/$log"
  if [ ! -f "$f" ]; then
    echo "  $log: missing"
    continue
  fi
  if [ "$log" = netproxy.log ]; then
    lines=$(awk '$3 !~ /#[0-9]+:$/ && $3 != "listening" || /: can.t make its /' "$f")
  else
    lines=$(grep -E '^[0-9TZ:.-]+ (warn|error) |\] error: ' "$f")
  fi
  n=$(grep -c . <<<"$lines")
  echo "  $log: $n in $(grep -c . "$f") lines"
  [ "$n" -gt 0 ] && tail -n "$ERROR_LINES" <<<"$lines" | cut -c1-200 | sed 's/^/    /'
done

if [ -n "$check_upstream" ]; then
  echo
  echo "Amp orb runtime (golden/fetch-upstream.py --check)"
  if [ ! -f "$repo/golden/upstream/MANIFEST.json" ]; then
    bad "no golden/upstream/MANIFEST.json to compare with. Run golden/fetch-upstream.py"
  else
    out=$(python3 -I "$repo/golden/fetch-upstream.py" --check 2>&1); rc=$?
    case $rc in
      0) ok "unchanged since the golden's fetch: $out" ;;
      10) bad "Amp changed its orb runtime, so rebuild the golden (docs/golden.md): $out" ;;
      *) bad "the check failed (exit $rc): $(tail -1 <<<"$out")" ;;
    esac
  fi
fi

echo
if [ "$problems" -eq 0 ]; then echo "all ok"; else echo "$problems problem(s)"; exit 1; fi
