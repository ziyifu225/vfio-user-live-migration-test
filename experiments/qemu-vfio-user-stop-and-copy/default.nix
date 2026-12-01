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
    inherit namespaceMigrationPatch;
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
  localPatches = [
    ./patches/0001-paused-full-ram-skip-dirty-log.patch
    ../qemu-cpr-transfer/patches/0002-vfio-user-normalize-migration-data-fd.patch
  ];
  qemu = components.qemu.overrideAttrs (old: {
    pname = "qemu-vfio-user-stop-and-copy";
    patches = old.patches ++ localPatches;
    postInstall = old.postInstall + ''
      chmod u+w "$out/share/qemu/experiment-patches"
      printf '%s\n' ${pkgs.lib.escapeShellArgs (map builtins.baseNameOf localPatches)} >> "$out/share/qemu/experiment-patches"
    '';
  });
  spdkPatchId = "ef52ff8675a00b9039fc211ba4c67b1d6fd7c4ac";
  namespaceMigrationPatch = ../qemu-vfio-user-migration/patches/0001-spdk-vfio-user-full-namespace.patch;
  spdk = components.spdk.overrideAttrs (_: {
    patches = [
      "${spdkSource}/patches/${spdkPatchId}.patch"
      namespaceMigrationPatch
    ];
    postInstall = ''
      printf '%s\n' '${spdkPatchId}' '${builtins.baseNameOf namespaceMigrationPatch}' > "$out/share/spdk/experiment-patches"
    '';
  });
  test = import ./test.nix {
    inherit
      pkgs
      testutils
      qemu
      spdk
      ;
  };
in
{
  packages = {
    qemu-vfio-user-stop-and-copy = test;
    qemu-vfio-user-stop-and-copy-qemu = qemu;
    qemu-vfio-user-stop-and-copy-spdk = spdk;
  };
  apps.qemu-vfio-user-stop-and-copy = {
    type = "app";
    program = "${test.driver}/bin/nixos-test-driver";
    meta.description = "Normal-mode stopped-source vfio-user migration without dirty logging";
  };
  checks.qemu-vfio-user-stop-and-copy = test;
}
