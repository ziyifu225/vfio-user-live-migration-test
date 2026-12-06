# vfio-user-live-migration-test

Device migration experiments on NixOS, with source revisions and build environments pinned through Nix.

## Experiments

- [Same-host QEMU migration with a physical USB device](experiments/qemu-physical-device/README.md)
- [QEMU same-host migration (NixOS integration test)](experiments/qemu-same-host-migration/README.md)
- [QEMU vfio-user migration with SPDK](experiments/qemu-vfio-user-migration/README.md)
- [QEMU vfio-user stop-and-copy without dirty logging](experiments/qemu-vfio-user-stop-and-copy/README.md)
- [QEMU CPR transfer and file descriptor handling](experiments/qemu-cpr-transfer/README.md)
- [Cloud Hypervisor memfds migration with independent SPDK NVMe backends](experiments/cloud-hypervisor-vfio-user-migration/README.md)
- [Cloud Hypervisor memfds migration with vfio-display-hid](experiments/cloud-hypervisor-hid-migration/README.md)

See each experiment's README for its environment, usage, permissions, and results.

## Repository structure

- `experiments/`: Test files, documentation, and results for each experiment.
- `source/`: Git submodules pinned to specific project revisions.
- `flake.nix` / `flake.lock`: Nix build entry points and dependency locks.
- `nix/testutils.nix`: Shared QEMU integration-test environment.

All experiments share the root flake. Integration tests reuse `nix/testutils.nix`
and keep their scenarios in each experiment's `test.nix`.
