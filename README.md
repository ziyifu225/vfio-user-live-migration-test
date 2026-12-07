# vfio-user-live-migration-test

Experiments supporting a thesis on vfio-user device migration in Cloud Hypervisor.
The repository has two parts: Cloud Hypervisor tests to validate the thesis
implementation, and QEMU experiments to provide a reference from a VMM with
more developed migration support.

## Cloud Hypervisor: implementation validation

These integration tests define the expected migration behavior. As the relevant
Cloud Hypervisor features are implemented, the tests can be rerun against the
updated implementation to check correctness. They use the `memfds` memory mode.

- [SPDK NVMe](experiments/cloud-hypervisor-vfio-user-migration/README.md):
  checks memory handoff, device restoration and continued storage access.
- [HID input](experiments/cloud-hypervisor-hid-migration/README.md):
  checks keyboard and tablet input and interrupt delivery after migration,
  complementing the NVMe storage case.

## QEMU: reference behavior

1. [Physical USB device](experiments/qemu-physical-device/README.md):
   runs on the host with real USB hardware to observe migration and device
   handoff behavior. This provides the reference for integration tests that
   use emulated devices.
2. [USB integration test](experiments/qemu-same-host-migration/README.md):
   follows the physical-device test's operation sequence using emulated USB
   devices inside a NixOS integration test, making the checks repeatable.
3. [vfio-user pre-copy](experiments/qemu-vfio-user-migration/README.md):
   introduces an SPDK-backed vfio-user NVMe device to examine QEMU's migration
   support. The tested QEMU/SPDK combination encounters a dirty-page reporting
   failure, motivating the next experiment.
4. [vfio-user stop-and-copy](experiments/qemu-vfio-user-stop-and-copy/README.md):
   checks the same scenario by stopping the source before copying, allowing
   state migration to be tested while skipping dirty-page tracking.
5. [CPR transfer](experiments/qemu-cpr-transfer/README.md):
   examines how QEMU passes memory file descriptors to the destination and
   preserves guest memory. This provides a reference for comparison with
   Cloud Hypervisor's similar `memfds` memory mode.

Each experiment's README contains its setup, run instructions and results.

## Dependency versions and applied patches

Each row describes one experiment, separating its **base versions**, **external
patches**, and **local patches or source adjustments**. Adjacent experiments with
the same base-version combination or external-patch selection share a merged
cell. Only patches actually applied by the Nix builds are listed. `None` means
no experiment-specific patch or source adjustment.

<table>
  <thead>
    <tr>
      <th>Experiment</th>
      <th>Base versions</th>
      <th>External patches applied</th>
      <th>Local patches / source adjustments</th>
    </tr>
  </thead>
  <tbody>
    <tr>
      <td><a href="experiments/cloud-hypervisor-vfio-user-migration/README.md">CHV SPDK NVMe</a></td>
      <td>CHV: <code>v55.0</code> (binary <code>v55.0.0</code>), commit <code>96bd3af</code><br>SPDK: <code>v26.09</code> (<code>26.09.0</code>)<br><code>vfio_user</code>: <code>0.1.7</code> from crates.io, pinned by CHV's <a href="source/cloud-hypervisor-v55.0/Cargo.lock">Cargo.lock</a></td>
      <td>SPDK: <a href="source/spdk-vfio-user-v26.09/patches/ef52ff8675a00b9039fc211ba4c67b1d6fd7c4ac.patch"><code>ef52ff8</code>: live migration v2</a></td>
      <td>None</td>
    </tr>
    <tr>
      <td><a href="experiments/cloud-hypervisor-hid-migration/README.md">CHV HID input</a></td>
      <td>CHV: <code>v55.0</code> (binary <code>v55.0.0</code>), commit <code>96bd3af</code><br><code>vfio_user</code>: <code>0.1.8</code>, tag <code>vfio-user-v0.1.8</code><br>vfio-display-hid: <code>0.1.0</code>, commit <code>4ee643f</code></td>
      <td>Shared <code>vfio_user</code> library for CHV and HID: <a href="source/rust-vmm-vfio/vfio-user/draft-pr/README.md">draft PR #156: migration v2</a>, commit <code>5d3da4d</code>; applies the <code>vfio-user/</code> changes, omitting the unrelated coverage-threshold hunk</td>
      <td><a href="experiments/cloud-hypervisor-hid-migration/packages.nix">Cargo dependency overrides, workspace declarations and lock files</a>: both consumers use the patched protocol library and <code>vfio-bindings 0.7.0</code>; HID's bindings requirement is updated from <code>0.6.2</code> to <code>0.7.0</code></td>
    </tr>
    <tr>
      <td><a href="experiments/qemu-physical-device/README.md">QEMU physical USB device</a></td>
      <td rowspan="2">QEMU: <code>11.1.3</code>, base commit <code>005c61c</code></td>
      <td rowspan="2">None</td>
      <td>None</td>
    </tr>
    <tr>
      <td><a href="experiments/qemu-same-host-migration/README.md">QEMU USB integration test</a></td>
      <td>None</td>
    </tr>
    <tr>
      <td><a href="experiments/qemu-vfio-user-migration/README.md">QEMU vfio-user pre-copy</a></td>
      <td rowspan="3">QEMU: <code>11.1.3</code>, base commit <code>005c61c</code><br>SPDK: <code>v26.09</code> (<code>26.09.0</code>)</td>
      <td>QEMU: all eight patches in the <a href="source/qemu-vfio-user-11.1.3/patches/vfio-user-live-migration-v2/README.md">vfio-user live migration v2 series</a><br>SPDK: <a href="source/spdk-vfio-user-v26.09/patches/ef52ff8675a00b9039fc211ba4c67b1d6fd7c4ac.patch"><code>ef52ff8</code>: live migration v2</a>, followed by <a href="source/spdk-vfio-user-v26.09/patches/8d4518833f7980935a4513b05f316b4e6ec8057c.patch"><code>8d45188</code>: CQ and shadow-doorbell dirty marking</a></td>
      <td>SPDK: <a href="experiments/qemu-vfio-user-migration/patches/0001-spdk-vfio-user-full-namespace.patch">complete namespace migration</a></td>
    </tr>
    <tr>
      <td><a href="experiments/qemu-vfio-user-stop-and-copy/README.md">QEMU vfio-user stop-and-copy</a></td>
      <td rowspan="2">QEMU: all eight patches in the <a href="source/qemu-vfio-user-11.1.3/patches/vfio-user-live-migration-v2/README.md">vfio-user live migration v2 series</a><br>SPDK: <a href="source/spdk-vfio-user-v26.09/patches/ef52ff8675a00b9039fc211ba4c67b1d6fd7c4ac.patch"><code>ef52ff8</code>: live migration v2</a></td>
      <td>QEMU: <a href="experiments/qemu-vfio-user-stop-and-copy/patches/0001-paused-full-ram-skip-dirty-log.patch">paused full-RAM transfer without dirty logging</a> and <a href="experiments/qemu-cpr-transfer/patches/0002-vfio-user-normalize-migration-data-fd.patch">migration data-fd normalization</a><br>SPDK: <a href="experiments/qemu-vfio-user-migration/patches/0001-spdk-vfio-user-full-namespace.patch">complete namespace migration</a></td>
    </tr>
    <tr>
      <td><a href="experiments/qemu-cpr-transfer/README.md">QEMU CPR transfer</a></td>
      <td>QEMU: <a href="experiments/qemu-cpr-transfer/patches/0001-cpr-transfer-skip-migration-dirty-log.patch">CPR dirty-logging adjustment</a> and <a href="experiments/qemu-cpr-transfer/patches/0002-vfio-user-normalize-migration-data-fd.patch">migration data-fd normalization</a><br>SPDK: None</td>
    </tr>
  </tbody>
</table>

The source pins that archive external patches are separate from the base versions:

- QEMU migration builds use `bfc357e`
  in `source/qemu-vfio-user-11.1.3`, which adds the eight-patch archive on top
  of the same `11.1.3` base used by both USB experiments.
- SPDK builds use `b3a0358`
  in `source/spdk-vfio-user-v26.09`, which archives the two external patches
  on top of `v26.09`. The older `source/spdk-vfio-user` checkout is not used
  by the current experiment builds.
- The HID protocol build uses `9bbfb58`
  in `source/rust-vmm-vfio`, which archives PR #156 on top of
  `vfio-user-v0.1.8`. The NVMe experiment uses CHV's original `vfio_user 0.1.7`
  dependency instead.

These archived patches are applied during Nix builds. Shared supporting inputs
are pinned in [`flake.lock`](flake.lock):

- All experiments: nixpkgs `da6dc0e`
  and guest Linux `6.18.57`.
- All four SPDK experiments: DPDK `26.03`, libvfio-user
  `f922ada`, Intel IPsec MB
  `935a380`, and ISA-L
  `7c3479e`.
- All five experimental QEMU builds: keycodemapdb
  `f5772a6`, SoftFloat
  `b64af41`, and TestFloat
  `e7af975`.

## Repository structure

- `experiments/`: Test files, documentation, and results for each experiment.
- `source/`: Git submodules pinned to specific project revisions.
- `flake.nix` / `flake.lock`: Nix build entry points and dependency locks.
- `nix/testutils.nix`: Shared QEMU integration-test environment.

All experiments share the root flake, which pins source revisions and build
environments through Nix.
