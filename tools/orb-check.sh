#!/bin/bash
# Readiness checks for a vmpal-mini orb, run inside it as the agent would: bash orb-check.sh
# Prints one PASS or FAIL line per check and exits with the number of failures.
fails=0
check() {  # check <name> <command...>: PASS when the command succeeds
  local name=$1; shift
  if out=$("$@" 2>&1); then printf 'PASS  %s\n' "$name"; else printf 'FAIL  %s: %s\n' "$name" "$(echo "$out" | tail -1)"; fails=$((fails+1)); fi
}
refused() {  # refused <url>: PASS when a connection to it fails at once
  ! curl -sS -m 5 -o /dev/null "$1"
}
reach() { curl -fsS -m 20 -o /dev/null "$1"; }

echo "# $(hostname) $(uname -m), $(nproc) CPUs, $(free -g | awk '/Mem:/{print $2}') GB, $(date -u +%FT%TZ)"

echo "## Network: the internet only"
check "DNS resolves github.com"                getent hosts github.com
check "HTTPS to github.com"                    reach https://github.com
check "git ls-remote over HTTPS"               git ls-remote https://github.com/git/git HEAD
check "npm registry"                           reach https://registry.npmjs.org/
check "PyPI"                                   reach https://pypi.org/simple/pip/
check "Debian mirror"                          reach https://deb.debian.org/debian/dists/trixie/Release
check "only tap0 is up, at 192.168.127.2 (besides Docker's bridges)" bash -c 'a=$(ip -4 -o addr show scope global | grep -Ev " (docker[0-9]+|br-[0-9a-f]+) "); echo "$a" | grep -q "tap0 .*192.168.127.2/24" && [ "$(echo "$a" | wc -l)" = 1 ]'
check "refused: the Mac via VMPal (192.168.64.1)" refused http://192.168.64.1:3283
check "refused: VMPal local network (192.168.128.1)" refused http://192.168.128.1
check "refused: LAN router (192.168.2.1)"      refused http://192.168.2.1
check "refused: 10.0.0.1"                      refused http://10.0.0.1
check "refused: 172.16.0.1"                    refused http://172.16.0.1
check "refused: Tailscale (100.100.100.100)"   refused http://100.100.100.100
check "refused: cloud metadata (169.254.169.254)" refused http://169.254.169.254
check "refused: the gateway's other ports"     refused http://192.168.127.1:22
check "refused: loopback through the proxy (127.0.0.2:5000)" refused http://127.0.0.2:5000

echo "## System"
check "root disk is the real 64 GB (< 70 GB)"  bash -c '[ "$(df -BG --output=size / | tail -1 | tr -dc 0-9)" -lt 70 ]'
check "/tmp on the root disk"                  bash -c '[ "$(findmnt -n -o TARGET --target /tmp)" = / ]'
check "no swap"                                bash -c '[ -z "$(swapon --noheadings)" ]'
check "no LLMNR listener (5355)"               bash -c '! ss -lnu | grep -q ":5355 "'
check "no GNOME (gnome-shell, fprintd absent)" bash -c '! dpkg -s gnome-shell fprintd >/dev/null 2>&1'
check "/opt/git/bin/git works"                 /opt/git/bin/git --version
check "hostname is the orb's VM name"          bash -c '[[ "$(hostname)" == amp-* ]]'
# VMPal's own per-VM Agent folder (notes, 1 GB at most) comes with agent control, which dispatch.sh uses.
check "no Mac folders shared in (besides VMPal's Agent folder)" bash -c '! ls /media/VMPal 2>/dev/null | grep -qvx Agent'

echo "## Tools"
check "node, bun, uv, rg, gh, python3"         bash -c 'node -v && bun -v && uv -V && rg -V && gh --version && python3 -V'
check "npm install (left-pad)"                 bash -c 'd=$(mktemp -d) && cd "$d" && npm init -y >/dev/null && npm install --silent left-pad'
check "pip install (in a venv)"                bash -c 'd=$(mktemp -d) && python3 -m venv "$d" && "$d/bin/pip" install -q six'
check "apt-get update"                         sudo apt-get update -qq
check "Docker: start and run hello-world"      bash -c 'sudo systemctl start docker && docker run --rm hello-world | grep -q "Hello from Docker"'
check "Docker container reaches the internet"  docker run --rm alpine wget -q -O /dev/null https://github.com
check "Docker container refused the LAN"       bash -c '! docker run --rm alpine wget -q -T 5 -O /dev/null http://192.168.2.1'

echo "## $fails failed"
exit $fails
