{
  pkgs,
  testutils,
  qemu,
  spdk,
}:
let
  inherit (pkgs) lib;
  guest = import ./guest.nix { inherit pkgs; };
  runtime = "/var/lib/qemu-cpr-transfer";
  cprChannel = {
    channel-type = "cpr";
    addr = {
      transport = "socket";
      type = "unix";
      path = "${runtime}/cpr.sock";
    };
  };
  traceEvents = pkgs.writeText "cpr-transfer-trace-events" ''
    cpr_*
    qemu_file_put_fd
    qemu_file_get_fd
    qio_channel_socket_connect_complete
    migration_bitmap_sync_start
    vfio_device_dirty_tracking_start
    vfio_user_*
    vfio_migration_*
    vfio_save_*
    vfio_load_*
    migrate_set_state
    vmstate_save
    vmstate_load_state
  '';
  mkBackend = role: mask: {
    serviceConfig = {
      Type = "exec";
      LimitMEMLOCK = "infinity";
      ExecStart = "${spdk}/bin/nvmf_tgt --no-huge --no-pci -s 512 -m ${mask} -r ${runtime}/${role}/rpc.sock -L nvmf_vfio";
      StandardOutput = "file:${runtime}/${role}/spdk.log";
      StandardError = "file:${runtime}/${role}/spdk.log";
      TimeoutStopSec = 20;
    };
  };
  mkQemu = role: port: {
    serviceConfig = {
      Type = "exec";
      LimitMEMLOCK = "infinity";
      ExecStart = lib.escapeShellArgs (
        [
          "${qemu}/bin/qemu-system-x86_64"
          "-name"
          "cpr-transfer-${role}"
          "-machine"
          "pc-q35-11.1,memory-backend=ram,aux-ram-share=on"
          "-accel"
          "tcg"
          "-cpu"
          "max"
          "-m"
          "256"
          "-smp"
          "1"
          "-object"
          "memory-backend-memfd,id=ram,size=256M,share=on"
          "-nodefaults"
          "-no-user-config"
          "-display"
          "none"
          "-monitor"
          "none"
          "-nic"
          "none"
          "-no-reboot"
          "-kernel"
          "${guest}/kernel"
          "-initrd"
          "${guest}/initrd"
          "-append"
          "console=ttyS0,115200 panic=-1 rdinit=/init nokaslr"
          "-serial"
          "file:${runtime}/${role}/guest.log"
          "-qmp"
          "tcp:0.0.0.0:${toString port},server=on,wait=off"
          "-D"
          "${runtime}/${role}/trace.log"
          "-trace"
          "events=${traceEvents}"
          "-device"
          (builtins.toJSON {
            driver = "vfio-user-pci";
            id = "nvme";
            bus = "pcie.0";
            addr = "0x5";
            socket = {
              type = "unix";
              path = "${runtime}/${role}/endpoint/cntrl";
            };
            enable-migration = "on";
          })
        ]
        ++ lib.optionals (role == "destination") [
          "-incoming"
          "defer"
          "-incoming"
          (builtins.toJSON cprChannel)
        ]
      );
      StandardOutput = "null";
      StandardError = "file:${runtime}/${role}/qemu.log";
      TimeoutStopSec = 15;
    };
  };
in
testutils.mkQemuTest {
  name = "qemu-cpr-transfer";
  inherit qemu;
  experimentDirectory = "experiments/qemu-cpr-transfer";
  memorySize = 4096;
  cores = 4;
  globalTimeout = 1200;
  hostConfig = {
    environment.systemPackages = [
      spdk
      pkgs.python3
    ];
    networking.firewall.allowedTCPPorts = [
      4444
      4445
    ];
    systemd.services = {
      vfio-user-spdk-source = mkBackend "source" "0x1";
      vfio-user-spdk-destination = mkBackend "destination" "0x2";
      vfio-user-qemu-source = mkQemu "source" 4444;
      vfio-user-qemu-destination = mkQemu "destination" 4445;
    };
  };
  testScript = ''
    import json
    import re
    import shlex
    import textwrap
    from typing import Any

    runtime = "${runtime}"
    monitors = {}
    records = []
    passed, failure = False, ""
    vm_migrated, nvme_ready, ram_fd_preserved = False, False, False
    irq_registered, irq_delivered = None, None
    snapshots = {}
    diagnostics = []
    health_offsets = {}
    health_faults_seen = set()
    read_evidence = {}
    expected_hash = Path("${guest}/payload.sha256").read_text().strip()
    guest_probe = re.compile(r"VFIO_USER_NVME boot=(\S+) seq=(\d+) state=ready sha256=([0-9a-f]{64}) irq_before=(\d+) irq_after=(\d+) irq_delta=(-?\d+)\r?\n")

    def record(role, **fields):
        line = f"[{len(records) + 1}] [{dt.datetime.now(dt.timezone.utc).isoformat()}] [{role}] {json.dumps(fields)}\n"
        records.append((role, line))
        with (result_directory / "migration.log").open("a") as logfile:
            logfile.write(line)

    def raw(role, filename):
        path = shlex.quote(f"{runtime}/{role}/{filename}")
        # A failing backend can append errors faster than a live cat reaches
        # EOF. Read only the size observed at the start of this snapshot.
        return host.succeed(f'test ! -f {path} || head -c "$(stat -c %s {path})" -- {path}')

    def observe_dirty_logging():
        # Record the CPR configuration behavior without determining PASS/FAIL.
        trace = raw("source", "trace.log")
        backend = raw("source", "spdk.log")
        errors = raw("source", "qemu.log")
        evidence = {
            "migration_bitmap_sync": "migration_bitmap_sync_start" in trace,
            "vfio_dma_logging_start": "vfio_device_dirty_tracking_start" in trace
                or "dirty pages: started logging" in backend,
            "vfio_dma_logging_report": "vfio_user_dma_logging_report" in trace
                or "vfio_user_dma_logging_report" in errors,
        }
        record("controller", phase="CPR migration dirty-log observation", **evidence)

    fd_observer = textwrap.dedent("""
        import json, os, pathlib, sys
        pid = int(sys.argv[1])
        entries = []
        for path in sorted(pathlib.Path(f"/proc/{pid}/fd").iterdir(), key=lambda p: int(p.name)):
            try:
                target = os.readlink(path)
                stat = path.stat()
                info = {}
                for line in pathlib.Path(f"/proc/{pid}/fdinfo/{path.name}").read_text().splitlines():
                    key, _, value = line.partition(":")
                    if key in ("flags", "eventfd-id", "eventfd-semaphore"):
                        info[key] = value.strip()
                entries.append({"fd": int(path.name), "target": target,
                    "device": stat.st_dev, "inode": stat.st_ino, "info": info})
            except FileNotFoundError:
                pass
        print(json.dumps({"pid": pid, "fds": entries}))
    """)

    def fd_record(role, phase, **fields):
        entry = {"role": role, "phase": phase, **fields}
        with (result_directory / "fd.log").open("a") as logfile:
            logfile.write(json.dumps(entry) + "\n")
        record(role, fd_observation=entry)

    def snapshot(role, phase, kind="qemu"):
        pid = int(host.succeed(f"systemctl show -p MainPID --value vfio-user-{kind}-{role}.service").strip())
        if not pid:
            fd_record(role, phase, process="not running", kind=kind)
            return None
        data = json.loads(host.succeed(
            f"${pkgs.python3}/bin/python3 -c {shlex.quote(fd_observer)} {pid}"))
        snapshots[(role, phase, kind)] = data
        fd_record(role, phase, kind=kind, **data)
        return data

    def identity(entry):
        target = entry["target"]
        if "memfd:" in target:
            return ("memfd", entry["device"], entry["inode"])
        if "eventfd-id" in entry["info"]:
            return ("eventfd", entry["info"]["eventfd-id"])
        if target.startswith("socket:["):
            return ("socket", entry["device"], entry["inode"])
        return None

    def compare_fds(destination):
        source = snapshots.get(("source", "before migration", "qemu"))
        if source is None or destination is None:
            return False
        matches = []
        for old in source["fds"]:
            key = identity(old)
            if key is not None:
                for new in destination["fds"]:
                    if key == identity(new):
                        matches.append({"kind": key[0], "source_fd": old["fd"],
                            "destination_fd": new["fd"], "target": old["target"]})
        shared_ram = any(m["kind"] == "memfd" and "memory-backend-memfd" in m["target"] for m in matches)
        sent = "qemu_file_put_fd ioc cpr-out" in raw("source", "trace.log")
        received = "qemu_file_get_fd ioc cpr-in" in raw("destination", "trace.log")
        fd_record("controller", "kernel object comparison", matches=matches,
            shared_guest_ram=shared_ram, cpr_fd_send=sent, cpr_fd_receive=received)
        return shared_ram and sent and received

    def qmp(role, command, arguments=None):
        record(role, command=command, arguments=arguments)
        monitor = monitors[role]
        monitor.writer.write(json.dumps({"execute": command, "arguments": arguments or {}}) + "\n")
        monitor.writer.flush()
        while True:
            line = monitor.reader.readline()
            assert line, f"{role}: QMP disconnected during {command}"
            reply = json.loads(line)
            if "event" in reply:
                record(role, event=reply)
                continue
            if "error" in reply:
                raise RuntimeError(f"{role}: {command}: {reply['error']}")
            value = reply["return"]
            break
        if command == "query-migrate":
            value = {key: value[key] for key in ("status", "error-desc", "blocked-reasons") if key in value}
        record(role, response=value)
        for event in monitor.events():
            record(role, event=event)
        return value

    def wait_for(description, predicate):
        found: Any = None
        def ready(_last_try):
            nonlocal found
            found = predicate()
            for role in monitors:
                host.succeed(f"systemctl is-active --quiet vfio-user-qemu-{role}.service")
                host.succeed(f"systemctl is-active --quiet vfio-user-spdk-{role}.service")
            return bool(found)
        with host.nested(description):
            retry(ready, 180)
        record("controller", phase=description)
        return found

    def probes(role):
        return [{"boot": m[1], "seq": int(m[2]), "sha256": m[3],
            "irq_before": int(m[4]), "irq_after": int(m[5]), "irq_delta": int(m[6])}
            for m in guest_probe.finditer(raw(role, "guest.log")) if m[3] == expected_hash]

    def irq_bindings(text):
        bindings = {}
        current = None
        for line in text.splitlines():
            disabled = re.search(r"disabling IRQ type (\S+) range \[(\d+), (\d+)\)", line)
            setting = re.search(r"setting IRQ (\S+) flags=(0x[0-9a-f]+) range \[(\d+), (\d+)\)", line)
            eventfd = re.search(r"event fd\[(\d+)\]=(-?\d+)", line)
            if disabled:
                for vector in range(int(disabled[2]), int(disabled[3])):
                    bindings.pop((disabled[1], vector), None)
                current = None
            elif setting:
                current = (setting[1], int(setting[3]), int(setting[4])) if int(setting[2], 16) == 0x24 else None
            elif eventfd and current is not None:
                vector, fd = int(eventfd[1]), int(eventfd[2])
                if current[1] <= vector < current[2]:
                    if fd >= 0:
                        bindings[(current[0], vector)] = fd
                    else:
                        bindings.pop((current[0], vector), None)
        return bindings

    def observe_irq_binding(role, phase):
        qemu_fds = snapshot(role, phase)
        backend_fds = snapshot(role, phase, "spdk")
        bindings = irq_bindings(raw(role, "spdk.log"))
        # This one-vCPU NVMe topology uses MSI-X vector 1 for its I/O queue.
        fd = bindings.get(("MSI-X", 1))
        backend_entry = next((e for e in backend_fds["fds"] if e["fd"] == fd), None) if backend_fds else None
        eventfd_id = backend_entry["info"].get("eventfd-id") if backend_entry else None
        matching = [e["fd"] for e in qemu_fds["fds"]
            if eventfd_id is not None and e["info"].get("eventfd-id") == eventfd_id] if qemu_fds else []
        registered = bool(matching)
        fd_record(role, "NVMe I/O IRQ binding", irq_type="MSI-X", vector=1,
            backend_fd=fd, eventfd_id=eventfd_id, qemu_fds=matching, registered=registered)
        return registered

    def health_faults(backend, guest):
        faults = []
        for line in backend.splitlines():
            if re.search(r"no fd for interrupt\s+\d+|failed to trigger interrupt|invalid SET_IRQS", line, re.I):
                faults.append(("spdk.log", line))
        for line in guest.splitlines():
            if re.search(r"\bnvme\S*.*(?:timeout|reset|I/O error)|I/O error.*nvme|completion polled|VFIO_USER_NVME .*state=io-error", line, re.I):
                faults.append(("guest.log", line))
        return faults

    def observe_destination_health():
        if not health_offsets:
            return []
        faults = health_faults(
            raw("destination", "spdk.log")[health_offsets.get("spdk.log", 0):],
            raw("destination", "guest.log")[health_offsets.get("guest.log", 0):])
        for filename, line in faults:
            if (filename, line) not in health_faults_seen:
                # Keep the first evidence in the ordered log; full peers' logs are also saved.
                if not any(previous[0] == filename for previous in health_faults_seen):
                    record("destination", phase="IRQ/I/O health failure", log=filename, evidence=line)
                health_faults_seen.add((filename, line))
        return faults

    def rpc(role, arguments):
        command = f"${pkgs.python3}/bin/python3 ${spdk}/scripts/rpc.py -s {runtime}/{role}/rpc.sock {arguments}"
        reply = host.succeed(command)
        record(role, spdk_rpc=arguments, response=reply)
        return reply

    def backend(role):
        host.succeed(f"mkdir -p {runtime}/{role}/endpoint")
        host.succeed(f"systemctl start vfio-user-spdk-{role}.service")
        host.wait_until_succeeds(f"test -S {runtime}/{role}/rpc.sock", timeout=60)
        rpc(role, "nvmf_create_transport -t VFIOUSER")
        rpc(role, f"bdev_aio_create {runtime}/namespace.raw NvmeData 512")
        rpc(role, "nvmf_create_subsystem nqn.2026-11.io.experiment:vm -a -s VFIOUSER0001")
        rpc(role, "nvmf_subsystem_add_ns nqn.2026-11.io.experiment:vm NvmeData")
        rpc(role, f"nvmf_subsystem_add_listener nqn.2026-11.io.experiment:vm -t VFIOUSER -a {runtime}/{role}/endpoint -s 0")
        host.wait_until_succeeds(f"test -S {runtime}/{role}/endpoint/cntrl", timeout=60)

    def launch(role, port):
        host.succeed(f"systemctl start vfio-user-qemu-{role}.service")
        record(role, phase="QEMU process started", command=host.succeed(
            f"systemctl show -p ExecStart --value vfio-user-qemu-{role}.service"))
        if role == "destination":
            host.wait_until_succeeds(f"test -S {runtime}/cpr.sock", timeout=60)
            snapshot(role, "waiting for CPR channel")
            return
        attach_monitor(role, port)

    def attach_monitor(role, port):
        def listening():
            host.succeed(f"systemctl is-active --quiet vfio-user-qemu-{role}.service")
            return host.execute(f"ss -ltn sport = :{port} | grep -q LISTEN")[0] == 0
        wait_for(f"{role} QMP monitor available", listening)
        monitors[role] = connect_qmp(port)
        # Read complete QMP lines even when large replies span TCP packets.
        monitors[role].sock.settimeout(30)
        assert qmp(role, "query-version")["qemu"] == {"major": 11, "minor": 1, "micro": 3}

    def stop_qemu(role):
        monitor = monitors.pop(role, None)
        try:
            if monitor is not None:
                record(role, command="quit", confirmation="service exit")
                monitor.writer.write(json.dumps({"execute": "quit"}) + "\n")
                monitor.writer.flush()
                host.wait_until_succeeds(f"! systemctl is-active --quiet vfio-user-qemu-{role}.service", timeout=30)
        finally:
            if monitor is not None:
                monitor.close()
            host.execute(f"systemctl stop vfio-user-qemu-{role}.service", timeout=30)

    try:
        host.succeed(f"mkdir -p {runtime}")
        host.succeed(f"cp ${guest}/payload.raw {runtime}/namespace.raw",
            f"truncate -s 67108864 {runtime}/namespace.raw")
        record("controller", phase="pinned vfio-user migration implementation",
            qemu_revision=Path("${qemu}/share/qemu/experiment-revision").read_text().strip(),
            qemu_patches=Path("${qemu}/share/qemu/experiment-patches").read_text().splitlines(),
            spdk_revision=Path("${spdk}/share/spdk/experiment-revision").read_text().strip(),
            spdk_version="${spdk.version}",
            spdk_patches=Path("${spdk}/share/spdk/experiment-patches").read_text().splitlines())
        qemu_patches = Path("${qemu}/share/qemu/experiment-patches").read_text().splitlines()
        for patch in ("0001-cpr-transfer-skip-migration-dirty-log.patch",
                "0002-vfio-user-normalize-migration-data-fd.patch"):
            assert patch in qemu_patches, qemu_patches
        assert Path("${spdk}/share/spdk/experiment-patches").read_text().splitlines() == [
            "ef52ff8675a00b9039fc211ba4c67b1d6fd7c4ac"]
        backend("source")
        backend("destination")
        launch("source", 4444)
        before = wait_for("source guest reads SPDK NVMe namespace with I/O interrupts",
            lambda: [p for p in probes("source") if p["irq_delta"] > 0])[-1]
        record("source", phase="before migration", guest=before,
            status=qmp("source", "query-status"), pci=qmp("source", "query-pci"))
        snapshot("source", "before migration")
        assert observe_irq_binding("source", "source IRQ positive control"), \
            "Source NVMe I/O IRQ binding not confirmed; cannot validate destination IRQ restoration"
        migration_parameters = {"mode": "cpr-transfer", "downtime-limit": 2000000,
            "avail-switchover-bandwidth": 1073741824}
        qmp("source", "migrate-set-parameters", migration_parameters)
        applied_parameters = qmp("source", "query-migrate-parameters")
        for name, value in migration_parameters.items():
            assert applied_parameters[name] == value, applied_parameters
        launch("destination", 4445)
        channels = [
            {"channel-type": "main", "addr": {"transport": "socket", "type": "unix",
                "path": f"{runtime}/migration.sock"}},
            {"channel-type": "cpr", "addr": {"transport": "socket", "type": "unix",
                "path": f"{runtime}/cpr.sock"}},
        ]
        qmp("source", "migrate", {"channels": channels})
        snapshot("source", "after CPR request")
        attach_monitor("destination", 4445)
        ram_fd_preserved = compare_fds(snapshot("destination", "after CPR fd handoff"))
        for filename in ("spdk.log", "guest.log"):
            health_offsets[filename] = len(raw("destination", filename))
        record("destination", phase="begin migration IRQ/I/O health observation", offsets=health_offsets)
        qmp("destination", "migrate-incoming", {"uri": f"unix:{runtime}/migration.sock"})

        def migrated():
            state = qmp("source", "query-migrate")
            assert state.get("status") not in ("failed", "cancelled"), state
            return state.get("status") == "completed"

        wait_for("outgoing migration completed", migrated)
        assert qmp("source", "query-status")["status"] == "postmigrate"
        wait_for("incoming migration completed", lambda: qmp("destination", "query-migrate").get("status") == "completed")
        vm_migrated = True
        assert qmp("destination", "query-status")["running"]
        record("controller", phase="native vfio-user device-state transfer evidence",
            source_mig_data_read="vfio_user_mig_data_read" in raw("source", "trace.log"),
            destination_mig_data_write="vfio_user_mig_data_write" in raw("destination", "trace.log"))
        ram_fd_preserved = compare_fds(snapshot("destination", "after migration"))
        assert ram_fd_preserved, "CPR fd transfer and shared guest RAM identity not confirmed"
        observe_dirty_logging()
        irq_registered = observe_irq_binding("destination", "destination IRQ restoration")
        faults = observe_destination_health()
        assert irq_registered, "Destination NVMe MSI-X vector 1 has no live eventfd binding shared with QEMU"
        assert not faults, f"Destination IRQ/I/O failure: {faults[0]}"

        # Source is now frozen. Skip its last completed read and the possible
        # read in flight at switchover, then require two new consecutive reads.
        frozen = probes("source")[-1]
        record("source", phase="frozen read sequence", guest=frozen)

        def resumed_reads():
            samples = [p for p in probes("destination")
                if p["boot"] == before["boot"] and p["seq"] >= frozen["seq"] + 2]
            read_evidence["samples"] = samples
            faults = observe_destination_health()
            assert not faults, f"Destination IRQ/I/O failure: {faults[0]}"
            assert all(p["irq_delta"] > 0 for p in samples), \
                f"Destination direct NVMe read completed without an I/O interrupt: {samples}"
            for first, second in zip(samples, samples[1:]):
                if second["seq"] == first["seq"] + 1:
                    return [first, second]
            return []

        after = wait_for("two fresh destination NVMe reads complete with I/O interrupts", resumed_reads)
        nvme_ready, irq_delivered = True, True
        record("destination", phase="migrated NVMe reads and IRQ delivery confirmed",
            before=before, frozen=frozen, after=after, pci=qmp("destination", "query-pci"))
        irq_registered = observe_irq_binding("destination", "final destination IRQ observation")
        assert irq_registered, "Destination NVMe I/O IRQ binding disappeared"
        faults = observe_destination_health()
        assert not faults, f"Destination IRQ/I/O failure: {faults[0]}"
        passed = True
    except Exception as error:
        failure = str(error) or type(error).__name__
        # Preserve source migration diagnostics if the peer exits before its monitor opens.
        if "source" in monitors and host.execute("systemctl is-active --quiet vfio-user-qemu-source.service")[0] == 0:
            try:
                state = qmp("source", "query-migrate")
                qmp("source", "query-status")
                if state.get("status") == "failed":
                    failure = state.get("error-desc", failure)
            except Exception as diagnostic:
                record("source", phase="QMP diagnostic unavailable", reason=str(diagnostic))
        record("controller", phase="failure", reason=failure)
    finally:
        if not passed:
            try:
                observe_destination_health()
                samples = read_evidence.get("samples", [])
                if samples:
                    nvme_ready = True
                    if any(p["irq_delta"] <= 0 for p in samples):
                        irq_delivered = False
                    record("destination", phase="destination read evidence before failure", samples=samples)
                observe_dirty_logging()
                observed = snapshot("destination", "failure observation")
                if observed is not None:
                    ram_fd_preserved = compare_fds(observed) or ram_fd_preserved
            except Exception as diagnostic:
                fd_record("controller", "fd observation unavailable", reason=str(diagnostic))
        for role in ("destination", "source"):
            try:
                stop_qemu(role)
                host.execute(f"systemctl stop vfio-user-spdk-{role}.service", timeout=30)
            except Exception as error:
                diagnostics.append(f"{role}: {error}")
                record(role, phase="cleanup diagnostic", reason=str(error))
            parts = ["=== QMP, SPDK RPC and orchestration ===\n" + "".join(line for peer,line in records if peer == role)]
            for title,filename in (("QEMU VFIO/migration trace","trace.log"), ("QEMU diagnostics","qemu.log"),
                ("SPDK vfio-user controller","spdk.log"), ("Guest NVMe driver and I/O","guest.log")):
                parts.append(f"=== {title} ===\n" + raw(role,filename))
            (result_directory / f"{role}.log").write_text("\n".join(parts))
        def verdict(value):
            return "NOT CONFIRMED" if value is None else "PASS" if value else "FAIL"

        result: list[str] = [f"Result: {'PASS' if passed else 'FAIL'}",
            f"VM migration: {'PASS' if vm_migrated else 'NOT COMPLETED'}",
            f"Destination NVMe reads: {'PASS' if nvme_ready else 'NOT CONFIRMED'}",
            f"CPR guest RAM fd: {'PASS' if ram_fd_preserved else 'NOT CONFIRMED'}",
            f"Destination NVMe IRQ registration: {verdict(irq_registered)}",
            f"Destination NVMe IRQ delivery: {verdict(irq_delivered)}",
            f"Destination IRQ/I/O health: {verdict(False if health_faults_seen else True if passed else None)}"]
        if failure:
            result.append(f"Failure: {failure}")
        result.extend(f"Cleanup diagnostic: {message}" for message in diagnostics)
        (result_directory / "result.log").write_text("\n".join(result) + "\n")
        print("\n".join(result), flush=True)
    assert passed, failure
  '';
}
