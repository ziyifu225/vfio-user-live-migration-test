{ pkgs, components }:
let
  inherit (pkgs) lib;
  inherit (components) cloudHypervisor hid protocolControl;
  guest = import ./guest.nix { inherit pkgs; };
  runtime = "/var/lib/chv-hid-migration";
  mkDevice = role: port: {
    serviceConfig = {
      ExecStart = "${hid}/bin/vfio-display-hid --socket ${runtime}/${role}/endpoint/device.sock --vnc tcp:${toString port}";
      Environment = [
        "RUST_LOG=info,vfio_user=debug"
        "RUST_BACKTRACE=1"
      ];
      StandardOutput = "file:${runtime}/${role}/device-stdout.log";
      StandardError = "file:${runtime}/${role}/device.log";
      LimitNOFILE = 65536;
      TimeoutStopSec = 10;
    };
  };
  mkVmm = role: backend: boot: {
    serviceConfig = {
      BindPaths = [ "${runtime}/${backend}/endpoint:${runtime}/device" ];
      Environment = "RUST_BACKTRACE=1";
      LimitMEMLOCK = "infinity";
      LimitNOFILE = 65536;
      ExecStart = lib.escapeShellArgs (
        [
          "${cloudHypervisor}/bin/cloud-hypervisor"
          "--api-socket"
          "${runtime}/${role}/api.sock"
          "--event-monitor"
          "path=${runtime}/${role}/events.json"
          "--guest-reset-action"
          "exit-vmm"
          "--log-file"
          "${runtime}/${role}/chv.log"
          "-vv"
        ]
        ++ lib.optionals boot [
          "--cpus"
          "boot=1"
          "--memory"
          "size=1G,shared=on"
          "--kernel"
          "${guest}/kernel"
          "--initramfs"
          "${guest}/initrd"
          "--cmdline"
          "console=ttyS0,115200 earlyprintk=serial,ttyS0,115200 panic=0 rdinit=/init nokaslr memmap=1M$0x10000000"
          "--serial"
          "file=${runtime}/${role}/guest.log"
          "--console"
          "off"
          "--user-device"
          "socket=${runtime}/device/device.sock,id=hid"
        ]
      );
      StandardOutput = "null";
      StandardError = "file:${runtime}/${role}/stderr.log";
      TimeoutStopSec = 10;
    };
  };
in
pkgs.testers.runNixOSTest {
  name = "cloud-hypervisor-hid-migration";
  globalTimeout = 900;
  nodes.host = {
    virtualisation = {
      memorySize = 4096;
      cores = 4;
      qemu.options = [ "-cpu host" ];
    };
    networking.firewall.allowedTCPPorts = [
      5901
      5902
    ];
    environment.systemPackages = [
      cloudHypervisor
      hid
      pkgs.python3
    ];
    systemd.services = {
      hid-device-source = mkDevice "source" 5901;
      hid-device-destination = mkDevice "destination" 5902;
      hid-source = mkVmm "source" "source" true;
      hid-destination = mkVmm "destination" "destination" false;
      hid-preflight = mkVmm "preflight" "destination" true;
      hid-receive.serviceConfig = {
        ExecStart = lib.escapeShellArgs [
          "${cloudHypervisor}/bin/ch-remote"
          "--api-socket"
          "${runtime}/destination/api.sock"
          "receive-migration"
          "receiver_url=unix:${runtime}/migration.sock,serial_file=${runtime}/destination/guest.log"
        ];
        StandardOutput = "file:${runtime}/destination/receive-api.log";
        StandardError = "append:${runtime}/destination/receive-api.log";
        TimeoutStopSec = 10;
      };
    };
    system.stateVersion = "26.05";
  };
  testScript = ''
    import datetime as dt
    import json
    import re
    import shlex
    import socket
    import struct
    import tempfile
    import textwrap
    import time
    from pathlib import Path
    from typing import Any
    from test_driver.driver import in_nix_sandbox

    runtime = "${runtime}"
    if in_nix_sandbox() or host.out_dir != Path.cwd():
        result_directory = host.out_dir
    else:
        repository = next(p for p in (Path.cwd(), *Path.cwd().parents)
            if (p / "experiments/cloud-hypervisor-hid-migration/test.nix").is_file())
        results = repository / "experiments/cloud-hypervisor-hid-migration/results"
        results.mkdir(parents=True, exist_ok=True)
        result_directory = Path(tempfile.mkdtemp(prefix=dt.datetime.now().strftime("%Y%m%d-%H%M%S-"), dir=results))
    result_directory.mkdir(parents=True, exist_ok=True)
    for filename in ("fd.log", "input.log", "dependencies.log", "protocol.log"):
        (result_directory / filename).touch()
    print(f"Integration logs: {result_directory}", flush=True)
    preparation: dict[str, bool | None] = dict(wiring=None, protocol=None, source=None, destination=None)
    checks: dict[str, bool | None] = dict(migration=None, running=None, ram=None, continuity=None, framebuffer=None, held=None,
        keyboard=None, tablet=None, binding=None, delivery=None, health=None)
    passed, failure, stage = False, "", "component dependencies"
    records, clients, seen_events = [], [], set()
    source_ram = set()
    health_offset = 0


    def record(role, **fields):
        item = dict(index=len(records)+1, role=role, **fields)
        records.append(item)
        with (result_directory / "migration.log").open("a") as output:
            output.write(json.dumps(item) + "\n")

    def raw(role, name):
        path = shlex.quote(f"{runtime}/{role}/{name}")
        return host.succeed(f'test ! -f {path} || head -c "$(stat -c %s {path})" -- {path}')

    def wait_for(description, predicate, timeout=60):
        found: Any = None
        def ready(_last_try):
            nonlocal found
            found = predicate()
            return bool(found)
        with host.nested(description):
            retry(ready, timeout)
        record("controller", phase=description)
        return found

    def active(unit):
        return host.execute(f"systemctl is-active --quiet {unit}.service")[0] == 0

    def guest_entries(role, kind):
        text = raw(role, "guest.log")
        boot_faults = [line for line in text.splitlines() if "Kernel panic" in line or "Initramfs unpacking failed" in line]
        assert not boot_faults, f"{role}: {boot_faults[0]}"
        assert "CHV_HID_PROBE_FAILED" not in text and "Traceback (most recent call last)" not in text, f"{role}: guest probe failed"
        result = []
        for line in text.splitlines():
            if line.startswith(f"CHV_HID_{kind} "):
                try:
                    result.append(json.JSONDecoder().raw_decode(line.partition(" ")[2])[0])
                except json.JSONDecodeError:
                    if text.endswith("\n"):
                        raise
        return result

    def guest_ready(role):
        assert active(f"hid-{role}"), f"{role}: CHV exited; see peer diagnostics"
        return guest_entries(role, "READY")

    def remote(role, command, argument=None):
        argv = ["${cloudHypervisor}/bin/ch-remote", "--api-socket", f"{runtime}/{role}/api.sock", command]
        if argument is not None:
            argv.append(argument)
        code, output = host.execute(shlex.join(argv), timeout=15)
        record(role, command=command, argument=argument, exit_code=code, response=output)
        assert code == 0, f"{role} {command}: {output.strip()}"
        return output

    def launch(role):
        host.succeed(f"systemctl start hid-{role}.service")
        host.wait_until_succeeds(f"test -S {runtime}/{role}/api.sock", timeout=30)
        record(role, phase="VMM started", command=host.succeed(f"systemctl show -p ExecStart --value hid-{role}.service"))

    def events(role):
        text = raw(role, "events.json").lstrip()
        result = set()
        index = 0
        while text:
            try:
                item, end = json.JSONDecoder().raw_decode(text)
            except json.JSONDecodeError:
                break
            result.add(f"{item['source']}.{item['event']}")
            if (role,index) not in seen_events:
                record(role, native_event=item)
                seen_events.add((role,index))
            index += 1
            text = text[end:].lstrip()
        return result

    fd_reader = textwrap.dedent("""
        import json, os, pathlib, sys
        pid = int(sys.argv[1])
        entries = []
        for fd in pathlib.Path(f"/proc/{pid}/fd").iterdir():
            try:
                target, stat = os.readlink(fd), fd.stat()
                info = {}
                for line in pathlib.Path(f"/proc/{pid}/fdinfo/{fd.name}").read_text().splitlines():
                    key, _, value = line.partition(":")
                    if key == "eventfd-id": info[key] = value.strip()
                entries.append(dict(fd=int(fd.name), target=target, device=stat.st_dev,
                    inode=stat.st_ino, size=stat.st_size, info=info))
            except FileNotFoundError:
                pass
        print(json.dumps(dict(pid=pid, fds=entries)))
    """)

    def fd_record(**fields):
        with (result_directory / "fd.log").open("a") as output:
            output.write(json.dumps(fields) + "\n")

    def snapshot(role, phase, backend=False):
        unit = f"hid-device-{role}" if backend else f"hid-{role}"
        pid = int(host.succeed(f"systemctl show -p MainPID --value {unit}.service").strip())
        if not pid:
            fd_record(role=role, phase=phase, kind="device" if backend else "CHV", running=False)
            return None
        data = json.loads(host.succeed(f"${pkgs.python3}/bin/python3 -c {shlex.quote(fd_reader)} {pid}"))
        fd_record(role=role, phase=phase, kind="device" if backend else "CHV", **data)
        return data

    def ram_objects(data):
        return {(e["device"],e["inode"]) for e in data["fds"]
            if "memfd:ch_ram" in e["target"] and e["size"] > 0} if data else set()

    def irq_binding(backend, vmm, phase):
        device, monitor = snapshot(backend, phase, True), snapshot(vmm, phase)
        def ids(data):
            return {e["info"]["eventfd-id"] for e in data["fds"] if "eventfd-id" in e["info"]} if data else set()
        matched = ids(device) & ids(monitor)
        fd_record(role=vmm, phase=phase, backend=backend, shared_eventfd_ids=sorted(matched))
        assert len(matched) == 1, f"{vmm}: cannot identify a live shared INTx eventfd: {matched}"
        return True

    def input_record(**fields):
        with (result_directory / "input.log").open("a") as output:
            output.write(json.dumps(fields) + "\n")

    class Vnc:
        def __init__(self, role):
            self.role = role
            guest_port = 5901 if role == "source" else 5902
            with socket.socket() as reservation:
                reservation.bind(("127.0.0.1", 0))
                port = reservation.getsockname()[1]
            assert host.qmp_client is not None
            response = host.qmp_client.send("human-monitor-command", {
                "command-line": f"hostfwd_add tcp:127.0.0.1:{port}-:{guest_port}"})
            assert response["return"] == "", response
            self.sock = socket.create_connection(("127.0.0.1",port), timeout=3)
            clients.append(self)
            assert self.read(12) == b"RFB 003.008\n", "VNC RFB version mismatch"
            self.sock.sendall(b"RFB 003.008\n")
            security = self.read(self.read(1)[0])
            assert 1 in security, security
            self.sock.sendall(b"\x01")
            assert self.read(4) == bytes(4), "VNC security negotiation failed"
            self.sock.sendall(b"\x01")
            init = self.read(24)
            self.width, self.height = struct.unpack_from(">HH", init)
            assert (self.width,self.height) == (64,64), "RAMFB geometry was not restored"
            assert init[4:8] == bytes([32,24,0,1]), "Unexpected VNC pixel format"
            self.read(struct.unpack_from(">I",init,20)[0])
            self.sock.sendall(struct.pack(">BBHi",2,0,1,0))  # raw encoding
            input_record(role=role, action="RFB connected", width=self.width, height=self.height)

        def read(self, size):
            data = bytearray()
            while len(data) < size:
                part = self.sock.recv(size-len(data))
                if not part:
                    raise EOFError(f"{self.role}: VNC connection closed")
                data.extend(part)
            return bytes(data)

        def key(self, key, down):
            self.sock.sendall(struct.pack(">BBHI",4,int(down),0,key))
            input_record(role=self.role, action="key", keysym=key, down=down)
            time.sleep(0.12)

        def pointer(self, x, y, buttons):
            self.sock.sendall(struct.pack(">BBHH",5,buttons,x,y))
            input_record(role=self.role, action="pointer", x=x,y=y,buttons=buttons)
            time.sleep(0.12)

        def frame(self):
            self.sock.sendall(struct.pack(">BBHHHH",3,0,0,0,64,64))
            head = self.read(4)
            assert head[0] == 0 and struct.unpack_from(">H",head,2)[0] == 1, head
            rectangle = struct.unpack(">HHHHi",self.read(12))
            assert rectangle == (0,0,64,64,0), rectangle
            values = set(struct.unpack("<4096I",self.read(64*64*4)))
            if len(values) != 1:
                return None  # The guest may be filling the next frame.
            value = values.pop()
            assert value >> 16 == 0x55, f"Corrupt RAMFB pixels: {value:x}"
            seq = value & 0xffff
            input_record(role=self.role, action="frame", guest_sequence=seq)
            return seq + 1  # sequence zero must still be a successful sample

    def event_sequence(entries, role, expected):
        pending = iter(expected)
        current = next(pending, None)
        for entry in entries:
            if entry["role"] == role and (entry["type"],entry["code"],entry["value"]) == current:
                current = next(pending,None)
        return current is None

    def challenge(vmm, client, key, code):
        before = guest_ready(vmm)[-1]
        start = len(guest_entries(vmm,"EVENT"))
        client.key(ord(key),True)
        client.key(ord(key),False)
        client.pointer(17,29,0)
        client.pointer(17,29,1)
        client.pointer(17,29,0)
        client.pointer(45,11,0)
        client.pointer(45,11,8)
        client.pointer(45,11,0)
        keyboard = [(1,code,1),(1,code,0)]
        tablet = [(3,0,17*32767//63),(3,1,29*32767//63),(1,272,1),(1,272,0),
            (3,0,45*32767//63),(3,1,11*32767//63),(2,8,1)]
        def received():
            entries = guest_entries(vmm,"EVENT")[start:]
            key_ok = event_sequence(entries,"keyboard",keyboard)
            tablet_ok = event_sequence(entries,"tablet",tablet)
            if vmm == "destination":
                checks["keyboard"], checks["tablet"] = key_ok, tablet_ok
            return key_ok and tablet_ok
        wait_for(f"{vmm} fresh keyboard/tablet events", received, 15)
        after = wait_for(f"{vmm} HID interrupt delivery",
            lambda: next((s for s in reversed(guest_ready(vmm)) if s["irq"] > before["irq"]), None), 10)
        assert after["boot"] == before["boot"] and after["usb"] == before["usb"], "HID devices re-enumerated during input checks"
        record(vmm, phase="keyboard/tablet challenge passed", key=key, irq_before=before["irq"], irq_after=after["irq"])

    def baseline(vmm, backend, key, code):
        client = None
        try:
            sample = wait_for(f"{vmm} USB keyboard/tablet enumeration", lambda: guest_ready(vmm))[-1]
            devices = guest_entries(vmm,"DEVICE")
            assert {d["role"] for d in devices} == {"keyboard","tablet"}, devices
            client = Vnc(backend)
            wait_for(f"{vmm} RAMFB pixels", client.frame, 10)
            irq_binding(backend,vmm,"independent HID baseline")
            challenge(vmm,client,key,code)
            preparation[backend] = True
            record(vmm,phase="pre-migration device check", result="PASS", backend=backend, guest=sample)
        except Exception as error:
            preparation[backend] = False
            record(vmm,phase="pre-migration device check", result="FAIL", backend=backend,
                reason=str(error) or type(error).__name__)
        return client

    def health():
        text = raw("destination","guest.log")[health_offset:]
        pattern = r"USB disconnect|reset (?:low|full|high)-speed USB device|host controller.*(?:halt|dead)|uhci_hcd.*(?:error|failed|timeout)|CHV_HID_PROBE_FAILED|Traceback"
        faults = [line for line in text.splitlines() if re.search(pattern,line,re.I)]
        if faults:
            checks["health"] = False
        return faults

    try:
        proofs = []
        for role,component in (("CHV",Path("${cloudHypervisor}")),("HID",Path("${hid}"))):
            proof = json.loads((component / "share/experiment/protocol-dependency.json").read_text())
            assert proof["draft_pr"] == 156 and proof["version"] == "0.1.8" and proof["source"] is None
            proofs.append(proof)
            with (result_directory / "dependencies.log").open("a") as output:
                output.write(json.dumps(dict(consumer=role,revision=(component / "share/experiment/source-revision").read_text().strip(),**proof)) + "\n")
                output.write((component / "share/experiment/protocol-dependency-tree.txt").read_text())
        assert proofs[0] == proofs[1], "CHV and HID must use the identical patched protocol source"
        preparation["wiring"] = True
        stage = "protocol preparation"
        protocol_log = Path("${protocolControl}/share/experiment/protocol-test.log").read_text()
        (result_directory / "protocol.log").write_text(protocol_log)
        assert "1 passed; 0 failed" in protocol_log, "PR 156 migration roundtrip control failed"
        preparation["protocol"] = True
        record("controller", phase="same PR 156 library and protocol roundtrip verified", dependencies=proofs[0])
        stage = "test host and independent devices"
        host.start()
        host.wait_for_unit("multi-user.target")
        host.succeed("modprobe kvm_intel || modprobe kvm_amd", "test -c /dev/kvm")
        host.wait_until_succeeds("ip -4 addr show dev eth0 | grep -q 'inet '",timeout=30)
        host.succeed(f"mkdir -p {runtime}/source/endpoint {runtime}/destination/endpoint {runtime}/preflight {runtime}/device")
        for role in ("source","destination"):
            host.succeed(f"systemctl start hid-device-{role}.service")
            host.wait_until_succeeds(f"test -S {runtime}/{role}/endpoint/device.sock",timeout=30)
        stage = "destination independent HID baseline"
        launch("preflight")
        baseline("preflight","destination","p",25)
        for client in clients:
            if client.role == "destination":
                client.sock.close()
        if active("hid-preflight"):
            try:
                remote("preflight","shutdown-vmm")
            except Exception as error:
                record("preflight",phase="preparation cleanup diagnostic",reason=str(error))
        host.succeed("systemctl stop hid-preflight.service")
        host.wait_until_succeeds("! systemctl is-active --quiet hid-preflight.service",timeout=20)
        stage = "source independent HID baseline"
        launch("source")
        source_client = baseline("source","source","a",30)
        stage = "held input preparation"
        if source_client is None:
            for client in clients:
                if client.role == "source":
                    client.sock.close()
            source_client = Vnc("source")
        before = wait_for("source ready to prepare held inputs",lambda: guest_ready("source"))[-1]
        source_client.key(0xffe1,True)
        source_client.pointer(48,16,1)
        wait_for("source holds Shift and left button", lambda: any(42 in s["held"]["keyboard"]
            and 272 in s["held"]["tablet"] for s in guest_ready("source") if s["seq"] > before["seq"]),10)
        source_ram = ram_objects(snapshot("source","before migration"))
        assert source_ram, "Source guest RAM is not memfd-backed"
        stage = "native memfds migration"
        launch("destination")
        health_offset = len(raw("destination","guest.log"))
        host.succeed("systemctl start hid-receive.service")
        wait_for("destination migration listener ready",lambda: "vm.migration-receive-ready" in events("destination"),30)
        remote("source","send-migration",f"destination_url=unix:{runtime}/migration.sock,memory_mode=memfds,timeout_s=90")
        def migrated():
            outgoing, incoming = events("source"),events("destination")
            for role,seen in (("source",outgoing),("destination",incoming)):
                faults = seen & {"vm.migration-failed","vm.migration-cancelled","vm.migration-receive-failed"}
                if faults:
                    checks["migration"] = False
                    raise RuntimeError(f"{role}: {sorted(faults)}")
            return "vm.migration-finished" in outgoing and "vm.migration-receive-finished" in incoming
        wait_for("both native migration completion events",migrated,180)
        checks["migration"] = True
        stage = "destination VM and shared RAM"
        info = json.loads(remote("destination","info"))
        checks["running"] = info["state"] == "Running"
        assert checks["running"], info
        imported = ram_objects(snapshot("destination","after migration"))
        checks["ram"] = bool(source_ram and source_ram <= imported)
        fd_record(phase="RAM handoff", shared_ram_objects=sorted(source_ram & imported))
        assert checks["ram"], "Destination did not inherit the original guest RAM objects"
        checks["binding"] = irq_binding("destination","destination","after migration")
        frozen = guest_entries("source","READY")[-1]
        stage = "guest and held input continuity"
        def resumed_guest():
            faults = health()
            if faults:
                checks["continuity"] = False
                raise RuntimeError(f"Destination USB/controller state lost: {faults[0]}")
            return next((s for s in guest_ready("destination")
                if s["boot"] == before["boot"] and s["seq"] >= frozen["seq"] + 2),None)
        resumed = wait_for("fresh destination guest heartbeat",resumed_guest,20)
        checks["continuity"] = resumed["usb"] == before["usb"]
        assert checks["continuity"], "USB devices re-enumerated across migration"
        assert not health(), "Guest USB/controller error after migration"
        stage = "destination RAMFB and VNC restoration"
        try:
            destination_client = Vnc("destination")
            wait_for("fresh destination RAMFB frame",lambda: (value if (value := destination_client.frame())
                and value-1 >= frozen["seq"] + 2 else None),15)
            checks["framebuffer"] = True
        except Exception:
            checks["framebuffer"] = False
            raise
        stage = "destination held input and fresh HID delivery"
        held_before = guest_ready("destination")[-1]
        checks["held"] = 42 in held_before["held"]["keyboard"] and 272 in held_before["held"]["tablet"]
        assert checks["held"], "Held input state was lost"
        event_start = len(guest_entries("destination","EVENT"))
        destination_client.key(0xffe1,False)
        destination_client.pointer(48,16,0)
        def released():
            entries = guest_entries("destination","EVENT")[event_start:]
            return event_sequence(entries,"keyboard",[(1,42,0)]) and event_sequence(entries,"tablet",[(1,272,0)])
        checks["held"] = False
        wait_for("destination releases source-held Shift and button",released,15)
        checks["held"] = True
        challenge("destination",destination_client,"z",44)
        checks["keyboard"],checks["tablet"],checks["delivery"] = True,True,True
        checks["binding"] = irq_binding("destination","destination","after fresh input")
        assert not health(), "Guest USB/controller error after input checks"
        checks["health"] = True
        assert all(value is True for value in checks.values()), checks
        passed = True
    except Exception as error:
        failure = str(error) or type(error).__name__
        if stage == "component dependencies":
            preparation["wiring"] = False
        elif stage == "protocol preparation":
            preparation["protocol"] = False
        elif stage in ("source independent HID baseline", "destination independent HID baseline"):
            backend = "source" if stage.startswith("source") else "destination"
            if preparation[backend] is None:
                preparation[backend] = False
                record("source" if backend == "source" else "preflight",phase="pre-migration device check",
                    result="FAIL",backend=backend,reason=failure)
        record("controller",phase="failure",stage=stage,reason=failure)
    finally:
        try:
            for role in ("source","destination"):
                events(role)
            faults = health()
            if faults:
                record("destination",phase="guest USB/controller faults",evidence=faults[:5])
            for role in ("source","destination"):
                snapshot(role,"final observation")
                snapshot(role,"final observation",True)
        except Exception as error:
            record("controller",phase="observation unavailable",reason=str(error))
        for client in clients:
            client.sock.close()
        for unit in ("hid-receive","hid-destination","hid-source","hid-preflight","hid-device-destination","hid-device-source"):
            try:
                host.execute(f"systemctl stop {unit}.service",timeout=20)
            except Exception as error:
                record("controller",phase="cleanup diagnostic",unit=unit,reason=str(error))
        for role in ("source","destination"):
            preparation_roles = (role,"preflight") if role == "destination" else (role,)
            parts = ["=== Preparation checks ===\n" + "".join(json.dumps(item) + "\n" for item in records
                if item["role"] in preparation_roles and item.get("phase") == "pre-migration device check")]
            for title,name in (("CHV diagnostics","chv.log"),("CHV stderr","stderr.log"),
                ("Native events","events.json"),("Guest HID","guest.log")):
                parts.append(f"=== {title} ===\n" + raw(role,name))
            if role == "destination":
                parts.append("=== Receive API ===\n" + raw(role,"receive-api.log"))
                for name in ("chv.log","stderr.log","guest.log"):
                    parts.append(f"=== Independent destination preflight: {name} ===\n" + raw("preflight",name))
            (result_directory / f"{role}.log").write_text("\n".join(parts))
        (result_directory / "device.log").write_text("\n".join(f"=== {role} device ===\n" + raw(role,"device.log")
            + raw(role,"device-stdout.log") for role in ("source","destination")))
        labels = [("Native migration completion","migration"),("Destination VM running","running"),
            ("Shared guest RAM","ram"),("Same guest and USB devices","continuity"),
            ("Destination RAMFB/VNC restoration","framebuffer"),("Held key/button continuity and release","held"),
            ("Fresh destination keyboard events","keyboard"),("Fresh destination tablet events","tablet"),
            ("Destination INTx eventfd binding","binding"),("Destination HID interrupt delivery","delivery"),
            ("Destination USB/controller health","health")]
        result: list[str] = [f"Result: {'PASS' if passed else 'FAIL'}"]
        result.extend(f"{label}: {'NOT CONFIRMED' if checks[key] is None else 'PASS' if checks[key] else 'FAIL'}" for label,key in labels)
        result.append("Preparation checks:")
        preparation_labels = [("Identical PR 156 protocol dependency","wiring"),("Protocol migration-v2 roundtrip","protocol"),
            ("Source pre-migration device check","source"),("Destination pre-migration device check","destination")]
        result.extend(f"{label}: {'NOT CONFIRMED' if preparation[key] is None else 'PASS' if preparation[key] else 'FAIL'}"
            for label,key in preparation_labels)
        if failure:
            result.extend([f"Failure stage: {stage}",f"Failure: {failure}"])
        (result_directory / "result.log").write_text("\n".join(result) + "\n")
        print("\n".join(result),flush=True)
    assert passed, failure
  '';
}
