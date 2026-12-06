{
  description = "Pinned, command-line migration experiments on NixOS";

  inputs = {
    rust-vmm-vfio-hid = {
      url = "github:ziyifu225/vfio/9bbfb58eda399c2eb58a794ba1e97d862cdf2ace";
      flake = false;
    };
    vfio-display-hid = {
      url = "git+ssh://git@gitlab.cyberus-technology.de/gonzo/vfio-display-hid.git?ref=main&rev=4ee643fc020b23a2287c893406c4acbbdabf41ad";
      flake = false;
    };
    cloud-hypervisor-v55 = {
      url = "github:ziyifu225/cloud-hypervisor/96bd3afd6d618102dcd4ca4782276468bb62f3ab";
      flake = false;
    };
    nixpkgs.url = "github:NixOS/nixpkgs/da6dc0e7b26060f2f71ce3ef7088fb56ee44fa36";
    qemu-usb-11-1-3 = {
      url = "github:ziyifu225/qemu/005c61c0ef6f6ae615283440b4bb7be51b2c6ddd";
      flake = false;
    };
    qemu-vfio-user = {
      url = "github:ziyifu225/qemu/bfc357efe8cbe80947f1a2ef850db95dde325493";
      flake = false;
    };
    spdk-vfio-user = {
      url = "github:ziyifu225/spdk/de53b8890817ffd46abfa9babfc8f882b7b4ccd5";
      flake = false;
    };
    spdk-vfio-user-v26-09 = {
      url = "github:ziyifu225/spdk/b3a035839dec7d9f8d4452cc8d8076d92e3fc8c4";
      flake = false;
    };
    spdk-libvfio-user = {
      url = "github:nutanix/libvfio-user/37491ed9af828fc161238dacd82e83ea35a09f87";
      flake = false;
    };
    spdk-ipsec-mb = {
      url = "github:intel/intel-ipsec-mb/1ef14617d9415ac79d261c06b7ec98143e43ad42";
      flake = false;
    };
    spdk-libvfio-user-v26-09 = {
      url = "github:nutanix/libvfio-user/f922ada35b3ef47407687d19c63db1ea19c96550";
      flake = false;
    };
    spdk-ipsec-mb-v26-09 = {
      url = "github:intel/intel-ipsec-mb/935a3802883249ba3b12e566833994af7991e808";
      flake = false;
    };
    spdk-isal-v26-09 = {
      url = "github:intel/isa-l/7c3479e0a9dac17f448603ec1ad64c7c625f530c";
      flake = false;
    };
    qemu-keycodemapdb = {
      url = "github:qemu/keycodemapdb/f5772a62ec52591ff6870b7e8ef32482371f22c6";
      flake = false;
    };
    qemu-softfloat = {
      url = "github:qemu/berkeley-softfloat-3/b64af41c3276f97f0e181920400ee056b9c88037";
      flake = false;
    };
    qemu-testfloat = {
      url = "github:qemu/berkeley-testfloat-3/e7af9751d9f9fd3b47911f51a5cfd08af256a9ab";
      flake = false;
    };
  };

  outputs =
    {
      self,
      cloud-hypervisor-v55,
      rust-vmm-vfio-hid,
      vfio-display-hid,
      nixpkgs,
      qemu-usb-11-1-3,
      qemu-vfio-user,
      spdk-vfio-user,
      spdk-vfio-user-v26-09,
      spdk-libvfio-user,
      spdk-ipsec-mb,
      spdk-libvfio-user-v26-09,
      spdk-ipsec-mb-v26-09,
      spdk-isal-v26-09,
      qemu-keycodemapdb,
      qemu-softfloat,
      qemu-testfloat,
    }:
    let
      system = "x86_64-linux";
      pkgs = import nixpkgs { inherit system; };
      experiment = pkgs.callPackage ./experiments/qemu-physical-device/default.nix {
        qemuSource = qemu-usb-11-1-3;
        keycodemapdbSource = qemu-keycodemapdb;
        softfloatSource = qemu-softfloat;
        testfloatSource = qemu-testfloat;
      };
      testutils = import ./nix/testutils.nix { inherit pkgs; };
      sameHostMigration = import ./experiments/qemu-same-host-migration {
        inherit pkgs testutils;
        qemu = experiment.qemu;
      };
      vfioUserMigration = import ./experiments/qemu-vfio-user-migration {
        inherit pkgs testutils;
        qemuBase = experiment.qemu;
        qemuSource = qemu-vfio-user;
        spdkSource = spdk-vfio-user-v26-09;
        libvfioUserSource = spdk-libvfio-user-v26-09;
        ipsecSource = spdk-ipsec-mb-v26-09;
        isalSource = spdk-isal-v26-09;
      };
      stopAndCopyMigration = import ./experiments/qemu-vfio-user-stop-and-copy {
        inherit pkgs testutils;
        qemuBase = experiment.qemu;
        qemuSource = qemu-vfio-user;
        spdkSource = spdk-vfio-user-v26-09;
        libvfioUserSource = spdk-libvfio-user-v26-09;
        ipsecSource = spdk-ipsec-mb-v26-09;
        isalSource = spdk-isal-v26-09;
      };
      cprTransfer = import ./experiments/qemu-cpr-transfer {
        inherit pkgs testutils;
        qemuBase = experiment.qemu;
        qemuSource = qemu-vfio-user;
        spdkSource = spdk-vfio-user-v26-09;
        libvfioUserSource = spdk-libvfio-user-v26-09;
        ipsecSource = spdk-ipsec-mb-v26-09;
        isalSource = spdk-isal-v26-09;
      };
      cloudHypervisorMigration = import ./experiments/cloud-hypervisor-vfio-user-migration {
        inherit pkgs;
        cloudHypervisorSource = cloud-hypervisor-v55;
        spdk = cprTransfer.packages.qemu-cpr-transfer-spdk;
      };
      cloudHypervisorHidMigration = import ./experiments/cloud-hypervisor-hid-migration {
        inherit pkgs;
        cloudHypervisorSource = cloud-hypervisor-v55;
        protocolSource = rust-vmm-vfio-hid;
        hidSource = vfio-display-hid;
      };
    in
    {
      packages.${system} =
        sameHostMigration.packages
        // vfioUserMigration.packages
        // stopAndCopyMigration.packages
        // cprTransfer.packages
        // cloudHypervisorMigration.packages
        // cloudHypervisorHidMigration.packages
        // {
          qemu-physical-device = experiment.runner;
          qemu-physical-device-qemu = experiment.qemu;
          qemu-physical-device-guest = experiment.guest;
          qemu-physical-device-test = experiment.hardwareTest;
          default = experiment.hardwareTest;
        };
      apps.${system} =
        sameHostMigration.apps
        // vfioUserMigration.apps
        // stopAndCopyMigration.apps
        // cprTransfer.apps
        // cloudHypervisorMigration.apps
        // cloudHypervisorHidMigration.apps
        // {
          qemu-physical-device = {
            type = "app";
            program = "${experiment.runner}/bin/qemu-physical-device";
            meta.description = "Same-host physical USB migration with pinned QEMU";
          };
          qemu-physical-device-test = {
            type = "app";
            program = "${experiment.hardwareTest}/bin/qemu-physical-device-test";
            meta.description = "Run the same-host integration test with a required real USB device";
          };
          default = self.apps.${system}.qemu-physical-device-test;
        };
      checks.${system} =
        sameHostMigration.checks
        // vfioUserMigration.checks
        // stopAndCopyMigration.checks
        // cprTransfer.checks
        // cloudHypervisorMigration.checks
        // cloudHypervisorHidMigration.checks
        // {
          runner =
            pkgs.runCommand "migration-runner-tests"
              {
                nativeBuildInputs = [ (pkgs.python3.withPackages (ps: [ ps.pytest ])) ];
              }
              ''
                cp -r ${./experiments/qemu-physical-device} ./experiment
                chmod -R u+w ./experiment
                cd experiment
                python -m unittest discover -s tests -v
                touch "$out"
              '';
        };
      devShells.${system}.default = pkgs.mkShell {
        packages = [
          (pkgs.python3.withPackages (ps: [ ps.pytest ]))
          experiment.runner
          pkgs.git
          pkgs.usbutils
          pkgs.nixfmt
        ];
      };
      formatter.${system} = pkgs.nixfmt;
    };
}
