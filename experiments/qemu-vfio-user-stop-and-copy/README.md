# QEMU vfio-user stop-and-copy migration with SPDK

This experiment migrates a VM with a `vfio-user-pci` NVMe controller implemented
by SPDK. Each peer has its own QEMU, SPDK endpoint, guest RAM and AIO namespace
file. The migration stream carries guest RAM, NVMe controller/queue state and
the entire 64 KiB namespace. It uses `mode=normal` with source `x-stop-and-copy` enabled: guest execution
and device DMA stop before the complete RAM and device-state transfer.
Migration dirty-page logging is skipped.

The root flake supplies the pinned builds and standard NixOS test driver.
`nix/testutils.nix` provides the test host, QMP connections and result handling.

## Run

From the repository root:

```sh
nix run .#qemu-vfio-user-stop-and-copy
```

For a cached test build, or individual component builds:

```sh
nix build .#qemu-vfio-user-stop-and-copy --no-link -L
nix build .#qemu-vfio-user-stop-and-copy-qemu --no-link -L
nix build .#qemu-vfio-user-stop-and-copy-spdk --no-link -L
```

`nix run` executes a fresh experiment and creates a date-prefixed directory under
`experiments/qemu-vfio-user-stop-and-copy/results/`. The outer host uses KVM and
requires access to `/dev/kvm`. The nested QEMUs use TCG. Sandboxed test builds use
the `kvm` and `nixos-test` system features.

## Experimental source versions and patches

The root `flake.nix` and `flake.lock` pin the sources and dependencies.

| Component | Pinned version |
| --- | --- |
| QEMU source | `ziyifu225/qemu`, `master-thesis`, `bfc357efe8cbe80947f1a2ef850db95dde325493` |
| QEMU version | `11.1.3` |
| QEMU archived patches | Eight patches in `patches/vfio-user-live-migration-v2/series` |
| SPDK source | `ziyifu225/spdk`, `master-thesis`, `b3a035839dec7d9f8d4452cc8d8076d92e3fc8c4` |
| SPDK version | `26.09.0`, based on upstream `v26.09` |
| SPDK archived patch | `ef52ff8675a00b9039fc211ba4c67b1d6fd7c4ac`: live migration v2 |
| libvfio-user | `nutanix/libvfio-user`, `f922ada35b3ef47407687d19c63db1ea19c96550` |
| Intel IPsec MB | `935a3802883249ba3b12e566833994af7991e808` |
| ISA-L | `7c3479e0a9dac17f448603ec1ad64c7c625f530c` |
| nixpkgs | `da6dc0e7b26060f2f71ce3ef7088fb56ee44fa36` |
| DPDK | `26.03` |
| Guest kernel | Linux `6.18.57` |

QEMU's eight archived patches implement vfio-user migration state control,
DMA logging and `MIG_DATA_READ/WRITE`. SPDK's `ef52ff8` patch implements the v2
migration callbacks and controller/queue serialization.

This experiment applies the following local SPDK patch:

- [Complete namespace migration](../qemu-vfio-user-migration/patches/0001-spdk-vfio-user-full-namespace.patch):
  appends every namespace byte to SPDK's controller/queue migration payload.
  The source snapshots the quiesced AIO bdev; destination validates the format,
  namespace ID, capacity and block size, writes its own AIO file and calls
  `fdatasync` before activating the restored controller. This experiment's local
  SPDK patch defines migration data format version `1` for a single regular-file
  AIO namespace with 512-byte blocks. The source and destination use this format.

This experiment applies the following local QEMU patches:

- [Paused full-RAM transfer](patches/0001-paused-full-ram-skip-dirty-log.patch):
  adds `x-stop-and-copy`, requires a paused source and VFIO `STOP`, retains the
  all-pages RAM bitmap and enters final save directly. Source execution stays
  stopped throughout transfer.
- [Migration data-fd normalization](../qemu-cpr-transfer/patches/0002-vfio-user-normalize-migration-data-fd.patch):
  sets the unused migration-state reply `data_fd` to `-1` for generic VFIO fd
  handling.

SPDK is built with `--with-vfio-user`. Source checkouts are available at
`source/qemu-vfio-user-11.1.3` and `source/spdk-vfio-user-v26.09`; Nix applies the
patches during builds. `migration.log` records source pins and patch manifests.

## Topology and runtime environment

```text
NixOS test host
  source storage      <-> source SPDK      ---- vfio-user ---> source QEMU
                                                                   |
                                                            state migration
                                                                   v
  destination storage <-> destination SPDK <--- vfio-user ---- destination QEMU
```

The arrows show the state-transfer path. The QEMU migration stream carries
both VM state and SPDK device state. Source SPDK exports its state to source
QEMU through vfio-user; destination QEMU forwards the received device state
through vfio-user to destination SPDK for restoration.

Each SPDK `nvmf_tgt` implements a matching NVMe controller and namespace layout.
The two namespace files have distinct inodes and different initial contents.
Source starts with the test payload and zeros; destination starts with `0xa5`
throughout its 64 KiB file. The guest writes a boot-specific marker to source
storage at runtime, before migration.

| Setting | Value |
| --- | --- |
| QEMU device | `vfio-user-pci,id=nvme,enable-migration=on` |
| PCI location | Bus `pcie.0`, address `0x5` |
| QEMU migration mode | `normal`, source `x-stop-and-copy=true` |
| SPDK transport | `VFIOUSER`, configured with `nvmf_create_transport -t VFIOUSER` |
| Subsystem NQN | `nqn.2026-11.io.experiment:vm` |
| Controller serial | `VFIOUSER0001` |
| Namespace | AIO bdev `NvmeData`, 64 KiB, 512-byte blocks |
| Source vfio-user socket | `/var/lib/qemu-vfio-user-stop-and-copy/source/endpoint/cntrl` |
| Destination vfio-user socket | `/var/lib/qemu-vfio-user-stop-and-copy/destination/endpoint/cntrl` |
| QEMU migration socket | `/var/lib/qemu-vfio-user-stop-and-copy/migration.sock` |

The outer host has four vCPUs and 4 GiB RAM. Each nested VM has one vCPU,
256 MiB RAM and a BusyBox initramfs with Linux's NVMe driver. Each QEMU creates
its own `memory-backend-memfd,share=on` object for DMA access by its corresponding
SPDK process. Normal-mode migration transfers RAM bytes to destination's RAM.
Each SPDK uses its own RPC socket, a 512 MiB DPDK allocation, `--no-huge --no-pci`
and `--iova-mode=va`.

SPDK's migration payload contains 45,056 bytes of controller/queue metadata and
65,536 namespace bytes: **110,592 bytes** in total. Source QEMU obtains it
with `MIG_DATA_READ`, transports it in the QEMU migration stream, and destination
QEMU passes it to its SPDK with `MIG_DATA_WRITE`.

The guest writes a 4 KiB marker at offset 4 KiB once, then directly reads both
the first 4 KiB payload and marker every second. It reports both hashes, its
boot UUID and a sequence counter. The in-memory marker-written flag migrates
with guest RAM, so execution continues with reads on destination.

## Procedure and expected behavior

The experiment checks whether a VM and its SPDK-backed NVMe device can move to
independent destination storage by stopping the source before copying begins.

1. Prepare the source and destination. Each has its own QEMU, SPDK service and
   storage. Give the two storage backends different initial contents so that
   successful data migration can be verified later.
2. Run the VM on the source. The guest writes a marker to its NVMe storage and
   repeatedly reads the test data and marker, confirming that the device works
   before migration.
3. Pause the source VM and stop its device activity. Keep the source paused
   throughout migration so that memory and storage contents stay unchanged
   while they are copied.
4. Transfer all guest memory, SPDK device state and storage data to the
   destination. The destination restores the received state and remains paused
   until the test resumes it.
5. After migration completes, shut down the source QEMU and SPDK, then resume
   the destination VM. It should continue the same guest boot and complete new
   NVMe reads, showing that it can operate independently of the source.
6. Compare the complete destination storage contents with the source data,
   including the marker written before migration. Save the migration result,
   read observations and data comparison in the experiment logs, then stop
   the remaining services.

## PASS criteria

The test reports `PASS` when all of the following hold:

- The source VM and its device activity stop before copying begins, and the
  source stays paused throughout the transfer.
- Migration completes on the source and destination. The logs confirm that
  all guest memory is copied and migration dirty-page tracking is skipped.
- SPDK's device state and all storage data are transferred and restored on
  the destination.
- Source and destination use separate storage throughout the test. After
  migration, the destination's complete storage contents match the source,
  including the marker written by the guest before migration.
- After source QEMU and SPDK have exited, the destination resumes the same
  guest boot and continues completing new NVMe reads with the expected data
  and marker.
- The destination's NVMe device operates normally, with working interrupts
  and no timeouts, resets, read errors or polling fallback.

## Observed result

The run in [`results/20261206-003545-wjqyczix/`](results/20261206-003545-wjqyczix/) reports:

```text
Result: PASS
VM migration: PASS
Migration mode: normal (stopped-source full RAM copy)
Full RAM transferred: PASS
Migration dirty logging skipped: PASS
Native device-state transfer: PASS
Full independent namespace transfer: PASS
Source QEMU and SPDK exited: PASS
Destination NVMe reads: PASS
```

The [migration log](results/20261206-003545-wjqyczix/migration.log) records independent
source/destination storage, with distinct inodes and different initial contents.
After migration, destination retains its own inode and its complete 64 KiB
SHA-256 matches source after the guest's runtime write.

Source and destination device-data traces each contain **110,592 payload bytes**
in one data message. QMP records complete RAM transfer with `remaining=0`,
`precopy-bytes=0`, `postcopy-bytes=0`, and `dirty-sync-count=1`.

Source QEMU and SPDK exit before destination resumes. The guest continues in
the same boot, advancing from sequence `1` to `3` with matching payload
and runtime-marker hashes. See the [source log](results/20261206-003545-wjqyczix/source.log)
and [destination log](results/20261206-003545-wjqyczix/destination.log) for the
migration and guest read observations.

## Logs

```text
experiments/qemu-vfio-user-stop-and-copy/results/<date-time-random>/
  result.log
  source.log
  destination.log
  migration.log
```

- `result.log`: overall result, VM migration, namespace transfer, source exit and
  destination I/O outcomes, plus any failure and cleanup diagnostics.
- `source.log`: source RPC/QMP, QEMU traces, SPDK snapshot and guest write/read logs.
- `destination.log`: state reception, namespace restoration, QEMU traces and
  resumed guest NVMe reads.
- `migration.log`: ordered orchestration, revisions, patch manifests, RAM/device
  transfer evidence, backend identities and full-file hashes.

## Files

- `default.nix`: root-flake packages, app and check exports.
- [`../qemu-vfio-user-migration/packages.nix`](../qemu-vfio-user-migration/packages.nix): pinned QEMU/SPDK builds and patch application.
- `guest.nix`: imports the common NVMe guest.
- `test.nix`: NixOS host, separate QEMU/SPDK services and migration validation.
- `patches/` and [`../qemu-vfio-user-migration/patches/`](../qemu-vfio-user-migration/patches/): experiment-local migration extensions.
