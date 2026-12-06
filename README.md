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

## Repository structure

- `experiments/`: Test files, documentation, and results for each experiment.
- `source/`: Git submodules pinned to specific project revisions.
- `flake.nix` / `flake.lock`: Nix build entry points and dependency locks.
- `nix/testutils.nix`: Shared QEMU integration-test environment.

All experiments share the root flake, which pins source revisions and build
environments through Nix.
