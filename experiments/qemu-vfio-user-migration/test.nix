{
  pkgs,
  testutils,
  qemu,
  spdk,
}:
let
  inherit (pkgs) lib;
  guest = import ./guest.nix { inherit pkgs; };
  runtime = "/var/lib/qemu-vfio-user-migration";
  traceEvents = pkgs.writeText "vfio-user-migration-trace-events" ''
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
          "vfio-user-migration-${role}"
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
  name = "qemu-vfio-user-migration";
  inherit qemu;
  experimentDirectory = "experiments/qemu-vfio-user-migration";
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
    from typing import Any

    runtime = "${runtime}"
    monitors = {}
    records = []
    passed, failure = False, ""
    vm_migrated, nvme_ready = False, False
    diagnostics = []
    expected_hash = Path("${guest}/payload.sha256").read_text().strip()
    guest_probe = re.compile(r"VFIO_USER_NVME boot=(\S+) seq=(\d+) state=ready sha256=([0-9a-f]{64})\r?\n")

    def record(role, **fields):
        line = f"[{len(records) + 1}] [{dt.datetime.now(dt.timezone.utc).isoformat()}] [{role}] {json.dumps(fields)}\n"
        records.append((role, line))
        with (result_directory / "migration.log").open("a") as logfile:
            logfile.write(line)

    def raw(role, filename):
        return host.succeed(f"cat {runtime}/{role}/{filename} 2>/dev/null || true")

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
        return [{"boot": m[1], "seq": int(m[2]), "sha256": m[3]}
            for m in guest_probe.finditer(raw(role, "guest.log")) if m[3] == expected_hash]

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
        host.wait_until_succeeds(f"ss -ltn sport = :{port} | grep -q LISTEN", timeout=60)
        monitors[role] = connect_qmp(port)
        # Read complete QMP lines even when large replies span TCP packets.
        monitors[role].sock.setblocking(True)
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
        host.succeed(f"cp ${guest}/payload.raw {runtime}/namespace.raw",
            f"truncate -s 67108864 {runtime}/namespace.raw")
        record("controller", phase="pinned vfio-user migration implementation",
            qemu_revision=Path("${qemu}/share/qemu/experiment-revision").read_text().strip(),
            qemu_patches=Path("${qemu}/share/qemu/experiment-patches").read_text().splitlines(),
            spdk_revision=Path("${spdk}/share/spdk/experiment-revision").read_text().strip(),
            spdk_version="${spdk.version}",
            spdk_patches=Path("${spdk}/share/spdk/experiment-patches").read_text().splitlines())
        assert Path("${spdk}/share/spdk/experiment-patches").read_text().splitlines() == [
            "ef52ff8675a00b9039fc211ba4c67b1d6fd7c4ac",
            "8d4518833f7980935a4513b05f316b4e6ec8057c"]
        backend("source")
        backend("destination")
        launch("source", 4444)
        before = wait_for("source guest reads SPDK NVMe namespace", lambda: probes("source"))[-1]
        record("source", phase="before migration", guest=before,
            status=qmp("source", "query-status"), pci=qmp("source", "query-pci"))
        launch("destination", 4445)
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
        assert qmp("destination", "query-status")["running"]
        after = wait_for("destination guest continues NVMe reads in the same boot", lambda: [
            p for p in probes("destination") if p["boot"] == before["boot"] and p["seq"] >= before["seq"] + 2])[-1]
        nvme_ready = True
        record("destination", phase="migrated NVMe namespace accessible", before=before, after=after,
            pci=qmp("destination", "query-pci"))
        record("controller", phase="native vfio-user device-state transfer evidence",
            source_mig_data_read="vfio_user_mig_data_read" in raw("source", "trace.log"),
            destination_mig_data_write="vfio_user_mig_data_write" in raw("destination", "trace.log"))
        passed = True
    except Exception as error:
        failure = str(error) or type(error).__name__
        record("controller", phase="failure", reason=failure)
    finally:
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
            f"Destination NVMe reads: {'PASS' if nvme_ready else 'NOT CONFIRMED'}"]
        if failure:
            result.append(f"Failure: {failure}")
        result.extend(f"Cleanup diagnostic: {message}" for message in diagnostics)
        (result_directory / "result.log").write_text("\n".join(result) + "\n")
        print("\n".join(result), flush=True)
    assert passed, failure
  '';
}
