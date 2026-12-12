# Linux orb provider reference

The [Mac provider](mac-provider.md) runs an arm64 Debian VM per thread. The [Modal provider](modal.md) runs an x64 sandbox per thread.

## Orb sizes

Both providers default to `medium` when Amp omits `ORB_TYPE`. The [Mac sizes](../provider/orb-types) specify virtual CPUs and GB of memory. The [Modal sizes](../modal/orb-types) specify CPU cores and GiB of memory. One Modal core equals two virtual CPUs.

| `ORB_TYPE` | Mac CPUs | Mac memory in GB | Modal cores | Modal memory in GiB |
| --- | ---: | ---: | ---: | ---: |
| `small` | 2 | 4 | 1 | 4 |
| `medium` | 4 | 8 | 2 | 8 |
| `large` | 8 | 16 | 4 | 16 |
| `xxlarge` | Unavailable | Unavailable | 8 | 32 |
| `3xlarge` | Unavailable | Unavailable | 8 | 44 |

## Mac capacity

All providers on a Mac share the [network proxy](network.md), the golden VM, and the host limits. The [dispatcher](../provider/dispatch.sh) counts every active VMPal VM, including runners and builds. Suspended VMs consume disk space instead of RAM.

| Variable | Default | Scope |
| --- | ---: | --- |
| `MAX_ORB_CPUS` | 12 | Total virtual CPUs on the Mac |
| `MAX_ORB_MEMORY_GB` | 24 | Total VM memory in GB on the Mac |
| `MIN_FREE_DISK_GB` | 20 | Free space in GB for new clones and memory saves. Existing orbs can still start below the limit. |
| `KEEP_SNAPSHOTS` | 25 | Most recently used project snapshots per provider |
| `LOG_MAX_MB` | 10 | Size in MB at which jobs rotate each provider log and the proxy log |

Each clone has a 64 GB disk limit. A suspended session can use as much disk space as the VM has RAM. A project snapshot takes about 5 GB. Archiving a thread does not delete its disk.

## Mac jobs and recovery

The dispatcher locks each orb during a job. A capacity failure returns exit code `3`. The Mac stores all VMs and snapshots locally. No other host takes over if the Mac goes offline.

| Job | Result |
| --- | --- |
| Start a new orb | The dispatcher clones a matching project snapshot or the golden VM. It removes the new clone if startup fails. |
| Resume an orb | VMPal restores memory or boots from disk if the saved session is damaged. The dispatcher restarts `gvforwarder` if the guest lacks a network address. |
| Pause an orb | VMPal saves disk and memory. If suspension fails or memory would exceed the disk budget, the VM shuts down and keeps its disk. |
| Save a project snapshot | The dispatcher clears thread credentials and machine identity. VMPal shuts down the VM to clone it, so processes stop. |
| Delete an orb | VMPal permanently removes the VM. |

`~/.config/morbs/goldens` maps each image reference to a VM name, one space-separated pair per line. Unmapped images use `DEFAULT_GOLDEN`. If the golden name or disk timestamp changes, the dispatcher discards the stale snapshot on the next request. Amp runs `.agents/setup` again.

## Modal costs

The sandbox requests half of each [size limit](#orb-sizes). Modal bills by the second for the greater of requested and actual usage. Paused orbs use no sandbox compute. Snapshot storage and the preemptible provider container have separate costs. The container requests 0.125 cores and 512 MiB. [Modal pricing](https://modal.com/pricing) lists the rates.

## Modal jobs and recovery

The [Modal app](../modal/app.py) allows one provider container. Every five minutes, `keepalive` starts a provider call if none is running or queued. The [dispatcher](../modal/dispatch.py) returns exit code `3` for unknown sizes, scheduling failures, or the `MAX_RUNNING_ORBS` limit of 10 orbs by default.

| Job | Result |
| --- | --- |
| Start a new orb | The sandbox boots a matching project snapshot or the base image. The dispatcher starts Docker and Amp directly because the sandbox lacks systemd. |
| Pause an orb | The dispatcher saves the disk before it attempts a memory snapshot. |
| Resume an orb | The dispatcher restores memory if at least an hour remains in the seven-day snapshot lifetime. If the boot image disappears or the restore fails, the sandbox boots from disk. The dispatcher restores missing portal entries in `/etc/hosts`. |
| Save a project snapshot | A second sandbox removes thread credentials from a disk copy. The provider keeps the 25 most recently used project snapshots by default. |
| Delete an orb | The dispatcher terminates the sandbox and deletes its disk images and record. Memory snapshots expire on their own. |

The `morbs-<name>-state` volume holds disk records, snapshot records, and the default image digest. Maintenance follows this schedule:

| Interval | Action |
| --- | --- |
| Every 15 minutes | Save disks and stop unclaimed sandboxes. Attempt to move orbs that have run for 23 hours into fresh sandboxes before the 24-hour limit. |
| Every six hours | Check Amp's default image. Refresh the image if the runtime changes or the image reaches seven days. Keep replaced images for eight days. Custom images bypass these checks. |

## Modal limits

The VM runtime has these limits:

- Orbs reach public addresses only. Connections to private and metadata addresses time out.
- Memory snapshots are experimental. Each resume can leave a defunct `tini` process because PID 1 does not reap it.
- A crash can lose work since the last disk save. If the provider crashes before it records a disk snapshot, the snapshot can remain unlisted.
- Tests in Amp threads have yet to cover **Terminal**, project snapshots from `.agents/setup`, and rotation after 23 hours.
