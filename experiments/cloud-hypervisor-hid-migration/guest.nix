{ pkgs }:
let
  kernel = pkgs.linuxPackages.kernel;
  modules = pkgs.makeModulesClosure {
    kernel = kernel.modules;
    firmware = pkgs.runCommand "chv-hid-empty-firmware" { } ''mkdir -p "$out/lib/firmware"'';
    rootModules = [
      "uhci_hcd"
      "usbhid"
      "hid_generic"
      "evdev"
    ];
  };
  probe = pkgs.writeText "chv-hid-guest-probe" ''
    import ctypes
    import fcntl
    import glob
    import json
    import mmap
    import os
    from pathlib import Path
    import select
    import struct
    import time

    def log(kind, **fields):
        print("CHV_HID_" + kind + " " + json.dumps(fields), flush=True)

    boot = Path("/proc/sys/kernel/random/boot_id").read_text().strip()
    pci = next(p for p in Path("/sys/bus/pci/devices").iterdir()
        if (p / "vendor").read_text().strip() == "0x8086"
        and (p / "device").read_text().strip() == "0x7020")
    # Reserve this RAM range through memmap=1M$0x10000000. Publish the
    # device's existing RAMFB mailbox once, as firmware normally would.
    mem = os.open("/dev/mem", os.O_RDWR | os.O_SYNC)
    fb = mmap.mmap(mem, 16384, offset=0x10000000)
    bar = os.open(pci / "resource0", os.O_RDWR | os.O_SYNC)
    regs = mmap.mmap(bar, 4096)
    for offset, value in [(8, 64), (12, 64), (16, 256), (20, 0x34325258)]:
        ctypes.c_uint32.from_buffer(regs, offset).value = value
    ctypes.c_uint64.from_buffer(regs, 0).value = 0x10000000
    log("FRAMEBUFFER", boot=boot, width=64, height=64, gpa=0x10000000)

    devices = {}
    deadline = time.monotonic() + 40
    while len(devices) != 2:
        for path in glob.glob("/sys/class/input/event*"):
            p = Path(path) / "device"
            if not (p / "id/vendor").exists():
                continue
            vendor = (p / "id/vendor").read_text().strip()
            product = (p / "id/product").read_text().strip()
            role = {"0100": "keyboard", "0102": "tablet"}.get(product)
            if vendor == "1b36" and role and role not in devices:
                node = "/dev/input/" + Path(path).name
                try:
                    fd = os.open(node, os.O_RDONLY | os.O_NONBLOCK)
                except FileNotFoundError:
                    continue  # Initial enumeration may precede devtmpfs node creation.
                devices[role] = dict(fd=fd, node=node, sysfs=path,
                    name=(p / "name").read_text().strip())
                log("DEVICE", boot=boot, role=role, node=node, vendor=vendor,
                    product=product, name=devices[role]["name"])
        if time.monotonic() > deadline:
            raise RuntimeError("Both USB HID evdev devices must enumerate")
        time.sleep(0.1)

    def usb_identity():
        result = {}
        for p in Path("/sys/bus/usb/devices").iterdir():
            if (p / "idVendor").exists() and (p / "idVendor").read_text().strip() == "1b36":
                result[p.name] = {n:(p / n).read_text().strip()
                    for n in ("idProduct", "devnum", "bConfigurationValue")}
        return result

    def irqs():
        lines = Path("/proc/interrupts").read_text().splitlines()
        cpus = len(lines[0].split())
        return sum(int(v) for line in lines[1:] if "uhci" in line.lower()
            for v in line.split()[1:cpus+1])

    def held(fd):
        bits = bytearray(96)
        fcntl.ioctl(fd, 0x80000000 | (len(bits) << 16) | (ord("E") << 8) | 0x18, bits, True)
        return [i for i in range(768) if bits[i // 8] & (1 << (i % 8))]

    event = struct.Struct("llHHi")
    by_fd = {d["fd"]:role for role,d in devices.items()}
    seq, index, next_tick = 0, 0, 0.0
    while True:
        ready, _, _ = select.select(list(by_fd), [], [], 0.1)
        for fd in ready:
            data = os.read(fd, event.size * 64)
            if not data or len(data) % event.size:
                raise RuntimeError("Invalid or closed evdev stream")
            for offset in range(0, len(data), event.size):
                _, _, typ, code, value = event.unpack_from(data, offset)
                log("EVENT", boot=boot, index=index, role=by_fd[fd], type=typ, code=code, value=value)
                index += 1
        if time.monotonic() >= next_tick:
            fb[:] = struct.pack("<I", 0x00550000 | (seq & 0xffff)) * (64 * 64)
            log("READY", boot=boot, seq=seq, irq=irqs(), usb=usb_identity(),
                held={r:held(d["fd"]) for r,d in devices.items()})
            seq += 1
            next_tick = time.monotonic() + 0.5
  '';
  init = pkgs.writeScript "chv-hid-guest-init" ''
    #!${pkgs.pkgsStatic.busybox}/bin/sh
    export PATH=${pkgs.kmod}/bin:/bin
    mkdir -p /proc /sys /dev /tmp
    mount -t proc proc /proc
    mount -t sysfs sysfs /sys
    mount -t devtmpfs devtmpfs /dev
    mount -t tmpfs tmpfs /tmp
    exec </dev/null >/dev/ttyS0 2>&1
    for driver in uhci_hcd usbhid hid_generic evdev; do
      modprobe "$driver" || { echo "CHV_HID_MODULE_FAILED $driver"; exec sleep infinity; }
    done
    ${pkgs.python3}/bin/python3 -u ${probe}
    echo CHV_HID_PROBE_FAILED
    exec sleep infinity
  '';
  initrd = pkgs.makeInitrd {
    name = "chv-hid-initrd";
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
      {
        object = pkgs.python3;
        symlink = "/tools/python";
      }
      {
        object = probe;
        symlink = "/probe";
      }
    ];
  };
in
pkgs.runCommand "chv-hid-guest" { } ''
  mkdir -p "$out"
  ln -s ${kernel}/bzImage "$out/kernel"
  ln -s ${initrd}/initrd "$out/initrd"
''
