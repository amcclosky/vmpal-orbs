#!/bin/bash
# Runs one of this Mac's orb providers in the foreground (provider/providers.sh):
#
#   provider/run.sh [name]      (default: vmpal-mini)
#
# launchd starts it (launchd/provider.plist, installed per provider by launchd/install.sh) and
# restarts it if it exits. The token is read here at launch so it never appears in the plist or on a
# command line.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/providers.sh"
name=${1:-vmpal-mini}
valid_provider_name "$name" || { echo "run.sh: odd provider name: $name" >&2; exit 2; }

export PATH="$HOME/.local/bin:/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export DEFAULT_GOLDEN=${DEFAULT_GOLDEN:-orb-golden-20261210b}
SNAP_PREFIX=$(provider_snap_prefix "$name")
export SNAP_PREFIX

AMP_ORB_PROVIDER_TOKEN=$(<"$(provider_token_file "$name")")
export AMP_ORB_PROVIDER_TOKEN

exec amp orb provider "$HERE/dispatch.sh"
