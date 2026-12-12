# Working on morbs

Start with `README.md` and `docs/mac-provider.md`. On a live host Mac, the providers and netproxy run as launchd agents and serve real
Amp threads, so changes here reach live orbs.

- Never print a provider token (`~/.config/vmpal-orbs/provider-token`, `providers/*.token`), a Modal secret, or the user's email.
- Run one `amp orb provider` per token only (launchd's). Restart one with `launchctl kickstart`, never a second copy.
- Ask before deleting VMs, changing the provider's golden (`DEFAULT_GOLDEN`), changing firewall or
  account settings, pushing, or publishing.
- Test a new golden by cloning it as `amp-<thread id without T->` and messaging that thread
  (`docs/golden.md`). Archive test threads when done; don't delete them.
- `netproxy/build.sh` runs the filter tests; run it after any change in `netproxy/`.
- `MODAL_ENVIRONMENT=<verify-env> python modal/verify.py` verifies `modal/dispatch.py` in a separate throwaway Modal environment; give every Modal provider its own environment (`docs/modal.md`).
- VMPal CLI: `/Applications/VMPal.app/Contents/Helpers/VMPalMachine.app/Contents/MacOS/VMPalMachine --cli`.
