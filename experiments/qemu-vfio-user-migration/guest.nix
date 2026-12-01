{ pkgs }:
let
  kernel = pkgs.linuxPackages.kernel;
  modules = pkgs.makeModulesClosure {
    kernel = kernel.modules;
    firmware = pkgs.runCommand "vfio-user-empty-firmware" { } ''mkdir -p "$out/lib/firmware"'';
    rootModules = [ "nvme" ];
  };
  init = pkgs.writeScript "vfio-user-nvme-guest-init" ''
    #!${pkgs.pkgsStatic.busybox}/bin/sh
    export PATH=${pkgs.kmod}/bin:/bin
    mkdir -p /proc /sys /dev /tmp
    mount -t proc proc /proc
    mount -t sysfs sysfs /sys
    mount -t devtmpfs devtmpfs /dev
    mount -t tmpfs tmpfs /tmp
    exec </dev/null >/dev/ttyS0 2>&1
    modprobe nvme || { echo VFIO_USER_NVME_MODULE_FAILED; exec sleep infinity; }
    boot=$(cat /proc/sys/kernel/random/boot_id)
    seq=0
    while :; do
      if [ -b /dev/nvme0n1 ]; then
        if dd if=/dev/nvme0n1 of=/tmp/payload bs=4096 count=1 iflag=direct 2>/dev/null; then
          hash=$(sha256sum /tmp/payload)
          hash=''${hash%% *}
          echo "VFIO_USER_NVME boot=$boot seq=$seq state=ready sha256=$hash"
        else
          echo "VFIO_USER_NVME boot=$boot seq=$seq state=io-error"
        fi
      else
        echo "VFIO_USER_NVME boot=$boot seq=$seq state=waiting"
      fi
      seq=$((seq + 1))
      sleep 1
    done
  '';
  initrd = pkgs.makeInitrd {
    name = "vfio-user-nvme-initrd";
    contents = [
      {
        object = init;
        symlink = "/init";
      }
      {
        object = pkgs.pkgsStatic.busybox;
        symlink = "/bin";
        suffix = "/bin";
      }
      {
        object = modules;
        symlink = "/lib";
        suffix = "/lib";
      }
      {
        object = pkgs.kmod;
        symlink = "/tools/kmod";
      }
    ];
  };
in
pkgs.runCommand "vfio-user-nvme-guest" { } ''
  mkdir -p "$out"
  ln -s ${kernel}/bzImage "$out/kernel"
  ln -s ${initrd}/initrd "$out/initrd"
  printf 'SPDK vfio-user migration payload\n' > "$out/payload.raw"
  truncate -s 4096 "$out/payload.raw"
  sha256sum "$out/payload.raw" | cut -d ' ' -f 1 > "$out/payload.sha256"
''
