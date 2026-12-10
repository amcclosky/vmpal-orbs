# Working on vmpal-mini

Start with README.md. The provider and netproxy run as launchd agents on this Mac and serve real
Amp threads, so changes here reach live orbs.

- Never print `~/.config/vmpal-orbs/provider-token` or the user's email.
- Run one provider only (launchd's). Restart it with `launchctl kickstart`, never a second copy.
- Ask before deleting VMs, changing the provider's golden (`DEFAULT_GOLDEN`), changing firewall or
  account settings, pushing, or publishing.
- Test a new golden by cloning it as `amp-<thread id without T->` and messaging that thread
  (docs/golden.md). Archive test threads when done; don't delete them.
- `netproxy/build.sh` runs the filter tests; run it after any change in `netproxy/`.
- VMPal CLI: `/Applications/VMPal.app/Contents/Helpers/VMPalMachine.app/Contents/MacOS/VMPalMachine --cli`.
