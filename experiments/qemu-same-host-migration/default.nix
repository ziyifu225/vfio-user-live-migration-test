{
  pkgs,
  testutils,
  qemu,
}:
let
  guest = import ./guest.nix { inherit pkgs; };
  test = import ./test.nix {
    inherit
      pkgs
      testutils
      qemu
      guest
      ;
  };
in
{
  packages.qemu-same-host-migration = test;
  apps.qemu-same-host-migration = {
    type = "app";
    program = "${test.driver}/bin/nixos-test-driver";
    meta.description = "Same-host QEMU migration, sequentially testing USB storage, HID, serial and network devices";
  };
  checks.qemu-same-host-migration = test;
}
