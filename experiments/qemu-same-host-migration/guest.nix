{ pkgs }:
let
  kernel = pkgs.linuxPackages.kernel;
  modules = pkgs.makeModulesClosure {
    kernel = kernel.modules;
    firmware = pkgs.runCommand "integration-empty-firmware" { } ''mkdir -p "$out/lib/firmware"'';
    rootModules = [
      "xhci_pci"
      "usbhid"
      "hid_generic"
      "evdev"
      "usb_storage"
      "uas"
      "sd_mod"
      "ftdi_sio"
      "cdc_ether"
    ];
  };
  # Minimal in-memory guest initialization and USB observations. These are
  # guest boot commands, not a separate experiment runner.
  init = pkgs.writeScript "usb-integration-guest-init" ''
    #!${pkgs.pkgsStatic.busybox}/bin/sh
    export PATH=${pkgs.kmod}/bin:/bin
    mkdir -p /proc /sys /dev /tmp
    mount -t proc proc /proc
    mount -t sysfs sysfs /sys
    mount -t devtmpfs devtmpfs /dev
    mount -t tmpfs tmpfs /tmp
    exec </dev/null >/dev/ttyS0 2>&1

    kind=
    for option in $(cat /proc/cmdline); do
        case "$option" in
            experiment.kind=*) kind=''${option#experiment.kind=} ;;
        esac
    done
    for module in xhci_pci usbhid hid_generic evdev usb_storage uas sd_mod ftdi_sio cdc_ether; do
        modprobe "$module" || { echo "INTEGRATION_MODULE_FAILED $module"; exec sleep infinity; }
    done

    boot=$(cat /proc/sys/kernel/random/boot_id)
    seq=0
    while :; do
        present=0
        for dev in /sys/bus/usb/devices/*; do
            [ -f "$dev/serial" ] || continue
            [ "$(cat "$dev/serial")" = "integration-$kind" ] || continue
            config=$(cat "$dev/bConfigurationValue" 2>/dev/null)
            [ -n "$config" ] && [ "$config" -gt 0 ] || continue
            present=1
            echo "INTEGRATION_USB kind=$kind boot=$boot seq=$seq state=present devnum=$(cat "$dev/devnum") config=$config"
            device_path=$(readlink -f "$dev")
            if [ "$kind" = block ]; then
                for block in /sys/class/block/sd*; do
                    block_path=$(readlink -f "$block")
                    case "$block_path" in
                        "$device_path"/*)
                            hash=$(sha256sum "/dev/''${block##*/}" 2>/dev/null)
                            hash=''${hash%% *}
                            [ -n "$hash" ] && echo "INTEGRATION_STORAGE boot=$boot seq=$seq sha256=$hash"
                            ;;
                    esac
                done
            fi
            case "$kind" in
                hid) nodes=/sys/class/input/event* ;;
                serial) nodes=/sys/class/tty/ttyUSB* ;;
                net) nodes=/sys/class/net/* ;;
                *) nodes= ;;
            esac
            for node in $nodes; do
                node_path=$(readlink -f "$node")
                case "$node_path" in
                    "$device_path"/*)
                        name=''${node##*/}
                        case "$kind" in
                            hid) [ -c "/dev/input/$name" ] || continue ;;
                            serial) [ -c "/dev/$name" ] || continue ;;
                            net)
                                ip addr add 10.0.3.15/24 dev "$name" 2>/dev/null || :
                                ip link set "$name" up || continue
                                ping -I "$name" -c 1 -W 2 10.0.3.2 >/dev/null 2>&1 || continue
                                ;;
                        esac
                        echo "INTEGRATION_FUNCTION kind=$kind boot=$boot seq=$seq status=ready node=$name"
                        ;;
                esac
            done
        done
        if [ "$present" -eq 0 ]; then
            echo "INTEGRATION_USB kind=$kind boot=$boot seq=$seq state=absent"
        fi
        seq=$((seq + 1))
        sleep 1
    done
  '';
  initrd = pkgs.makeInitrd {
    name = "usb-integration-initrd";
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
pkgs.runCommand "usb-integration-guest" { } ''
  mkdir -p "$out"
  ln -s ${kernel}/bzImage "$out/kernel"
  ln -s ${initrd}/initrd "$out/initrd"
  printf 'USB integration test payload\n' > "$out/storage.raw"
  truncate -s 1048576 "$out/storage.raw"
  sha256sum "$out/storage.raw" | cut -d ' ' -f 1 > "$out/storage.sha256"
''
