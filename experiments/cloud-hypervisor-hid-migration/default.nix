{
  pkgs,
  cloudHypervisorSource,
  protocolSource,
  hidSource,
}:
let
  components = import ./packages.nix {
    inherit
      pkgs
      cloudHypervisorSource
      protocolSource
      hidSource
      ;
  };
  test = import ./test.nix { inherit pkgs components; };
in
{
  packages = {
    cloud-hypervisor-hid-migration = test;
    cloud-hypervisor-hid-migration-chv = components.cloudHypervisor;
    cloud-hypervisor-hid-migration-device = components.hid;
    cloud-hypervisor-hid-migration-protocol = components.protocolControl;
  };
  apps.cloud-hypervisor-hid-migration = {
    type = "app";
    program = "${test.driver}/bin/nixos-test-driver";
    meta.description = "Cloud Hypervisor memfds migration with vfio-display-hid and vfio-user PR 156";
  };
  checks.cloud-hypervisor-hid-migration = test;
}
