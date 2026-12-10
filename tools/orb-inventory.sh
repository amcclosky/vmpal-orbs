#!/bin/bash
# Prints a comparable inventory of an Amp orb. Run as the orb's agent would: bash orb-inventory.sh <part>
#   sys | env | svc | pkgs | mem
# Secret-looking environment values are masked.
part=${1:-sys}
s() { printf '\n## %s\n' "$*"; }
v() { "$@" 2>&1 | head -1; }

cg_walk() { # cgroup settings from this process's cgroup up to the root
  local p; p=$(cut -d: -f3 /proc/self/cgroup)
  while :; do
    local d=/sys/fs/cgroup$p out=""
    for f in memory.max memory.high memory.low memory.swap.max memory.oom.group cpu.max cpu.weight io.weight pids.max; do
      [ -r "$d/$f" ] && out+=" $f=$(tr '\n' ' ' < "$d/$f" | sed 's/ $//')"
    done
    echo "${p:-/}:$out"
    [ -z "$p" ] || [ "$p" = / ] && break
    p=${p%/*}
  done
}

case $part in
sys)
  s os;       . /etc/os-release; echo "$PRETTY_NAME"; uname -srm; echo "virt=$(systemd-detect-virt 2>/dev/null) pid1=$(ps -o comm= -p 1)"
  s kernel-cmdline; cat /proc/cmdline
  s cpu;      echo "nproc=$(nproc)"; lscpu 2>/dev/null | grep -E '^(Model name|Architecture|CPU\(s\)|Flags)' | cut -c1-200
  s memory;   grep -E '^(MemTotal|MemAvailable|SwapTotal|SwapFree|CommitLimit|HugePages_Total|Hugepagesize)' /proc/meminfo
  s swap;     cat /proc/swaps; ls /sys/block | grep -E 'zram|nbd' || echo "no zram"; for z in /sys/block/zram*; do [ -e "$z" ] && echo "$z disksize=$(cat $z/disksize) algo=$(cat $z/comp_algorithm)"; done
  s sysctl;   for k in vm.swappiness vm.overcommit_memory vm.overcommit_ratio vm.panic_on_oom vm.oom_kill_allocating_task vm.max_map_count vm.min_free_kbytes kernel.pid_max kernel.threads-max fs.file-max fs.inotify.max_user_watches fs.inotify.max_user_instances net.core.somaxconn net.ipv4.ip_unprivileged_port_start kernel.unprivileged_userns_clone user.max_user_namespaces kernel.yama.ptrace_scope kernel.dmesg_restrict; do echo "$k=$(sysctl -n $k 2>/dev/null || echo -)"; done
  s ulimit;   ulimit -a
  s cgroup-self; cat /proc/self/cgroup; echo "controllers=$(cat /sys/fs/cgroup/cgroup.controllers)"
  s cgroup-walk; cg_walk
  s amp-slices; for u in amp.slice amp-control.slice amp-workload.slice; do echo "$u: $(systemctl show $u -p MemoryLow -p MemoryHigh -p MemoryMax -p MemorySwapMax -p CPUWeight -p IOWeight -p TasksMax -p ManagedOOMMemoryPressure -p ManagedOOMSwap 2>&1 | tr '\n' ' ')"; done
  echo "amp-headless.service: $(systemctl show amp-headless.service -p OOMScoreAdjust -p OOMPolicy -p Restart -p Slice | tr '\n' ' ')"
  echo "systemd-oomd: $(systemctl is-active systemd-oomd 2>&1) earlyoom: $(systemctl is-active earlyoom 2>&1)"
  s disks;    df -hT / /tmp /home /var/lib/docker /dev/shm 2>/dev/null | sort -u; lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINTS 2>/dev/null
  s mounts;   findmnt -rn -o TARGET,FSTYPE,OPTIONS | grep -vE '^/(proc|sys|run/credentials)|cgroup|^/dev/(pts|mqueue|hugepages)' | cut -c1-160
  s network;  ip -br addr; ip route; grep -vE '^#|^$' /etc/resolv.conf; echo "mtu=$(ip -o link | awk '/state UP/{print $2, $5}' | head -3 | tr '\n' ' ')"
  s listening; sudo -n ss -ltnupH 2>/dev/null | awk '{print $1, $5, $7}' | sed -E 's/pid=[0-9]+,//g; s/fd=[0-9]+//g' | sort -u
  s time-locale; date '+%Z %z'; cat /etc/timezone 2>/dev/null; echo "LANG=$LANG LC_ALL=${LC_ALL-}"; locale -a 2>/dev/null | head -5 | tr '\n' ' '; echo
  s identity; id; echo "shell=$(getent passwd "$(id -un)" | cut -d: -f7) home=$HOME umask=$(umask) hostname=$(hostname)"; sudo -n -l 2>&1 | tail -3; ls /etc/sudoers.d
  ;;
env)
  s env; env | sort | sed -E 's/^([^=]*(TOKEN|SECRET|PASSWORD|KEY|AUTH|CREDENTIAL|COOKIE)[^=]*)=.*/\1=<masked>/I' | cut -c1-200
  s path; echo "$PATH" | tr ':' '\n'
  s tools
  for t in bash dash zsh fish git git-lfs node npm npx pnpm yarn bun deno python python3 pip pip3 uv uvx ruby gem go rustc cargo java javac gcc g++ clang make cmake pkg-config docker docker-compose containerd runc nix nix-env rg fd fdfind fzf jq yq gh curl wget tmux vim nvim nano less ffmpeg magick convert chromium chromium-browser google-chrome agent-browser playwright websocat ssh sshd sudo psql mysql sqlite3 redis-cli unzip zip zstd xz tar rsync lsof strace gdb perl php file tree htop bc gawk ip dig ping amp; do
    p=$(command -v $t 2>/dev/null) || { echo "$t: -"; continue; }
    case $t in go) ver=$(v go version);; java|javac) ver=$(v $t -version);; ssh) ver=$(v ssh -V);; sshd) ver=-;; tmux) ver=$(v tmux -V);; dig) ver=$(v dig -v);; ip) ver=$(v ip -V);; zip|unzip) ver=$($t -v 2>&1 | sed -n 2p | cut -c1-40);; less|bc|file|htop|tree|gawk|lsof|strace|gdb|perl|php|ping|nano|vim|nvim|rsync|tar|xz|zstd) ver=$(v $t --version | cut -c1-60);; *) ver=$(v $t --version | cut -c1-80);; esac
    echo "$t: $p | $ver"
  done
  s usr-local-bin; ls /usr/local/bin | tr '\n' ' '; echo
  s opt; ls /opt; for d in /opt/*; do echo "$d $(du -sh "$d" 2>/dev/null | cut -f1)"; done
  s home; ls -A ~ | tr '\n' ' '; echo; ls -A ~/.config 2>/dev/null | tr '\n' ' '; echo; ls -A ~/.local/bin ~/.amp/bin 2>/dev/null | tr '\n' ' '; echo
  s profile.d; ls /etc/profile.d; grep -vE '^#|^$' /etc/environment
  s npm-global; npm -g ls --depth=0 2>/dev/null | tail -n +2
  s pip-global; python3 -m pip list --format=freeze 2>/dev/null | tr '\n' ' '; echo
  s git-config; git config --system --list 2>/dev/null; git config --global --list 2>/dev/null | sed -E 's/(token|password)=.*/\1=<masked>/I'
  ;;
svc)
  s running-services; systemctl list-units --type=service --state=running --no-legend --plain | awk '{print $1}' | sed -E 's/amp-svc-.*/amp-svc-*/; s/^(user@|session-|run-).*/\1*/' | sort -u | tr '\n' ' '; echo
  s enabled-units; systemctl list-unit-files --state=enabled --no-legend | awk '{print $1}' | tr '\n' ' '; echo
  s timers; systemctl list-timers --all --no-legend | awk '{print $(NF-1)}' | tr '\n' ' '; echo
  s failed; systemctl --failed --no-legend --plain | awk '{print $1}'
  s processes; ps -eo user:12,comm --no-headers | sort -u | awk '{a[$1]=a[$1]" "$2} END{for(u in a) print u":"a[u]}'
  s docker; docker info --format 'server={{.ServerVersion}} storage={{.Driver}} cgroupdriver={{.CgroupDriver}} cgroupv={{.CgroupVersion}} runtimes={{range $k,$v := .Runtimes}}{{$k}},{{end}} default={{.DefaultRuntime}} rootless={{range .SecurityOptions}}{{.}};{{end}} mem={{.MemTotal}} ncpu={{.NCPU}}' 2>&1; ls -l /var/run/docker.sock 2>&1; cat /etc/docker/daemon.json 2>/dev/null
  s desktop; ls /opt/amp-wayland/bin 2>/dev/null | tr '\n' ' '; echo; systemctl is-active amp-desktop 2>&1
  ;;
pkgs)
  s dpkg; echo "count=$(dpkg-query -W | wc -l)"; dpkg-query -W -f '${Package}\n' | sort | tr '\n' ' '; echo
  ;;
mem)
  s limits-before; cg_walk; grep -E '^(MemTotal|MemAvailable|SwapTotal)' /proc/meminfo
  w=/sys/fs/cgroup/amp.slice/amp-workload.slice
  [ -d $w ] && echo "workload memory.events: $(tr '\n' ' ' < $w/memory.events)"
  s hog
  # Allocate and touch 128 MiB at a time until killed, printing how far it got and how memory is spread.
  self=/sys/fs/cgroup$(cut -d: -f3 /proc/self/cgroup)
  python3 - "$self" "$w" <<'PY'
import sys, time, os
self_cg, wl = sys.argv[1], sys.argv[2]
def rd(p):
    try: return open(p).read().split()[0]
    except Exception: return "-"
def mib(x): return str(int(x)//1048576) if x.isdigit() else x
chunks=[]; t0=time.time()
for i in range(1, 1000):
    t=time.time(); b=bytearray(128*1024*1024)
    for j in range(0, len(b), 4096): b[j]=1
    chunks.append(b)
    sw=[l for l in open('/proc/meminfo') if l.startswith(('SwapFree','MemAvailable'))]
    print(f"{i*128:6d} MiB  step={time.time()-t:5.2f}s  scope.cur={mib(rd(self_cg+'/memory.current'))}M  wl.cur={mib(rd(wl+'/memory.current'))}M  wl.swap={mib(rd(wl+'/memory.swap.current'))}M  {' '.join(s.split()[0]+s.split()[1] for s in sw)}", flush=True)
PY
  echo "hog exit=$?"
  ;;
after)
  w=/sys/fs/cgroup/amp.slice/amp-workload.slice
  s after; [ -d $w ] && echo "workload memory.events: $(tr '\n' ' ' < $w/memory.events)"; grep -E '^(MemAvailable|SwapTotal|SwapFree)' /proc/meminfo
  sudo -n dmesg 2>/dev/null | grep -iE 'oom|killed process|memory cgroup' | tail -8 | cut -c1-220
  sudo -n journalctl -b --no-pager -o short 2>/dev/null | grep -iE 'oom|Killed process|amp-run.*(oom|Failed)' | tail -8 | cut -c1-220
  echo "agent still alive: $(systemctl is-active amp-headless.service)"
  ;;
esac
