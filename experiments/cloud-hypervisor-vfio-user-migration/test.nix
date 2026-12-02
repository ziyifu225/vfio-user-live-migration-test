{
  pkgs,
  cloudHypervisor,
  spdk,
}:
let
  inherit (pkgs) lib;
  guest = import ./guest.nix { inherit pkgs; };
  runtime = "/var/lib/cloud-hypervisor-vfio-user-migration";
  logicalEndpoint = "${runtime}/device";
  mkBackend = role: mask: {
    serviceConfig = {
      ExecStart = "${spdk}/bin/nvmf_tgt --no-huge --no-pci -s 512 -m ${mask} -r ${runtime}/${role}/rpc.sock -L nvmf_vfio";
      Environment = "PYTHONPATH=${spdk}/python";
      LimitMEMLOCK = "infinity";
      LimitNOFILE = 65536;
      StandardOutput = "file:${runtime}/${role}/spdk.log";
      StandardError = "file:${runtime}/${role}/spdk.log";
      TimeoutStopSec = 10;
    };
  };
  mkVmm = role: backendRole: boot: {
    serviceConfig = {
      # The received VM config retains its logical socket path. Each VMM
      # resolves that path to its own backend without editing migration data.
      BindPaths = [ "${runtime}/${backendRole}/endpoint:${logicalEndpoint}" ];
      LimitMEMLOCK = "infinity";
      LimitNOFILE = 65536;
      Environment = "RUST_BACKTRACE=1";
      ExecStart = lib.escapeShellArgs (
        [
          "${cloudHypervisor}/bin/cloud-hypervisor"
          "--api-socket"
          "${runtime}/${role}/api.sock"
          "--event-monitor"
          "path=${runtime}/${role}/events.json"
          "--log-file"
          "${runtime}/${role}/chv.log"
          "-vv"
        ]
        ++ lib.optionals boot [
          "--cpus"
          "boot=1"
          "--memory"
          "size=256M,shared=on"
          "--kernel"
          "${guest}/kernel"
          "--initramfs"
          "${guest}/initrd"
          "--cmdline"
          "console=ttyS0,115200 panic=-1 rdinit=/init nokaslr"
          "--serial"
          "file=${runtime}/${role}/guest.log"
          "--console"
          "off"
          "--user-device"
          "socket=${logicalEndpoint}/cntrl,id=nvme"
        ]
      );
      StandardOutput = "null";
      StandardError = "file:${runtime}/${role}/stderr.log";
      TimeoutStopSec = 10;
    };
  };
in
pkgs.testers.runNixOSTest {
  name = "cloud-hypervisor-vfio-user-migration";
  globalTimeout = 900;
  nodes.host = {
    virtualisation = {
      memorySize = 4096;
      cores = 4;
      qemu.options = [ "-cpu host" ];
    };
    environment.systemPackages = [
      cloudHypervisor
      spdk
      pkgs.python3
    ];
    systemd.services = {
      chv-spdk-source = mkBackend "source" "0x1";
      chv-spdk-destination = mkBackend "destination" "0x2";
      chv-source = mkVmm "source" "source" true;
      chv-destination = mkVmm "destination" "destination" false;
      chv-preflight = mkVmm "preflight" "destination" true;
      chv-receive = {
        serviceConfig = {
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
    };
    system.stateVersion = "26.05";
  };
  testScript = ''
    import datetime as dt
    import hashlib
    import json
    import re
    import shlex
    import tempfile
    import textwrap
    from pathlib import Path
    from typing import Any
    from test_driver.driver import in_nix_sandbox

    runtime = "${runtime}"
    if in_nix_sandbox() or host.out_dir != Path.cwd():
        result_directory = host.out_dir
    else:
        repository = next(p for p in (Path.cwd(), *Path.cwd().parents)
            if (p / "experiments/cloud-hypervisor-vfio-user-migration/test.nix").is_file())
        results = repository / "experiments/cloud-hypervisor-vfio-user-migration/results"
        results.mkdir(parents=True, exist_ok=True)
        result_directory = Path(tempfile.mkdtemp(prefix=dt.datetime.now().strftime("%Y%m%d-%H%M%S-"), dir=results))
    result_directory.mkdir(parents=True, exist_ok=True)
    (result_directory / "fd.log").touch()
    print(f"Integration logs: {result_directory}", flush=True)
    records = []
    checks: dict[str, bool | None] = dict(preflight=None, protocol=None, running=None, ram=None, reads=None, irq=None, delivery=None, health=None)
    passed, failure, stage = False, "", "host preparation"
    cleanup = []
    events_seen = set()
    health_offsets = {}
    source_ram = set()
    fd_observation_started = False
    expected_hash = Path("${guest}/payload.sha256").read_text().strip()
    probe_re = re.compile(r"CHV_NVME_IO boot=(\S+) seq=(\d+) state=ready sha256=([0-9a-f]{64}) marker=([0-9a-f]{64}) irq_before=(\d+) irq_after=(\d+) irq_delta=(-?\d+)")

    def record(role, **fields):
        line = f"[{len(records) + 1}] [{dt.datetime.now(dt.timezone.utc).isoformat()}] [{role}] {json.dumps(fields)}\n"
        records.append((role, line))
        with (result_directory / "migration.log").open("a") as output:
            output.write(line)

    def raw(role, filename):
        path = shlex.quote(f"{runtime}/{role}/{filename}")
        return host.succeed(f'test ! -f {path} || head -c "$(stat -c %s {path})" -- {path}')

    def active(unit):
        return host.execute(f"systemctl is-active --quiet {unit}.service")[0] == 0

    def remote(role, command, argument=None):
        argv = ["${cloudHypervisor}/bin/ch-remote", "--api-socket", f"{runtime}/{role}/api.sock", command]
        if argument is not None:
            argv.append(argument)
        record(role, command=command, argument=argument)
        code, output = host.execute(shlex.join(argv), timeout=15)
        record(role, exit_code=code, response=output)
        assert code == 0, f"{role} {command}: {output.strip()}"
        return output

    def wait_for(description, predicate, timeout=180):
        found: Any = None
        def ready(_last_try):
            nonlocal found
            found = predicate()
            return bool(found)
        with host.nested(description):
            retry(ready, timeout)
        record("controller", phase=description)
        return found

    def probes(role):
        samples = []
        for m in probe_re.finditer(raw(role, "guest.log")):
            marker = hashlib.sha256(f"CHV NVMe marker boot={m[1]}\n".encode().ljust(4096, b"\x00")).hexdigest()
            assert m[3] == expected_hash and m[4] == marker, f"{role}: NVMe data mismatch"
            samples.append(dict(boot=m[1], seq=int(m[2]), irq_before=int(m[5]), irq_after=int(m[6]), irq_delta=int(m[7])))
        return samples

    def events(role):
        text = raw(role, "events.json").lstrip()
        decoded = []
        while text:
            try:
                item, end = json.JSONDecoder().raw_decode(text)
            except json.JSONDecodeError:
                break  # The writer may still be appending its final event.
            decoded.append(item)
            text = text[end:].lstrip()
        for index, item in enumerate(decoded):
            key = (role, index)
            if key not in events_seen:
                events_seen.add(key)
                record(role, native_event=item)
        return {f"{item['source']}.{item['event']}" for item in decoded}

    fd_reader = textwrap.dedent("""
        import json, os, pathlib, sys
        pid = int(sys.argv[1])
        entries = []
        for fd in pathlib.Path(f"/proc/{pid}/fd").iterdir():
            try:
                target = os.readlink(fd)
                stat = fd.stat()
                info = {}
                for line in pathlib.Path(f"/proc/{pid}/fdinfo/{fd.name}").read_text().splitlines():
                    key, _, value = line.partition(":")
                    if key in ("eventfd-id", "flags"):
                        info[key] = value.strip()
                entries.append(dict(fd=int(fd.name), target=target, device=stat.st_dev,
                    inode=stat.st_ino, size=stat.st_size, info=info))
            except FileNotFoundError:
                pass
        print(json.dumps(dict(pid=pid, fds=entries)))
    """)

    def fd_record(role, phase, **fields):
        with (result_directory / "fd.log").open("a") as output:
            output.write(json.dumps(dict(role=role, phase=phase, **fields)) + "\n")

    def snapshot(role, phase, backend=False):
        unit = f"chv-spdk-{role}" if backend else f"chv-{role}"
        pid = int(host.succeed(f"systemctl show -p MainPID --value {unit}.service").strip())
        if not pid:
            fd_record(role, phase, kind="spdk" if backend else "chv", process="not running")
            return None
        data = json.loads(host.succeed(f"${pkgs.python3}/bin/python3 -c {shlex.quote(fd_reader)} {pid}"))
        fd_record(role, phase, kind="spdk" if backend else "chv", **data)
        return data

    def ram_objects(snapshot_data):
        return {(e["device"], e["inode"]) for e in snapshot_data["fds"]
            if "memfd:ch_ram" in e["target"] and e["size"] > 0} if snapshot_data else set()

    def observe_ram(phase):
        imported = ram_objects(snapshot("destination", phase))
        matched = sorted(source_ram & imported)
        fd_record("controller", phase, shared_ram_objects=matched)
        if source_ram and source_ram <= imported:
            checks["ram"] = True

    def irq_binding(backend_role, vmm_role, phase):
        bindings, current = {}, None
        for line in raw(backend_role, "spdk.log").splitlines():
            disable = re.search(r"disabling IRQ type (\S+) range \[(\d+), (\d+)\)", line)
            setting = re.search(r"setting IRQ (\S+) flags=(0x[0-9a-f]+) range \[(\d+), (\d+)\)", line)
            fd = re.search(r"event fd\[(\d+)\]=(-?\d+)", line)
            if disable:
                for vector in range(int(disable[2]), int(disable[3])):
                    bindings.pop((disable[1], vector), None)
                current = None
            elif setting:
                current = (setting[1], int(setting[3]), int(setting[4])) if int(setting[2],16) == 0x24 else None
            elif fd and current and current[1] <= int(fd[1]) < current[2]:
                bindings[(current[0], int(fd[1]))] = int(fd[2])
        backend = snapshot(backend_role, phase, backend=True)
        vmm = snapshot(vmm_role, phase)
        fd = bindings.get(("MSI-X", 1))
        entry = next((e for e in backend["fds"] if e["fd"] == fd), None) if backend else None
        identity = entry["info"].get("eventfd-id") if entry else None
        matched = [e["fd"] for e in vmm["fds"] if identity and e["info"].get("eventfd-id") == identity] if vmm else []
        fd_record(vmm_role, phase, backend_role=backend_role, vector=1,
            backend_fd=fd, eventfd_id=identity, vmm_fds=matched, registered=bool(matched))
        return bool(matched)

    def health_faults():
        if not health_offsets:
            return []
        faults = []
        for filename, pattern in [("spdk.log", r"no fd for interrupt|failed to trigger interrupt|invalid SET_IRQS"),
            ("guest.log", r"completion polled|\bnvme\S*.*(?:timeout|reset|I/O error)|I/O error.*nvme|CHV_NVME_IO .*state=(?:io-error|data-error)")]:
            for line in raw("destination", filename)[health_offsets[filename]:].splitlines():
                if re.search(pattern, line, re.I):
                    faults.append((filename, line))
        if faults:
            checks["health"] = False
        return faults

    def rpc(role, arguments):
        command = f"PYTHONPATH=${spdk}/python ${pkgs.python3}/bin/python3 ${spdk}/scripts/rpc.py -s {runtime}/{role}/rpc.sock {arguments}"
        output = host.succeed(command)
        record(role, spdk_rpc=arguments, response=output)
        return output

    def backend(role):
        host.succeed(f"systemctl start chv-spdk-{role}.service")
        host.wait_until_succeeds(f"test -S {runtime}/{role}/rpc.sock", timeout=60)
        rpc(role, "nvmf_create_transport -t VFIOUSER")
        rpc(role, f"bdev_aio_create {runtime}/namespace.raw NvmeData 512")
        rpc(role, "nvmf_create_subsystem nqn.2026-12.io.experiment:chv -a -s CHVNVME0001")
        rpc(role, "nvmf_subsystem_add_ns nqn.2026-12.io.experiment:chv NvmeData")
        rpc(role, f"nvmf_subsystem_add_listener nqn.2026-12.io.experiment:chv -t VFIOUSER -a {runtime}/{role}/endpoint -s 0")
        host.wait_until_succeeds(f"test -S {runtime}/{role}/endpoint/cntrl", timeout=60)

    def launch(role):
        host.succeed(f"systemctl start chv-{role}.service")
        host.wait_until_succeeds(f"test -S {runtime}/{role}/api.sock", timeout=60)
        record(role, phase="VMM started", command=host.succeed(f"systemctl show -p ExecStart --value chv-{role}.service"))

    def baseline(vmm_role, backend_role):
        def healthy_io():
            assert active(f"chv-{vmm_role}"), f"{vmm_role} VMM exited during backend preflight; see VMM and guest logs"
            assert active(f"chv-spdk-{backend_role}"), f"{backend_role} SPDK exited during preflight"
            return [p for p in probes(vmm_role) if p["irq_delta"] > 0]
        sample = wait_for(f"{backend_role} NVMe direct write/read and IRQ baseline",
            healthy_io)[-1]
        assert irq_binding(backend_role, vmm_role, "pre-migration IRQ baseline"), f"{backend_role}: invalid baseline IRQ binding"
        record(vmm_role, phase="NVMe backend baseline passed", backend=backend_role, guest=sample)
        return sample

    try:
        host.start()
        host.wait_for_unit("multi-user.target")
        host.succeed("modprobe kvm_intel || modprobe kvm_amd", "test -c /dev/kvm")
        host.succeed(f"mkdir -p {runtime}/source/endpoint {runtime}/destination/endpoint {runtime}/preflight {runtime}/device")
        host.succeed(f"cp ${guest}/payload.raw {runtime}/namespace.raw", f"truncate -s 67108864 {runtime}/namespace.raw")
        record("controller", phase="pinned implementation",
            chv_revision=Path("${cloudHypervisor}/share/cloud-hypervisor/experiment-revision").read_text().strip(),
            chv_version=host.succeed("${cloudHypervisor}/bin/cloud-hypervisor --version").strip(),
            spdk_revision=Path("${spdk}/share/spdk/experiment-revision").read_text().strip(),
            spdk_version="${spdk.version}",
            spdk_patches=Path("${spdk}/share/spdk/experiment-patches").read_text().splitlines())
        assert Path("${spdk}/share/spdk/experiment-patches").read_text().splitlines() == ["ef52ff8675a00b9039fc211ba4c67b1d6fd7c4ac"]
        stage = "independent NVMe backend baselines"
        backend("source")
        backend("destination")
        launch("preflight")
        baseline("preflight", "destination")
        remote("preflight", "shutdown-vmm")
        host.wait_until_succeeds("! systemctl is-active --quiet chv-preflight.service", timeout=30)
        host.succeed("systemctl stop chv-preflight.service")
        launch("source")
        before = baseline("source", "source")
        checks["preflight"] = True
        info = json.loads(remote("source", "info"))
        assert info["state"] == "Running" and info["config"]["memory"]["shared"], info
        source_ram = ram_objects(snapshot("source", "before migration"))
        assert source_ram, "Source guest RAM is not backed by a memfd"
        stage = "native memfds migration"
        launch("destination")
        health_offsets = {name:len(raw("destination", name)) for name in ("spdk.log", "guest.log")}
        host.succeed("systemctl start chv-receive.service")
        wait_for("destination migration listener ready", lambda: "vm.migration-receive-ready" in events("destination"), 30)
        remote("source", "send-migration", f"destination_url=unix:{runtime}/migration.sock,memory_mode=memfds,timeout_s=90")

        def migrated():
            global fd_observation_started
            outgoing, incoming = events("source"), events("destination")
            if not fd_observation_started and "vm.migration-receive-started" in incoming:
                observe_ram("during migration")
                fd_observation_started = True
            for role, seen in (("source", outgoing), ("destination", incoming)):
                failures = seen & {"vm.migration-failed", "vm.migration-cancelled", "vm.migration-receive-failed"}
                if failures:
                    checks["protocol"] = False
                    raise RuntimeError(f"{role}: {sorted(failures)}; see native VMM log")
            return "vm.migration-finished" in outgoing and "vm.migration-receive-finished" in incoming

        wait_for("both native migration completion events", migrated)
        checks["protocol"] = True
        stage = "destination state and NVMe restoration"
        info = json.loads(remote("destination", "info"))
        checks["running"] = info["state"] == "Running"
        assert checks["running"], info
        observe_ram("after migration")
        assert checks["ram"], "Destination did not inherit the source guest RAM objects"
        checks["irq"] = irq_binding("destination", "destination", "destination IRQ restoration")
        assert checks["irq"], "Destination SPDK has no live NVMe I/O eventfd binding to CHV"
        frozen = probes("source")[-1]

        def io_ready():
            samples = [p for p in probes("destination") if p["boot"] == before["boot"] and p["seq"] >= frozen["seq"] + 2]
            faults = health_faults()
            if faults:
                checks["reads"] = False
            assert not faults, f"Destination IRQ/I/O error: {faults[0]}"
            if samples and any(p["irq_delta"] <= 0 for p in samples):
                checks["delivery"] = False
                raise RuntimeError(f"Destination I/O completed without an interrupt: {samples}")
            for first, second in zip(samples, samples[1:]):
                if second["seq"] == first["seq"] + 1:
                    record("destination", phase="fresh direct write/read iterations passed", samples=[first,second])
                    return True
            return False

        wait_for("two fresh destination NVMe write/read iterations with interrupts", io_ready)
        checks["reads"] = True
        checks["delivery"] = True
        checks["irq"] = irq_binding("destination", "destination", "final destination IRQ binding")
        assert checks["irq"], "Destination IRQ binding disappeared"
        assert not health_faults(), "Destination IRQ/I/O errors recorded"
        checks["health"] = True
        passed = True
    except Exception as error:
        failure = str(error) or type(error).__name__
        record("controller", phase="failure", stage=stage, reason=failure)
    finally:
        try:
            for role in ("source", "destination"):
                events(role)
            faults = health_faults()
            if faults:
                record("destination", phase="IRQ/I/O health failure", evidence=faults[:3])
            if source_ram:
                observe_ram("final observation before cleanup")
        except Exception as diagnostic:
            record("controller", phase="observation unavailable", reason=str(diagnostic))
        for unit in ("chv-receive", "chv-destination", "chv-source", "chv-preflight", "chv-spdk-destination", "chv-spdk-source"):
            try:
                host.execute(f"systemctl stop {unit}.service", timeout=20)
            except Exception as error:
                cleanup.append(f"{unit}: {error}")
        for role in ("source", "destination"):
            parts = ["=== Orchestration ===\n" + "".join(line for peer,line in records if peer in (role, "preflight" if role == "destination" else role))]
            for title,filename in (("CHV diagnostics","chv.log"), ("CHV stderr and backtraces","stderr.log"), ("Native events","events.json"), ("Guest NVMe I/O","guest.log")):
                parts.append(f"=== {title} ===\n" + raw(role, filename))
            if role == "destination":
                parts.append("=== Receive API ===\n" + raw(role, "receive-api.log"))
                parts.append("=== Destination backend preflight VMM ===\n" + raw("preflight", "chv.log"))
                parts.append("=== Destination backend preflight stderr ===\n" + raw("preflight", "stderr.log"))
                parts.append("=== Destination backend preflight guest ===\n" + raw("preflight", "guest.log"))
            (result_directory / f"{role}.log").write_text("\n".join(parts))
        (result_directory / "spdk.log").write_text("\n".join(f"=== {role} backend ===\n" + raw(role,"spdk.log") for role in ("source","destination")))
        def verdict(value):
            return "NOT CONFIRMED" if value is None else "PASS" if value else "FAIL"
        result: list[str] = [f"Result: {'PASS' if passed else 'FAIL'}"]
        for label,key in (("Independent backend preflight","preflight"),("Native migration completion","protocol"),
            ("Destination VM running","running"),("Shared guest RAM fd","ram"),
            ("Destination NVMe write/read","reads"),("Destination IRQ eventfd binding","irq"),
            ("Destination NVMe interrupt delivery","delivery"),("Destination IRQ/I/O health","health")):
            result.append(f"{label}: {verdict(checks[key])}")
        if failure:
            result.extend([f"Failure stage: {stage}", f"Failure: {failure}"])
        result.extend(f"Cleanup diagnostic: {message}" for message in cleanup)
        (result_directory / "result.log").write_text("\n".join(result) + "\n")
        print("\n".join(result), flush=True)
    assert passed, failure
  '';
}
