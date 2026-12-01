# QEMU CPR transfer with SPDK NVMe

This NixOS integration experiment moves a running guest between two QEMU
processes on the same host using `cpr-transfer`. It records the migration result,
guest NVMe access, and how QEMU transfers and reuses file descriptors.

The device is a `vfio-user-pci` NVMe controller implemented by SPDK. CPR itself
uses a Unix socket to transfer open descriptors and preserves guest RAM through
shared backing objects. The experiment observes both this memory handoff and
the device's native migration behavior.

## Run

From the repository root:

```sh
nix run .#qemu-cpr-transfer
```

This runs a fresh experiment and saves logs under
`experiments/qemu-cpr-transfer/results/<date-time-random>/`.

The root flake also exposes the NixOS test and component builds:

```sh
nix build .#qemu-cpr-transfer --no-link -L
nix build .#qemu-cpr-transfer-qemu --no-link -L
nix build .#qemu-cpr-transfer-spdk --no-link -L
```

The outer NixOS host uses KVM and needs access to `/dev/kvm`. The two nested
QEMUs use TCG. Sandboxed test builds require the `kvm` and `nixos-test` features.

## Source versions and environment

All inputs come from the root `flake.lock` and the existing `source/` checkouts.

| Component | Version used |
| --- | --- |
| QEMU | `11.1.3`, `master-thesis`, `bfc357efe8cbe80947f1a2ef850db95dde325493` |
| QEMU patches | All eight patches in `patches/vfio-user-live-migration-v2/series` |
| Experiment-local QEMU patches | Dirty logging adjustment and vfio-user `data_fd` normalization, listed below |
| SPDK | `26.09.0`, `master-thesis`, `b3a035839dec7d9f8d4452cc8d8076d92e3fc8c4`, based on upstream `v26.09` |
| SPDK applied patch | Only `ef52ff8675a00b9039fc211ba4c67b1d6fd7c4ac` |
| libvfio-user | `f922ada35b3ef47407687d19c63db1ea19c96550`, matching the SPDK submodule pin |
| Intel IPsec MB | `935a3802883249ba3b12e566833994af7991e808`, matching the SPDK submodule pin |
| ISA-L | `7c3479e0a9dac17f448603ec1ad64c7c625f530c`, matching the SPDK submodule pin |
| nixpkgs | `da6dc0e7b26060f2f71ce3ef7088fb56ee44fa36` |
| DPDK / guest Linux | `26.03` / `6.18.57` |

QEMU starts from the same experimental source and unmerged mailing-list patches
as the vfio-user migration experiment, then applies this experiment's local
adjustments. The SPDK variant applies
the first patch, which adds v2 migration state transitions and controller/queue
serialization. Its applied-patch manifest is checked at runtime and recorded in
`migration.log`.

The SPDK checkout is `source/spdk-vfio-user-v26.09`. Its two commits after the
upstream release archive patch files without applying them to the source.
This experiment's build applies only `ef52ff8`; the runtime manifest must
contain that single patch. The v26.09 dependencies and build compatibility
settings are shared with the vfio-user migration experiment.

The builds reuse `qemu-vfio-user-migration/packages.nix`. This experiment's
`guest.nix` adds NVMe I/O interrupt observations to the minimal Linux guest.
The guest and SPDK patch selection belong to this experiment; the preceding
experiment continues to use its original guest and both SPDK patches.

## Experiment-local QEMU adjustments

This experiment builds its own QEMU variant with
[`0001-cpr-transfer-skip-migration-dirty-log.patch`](patches/0001-cpr-transfer-skip-migration-dirty-log.patch).
For `cpr-transfer`, RAM is preserved through shared backing objects. The patch
skips startup of `GLOBAL_DIRTY_MIGRATION`, skips the corresponding bitmap
synchronization and listener callbacks, and keeps the cleanup path consistent
with that decision. RAM-block setup, descriptor handoff and device-state
migration remain active.

The dirty logging change is conditional on `cpr-transfer`. Normal live
migration retains its existing dirty-page handling, and the change does not
disable dirty tracking for other purposes.

[`0002-vfio-user-normalize-migration-data-fd.patch`](patches/0002-vfio-user-normalize-migration-data-fd.patch)
translates the unused `data_fd` field to `-1` in successful vfio-user migration
state GET/SET replies before they reach generic VFIO code. Migration payloads
continue to use `MIG_DATA_READ/WRITE` messages. PROBE replies and the kernel
VFIO fd lifecycle retain their existing handling. The
`vfio_user_migration_data_fd` trace records the value being normalized.

Both patches are applied only by this directory's QEMU derivation. Other
experiments retain their original QEMU builds.

The runtime log records both local patches in QEMU's patch manifest and checks
for migration bitmap synchronization, VFIO DMA logging startup and dirty-bitmap
report requests. These observations are saved on both success and failure.

## Topology and CPR configuration

One NixOS test host runs source and destination QEMU, with a separate SPDK
endpoint for each. Both NVMe namespaces use the same 64 MiB AIO file and matching
NQN, serial number and PCI topology. Each guest has one vCPU and 256 MiB of RAM.

The QEMUs use `memory-backend-memfd,share=on` and
`-machine aux-ram-share=on`. The latter also gives implicit RAM regions, such as
ROM, shareable backing objects. Each PCI device uses `enable-migration=on`.

There are three kinds of Unix socket:

- The CPR channel transfers descriptors using `SCM_RIGHTS`.
- The main migration channel transfers VM and device state.
- Each vfio-user endpoint connects its QEMU to its SPDK backend.

The two SPDK endpoints have separate connection sockets. The logs distinguish
the transfer of shared-memory descriptors from NVMe controller-state transfer
and creation of backend connections.

Source uses the following diagnostic switchover parameters:

```json
{"mode":"cpr-transfer","downtime-limit":2000000,"avail-switchover-bandwidth":1073741824}
```

The allowance is 2,000,000 ms and the supplied bandwidth estimate is 1 GiB/s.
Together they make the switchover threshold exceed QEMU's 100 GiB pending-state
fallback when `MIG_DATA_SIZE` is unsupported. These are inputs to QEMU's
switchover decision; the experiment retains its existing completion checks.
The test queries the applied values before migrating and records both the
request and response in `migration.log`.

## Procedure and expected behavior

1. Start both SPDK endpoints and configure matching AIO-backed NVMe controllers.
2. Boot source and wait for a successful direct read of the known NVMe payload
   with an increasing NVMe I/O queue interrupt counter. Confirm that SPDK's
   MSI-X vector 1 eventfd is also held by source QEMU. This provides a positive
   control for the destination checks. Record the boot UUID, read sequence,
   interrupt counters and file descriptors.
3. Set source migration mode to `cpr-transfer` and apply the diagnostic
   switchover parameters above. Start destination with
   `-incoming defer` and an additional incoming CPR channel.
4. Wait for the CPR listener, then issue source QMP `migrate` with both channels.
   Destination reads CPR state before its monitor becomes available, so the
   test connects to destination QMP after starting the transfer. Record the
   imported descriptors, then begin the destination IRQ/I/O health observation
   and issue `migrate-incoming` to open the main channel. This documented
   sequence provides an observation point before the main migration begins.
5. Observe source/destination migration status, descriptor send/receive traces,
   and descriptor identities. On successful migration, source enters
   `postmigrate`, destination runs, and the same guest boot continues NVMe reads.
   Check destination's live MSI-X binding and two fresh direct reads with
   increasing I/O interrupt counters. Reject interrupt errors and NVMe timeout,
   polled-completion, I/O-error or reset messages during this observation.
6. Save the logs and stop both QEMUs and SPDK endpoints.

QEMU's CPR and vfio-user implementations, with the local adjustments,
control the handoff. The test supplies the configuration, initiates
migration and observes the outcome.

## File descriptor evidence

The test checks whether CPR hands resources to destination and whether NVMe
interrupt notifications work after the handoff. Receiving a descriptor and
using it successfully are separate checks.

A file descriptor (fd) is a number a process uses to access an open resource.
Here, those resources include shared RAM, socket connections and eventfds.
An eventfd is a notification object: SPDK uses it to notify QEMU that an NVMe
operation has completed, and QEMU delivers an interrupt to the guest.

The evidence is collected in four steps:

1. **Record which resources each process holds.** `fd.log` records QEMU's open
   descriptors before migration, during the CPR handoff, and after completion
   or failure. IRQ checks also record SPDK's descriptors. The data comes from
   `/proc/<pid>/fd` and `fdinfo`, with the process, observation phase, fd number,
   resource target and kernel identity. An fd number is local to its process:
   source fd `11` and destination fd `18`, for example, can refer to the same
   RAM object. The test identifies shared memory and socket objects by
   device/inode, and eventfds by `eventfd-id`.

2. **Check the CPR handoff.** QEMU's traces show the steps in the transfer:
   `cpr_save_fd` registers a descriptor for CPR, `qemu_file_put_fd` sends it,
   and `qemu_file_get_fd` receives it. `cpr_find_fd` shows whether destination
   can find a saved descriptor for reuse. Together with the object identities
   in `fd.log`, these traces show what was transferred and what destination
   looked up.

3. **Check the NVMe interrupt binding.** SPDK needs an eventfd connected to its
   QEMU so it can signal I/O completion. For this single-vCPU guest, the NVMe
   I/O queue uses MSI-X vector 1. The test reads SPDK's IRQ registration and
   disable messages to find its current binding, checks that the bound fd is
   still an open eventfd, and verifies that the corresponding QEMU holds the
   same eventfd. An eventfd received by destination QEMU is insufficient if
   destination SPDK has no usable binding to it.

4. **Check that the guest receives I/O interrupts.** The guest records its
   NVMe I/O queue interrupt counters from `/proc/interrupts` before and after
   each direct read. A change from `5` to `6` gives `irq_delta=1`; an unchanged
   count gives `irq_delta=0`. The test requires an increase during the checked
   destination reads. It counts I/O queue interrupts only, so an unrelated
   NVMe admin-queue interrupt cannot satisfy this check. The guest's NVMe
   interrupt table is also saved in the peer logs.

These checks separately establish resource handoff, device interrupt binding,
and interrupt delivery to the guest. The observations and checks reached in
the latest run are described below.

## PASS criteria

`PASS` means that the guest moves to destination and its NVMe device continues
to work normally. All five conditions below must hold:

1. **The device works before migration.** Source can read the known test data
   correctly and receive the I/O completion interrupt. SPDK and QEMU also have
   a valid interrupt notification binding. This establishes a working starting
   point for the migration test.
2. **The same guest continues on destination.** Both QEMUs report migration
   `completed`, source stops guest execution (`postmigrate`), and destination
   runs the guest. The guest boot ID stays the same, confirming that it
   continued from its previous state rather than booting again.
3. **Destination reuses the guest's shared RAM.** The fd identities show that
   both QEMUs hold the same RAM object, and the CPR traces confirm that its fd
   was sent and received.
4. **NVMe reads work normally after migration.** Destination completes two
   consecutive new direct reads, both returning the expected data. Reads that
   may have started on source are excluded. Each read must receive an I/O
   completion interrupt, shown by an increasing guest interrupt counter.
   SPDK's interrupt notification binding to QEMU must be valid after migration
   and remain valid after these reads. A correct read that completes only
   through timeout polling does not satisfy this condition.
5. **The destination shows no interrupt or NVMe I/O failures.** From the start
   of incoming migration through the final read and binding checks, the logs
   must contain no missing interrupt fd, failed interrupt notification,
   rejected interrupt configuration, NVMe timeout, controller reset, I/O error
   or guest read failure. In particular, `completion polled` indicates the
   timeout fallback and causes the experiment to fail.

`result.log` reports migration, data reads, shared RAM, IRQ registration, IRQ
delivery and IRQ/I/O health separately. A failed prerequisite stops the test;
checks that have not obtained evidence are `NOT CONFIRMED`. All required checks
must succeed for the overall result to be `PASS`.

## Observed results

The run in [`results/20261202-142131-9bbpaj8p/`](results/20261202-142131-9bbpaj8p/)
uses SPDK v26.09 at commit `b3a035839dec7d9f8d4452cc8d8076d92e3fc8c4`, with
only `ef52ff8` applied. Both backend startup logs identify
`SPDK v26.09 / DPDK 26.03.0`, and `migration.log` records the source revision,
version and single-patch manifest.

QMP confirms that migration completed and guest execution switched to
destination. The experiment then fails its destination NVMe interrupt binding
check. Its [`result.log`](results/20261202-142131-9bbpaj8p/result.log) reports:

```text
Result: FAIL
VM migration: PASS
Destination NVMe reads: NOT CONFIRMED
CPR guest RAM fd: PASS
Destination NVMe IRQ registration: FAIL
Destination NVMe IRQ delivery: NOT CONFIRMED
Destination IRQ/I/O health: FAIL
Failure: Destination NVMe MSI-X vector 1 has no live eventfd binding shared with QEMU
```

### QMP confirms migration completion and execution handoff

[`migration.log`](results/20261202-142131-9bbpaj8p/migration.log) records all
four completion checks:

| Peer and query | Recorded reply |
| --- | --- |
| Source `query-migrate` | `status: completed` |
| Source `query-status` | `status: postmigrate`, `running: false` |
| Destination `query-migrate` | `status: completed` |
| Destination `query-status` | `status: running`, `running: true` |

Both QEMU traces also contain `migrate_set_state new state completed`.
These observations establish the QEMU handoff and produce `VM migration: PASS`.
The failure recorded in this run is the missing destination interrupt binding.

### Shared RAM and device-state data reach destination

[`fd.log`](results/20261202-142131-9bbpaj8p/fd.log) shows source RAM fd `11`
and destination RAM fd `18` referring to the same memory object, with
device/inode identity `(1, 3097)`. The shared object is present after the CPR
fd handoff, after migration, and in the failure-observation snapshot.
The peer traces show:

```text
source:      cpr_save_fd ram, id 0, fd 11
source:      qemu_file_put_fd ioc cpr-out, fd 11 -> status 0
destination: qemu_file_get_fd ioc cpr-in -> fd 18
destination: cpr_find_fd ram, id 0 returns 18
```

The [`source trace`](results/20261202-142131-9bbpaj8p/source.log) records
`vfio_user_mig_data_read size 45056`, followed by a read of size `0`; the
[`destination trace`](results/20261202-142131-9bbpaj8p/destination.log) records
`vfio_user_mig_data_write size 45056`. Shared-RAM handoff and device-state
payload transfer are therefore confirmed by the snapshots and traces.

### Destination IRQ binding fails the live descriptor check

Before migration, source successfully reads the expected payload with sequence
numbers `0`, `1` and `2`, each with `irq_delta=1`. Source SPDK fd `28` and
source QEMU fd `29` share `eventfd-id=13`, confirming a working source I/O
interrupt binding.

Destination QEMU receives that eventfd as fd `19` and still holds it after
migration. However, the live destination binding check finds no active SPDK
MSI-X vector 1 binding. Its `NVMe I/O IRQ binding` entry in `fd.log` includes:

```json
{"irq_type": "MSI-X", "vector": 1, "backend_fd": null, "eventfd_id": null, "qemu_fds": [], "registered": false}
```

Here, `qemu_fds: []` means no QEMU descriptor could be matched to an active
SPDK binding; the snapshots separately confirm that QEMU holds the imported
eventfd. Destination SPDK repeatedly reports:

```text
no fd for interrupt 1
failed to trigger interrupt: No such file or directory
```

The `1` identifies the NVMe I/O interrupt vector. The failed live binding
check produces `Destination NVMe IRQ registration: FAIL`; the notification
errors also produce `Destination IRQ/I/O health: FAIL`.

### Destination reads complete through timeout polling

The destination guest continues in the same boot and records three completed
reads with sequence numbers `3`, `4` and `5`. All return the expected payload
hash, but each reports unchanged interrupt counters:

```text
irq_before=4 irq_after=4 irq_delta=0
```

Before each completed read, the guest NVMe driver reports:

```text
timeout, completion polled
```

The driver obtains the correct data by polling after an interrupt wait times
out. These reads establish resumed guest execution and partial device
operation, while the unchanged counters show that normal I/O interrupt
notification was not restored.

The scenario stops at the failed IRQ registration prerequisite, before its
dedicated two-fresh-read validation runs. That leaves `Destination NVMe reads`
and `Destination NVMe IRQ delivery` as `NOT CONFIRMED` in the summary, even
though completed reads appear in the guest log. Those reads all have
`irq_delta=0` and do not satisfy the requirement for working I/O interrupts.

The overall `FAIL` therefore reflects a device-function failure after a
confirmed QEMU migration and shared-RAM handoff: NVMe data can be read through
timeout polling, but the destination interrupt notification path is broken.

### Configuration and restoration-code analysis

The inspected vfio-user migration patches reuse the ordinary VFIO PCI
configuration restore helper. In CPR receiving mode, the shared MSI-X
vector-use callback skips its normal interrupt registration, expecting a
separate CPR restoration path to reclaim the vectors. Kernel `vfio-pci`
registers that path through its CPR VM state, but the current `vfio-user-pci`
implementation does not register the equivalent path. This code behavior is
consistent with destination's failed interrupt notifications. The relevant
code is in QEMU's `hw/vfio/pci.c`, `hw/vfio/cpr.c`, `hw/vfio-user/pci.c`, and the
vfio-user PCI migration patch.

The topology adds a requirement to rebuild that binding: source and
destination use independent SPDK processes and different endpoint paths.
Their common AIO file provides the same storage contents, while each backend
has its own controller and interrupt state. The endpoint paths also appear in
CPR descriptor lookup names. Destination's INTx lookup uses its own path and
returns `-1`, while the received descriptors retain source's names.

The working source interrupts, the skipped registration path, and the
backend's missing-interrupt-fd errors point to a restoration-code compatibility
gap exposed by this topology. This diagnosis concerns CPR combined with
transfer to a separate vfio-user backend; it does not establish failure of CPR configurations
that preserve an existing device. Correcting the restoration path and
repeating the experiment would test this diagnosis.

## Logs

| File | Contents |
| --- | --- |
| `result.log` | Overall result, VM migration, NVMe reads, RAM fd, IRQ registration/delivery, IRQ/I/O health and failure reason |
| `migration.log` | Ordered QMP/RPC requests, source/patch identifiers and fd observations |
| `fd.log` | Descriptor snapshots and kernel-object comparisons |
| `source.log` | Source orchestration, CPR/VFIO traces, QEMU/SPDK diagnostics and guest NVMe reads |
| `destination.log` | Destination CPR reception, device restoration, diagnostics and guest NVMe reads |

## Files and reference

- `default.nix`: component variants and root-flake exports.
- `patches/0001-cpr-transfer-skip-migration-dirty-log.patch`: the CPR-only
  migration dirty logging adjustment.
- `patches/0002-vfio-user-normalize-migration-data-fd.patch`: translation of the
  unused wire `data_fd` to the generic VFIO sentinel, with a trace observation.
- `test.nix`: NixOS host, QEMU/SPDK services and the complete test scenario.
- `guest.nix`: minimal NVMe guest with direct-read hashes, I/O interrupt
  counters and NVMe interrupt table samples.
- [QEMU CPR documentation](https://www.qemu.org/docs/master/devel/migration/CPR.html)
  describes the shared-memory requirements and incoming-channel ordering used
  by this experiment. The pinned QEMU tree also contains `docs/devel/migration/CPR.rst`.
