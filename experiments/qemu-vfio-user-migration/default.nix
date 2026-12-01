{
  pkgs,
  testutils,
  qemuBase,
  qemuSource,
  spdkSource,
  libvfioUserSource,
  ipsecSource,
  isalSource,
}:
let
  components = import ./packages.nix {
    spdkRevision = "b3a035839dec7d9f8d4452cc8d8076d92e3fc8c4";
    spdkVersion = "26.09.0";
    namespaceMigrationPatch = ./patches/0001-spdk-vfio-user-full-namespace.patch;
    inherit
      pkgs
      qemuBase
      qemuSource
      spdkSource
      libvfioUserSource
      ipsecSource
      isalSource
      ;
  };
  test = import ./test.nix {
    inherit pkgs testutils;
    inherit (components) qemu spdk;
  };
in
{
  packages = {
    qemu-vfio-user-migration-qemu = components.qemu;
    qemu-vfio-user-migration-spdk = components.spdk;
    qemu-vfio-user-migration = test;
  };
  apps.qemu-vfio-user-migration = {
    type = "app";
    program = "${test.driver}/bin/nixos-test-driver";
    meta.description = "QEMU vfio-user PCI migration with the SPDK NVMe controller";
  };
  checks.qemu-vfio-user-migration = test;
}
