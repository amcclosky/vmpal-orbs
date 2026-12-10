# The orb providers this Mac runs: one `amp orb provider` per Amp provider token, each its own
# launchd agent and log, all sharing dispatch.sh, this Mac's CPU and memory limits, its disk, its
# project snapshots and netproxy. Sourced by run.sh, status.sh and launchd/install.sh.
#
# vmpal-mini, the first, keeps its original token file, agent and log. Each other provider has a
# local name (letters, digits, . _ -) and its token in providers/<name>.token (mode 600).

PROVIDERS_CONF=${VMPAL_ORBS_CONF:-"$HOME/.config/vmpal-orbs"}

# Names of the providers with a token on this Mac, vmpal-mini first.
provider_names() {
  local f
  [ -f "$PROVIDERS_CONF/provider-token" ] && echo vmpal-mini
  for f in "$PROVIDERS_CONF"/providers/*.token; do
    [ -f "$f" ] && basename "$f" .token
  done
  return 0
}

provider_token_file() {
  if [ "$1" = vmpal-mini ]; then echo "$PROVIDERS_CONF/provider-token"; else echo "$PROVIDERS_CONF/providers/$1.token"; fi
}
provider_label() {
  if [ "$1" = vmpal-mini ]; then echo com.amcclosky.vmpal-orbs.provider; else echo "com.amcclosky.vmpal-orbs.provider.$1"; fi
}
provider_log() {  # file name, in ~/Library/Logs/vmpal-orbs
  if [ "$1" = vmpal-mini ]; then echo provider.log; else echo "provider.$1.log"; fi
}
valid_provider_name() { [[ $1 =~ ^[A-Za-z0-9._-]+$ ]]; }
