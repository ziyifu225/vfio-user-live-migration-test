# QEMU vfio-user migration with SPDK

This experiment migrates a VM with a `vfio-user-pci` NVMe controller implemented
by SPDK. Source and destination QEMU processes run on the same NixOS test host,
with a separate SPDK endpoint for each peer. The experiment records QEMU device
migration, SPDK controller state transitions, and NVMe reads in the guest before
and after migration.

The root flake provides the pinned builds and the standard NixOS test driver.
`nix/testutils.nix` supplies the common test host, QMP connections and result
handling. This directory contains the vfio-user/SPDK builds, guest and scenario.

## Run

From the repository root:

```sh
nix run .#qemu-vfio-user-migration
```

For a cached test build:

```sh
nix build .#qemu-vfio-user-migration --no-link -L
```

Build the components individually:

```sh
nix build .#qemu-vfio-user-migration-qemu --no-link -L
nix build .#qemu-vfio-user-migration-spdk --no-link -L
```

`nix run` executes a fresh experiment and creates a date-prefixed directory under
`experiments/qemu-vfio-user-migration/results/`. The outer host uses KVM and
requires access to `/dev/kvm`. The nested QEMUs use TCG. Sandboxed test builds use
the `kvm` and `nixos-test` system features.

## Experimental source versions and patches

The source pins are the latest commits of the supplied local `master-thesis`
branches inspected for this experiment. The same commits are published in the
corresponding GitHub branches and recorded in the root `flake.lock` and the
`source/` submodules.

| Component | Pinned version |
| --- | --- |
| QEMU source | `ziyifu225/qemu`, `master-thesis`, `bfc357efe8cbe80947f1a2ef850db95dde325493` |
| QEMU version string | `11.1.3` |
| QEMU migration patches | Eight patches in `patches/vfio-user-live-migration-v2/series` at that commit |
| SPDK source | `ziyifu225/spdk`, `master-thesis`, `b3a035839dec7d9f8d4452cc8d8076d92e3fc8c4` |
| SPDK version | `26.09.0`, based on upstream `v26.09` (`0bbb7fe4dccfb31e8d446da8822360704949d1e9`) |
| SPDK applied patch 1 | `ef52ff8675a00b9039fc211ba4c67b1d6fd7c4ac`: vfio-user live migration v2 |
| SPDK applied patch 2 | `8d4518833f7980935a4513b05f316b4e6ec8057c`: CQ and shadow doorbell dirty tracking |
| SPDK libvfio-user | `f922ada35b3ef47407687d19c63db1ea19c96550`, matching the SPDK submodule pin |
| SPDK Intel IPsec MB dependency | `935a3802883249ba3b12e566833994af7991e808`, matching the SPDK submodule pin |
| SPDK ISA-L dependency | `7c3479e0a9dac17f448603ec1ad64c7c625f530c`, matching the SPDK submodule pin |
| nixpkgs | `da6dc0e7b26060f2f71ce3ef7088fb56ee44fa36` |
| DPDK | `26.03`, supplied by the pinned nixpkgs |
| Guest kernel | Linux `6.18.57` |

**This QEMU is an experimental build containing unmerged mailing-list
functionality.** Its pinned commit archives the
[vfio-user live migration v2 mailing-list series](https://lists.nongnu.org/archive/html/qemu-s390x/2026-09/msg00202.html)
(cover Message-ID `20260911140710.2348139-1-hugo.komatsu@nutanix.com`). Nix applies
all eight archived patches in `series` order during the build. They route VFIO
operations through the vfio-user I/O abstraction, add DMA logging and migration
data socket operations, and enable PCI device migration through QEMU's existing
VFIO migration infrastructure. The binary identifies as `11.1.3`; the source
commit and applied patch series identify the implementation being tested.

The two commits after upstream `v26.09` archive the original patch files;
they do not apply the changes to SPDK's source. Nix applies both archived
patches to the pinned source in this order:

1. [`ef52ff8`](../../source/spdk-vfio-user-v26.09/patches/ef52ff8675a00b9039fc211ba4c67b1d6fd7c4ac.patch),
   `nvmf/vfio_user: add vfio-user live migration (v2) support`. It implements
   migration state transitions, controller serialization, and `read_data` and
   `write_data` callbacks using libvfio-user's v2 migration API.
2. [`8d45188`](../../source/spdk-vfio-user-v26.09/patches/8d4518833f7980935a4513b05f316b4e6ec8057c.patch),
   `nvmf/vfio_user: mark CQ and shadow doorbell pages dirty for migration`.
   It marks persistently mapped completion queues and shadow doorbells dirty
   during the STOP transition, before QEMU's final RAM dirty-page snapshot.

Device state uses single-stream stop-and-copy. The builds preserve both archived
patches and record their identifiers in application order in `migration.log`.

The original local repositories remain the source references. Reproducible
checkouts live at `source/qemu-vfio-user-11.1.3` and `source/spdk-vfio-user-v26.09`;
patches are applied inside the Nix builds.

The v26.09 build includes its pinned ISA-L source and the Autotools needed to
configure it. ISA-L selects NASM rather than inheriting Nix's GNU assembler.
Deprecated declarations in the older libvfio-user tests remain warnings when
building against the pinned cmocka version.

## Topology and runtime environment

```text
NixOS test host
  source SPDK endpoint  <--- vfio-user socket --->  source QEMU
          |                                          |
          | shared AIO namespace file                | QEMU migration stream
          |                                          v
  destination SPDK endpoint <--- vfio-user socket ---> destination QEMU
```

Both endpoints expose the same NQN, controller serial number and namespace
layout, backed by a shared 64 MiB AIO file. QEMU migration carries guest RAM and
the vfio-user NVMe controller state; the file provides the common storage
backend. Source and destination use the same PCI topology and a
`vfio-user-pci,id=nvme` device with `enable-migration=on` at PCI address `0x5`.

The outer host has four vCPUs and 4 GiB of RAM. Each nested VM has one vCPU,
256 MiB of shareable memfd-backed RAM and a BusyBox initramfs with the Linux NVMe
driver. Each SPDK service uses its own RPC socket and vfio-user endpoint, runs
with `--no-huge --no-pci`, and uses a 512 MiB DPDK allocation. SPDK selects
`--iova-mode=va` for this configuration.

The guest repeatedly reads the first 4 KiB of the NVMe namespace and reports its
SHA-256, boot UUID and advancing sequence counter. The namespace starts with a
deterministic payload created by Nix.

## Procedure and expected behavior

1. Create the namespace file and start source and destination SPDK services.
   Configure their VFIOUSER transports, AIO bdevs, NVMe subsystems, namespaces
   and endpoint listeners through SPDK's supplied RPC interface.
2. Start source QEMU with the SPDK-backed vfio-user PCI device. Wait for the guest
   NVMe driver to read the expected payload and record source PCI/QMP state.
3. Start destination QEMU with its corresponding SPDK endpoint and
   `-incoming defer`. Open the incoming migration listener and issue source QMP
   `migrate` over a private Unix socket.
4. Let QEMU and SPDK execute their migration machinery. QEMU transfers controller
   state through vfio-user migration data messages; SPDK serializes source state
   and reconstructs destination controller and queue state through its callbacks.
5. Observe completed outgoing/incoming migration, source `postmigrate`, and the
   running destination. Wait for fresh NVMe reads with the expected payload and
   an advancing counter in the same guest boot.
6. Save the migration and device logs, then stop the QEMU and SPDK services.
   Cleanup diagnostics are recorded separately from the experiment result.

Device handling follows the pinned QEMU/SPDK implementation and its native VFIO
migration state machine. The experiment's operations are backend configuration,
guest NVMe I/O, ordinary QMP migration and observation of the restored guest.

## PASS criteria

The case reports `PASS` when source can read the configured NVMe namespace,
outgoing and incoming QMP migration reach `completed`, source reaches
`postmigrate`, and destination is running and continues reading the expected
payload in the same guest boot with an advancing sequence counter.

Migration failure replies, service failures and missing destination I/O are
recorded in `result.log` and `migration.log`. Native device-state transfer
observations include `vfio_user_mig_data_read` on source and
`vfio_user_mig_data_write` on destination, alongside VFIO migration states and
SPDK's migration callback logs.

## Observed result with SPDK v26.09

The run in [`results/20261202-134644-x7rxu7i4/`](results/20261202-134644-x7rxu7i4/)
uses the updated SPDK `master-thesis` commit
`b3a035839dec7d9f8d4452cc8d8076d92e3fc8c4`. Both backend startup logs identify
`SPDK v26.09 / DPDK 26.03.0`. The first entry in
[`migration.log`](results/20261202-134644-x7rxu7i4/migration.log) records the
new source revision, version `26.09.0-b3a0358`, and both applied patches in order:
`ef52ff8675a00b9039fc211ba4c67b1d6fd7c4ac` and
`8d4518833f7980935a4513b05f316b4e6ec8057c`.

[`result.log`](results/20261202-134644-x7rxu7i4/result.log) reports:

```text
Result: FAIL
VM migration: NOT COMPLETED
Destination NVMe reads: NOT CONFIRMED
Failure: {'status': 'failed', 'error-desc': 'ram_save_setup failed: Invalid argument'}
```

### Source reads work before migration

Both SPDK endpoints and both QEMUs start successfully. Source's guest completes
two reads with sequence numbers `0` and `1`, both returning the expected
payload hash. This confirms working source NVMe access before migration begins.

### Source dirty-page query fails during RAM migration setup

After QMP `migrate`, the source backend starts dirty logging and returns dirty
bitmaps for several memory ranges. It then rejects a query with `EINVAL`.
The SPDK/libvfio-user section of
[`source.log`](results/20261202-134644-x7rxu7i4/source.log) contains:

```text
dirty pages: started logging
region 6 is not mapped
msg0x1a5: cmd 16 failed: Invalid argument
```

The QEMU diagnostics in the same file show the resulting failure:

```text
qemu-system-x86_64: vfio_user_dma_logging_report: server returned error 22
qemu-system-x86_64: ram_save_setup failed: Invalid argument
```

Error 22 is `EINVAL`. The backend's rejection prevents QEMU from completing
RAM migration setup. The peer traces contain no `vfio_user_mig_data_read` or
`vfio_user_mig_data_write` entries: this attempt stops before the NVMe
stop-and-copy device-state transfer.

### QMP confirms the source migration failure

[`migration.log`](results/20261202-134644-x7rxu7i4/migration.log) captures the
source `query-migrate` reply:

```json
{"status": "failed", "error-desc": "ram_save_setup failed: Invalid argument"}
```

The test records this failed migration reply as the failure reason in
`result.log`. The QMP reply, source QEMU diagnostics and backend error agree:
the dirty-page query is rejected, and RAM migration setup fails.

### Destination exits after the migration stream closes

[`destination.log`](results/20261202-134644-x7rxu7i4/destination.log) reports:

```text
qemu-system-x86_64: Failed to peek at channel
```

Destination exits after source aborts the stream. Its channel error follows
the source RAM setup failure. No completed migration or destination guest
NVMe-read sample is recorded, so VM migration is `NOT COMPLETED` and
destination NVMe reads remain `NOT CONFIRMED`.

The updated v26.09-based build therefore still fails during dirty-page bitmap
reporting, before device-state restoration and destination I/O can be tested.
Both patches were applied successfully, but their presence does not establish
a successful migration.

The [earlier SPDK 27.01.0-pre run](results/20261130-232941-q3xxw8bl/) used source
`de53b8890817ffd46abfa9babfc8f882b7b4ccd5` and reported the same QEMU
`vfio_user_dma_logging_report` / `ram_save_setup` errors. Its backend described
the rejected region as not directly accessible; the current backend reports
`region 6 is not mapped`. Both runs fail at RAM setup rather than during the
NVMe device-state transfer.

## Logs

```text
experiments/qemu-vfio-user-migration/results/<date-time-random>/
  result.log
  source.log
  destination.log
  migration.log
```

- `result.log`: experiment result, VM migration and destination NVMe-read outcome,
  failure reason and cleanup diagnostics.
- `source.log`: source QMP/RPC operations, QEMU VFIO/migration trace, SPDK
  controller log and guest NVMe driver/read observations.
- `destination.log`: destination state reception, SPDK controller restoration,
  QEMU migration trace and post-migration guest NVMe reads.
- `migration.log`: ordered SPDK RPC configuration, QMP requests/replies/events,
  version/patch identifiers, migration state and device-data transfer observations.

## Files

- `default.nix`: root-flake package, app and check exports.
- `packages.nix`: pinned QEMU/SPDK builds and archived patch application.
- `guest.nix`: NVMe guest initramfs and deterministic payload.
- `test.nix`: NixOS host, QEMU/SPDK services and the complete experiment.
