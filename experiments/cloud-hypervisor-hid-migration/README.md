# Cloud Hypervisor memfds migration with vfio-display-hid

This NixOS integration experiment migrates a running guest between two Cloud
Hypervisor (CHV) processes on the same host. Each CHV connects to an independent
`vfio-display-hid` process, providing a PCI UHCI controller with a USB keyboard
and absolute tablet. Migration uses `memory_mode=memfds`.

Both CHV and the HID backend use the same `rust-vmm/vfio` vfio-user library,
including the archived draft PR #156. The experiment checks the full path:

```text
VNC input -> vfio-display-hid -> patched vfio_user server
          -> patched vfio_user client -> CHV -> guest UHCI/USB/HID drivers
          -> guest evdev events and UHCI interrupts

source CHV      <---- vfio-user ----> source HID backend / VNC
    |
    | native migration: memfds and VM/device state
    v
destination CHV <---- vfio-user ----> destination HID backend / VNC
```

The two backends own separate controller registers, USB state, input queues,
framebuffer configuration and interrupt bindings. Guest RAM is shared through
the transferred memfds. A successful experiment requires the destination's
own backend to continue serving the migrated guest.

## Run

From the repository root:

```sh
nix run .#cloud-hypervisor-hid-migration
```

Each run saves its evidence under
`experiments/cloud-hypervisor-hid-migration/results/<date-time-random>/`.
An unsuccessful experiment returns a nonzero exit status.

The root flake also exposes the component builds and the cached NixOS test:

```sh
nix build .#cloud-hypervisor-hid-migration --no-link -L
nix build .#cloud-hypervisor-hid-migration-chv --no-link -L
nix build .#cloud-hypervisor-hid-migration-device --no-link -L
nix build .#cloud-hypervisor-hid-migration-protocol --no-link -L
```

The host needs access to `/dev/kvm` and nested Intel VMX or AMD SVM support.
Sandboxed NixOS test builds require the `kvm` and `nixos-test` system features.
The pinned HID source is fetched through its GitLab SSH remote, using the
account's existing repository access.

## Source versions and dependency wiring

| Component | Pinned source |
| --- | --- |
| CHV | `master-thesis`, tag `v55.0`, `96bd3afd6d618102dcd4ca4782276468bb62f3ab` |
| vfio-display-hid | Local `master-thesis`, `4ee643fc020b23a2287c893406c4acbbdabf41ad`; this commit is also published on the remote `main` branch |
| rust-vmm/vfio fork | `vfio_user 0.1.8`, based on tag `vfio-user-v0.1.8`; `master-thesis`, `9bbfb58eda399c2eb58a794ba1e97d862cdf2ace` |
| Applied vfio-user draft | PR #156, archived commit `5d3da4d0fba667171439c413eafdaf5a0f6a0ef9` |
| Protocol library / bindings | `vfio_user 0.1.8` / `vfio-bindings 0.7.0`, from the pinned fork |
| nixpkgs | `da6dc0e7b26060f2f71ce3ef7088fb56ee44fa36` |
| Guest Linux | `6.18.57` |

The vfio repository versions its crates separately. Here, `0.1.8` identifies
the `vfio_user` protocol library, which this experiment builds with draft
PR #156 applied.

The source checkouts are `source/cloud-hypervisor-v55.0`,
`source/vfio-display-hid` and `source/rust-vmm-vfio`. The root `flake.lock`
and the experiment's effective Cargo locks pin their build inputs.

The vfio fork archives the draft under `vfio-user/draft-pr/`; the archived
patch has not been applied to that checkout. Nix applies its vfio-user Rust
and changelog changes during this experiment's build. The obsolete coverage
threshold hunk is omitted because the fork already has a different score.
The [archive README](https://github.com/ziyifu225/vfio/blob/master-thesis/vfio-user/draft-pr/README.md)
records the draft's origin and archived status.

`packages.nix` overrides `vfio_user` in both consumers with the same patched
source. It also aligns `vfio-bindings` to the fork's `0.7.0` and gives the
nested library packages an explicit Cargo workspace. These manifest changes
connect the requested dependency versions. The CHV and HID runtime
implementations remain the pinned source implementations.

Each build audits Cargo metadata and dependency trees. It requires exactly
one `vfio_user` package, supplied by the patched path, and one matching
`vfio-bindings` package. At runtime the test compares the consumers' source
hashes and patch identifiers, recording them in `dependencies.log`.

The draft supplies migration-v2 client/server APIs and default backend hooks.
CHV must call those APIs, and the HID backend must implement its state
transitions and serialization. The experiment records the draft's existing
`migration_v2_roundtrip` test separately in `protocol.log`, then exercises the
actual CHV/HID pairing against the end-to-end requirements below.

## Environment and guest workload

The outer NixOS VM has four vCPUs and 4 GiB RAM. Each inner guest has one vCPU
and 1 GiB of shared, memfd-backed RAM. The two device processes expose
independent vfio-user sockets and VNC endpoints. As in the NVMe experiment,
per-VMM mount namespaces map the serialized logical socket path to each
peer's own backend.

The guest loads the standard `uhci_hcd`, `usbhid`, `hid_generic` and `evdev`
drivers. It identifies keyboard `1b36:0100` and tablet `1b36:0102`, opens their
evdev streams, and logs input events, held keys/buttons, USB addresses, guest
boot identity and UHCI interrupt counts.

The backend's VNC input uses its RAMFB configuration. At initial boot, the
test guest publishes a 64 by 64 framebuffer through the existing BAR0 mailbox,
using a reserved RAM range at `0x10000000`. This exercises the device interface
normally configured by firmware. The guest updates a sequence-coded pixel
pattern throughout the run. It publishes the BAR0 configuration once; native
device restoration is responsible for making it available on destination.

## Procedure and expected behavior

The test first records dependency and device preparation checks, then runs
the migration and destination checks. A failure during migration or subsequent
validation is recorded before saving the logs and stopping. Checks that are
not reached remain `NOT CONFIRMED`.

1. **Check that both sides work before migration.** Start a separate HID backend
   for each CHV. On each side, check screen updates, keyboard input, pointer
   movement, buttons and scrolling through VNC. The guest should receive the
   expected input. Destination uses a temporary VM for these checks, which is
   stopped afterward. Device-check failures are explicitly marked in the logs;
   the scenario continues when source can still prepare the input state needed
   for migration.
2. **Leave input held on source.** In the source guest, press and hold Shift
   and the left pointer button. Confirm that the guest sees both as pressed,
   and keep the source VNC connection open so they remain held during handoff.
3. **Prepare destination to receive the VM.** Start destination CHV with its
   own HID backend and put it into the migration-receive state. Wait for it
   to report that it is ready to receive source's running VM.
4. **Choose the migration point and start the handoff.** Trigger migration
   after the initial device checks, once source has confirmed the held inputs
   and destination is ready to receive. Source is still running
   at this point. Use CHV's native `memfds` migration to hand over guest memory
   and restore the device state on destination's own backend.
5. **Check destination after the handoff.** Wait for both CHVs to report
   completion. Confirm that destination runs the original guest with its
   original memory, produces new guest status updates, and keeps the keyboard
   and tablet connected.
6. **Check the state carried over from source.** Connect to destination's VNC
   endpoint and check that the display shows fresh updates. Confirm that Shift
   and the left button are still held, then release them through destination
   and verify that the guest receives both releases.
7. **Send new input through destination.** Send a new key press/release,
   pointer movements, clicks and scrolling. The guest should receive the
   expected events, with working device interrupts.
8. **Save the results and logs.** Report which stages passed and where any
   failure occurred, together with logs from both CHVs and their HID backends.

## PASS criteria

All of the following must hold:

1. **CHV completes migration and shares the original RAM.** Both native
   completion events occur, destination reports `Running`, and its RAM objects
   match source by device/inode.
2. **The original guest and USB devices continue.** Fresh destination
   heartbeats retain the boot ID, USB addresses and configuration, with healthy
   USB/controller behavior.
3. **The destination backend restores its framebuffer and input state.** Its
   VNC connection serves newly updated pixels. Shift and the left button remain
   held across handoff and produce release events when released at destination.
4. **Fresh destination input reaches the guest.** A new key press/release,
   absolute tablet positions, button transitions and wheel input arrive in
   order. UHCI interrupts increase, and the destination backend shares a live
   INTx eventfd with its CHV.

`result.log` reports the individual checkpoints. A check without sufficient
evidence is `NOT CONFIRMED`; the overall experiment remains `FAIL` until all
requirements are satisfied.

## Observed results

Run [`20261203-162809-45y4s1t6`](results/20261203-162809-45y4s1t6/result.log)
reports **FAIL** after the native VM and RAM handoff.

Both consumers resolved the identical PR #156 library source, and the draft's
migration-v2 roundtrip passed. Both pre-migration device checks recorded `PASS`:
guest enumeration, sequence-coded VNC pixels, keyboard press/release, absolute
tablet positions, button transitions, wheel input and UHCI interrupts worked
through the requested CHV/library/HID path.

Source and destination emitted their native migration completion events.
Destination reported `Running`, inherited the original guest RAM objects,
and shared a live INTx eventfd with its own HID backend.

However, the migrated guest reported:

```text
usb 1-1: USB disconnect, device number 2
```

The test records USB device continuity and USB/controller health as `FAIL`,
then saves the failure evidence and stops. It does not reach the subsequent
framebuffer, held-input release or fresh-input checks, which remain
`NOT CONFIRMED`.

The Shift autorepeat events in the destination log are kernel-generated
repeats of an already held key. They do not demonstrate new input arriving
from destination's backend.

The pinned CHV vfio-user wrapper still uses the default unsupported migration
operations, and the pinned HID backend inherits the library's default migration
hooks. The generic PCI/interrupt snapshot and shared RAM handoff therefore
leave the backend's operational controller, USB and input state to be
implemented. The observed disconnect is consistent with that incomplete
restoration path. Later implementations must satisfy the same guest-visible
continuity and fresh-input checks for the experiment to pass.

## Logs

| File | Evidence |
| --- | --- |
| `result.log` | Overall result, migration checkpoints, separately listed preparation checks and failure stage |
| `dependencies.log` | Actual dependency trees, pins, patch and library hashes |
| `protocol.log` | Archived PR's migration-v2 roundtrip control |
| `migration.log` | Native API requests, events, preparation-check results and diagnostic observations |
| `input.log` | VNC input sent and framebuffer sequence observations |
| `fd.log` | CHV/backend fd snapshots, shared RAM and INTx eventfd identities |
| `source.log` | Source preparation-check result, CHV diagnostics, stderr, native events and guest HID evidence |
| `destination.log` | Destination preparation-check result, migration evidence and separately labelled preflight guest logs |
| `device.log` | Source and destination HID backend diagnostics |

## Updating implementations

Update the relevant source pin in the root flake and the corresponding revision
and effective Cargo lock in this directory when applying implementation changes.
Keep the protocol dependency override on both consumers. The same checkpoints
then identify whether dependency integration, basic device function, native
migration, state restoration and guest input continuity have been completed.
