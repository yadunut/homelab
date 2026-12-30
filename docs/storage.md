# Storage placement and recovery

## Sites

Penguin is a separate site from `nut-gc1` and `nut-gc2`. Measurements on
2026-11-28 found roughly 189–197 ms round-trip latency between sites, versus
0.7 ms between the cloud nodes. Synchronous writes across that link delay
application I/O and make rebuilds slow.

The [Longhorn Node manifests](../cluster/infrastructure/longhorn/storage-sites.yaml)
manage placement tags. Both cloud nodes carry `cloud`. Penguin carries
`penguin`. Penguin and `nut-gc2` also carry `cross-site` and `ynab`.
Disk paths, reservations and scheduling settings remain operational configuration.

| Storage class | Placement | Copies | Reclaim policy |
| --- | --- | --- | --- |
| `longhorn` (default) | Cloud nodes | 2 | Delete |
| `longhorn-penguin-1r` | Penguin, strict local | 1 | Retain |
| `longhorn-local-1r` | Legacy/general local volumes, best effort | 1 | Delete |
| `longhorn-cross-site-2r` | Penguin and `nut-gc2`, selected by `cross-site` | 2 | Retain |
| `longhorn-ynab-2r` | Penguin and `nut-gc2`, selected by `ynab` | 2 | Retain |

Changing a StorageClass affects newly provisioned volumes. Existing volumes
keep their own replica count and node selector. Existing active cloud volumes
were assigned the `cloud` selector; existing Penguin volumes were assigned
`penguin`. Do not adopt individual PVC-generated Longhorn Volume resources into
Flux: their lifecycle belongs to the CSI provisioner.

Keep workloads beside their state. Books, Hermes, Harbor, and Forgejo have
required cloud node affinity. Forgejo mounts its replicated repository volume
and connects to PostgreSQL within the cloud to avoid cross-site indexing delays.
Immich runs [one PostgreSQL instance](../cluster/apps/immich/database.yaml).
Longhorn keeps two cloud copies of each active PostgreSQL and Valkey volume.
The photo library uses `longhorn-cross-site-2r`. Machine learning uses
its cache on Penguin.

## Backups

The Longhorn CronJobs omit `spec.timeZone`, so [Kubernetes uses the controller
manager's local time](https://kubernetes.io/docs/concepts/workloads/controllers/cron-jobs/#time-zones).
The current controller on `nut-gc1` uses `Asia/Singapore` (UTC+8).

| Job | Singapore time | UTC |
| --- | --- | --- |
| `penguin-backup` | 00:15, 06:15, 12:15, 18:15 | 16:15, 22:15, 04:15, 10:15 |
| `system-backup` | 00:10 | 16:10 the previous day |
| `volume-backup` | 00:30 | 16:30 the previous day |

`penguin-backup` retains seven backups and processes one volume at a time.
Volumes select it using
`recurring-job-group.longhorn.io/penguin=enabled`. The Penguin StorageClass adds
this group to newly created volumes. A PVC can manage its volume's labels only
when `recurring-job.longhorn.io/source=enabled` is also present.

Backups go to the Garage S3 target on `nut-gc2`. Garage uses a replication
factor of one and shares `/srv` with Longhorn. This gives Penguin an offsite
copy. A failure of that disk can affect both a cloud replica and its backup.
Credentials remain in the 1Password-backed `longhorn-garage-key` Secret.
The existing daily default-group backups remain enabled on legacy volumes.

Jellyfin media (`jellyfin-media`) is intentionally excluded from backups;
the media is replaceable. Its PVC is the recurring-job label source and selects
only the `no-backup` sentinel, which is not an actual job. Do not add the
`default` or `penguin` backup groups or manually back up this volume.
Jellyfin configuration and the other application configuration volumes remain
backed up. The [Loyal model cache](../cluster/apps/llama/loyal-pvc.yaml)
also selects `no-backup` because its contents can be downloaded again.

Six hours is a scheduling interval, not a guaranteed recovery point: the actual
RPO is the age of the latest **completed** backup. Large initial backups and a
WAN outage can extend it. Detached volumes are not automatically attached for
scheduled backups. Monitor backup errors, last completion times, disk space,
and failed recurring Jobs. Single-copy Penguin volumes do not provide live
failover when Penguin or its disk is unavailable.

Penguin's native public IPv6 uplink was unavailable during migration. CoreDNS
uses a scoped DNS64 view for Penguin pod addresses (`fd00:10:96:2::/64`) to
route public dual-stack names through NAT64. Internal cluster and reverse DNS
retain their normal behavior. Cloud pods retain native public AAAA answers.
This workaround does not repair the host's uplink or make IPv6-only public
services reachable.

## November 2026 migration

Cloud volumes were reduced from three copies to two only after verifying two
healthy cloud replicas and a recent completed backup. Incomplete, superseded
Penguin rebuild replicas were removed after those checks. Existing unused
legacy volumes were retained.

Immich Valkey was quiesced, saved, and copied through Valkey's RDB replication
protocol. The copied RDB passed its checksum check and loaded the same 49 keys
as the quiesced source. The original `immich-valkey` PVC has Helm's `keep`
policy and remains available for rollback. It becomes stale once the new
instance accepts writes; copy the current RDB back during another quiesced
window before switching back. Never run two writable instances against one
data directory.

The new local Valkey volume was backed up to Garage and independently restored
on Penguin. `valkey-check-rdb` validated the restored checksum; the temporary
server loaded 49 unexpired keys (the backup contained 57 keys, eight expired).
The disposable restore-check volume was then removed; the backup and original
rollback PVC were retained. With Longhorn 1.11.2, a restore using `strict-local`
initially selected an incompatible node. Restore with `best-effort` and the
`penguin` replica selector, verify the data, and only change to `strict-local`
while the restored volume is detached.

The old `penguin-finish-library` Job reached its retry limit. Its failed Job
and pod can still appear in cluster status. The subsequent Immich migration
keeps both library replicas and removes the PV attachment restriction. Do not
rerun the old single-replica conversion.

The Jellyfin media backup started during migration was subsequently cancelled
at the owner's request. Media is excluded from future backups. Other migration
backup retries completed after the DNS64 fix.

Migration inputs, original resources, the quiesced Valkey RDB, and the temporary
Job definition are kept privately under
`/Users/yadunut/.bb/thread-storage/penguin-site-migration/`. Earlier recovery and
the verified pre-upgrade Immich PostgreSQL dump are under
`/Users/yadunut/.bb/thread-storage/penguin-recovery/`.

Retain the original PostgreSQL volume, Valkey claims, and backups until their owner
explicitly retires them.

## Capacity

On `nut-gc2`, `/srv` is shared by Longhorn and Garage. Do not count those as
independent capacity pools. Longhorn's minimum free disk percentage is 15%;
nut-gc1's reserved space is 23,342,388,838 bytes (20% of its data filesystem).
Check current physical free space before restores or rebuilds; logical PVC
sizes, sparse replica allocation, backup size, and filesystem free space are
different measurements.
