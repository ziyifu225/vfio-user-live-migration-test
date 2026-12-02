# Cloud Hypervisor memfds migration with independent SPDK NVMe backends

This NixOS integration experiment moves a running guest between two Cloud
Hypervisor (CHV) processes on the same host, using `memory_mode=memfds`.
Each CHV connects to its own SPDK vfio-user NVMe backend. The test checks
guest-memory handoff, device restoration, direct NVMe writes and reads, and
I/O interrupt delivery after migration.

The test defines a working migration as `PASS`. The current implementation
is exercised against those requirements, so an unsupported operation or
failed device restoration produces `FAIL`. The same checks can validate a
later CHV implementation by updating the pinned CHV source revision.

## Run

From the repository root:

```sh
nix run .#cloud-hypervisor-vfio-user-migration
```

Each run saves its logs under
`experiments/cloud-hypervisor-vfio-user-migration/results/<date-time-random>/`.
A failed experiment returns a nonzero exit status.

The root flake also provides the test and component builds:

```sh
nix build .#cloud-hypervisor-vfio-user-migration --no-link -L
nix build .#cloud-hypervisor-vfio-user-migration-chv --no-link -L
nix build .#cloud-hypervisor-vfio-user-migration-spdk --no-link -L
```

The outer NixOS test VM needs `/dev/kvm`. It exposes the host CPU's nested
virtualization support so that both CHVs can use KVM inside it. The physical
host must support nested Intel VMX or AMD SVM. Sandboxed NixOS test builds
require the `kvm` and `nixos-test` system features.

## Source versions and environment

| Component | Pinned version |
| --- | --- |
| Cloud Hypervisor | `master-thesis`, tag `v55.0`, commit `96bd3afd6d618102dcd4ca4782276468bb62f3ab`; binary version `v55.0.0` |
| SPDK | `26.09.0`, `master-thesis`, commit `b3a035839dec7d9f8d4452cc8d8076d92e3fc8c4` |
| SPDK applied patch | `ef52ff8675a00b9039fc211ba4c67b1d6fd7c4ac`: vfio-user live migration v2 |
| libvfio-user | `f922ada35b3ef47407687d19c63db1ea19c96550` |
| Intel IPsec MB | `935a3802883249ba3b12e566833994af7991e808` |
| ISA-L | `7c3479e0a9dac17f448603ec1ad64c7c625f530c` |
| nixpkgs | `da6dc0e7b26060f2f71ce3ef7088fb56ee44fa36` |
| DPDK / guest Linux | `26.03` / `6.18.57` |

The root `flake.lock` pins the inputs. The CHV checkout is
`source/cloud-hypervisor-v55.0`, and the SPDK checkout is
`source/spdk-vfio-user-v26.09`. The SPDK commit archives the patch files;
its Nix build applies only `ef52ff8`. The test checks the single-patch
manifest and records it with the source revisions in `migration.log`.

Both endpoints use the existing SPDK build. Device behavior is supplied by
that binary and its patch; the experiment adds the guest workload,
environment configuration, CHV migration requests and observations.

## Two independent backends on one host

```text
source CHV       <---- vfio-user ----> source SPDK NVMe
     |
     | UNIX migration socket: guest memory fds and VM state
     v
destination CHV  <---- vfio-user ----> destination SPDK NVMe

source SPDK      ---- shared storage file ---- destination SPDK
```

The two SPDK processes have separate RPC sockets, vfio-user connections,
controllers, queues, BAR mappings and interrupt bindings. They expose matching
NVMe identities and the same 64 MiB AIO storage file. The file supplies common
storage contents across migration; controller and queue state belong to each
backend independently. `memfds` transfers guest-memory backing descriptors
between CHVs.

The serialized CHV configuration retains the device socket path. Each CHV
therefore runs in a mount namespace where the same logical path
`/var/lib/cloud-hypervisor-vfio-user-migration/device/cntrl` resolves to its
own backend's actual endpoint directory. Systemd `BindPaths` supplies this
path mapping. The migration protocol and device state pass through CHV's
native implementation.

The outer test host has four vCPUs and 4 GiB of RAM. Each guest has one vCPU
and 256 MiB of shared, memfd-backed RAM. Each SPDK endpoint runs with
`--no-huge --no-pci`, a 512 MiB allocation and its own CPU mask.
CHV and SPDK services have a 65,536-file descriptor limit so that NVMe MSI-X
eventfd allocation fits within the runtime limits.

## Procedure and expected behavior

1. Start and configure both SPDK NVMe endpoints, using matching namespace and
   controller identities.
2. Boot a temporary CHV guest against the destination backend. Confirm direct
   writes, read-back hashes, payload reads and NVMe I/O interrupts. Shut down
   that temporary VMM, leaving its SPDK backend available for migration.
3. Boot source against the source backend and perform the same checks.
   Record the guest boot ID, sequence number, interrupt counters and RAM fds.
   These independent baselines establish working devices before migration.
4. Start an empty destination CHV. Issue native `receive-migration` and wait
   for its `vm.migration-receive-ready` event. Redirect the received guest's
   serial output to the destination log through `serial_file`.
5. Issue source `send-migration` with
   `destination_url=unix:...,memory_mode=memfds,timeout_s=90`. Observe the
   native completion or failure events on both peers. A successful command
   return means the request was accepted; completion is checked separately.
6. On completion, confirm destination is running and holds the original
   guest RAM objects. Check destination's own SPDK interrupt binding and wait
   for two fresh guest write/read iterations with correct data and I/O
   interrupts in the same guest boot.
7. Save the peer, backend, event and fd evidence, then stop the services.

Each guest iteration writes a boot-specific 4 KiB marker at namespace offset
4 KiB, reads it back, and reads the known payload at offset zero. All I/O uses
direct access. The guest records hashes and NVMe I/O queue interrupt counters
before and after the operations. Its workload and sequence continue across
migration.

## PASS criteria

The experiment reports `PASS` when all of the following hold:

1. **Both devices work independently before migration.** The destination
   preflight and source guest complete correct writes and reads, receive I/O
   interrupts, and have valid eventfd bindings to their respective backends.
2. **CHV completes the handoff.** Source emits `vm.migration-finished`,
   destination emits `vm.migration-receive-finished`, and destination's API
   reports the VM as `Running`.
3. **Destination inherits the original shared RAM.** The destination fd
   snapshot contains the source guest RAM objects, matched by device/inode.
4. **The guest continues normal NVMe I/O on the destination backend.** Two
   consecutive fresh iterations preserve the source boot ID, return the
   expected payload and marker hashes, and increase the I/O interrupt count.
   An iteration that could have started on source is skipped.
5. **The destination's interrupt path stays valid.** Its SPDK backend's active
   I/O eventfd is held by destination CHV after migration and after the fresh
   I/O checks. The observation window contains no interrupt trigger errors,
   NVMe timeouts, resets, polled completions, I/O errors or data mismatches.

`result.log` reports each part separately. `NOT CONFIRMED` identifies checks
that have not obtained the required evidence. IRQ eventfd binding and actual
interrupt delivery have separate results: the binding check confirms the
connection between SPDK and CHV, while delivery requires completed guest I/O
with an increased interrupt count.

## Observed results

Run [`20261202-161153-wfz1999d`](results/20261202-161153-wfz1999d/result.log)
reports **FAIL** at the destination NVMe restoration check.

Both independent backend baselines passed: the destination preflight guest
and source guest completed direct writes, read-back verification and payload
reads, with three I/O interrupts per iteration. The unchanged, first-patch-only
SPDK build therefore provided working devices before migration.

CHV emitted both native migration completion events, and destination's API
reported `Running`. `fd.log` also confirmed that destination held the original
guest RAM memfd, matched by device/inode. Its own SPDK backend had an active
MSI-X vector 1 eventfd also held by destination CHV. The IRQ eventfd binding
check passed; actual post-migration interrupt delivery remained
`NOT CONFIRMED` because no fresh guest I/O iteration completed.

However, the migrated guest did not complete fresh NVMe write/read iterations.
Its destination serial log recorded:

```text
nvme nvme0: I/O tag 13 (000d) opcode 0x1 (I/O Cmd) QID 1 timeout, aborting req_op:WRITE(1) size:4096
```

The destination backend subsequently returned zero for the controller status
register (`CSTS.RDY=0`). Its migration-time logs show connection setup, DMA
mappings and IRQ registration, without SPDK migration state save/restore
callbacks. The successful destination I/O samples are from the temporary
preflight guest; the migrated guest's I/O section contains the write timeout.
Consequently, both destination NVMe write/read and IRQ/I/O health report
`FAIL`.

This behavior is consistent with the pinned CHV vfio-user migration path:
the vfio-user wrapper uses the default unsupported migration operations,
and the device snapshot saves generic PCI/MSI-X state. Transferring the RAM
memfd preserves guest memory, while the independent destination controller
still needs its operational state and queues restored through the native
device migration protocol. The observed VM and memory handoff completed;
NVMe service continuity failed. The experiment keeps that restoration as
a requirement for a future `PASS`.

## Logs

| File | Contents |
| --- | --- |
| `result.log` | Overall result, backend baselines, migration, memory handoff, destination I/O and failure stage |
| `migration.log` | Ordered requests, source/patch identifiers, native events and diagnostic observations |
| `fd.log` | CHV/SPDK descriptor snapshots, RAM object comparisons and IRQ bindings |
| `source.log` | Source orchestration, CHV diagnostics, events and guest I/O |
| `destination.log` | Destination orchestration, receive API, CHV diagnostics, events, guest I/O and destination preflight logs |
| `spdk.log` | Separate source and destination SPDK backend logs |

## Files and API reference

- `default.nix`: packages, app and check exports through the root flake.
- `packages.nix`: pinned CHV source and Cargo dependency build.
- `guest.nix`: minimal Linux guest and direct NVMe write/read workload.
- `test.nix`: independent backend setup, baselines, native migration and checks.
- The pinned CHV tree's `docs/live_migration.md` and `docs/event-monitor.md`
  describe the migration requests and machine-readable completion events.
