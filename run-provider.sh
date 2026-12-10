#!/bin/bash
# Runs the vmpal-mini orb provider in the foreground. launchd starts it from
# ~/Library/LaunchAgents/com.amcclosky.vmpal-orbs.provider.plist and restarts it if it exits.
# The token is read here at launch so it never appears in the plist or on a command line.
set -euo pipefail

export PATH="$HOME/.local/bin:/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export DEFAULT_GOLDEN=${DEFAULT_GOLDEN:-orb-golden-b-new}

AMP_ORB_PROVIDER_TOKEN=$(<"$HOME/.config/vmpal-orbs/provider-token")
export AMP_ORB_PROVIDER_TOKEN

exec amp orb provider "$HOME/scratch/vmpal-orbs/dispatch.sh"
