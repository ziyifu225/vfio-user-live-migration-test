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
  components = import ../qemu-vfio-user-migration/packages.nix {
    spdkRevision = "b3a035839dec7d9f8d4452cc8d8076d92e3fc8c4";
    spdkVersion = "26.09.0";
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
  patchId = "ef52ff8675a00b9039fc211ba4c67b1d6fd7c4ac";
  qemuPatches = [
    "0001-cpr-transfer-skip-migration-dirty-log.patch"
    "0002-vfio-user-normalize-migration-data-fd.patch"
  ];
  qemu = components.qemu.overrideAttrs (old: {
    pname = "qemu-cpr-transfer";
    patches = old.patches ++ map (name: ./patches + "/${name}") qemuPatches;
    postInstall = old.postInstall + ''
      chmod u+w "$out/share/qemu/experiment-patches"
      printf '%s\n' ${pkgs.lib.escapeShellArgs qemuPatches} >> "$out/share/qemu/experiment-patches"
    '';
  });
  spdk = components.spdk.overrideAttrs (_: {
    patches = [ "${spdkSource}/patches/${patchId}.patch" ];
    postInstall = ''
      printf '%s\n' '${patchId}' > "$out/share/spdk/experiment-patches"
    '';
  });
  test = import ./test.nix {
    inherit
      pkgs
      testutils
      spdk
      qemu
      ;
  };
in
{
  packages = {
    qemu-cpr-transfer = test;
    qemu-cpr-transfer-qemu = qemu;
    qemu-cpr-transfer-spdk = spdk;
  };
  apps.qemu-cpr-transfer = {
    type = "app";
    program = "${test.driver}/bin/nixos-test-driver";
    meta.description = "Same-host CPR transfer with SPDK NVMe and file descriptor observations";
  };
  checks.qemu-cpr-transfer = test;
}
