# qemu-same-host-migration

This experiment tests same-host QEMU migration with USB storage, keyboard, serial
and network devices. It runs the four device cases sequentially, exercises USB
removal and reconnection after migration, and records source/destination behavior
and a separate result for each device.

The root flake supplies the pinned environment. `pkgs.testers.runNixOSTest`
starts the NixOS test host, and systemd services declared in `test.nix` run source
and destination QEMU. The embedded `testScript` controls migration, simulated
unplug/replug, assertions and log export. `guest.nix` defines the guest kernel,
initramfs and USB observations.

## Run

From the repository root:

```sh
nix run .#qemu-same-host-migration
```

This is the only experiment entry point. It directly starts the standard
`nixos-test-driver` and runs these device cases **sequentially**:

```text
block -> hid -> serial -> net
```

Each case creates one emulated USB fixture, starts fresh source/destination QEMU
services, tests migration and reconnect, saves its results, and removes the
fixture before the next case starts. All cases share one outer NixOS host VM.
The device labels identify each case in the logs and result summary.

Logs are automatically saved in this experiment's date-prefixed `results/`
directory. When running outside the repository, use the standard driver's output
option, for example:

```sh
nix run /path/to/repository#qemu-same-host-migration -- \
  --output_directory /path/to/repository/experiments/qemu-same-host-migration/results/my-run
```

For a cached Nix build or repository checks:

```sh
nix build .#qemu-same-host-migration --no-link -L
nix flake check -L
```

The root flake exposes one package, app and check named
`qemu-same-host-migration`. Successful builds can be cached; use `nix run` for a
fresh execution of all four cases. Build-time logs are stored in the Nix test
output. The outer test VM requires `/dev/kvm` access; sandboxed builds require
the `kvm` and `nixos-test` system features. Nested QEMUs use TCG.

## Topology and devices

```text
Standard NixOS test driver
  Outer QEMU: one selected USB fixture at a time on simulated-xhci
    NixOS host VM: /dev/bus/usb/...
      source QEMU usb-host  -- migration -->  destination QEMU usb-host
        Linux guest USB driver                 restored guest USB driver
```

The outer NixOS VM exposes one selected emulated USB device at a time. Source and
destination run on that same host and use `usb-host` / libusb to access it.

| Category | Outer model | Device |
| --- | --- | --- |
| `block` | `usb-storage` | USB storage |
| `hid` | `usb-kbd` | USB keyboard |
| `serial` | `usb-serial` | FTDI USB serial adapter |
| `net` | `usb-net` | CDC Ethernet USB network adapter |

Every case uses an outer and an inner xHCI controller. HID is represented by a
keyboard. The emulated device models run in the outer QEMU, while the nested VM
migrates the fork's `usb-host` object and its guest USB state. The destination
executes the `usb-host` post-load hook as part of restoring the VM.

### Removal and reconnection behavior

The device behavior models the handling of a physical USB device in QEMU,
as exercised by [experiments/qemu-physical-device](../qemu-physical-device/README.md).
In that experiment, source exits and releases its libusb ownership. On
destination, the `usb-host` post-load hook removes the restored guest USB
attachment and triggers a rescan. Destination acquires the device after source
releases it, and the guest enumerates and configures the device again.

This experiment reproduces that removal and reconnection sequence for each
emulated USB device. The test issues outer-QEMU `device_del`, waits for the
destination guest to observe removal, and then issues `device_add` with the same
model, serial number, port and backend. Destination's existing `usb-host` object
automatically scans and reacquires the device. The logs show the libusb handoff,
guest disconnect, new USB device number and restored device functionality.

## Pinned environment

| Component | Value |
| --- | --- |
| QEMU repository / source branch | `ziyifu225/qemu`, `master-thesis` |
| QEMU commit | `005c61c0ef6f6ae615283440b4bb7be51b2c6ddd` |
| Nested QEMU version | `11.1.3` in that fork |
| nixpkgs | `da6dc0e7b26060f2f71ce3ef7088fb56ee44fa36` |
| Guest kernel | Linux `6.18.57` |
| Guest userspace | BusyBox initramfs; xHCI, HID/evdev, USB storage, FTDI and CDC Ethernet drivers |
| Nested VM | `pc-q35-11.1`, 1 vCPU, 256 MiB RAM, TCG |
| Nested USB device | `usb-host,id=target` on `xhci.0`, port `1` |
| Outer USB device | Dedicated xHCI controller at PCI `0x10`, port `1` |
| Migration channel | Private Unix socket inside the NixOS host VM |
| QMP control | Standard test-driver QMP client, forwarded through the outer VM's user network |
| Storage payload | Deterministic 1 MiB raw image, read-only |
| Network backend | Restricted user network `10.0.3.0/24`; guest `10.0.3.15`, gateway `10.0.3.2` |
| Serial backend | Null chardev with `always-plugged=on` |

All source revisions and dependencies use the root `flake.nix` / `flake.lock`.
The root supplies the same QEMU build used by the physical-device experiment;
the outer QEMU comes from the pinned NixOS test infrastructure.

## Procedure and expected behavior

The host starts once. Repeat the following steps for `block`, `hid`, `serial`,
and `net`, in that order:

1. Create the selected emulated USB device with outer-QEMU `device_add`. Keep
   host class drivers from claiming it. Identify its `integration-<category>` serial number and
   record its stable host bus/port and VID:PID.
2. Start the Nix-defined source service with those `usb-host` selectors. Require
   a configured guest device, a successful category check, and libusb
   open/configuration traces.
3. Start the destination service with identical selectors and guest topology,
   using `-S -incoming defer`. Issue QMP migration commands. Require completed
   outgoing/incoming migration, source `postmigrate`, and destination paused
   through the device-ownership handoff.
4. Quit source and wait for its service to exit successfully, releasing libusb
   ownership.
5. **Simulate host unplug and record removal:** send outer-QEMU `device_del`,
   observe `DEVICE_DELETED`, and record the device disappearing from host sysfs.
6. Resume destination. Its `usb-host` post-load hook detaches the restored guest
   attachment. Wait for a guest `USB disconnect` message and an absent-device
   observation in the same guest boot. Record the observations and any diagnostic
   information from this step.
7. **Simulate host replug:** send outer-QEMU `device_add` with the same model,
   serial number, port and backend. Wait for host enumeration. The existing
   destination `usb-host` object automatically scans and opens the device.
8. Record the guest USB number before and after the procedure, libusb
   reopen/configuration traces and USB detach/reattach traces. Check that
   destination is running in the same guest boot and produces fresh configured
   device observations and a successful category-specific check.
9. Stop both services, save source/destination/migration/result logs, and remove
   the outer USB fixture so port `1` is free for the next case. Each case has its
   own service instances and runtime files.

A failed case records its failure and still attempts cleanup; the remaining
cases are then attempted. The final Nix test fails if any device case fails.

**Removal and reconnection are explicit experiment steps.** The test script
attempts simulated unplug, observes guest removal, and then attempts simulated
replug for each device. It waits for guest absence to make the two transitions
separately observable; an observation timeout is logged and the replug step is
still attempted. The migration log preserves each command and its outcome.

USB disconnect messages, changes in USB device number and detach/attach traces
are experiment observations. Their availability and observation diagnostics are
recorded independently of the PASS/FAIL criteria below.

`SIMULATION` marks the outer device operations in `migration.log`. The migration,
libusb handoff and `usb-host` post-load hook execute in QEMU. HID and serial checks
verify driver recovery; storage verifies read-only data, and networking verifies
connectivity.

## PASS criteria

Each device case is evaluated independently. The overall experiment reports
`PASS` when **all four cases (`block`, `hid`, `serial`, and `net`) pass**.

Each case uses the pinned QEMU build and a uniquely identified USB fixture, and
must satisfy all of the following:

1. **Source device ready.** The source guest enumerates the selected device with
   a nonzero USB configuration and passes its category-specific check. Source
   traces contain `usb_host_open_success` and `usb_host_set_config`.
2. **VM migration completed and ownership handed off.** Both peers report
   `query-migrate.status = completed`, and source reaches `postmigrate`.
   Destination remains paused through the handoff and resumes after source has
   exited successfully and released its libusb ownership.
3. **Destination running with the device available.** Destination reports
   `running`, the guest boot UUID matches source, and fresh observations show a
   configured device and an advancing counter. The category-specific check
   succeeds on destination.

After these checks determine the case result, cleanup stops the QEMU services
and removes the outer USB fixture. Cleanup diagnostics are recorded separately
in the logs and preserve the migration and device-readiness result.

The category-specific checks must succeed **on source before migration and on
destination after the unplug/replug procedure**:

| Category | Required check |
| --- | --- |
| `block` | Read the USB storage payload and verify its SHA-256 against the expected image hash |
| `hid` | Find a `/dev/input/event*` character device associated with the selected USB device |
| `serial` | Find a `/dev/ttyUSB*` character device associated with the selected USB device |
| `net` | Bring up the USB network interface and successfully ping gateway `10.0.3.2` through it |

The migration and device-readiness assertions are defined in [test.nix](test.nix).
The guest's USB observations and category-specific checks are defined in
[guest.nix](guest.nix).

## Logs

A normal runtime invocation creates:

```text
experiments/qemu-same-host-migration/results/<date-time-random>/
  result.log             # Overall outcome plus one line per device
  block/
    result.log
    source.log
    destination.log
    migration.log
  hid/
    ...                  # The same four logs
  serial/
    ...
  net/
    ...
```

For a successful run, the top-level `result.log` contains:

```text
Experiment: qemu-same-host-migration
Result: PASS
block: PASS
hid: PASS
serial: PASS
net: PASS
```

It is updated after each case. Pending cases are shown as `NOT RUN`; individual
failures are shown as `FAIL` and their reasons appear in the device's logs.

- `source.log`: Nix-defined service command, QMP status/events, libusb and
  migration traces, guest observations and cleanup.
- `destination.log`: restored state, post-load detach, libusb reopen, guest
  re-enumeration, driver recovery and cleanup.
- `migration.log`: ordered QMP commands, responses/events, handoff and explicitly
  marked outer-host simulation operations.
- `result.log`: pass/fail outcomes and failure reasons.

Device result logs also contain separate disconnect and USB-number observations.
`Observation diagnostic` entries describe unavailable observations or errors in
the simulated unplug/replug steps; `Cleanup diagnostic` entries describe cleanup.

Event timestamps preserve ordering. The standard NixOS driver prints its own
diagnostics to the terminal.

## Shared configuration and future experiments

- Root `flake.nix` / `flake.lock`: all versions and experiment entry points.
- `nix/testutils.nix`: shared `mkQemuTest`, host startup, output-directory handling
  and connection to nested QEMU using the standard driver's QMP implementation.
- This experiment's `default.nix`: guest build and the single named driver export.
- This experiment's `test.nix`: USB fixtures, per-case source/destination services,
  sequential migration/reconnect `testScript` and aggregate results.
- This experiment's `guest.nix`: guest kernel, modules, initramfs and observations.

For another QEMU experiment, add its own `test.nix` using `mkQemuTest`, supply its
QEMU build and host configuration, and register its exports in the root flake.
The NixOS `testScript` defines the experiment's control flow and assertions.
