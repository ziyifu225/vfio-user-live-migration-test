{
  pkgs,
  testutils,
  qemu,
  spdk,
}:
let
  inherit (pkgs) lib;
  guest = import ./guest.nix { inherit pkgs; };
  runtime = "/var/lib/qemu-vfio-user-stop-and-copy";
  traceEvents = pkgs.writeText "vfio-user-stop-and-copy-trace-events" ''
    ram_stop_and_copy_setup
    ram_save_complete
    migration_bitmap_sync_start
    vfio_device_dirty_tracking_start
    vfio_vmstate_change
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
          "vfio-user-stop-and-copy-${role}"
          "-machine"
          "pc-q35-11.1,memory-backend=ram"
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
        ]
      );
      StandardOutput = "null";
      StandardError = "file:${runtime}/${role}/qemu.log";
      TimeoutStopSec = 15;
    };
  };
in
testutils.mkQemuTest {
  name = "qemu-vfio-user-stop-and-copy";
  inherit qemu;
  experimentDirectory = "experiments/qemu-vfio-user-stop-and-copy";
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
    import hashlib
    import re
    import shlex
    from typing import Any

    runtime = "${runtime}"
    monitors = {}
    records = []
    passed, failure = False, ""
    vm_migrated, nvme_ready = False, False
    full_ram, dirty_skipped, device_transferred = False, False, False
    diagnostics = []
    namespace_size = 64 * 1024
    storage_transferred, source_exited = False, False
    expected_hash = Path("${guest}/payload.sha256").read_text().strip()
    guest_probe = re.compile(r"VFIO_USER_NVME boot=(\S+) seq=(\d+) state=ready sha256=([0-9a-f]{64}) marker=([0-9a-f]{64})\r?\n")

    def record(role, **fields):
        line = f"[{len(records) + 1}] [{dt.datetime.now(dt.timezone.utc).isoformat()}] [{role}] {json.dumps(fields)}\n"
        records.append((role, line))
        with (result_directory / "migration.log").open("a") as logfile:
            logfile.write(line)

    def raw(role, filename):
        path = shlex.quote(f"{runtime}/{role}/{filename}")
        # Read a bounded snapshot while the backend may still append diagnostics.
        return host.succeed(f'test ! -f {path} || head -c "$(stat -c %s {path})" -- {path}')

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
            value = {key: value[key] for key in ("status", "error-desc", "blocked-reasons", "ram", "downtime", "total-time") if key in value}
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

    def probes(role, since=0):
        observations = []
        for m in guest_probe.finditer(raw(role, "guest.log")[since:]):
            marker = hashlib.sha256(
                f"SPDK namespace migration marker boot={m[1]}\n".encode().ljust(4096, b"\x00")).hexdigest()
            if m[3] == expected_hash and m[4] == marker:
                observations.append({"boot": m[1], "seq": int(m[2]), "sha256": m[3], "marker": m[4]})
        return observations

    def storage_identity(role, phase):
        filename = f"{runtime}/{role}/namespace.raw"
        bdevs = json.loads(rpc(role, "bdev_get_bdevs -b NvmeData"))
        assert len(bdevs) == 1 and bdevs[0]["driver_specific"]["aio"]["filename"] == filename, bdevs
        pid = host.succeed(f"systemctl show -p MainPID --value vfio-user-spdk-{role}.service").strip()
        observer = """
    import hashlib, json, pathlib, sys
    path = pathlib.Path(sys.argv[2])
    status = path.stat()
    handles, namespaces = [], set()
    for fd in pathlib.Path('/proc/' + sys.argv[1] + '/fd').iterdir():
        try:
            opened = fd.stat()
            target = str(fd.readlink())
            if target.endswith('/namespace.raw'):
                namespaces.add(target)
            if (opened.st_dev, opened.st_ino) == (status.st_dev, status.st_ino):
                handles.append(int(fd.name))
        except FileNotFoundError:
            pass
    with path.open('rb') as image:
        digest = hashlib.file_digest(image, 'sha256').hexdigest()
    print(json.dumps({'path': str(path), 'device': status.st_dev,
        'inode': status.st_ino, 'size': status.st_size,
        'sha256': digest, 'backend_fds': sorted(handles),
        'namespace_files': sorted(namespaces)}))
    """
        data = json.loads(host.succeed(
            f"${pkgs.python3}/bin/python3 -c {shlex.quote(observer)} {pid} {shlex.quote(filename)}"))
        assert data["size"] == namespace_size and data["backend_fds"], data
        assert data["namespace_files"] == [filename], data
        record(role, phase=phase, storage=data)
        return data

    def storage_key(entry):
        return (entry["device"], entry["inode"])


    def observe_dirty_logging():
        trace = raw("source", "trace.log")
        evidence = {
            "full_copy_setup": "ram_stop_and_copy_setup" in trace,
            "migration_bitmap_sync": "migration_bitmap_sync_start" in trace,
            "vfio_dma_logging_start": "vfio_device_dirty_tracking_start" in trace
                or "dirty pages: started logging" in raw("source", "spdk.log"),
            "vfio_dma_logging_report": "vfio_user_dma_logging_report" in trace
                or "vfio_user_dma_logging_report" in raw("source", "qemu.log"),
        }
        record("controller", phase="stop-and-copy dirty-log evidence", **evidence)
        return evidence["full_copy_setup"] and not any(evidence[key] for key in (
            "migration_bitmap_sync", "vfio_dma_logging_start", "vfio_dma_logging_report"))

    def check_destination_health():
        backend = raw("destination", "spdk.log")
        guest_log = raw("destination", "guest.log")
        assert not re.search(r"no fd for interrupt|failed to trigger interrupt|invalid SET_IRQS", backend, re.I), \
            "Destination SPDK interrupt notification failed"
        assert not re.search(r"completion polled|\bnvme\S*.*(?:timeout|reset|I/O error)|I/O error.*nvme|VFIO_USER_NVME .*state=io-error", guest_log, re.I), \
            "Destination NVMe timeout, polling fallback, reset or I/O error"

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
        rpc(role, f"bdev_aio_create {runtime}/{role}/namespace.raw NvmeData 512")
        rpc(role, "nvmf_create_subsystem nqn.2026-11.io.experiment:vm -a -s VFIOUSER0001")
        rpc(role, "nvmf_subsystem_add_ns nqn.2026-11.io.experiment:vm NvmeData")
        rpc(role, f"nvmf_subsystem_add_listener nqn.2026-11.io.experiment:vm -t VFIOUSER -a {runtime}/{role}/endpoint -s 0")
        host.wait_until_succeeds(f"test -S {runtime}/{role}/endpoint/cntrl", timeout=60)

    def launch(role, port):
        host.succeed(f"systemctl start vfio-user-qemu-{role}.service")
        host.wait_until_succeeds(f"ss -ltn sport = :{port} | grep -q LISTEN", timeout=60)
        monitors[role] = connect_qmp(port)
        # Read complete QMP lines even when large replies span TCP packets.
        monitors[role].sock.settimeout(30)
        assert qmp(role, "query-version")["qemu"] == {"major": 11, "minor": 1, "micro": 3}
        record(role, phase="QEMU service started", command=host.succeed(
            f"systemctl show -p ExecStart --value vfio-user-qemu-{role}.service"))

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
        host.succeed(f"mkdir -p {runtime}/source {runtime}/destination",
            f"cp --reflink=never ${guest}/payload.raw {runtime}/source/namespace.raw",
            f"truncate -s {namespace_size} {runtime}/source/namespace.raw")
        initializer = "import pathlib,sys; p=pathlib.Path(sys.argv[1]); p.write_bytes(bytes([0xa5]) * int(sys.argv[2]))"
        host.succeed(f"${pkgs.python3}/bin/python3 -c {shlex.quote(initializer)} {runtime}/destination/namespace.raw {namespace_size}")
        record("controller", phase="pinned vfio-user migration implementation",
            qemu_revision=Path("${qemu}/share/qemu/experiment-revision").read_text().strip(),
            qemu_patches=Path("${qemu}/share/qemu/experiment-patches").read_text().splitlines(),
            spdk_revision=Path("${spdk}/share/spdk/experiment-revision").read_text().strip(),
            spdk_version="${spdk.version}",
            spdk_patches=Path("${spdk}/share/spdk/experiment-patches").read_text().splitlines())
        assert Path("${spdk}/share/spdk/experiment-patches").read_text().splitlines() == [
            "ef52ff8675a00b9039fc211ba4c67b1d6fd7c4ac",
            "0001-spdk-vfio-user-full-namespace.patch"]
        qemu_patches = Path("${qemu}/share/qemu/experiment-patches").read_text().splitlines()
        assert qemu_patches[-2:] == ["0001-paused-full-ram-skip-dirty-log.patch",
            "0002-vfio-user-normalize-migration-data-fd.patch"], qemu_patches
        backend("source")
        backend("destination")
        initial_storage = {role: storage_identity(role, "namespace before guest writes")
            for role in ("source", "destination")}
        assert storage_key(initial_storage["source"]) != storage_key(initial_storage["destination"]), initial_storage
        assert initial_storage["source"]["sha256"] != initial_storage["destination"]["sha256"], initial_storage
        record("controller", phase="independent namespace negative control", storage=initial_storage)
        launch("source", 4444)
        before = wait_for("source guest reads SPDK NVMe namespace", lambda: probes("source"))[-1]
        record("source", phase="before migration", guest=before,
            status=qmp("source", "query-status"), pci=qmp("source", "query-pci"))
        written_storage = storage_identity("source", "namespace after guest runtime write")
        assert written_storage["sha256"] != initial_storage["source"]["sha256"], written_storage
        assert written_storage["sha256"] != initial_storage["destination"]["sha256"], written_storage
        launch("destination", 4445)
        for role in ("source", "destination"):
            assert qmp(role, "query-migrate-parameters")["mode"] == "normal"
            capabilities = {item["capability"]: item["state"]
                for item in qmp(role, "query-migrate-capabilities")}
            assert not capabilities["postcopy-ram"]
            assert not capabilities["x-ignore-shared"]
        qmp("source", "migrate-set-capabilities", {"capabilities": [
            {"capability": "x-stop-and-copy", "state": True}]})
        assert any(item["capability"] == "x-stop-and-copy" and item["state"]
            for item in qmp("source", "query-migrate-capabilities"))
        qmp("source", "stop")
        assert qmp("source", "query-status")["status"] == "paused"
        assert re.search(r"vfio_vmstate_change .*running 0 reason paused device state STOP\b",
            raw("source", "trace.log")), "Source VFIO device did not enter STOP before RAM copy"
        before = probes("source")[-1]
        record("source", phase="source paused and VFIO DMA stopped before full RAM copy", guest=before)
        uri = f"unix:{runtime}/migration.sock"
        qmp("destination", "migrate-incoming", {"uri": uri})
        host.wait_until_succeeds(f"test -S {runtime}/migration.sock", timeout=60)
        qmp("source", "migrate", {"uri": uri})

        def migrated():
            state = qmp("source", "query-migrate")
            assert state.get("status") not in ("failed", "cancelled"), state
            return state.get("status") == "completed"

        wait_for("outgoing migration completed", migrated)
        assert qmp("source", "query-status")["status"] == "postmigrate"
        wait_for("incoming migration completed", lambda: qmp("destination", "query-migrate").get("status") == "completed")
        vm_migrated = True
        assert qmp("destination", "query-status")["status"] == "paused"
        ram = qmp("source", "query-migrate")["ram"]
        represented = (ram["normal"] + ram["duplicate"]) * ram["page-size"]
        assert ram["total"] >= 256 * 1024 * 1024 and ram["remaining"] == 0, ram
        assert ram["normal-bytes"] > 0 and represented >= ram["total"], ram
        # migrate_init() initializes this counter to 1 in the pinned QEMU.
        assert ram["dirty-sync-count"] == 1 and ram["postcopy-requests"] == 0, ram
        assert ram["precopy-bytes"] == 0 and ram["postcopy-bytes"] == 0, ram
        full_ram = True
        dirty_skipped = observe_dirty_logging()
        assert dirty_skipped, "Migration dirty logging was not skipped"
        source_sizes = [int(size) for size in re.findall(r"vfio_user_mig_data_read\s+size (\d+)", raw("source", "trace.log"))]
        destination_sizes = [int(size) for size in re.findall(r"vfio_user_mig_data_write\s+size (\d+)", raw("destination", "trace.log"))]
        assert sum(source_sizes) == sum(destination_sizes) == namespace_size + 45056, (source_sizes, destination_sizes)
        device_transferred = True
        record("controller", phase="full RAM and native device-state transfer verified",
            ram=ram, source_state_bytes=sum(source_sizes), destination_state_bytes=sum(destination_sizes))
        final_source_storage = storage_identity("source", "source namespace after transfer")
        assert storage_key(final_source_storage) == storage_key(initial_storage["source"]), final_source_storage
        assert final_source_storage["sha256"] == written_storage["sha256"], final_source_storage
        stop_qemu("source")
        host.succeed("systemctl stop vfio-user-spdk-source.service")
        host.succeed("test $(systemctl show -p MainPID --value vfio-user-qemu-source.service) = 0",
            "test $(systemctl show -p MainPID --value vfio-user-spdk-source.service) = 0")
        source_exited = True
        record("controller", phase="source QEMU and SPDK exited before destination I/O validation")
        destination_offset = len(raw("destination", "guest.log"))
        qmp("destination", "cont")
        assert qmp("destination", "query-status")["running"]

        def continued_reads():
            check_destination_health()
            return [p for p in probes("destination", since=destination_offset)
                if p["boot"] == before["boot"] and p["seq"] >= before["seq"] + 2]

        after = wait_for("destination guest continues NVMe reads in the same boot", continued_reads)[-1]
        check_destination_health()
        nvme_ready = True
        record("destination", phase="migrated NVMe namespace accessible", before=before, after=after,
            pci=qmp("destination", "query-pci"))
        record("controller", phase="native vfio-user device-state transfer evidence",
            source_mig_data_read="vfio_user_mig_data_read" in raw("source", "trace.log"),
            destination_mig_data_write="vfio_user_mig_data_write" in raw("destination", "trace.log"))
        final_destination_storage = storage_identity("destination", "restored independent namespace after guest reads")
        assert storage_key(final_destination_storage) == storage_key(initial_storage["destination"]), final_destination_storage
        assert final_destination_storage["sha256"] == written_storage["sha256"], final_destination_storage
        assert final_destination_storage["sha256"] != initial_storage["destination"]["sha256"], final_destination_storage
        assert "VFIO_USER_NVME_MARKER_WRITTEN" not in raw("destination", "guest.log"), "Destination rewrote the source marker"
        assert f"vfio-user namespace saved nsid=1 bytes={namespace_size}" in raw("source", "spdk.log")
        assert f"vfio-user namespace restored nsid=1 bytes={namespace_size}" in raw("destination", "spdk.log")
        storage_transferred = True
        record("controller", phase="complete namespace restored through vfio-user migration",
            initial=initial_storage, source=written_storage, destination=final_destination_storage)
        passed = True
    except Exception as error:
        failure = str(error) or type(error).__name__
        record("controller", phase="failure", reason=failure)
    finally:
        try:
            dirty_skipped = observe_dirty_logging()
        except Exception as error:
            diagnostics.append(f"dirty-log observation: {error}")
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
        result: list[str] = [f"Result: {'PASS' if passed else 'FAIL'}",
            f"VM migration: {'PASS' if vm_migrated else 'NOT COMPLETED'}",
            "Migration mode: normal (stopped-source full RAM copy)",
            f"Full RAM transferred: {'PASS' if full_ram else 'NOT CONFIRMED'}",
            f"Migration dirty logging skipped: {'PASS' if dirty_skipped else 'NOT CONFIRMED'}",
            f"Native device-state transfer: {'PASS' if device_transferred else 'NOT CONFIRMED'}",
            f"Full independent namespace transfer: {'PASS' if storage_transferred else 'NOT CONFIRMED'}",
            f"Source QEMU and SPDK exited: {'PASS' if source_exited else 'NOT CONFIRMED'}",
            f"Destination NVMe reads: {'PASS' if nvme_ready else 'NOT CONFIRMED'}"]
        if failure:
            result.append(f"Failure: {failure}")
        result.extend(f"Cleanup diagnostic: {message}" for message in diagnostics)
        (result_directory / "result.log").write_text("\n".join(result) + "\n")
        print("\n".join(result), flush=True)
    assert passed, failure
  '';
}
