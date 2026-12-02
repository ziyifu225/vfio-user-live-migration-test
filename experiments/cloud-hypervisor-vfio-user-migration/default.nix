{
  pkgs,
  cloudHypervisorSource,
  spdk,
}:
let
  cloudHypervisor = import ./packages.nix { inherit pkgs cloudHypervisorSource; };
  test = import ./test.nix { inherit pkgs cloudHypervisor spdk; };
in
{
  packages = {
    cloud-hypervisor-vfio-user-migration = test;
    cloud-hypervisor-vfio-user-migration-chv = cloudHypervisor;
    cloud-hypervisor-vfio-user-migration-spdk = spdk;
  };
  apps.cloud-hypervisor-vfio-user-migration = {
    type = "app";
    program = "${test.driver}/bin/nixos-test-driver";
    meta.description = "Same-host Cloud Hypervisor memfds migration with SPDK NVMe";
  };
  checks.cloud-hypervisor-vfio-user-migration = test;
}
