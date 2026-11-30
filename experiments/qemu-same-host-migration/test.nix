{
  pkgs,
  testutils,
  qemu,
  guest,
}:
let
  inherit (pkgs) lib;
  models = {
    block = "usb-storage";
    hid = "usb-kbd";
    serial = "usb-serial";
    net = "usb-net";
  };
  # The device stays on this outer host port across unplug/replug. Inner QEMUs
  # select it using usb-host's hostbus/hostport, not a changing device address.
  mkDeviceProperties =
    device:
    let
      kind = device.type;
      extra = {
        block = {
          drive = "payload";
        };
        hid = { };
        serial = {
          chardev = "serial-backend";
          # The null backend does not signal OPENED. USB presence is controlled
          # explicitly by device_del/device_add, independently of the chardev.
          always-plugged = true;
        };
        net = {
          netdev = "net-backend";
          mac = "52:54:00:12:34:99";
        };
      };
    in
    {
      driver = models.${kind};
      id = "simulated-${kind}";
      serial = "integration-${kind}";
      bus = "simulated-xhci.0";
      port = toString device.usbPort;
    }
    // extra.${kind};
  mkBackend =
    kind:
    {
      block = [
        "-blockdev driver=raw,node-name=payload,read-only=on,file.driver=file,file.filename=${guest}/storage.raw"
      ];
      hid = [ ];
      serial = [ "-chardev null,id=serial-backend" ];
      net = [ "-netdev user,id=net-backend,net=10.0.3.0/24,restrict=on" ];
    }
    .${kind};
  deviceTypes = [
    "block"
    "hid"
    "serial"
    "net"
  ];
  runtime = "/run/qemu-same-host-migration";
  traceEvents = pkgs.writeText "usb-migration-trace-events" ''
    usb_port_*
    usb_host_*
    usb_xhci_port_reset
    usb_xhci_port_link
    usb_msd_reset
    migrate_set_state
    vmstate_save
    vmstate_load
    vmstate_load_state
  '';
  mkQemuService = role: port: {
    serviceConfig = {
      Type = "exec";
      EnvironmentFile = "${runtime}/%i/device.env";
      StandardOutput = "null";
      StandardError = "file:${runtime}/%i/${role}.stderr";
      TimeoutStopSec = 10;
      ExecStart = lib.escapeShellArgs (
        [
          "${qemu}/bin/qemu-system-x86_64"
          "-name"
          "qemu-same-host-migration-%i-${role}"
          "-machine"
          "pc-q35-11.1"
          "-accel"
          "tcg"
          "-cpu"
          "max"
          "-m"
          "256"
          "-smp"
          "1"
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
          "console=ttyS0,115200 panic=-1 rdinit=/init nokaslr experiment.kind=%i"
          "-serial"
          "file:${runtime}/%i/${role}.serial"
          "-qmp"
          "tcp:0.0.0.0:${toString port},server=on,wait=off"
          "-D"
          "${runtime}/%i/${role}.trace"
          "-trace"
          "events=${traceEvents}"
          "-device"
          "qemu-xhci,id=xhci,bus=pcie.0,addr=0x5"
          "-device"
          "usb-host,id=target,bus=xhci.0,port=1,hostbus=\${USB_BUS},hostport=\${USB_PORT},vendorid=0x\${USB_VENDOR},productid=0x\${USB_PRODUCT}"
        ]
        ++ lib.optionals (role == "destination") [
          "-S"
          "-incoming"
          "defer"
        ]
      );
    };
  };
  fixtures = lib.genAttrs deviceTypes (
    type:
    mkDeviceProperties {
      inherit type;
      usbPort = 1;
    }
  );
in
testutils.mkQemuTest {
  name = "qemu-same-host-migration";
  inherit qemu;
  experimentDirectory = "experiments/qemu-same-host-migration";
  hostConfig = {
    virtualisation.qemu.options = [
      "-device qemu-xhci,id=simulated-xhci,addr=0x10"
    ]
    ++ lib.concatMap mkBackend deviceTypes;
    # Keep host class drivers from claiming the fixture; the nested guest
    # loads those drivers after usb-host has claimed the device through libusb.
    boot.blacklistedKernelModules = [
      "usb_storage"
      "uas"
      "usbhid"
      "ftdi_sio"
      "cdc_ether"
      "cdc_subset"
      "rndis_host"
    ];
    environment.systemPackages = [ pkgs.usbutils ];
    networking.firewall.allowedTCPPorts = [
      4444
      4445
    ];
    systemd.services."qemu-same-host-migration-source@" = mkQemuService "source" 4444;
    systemd.services."qemu-same-host-migration-destination@" = mkQemuService "destination" 4445;
  };
  testScript = ''
    import json
    import re
    import shlex
    from typing import Any

    device_order = json.loads(r"""${builtins.toJSON deviceTypes}""")
    fixtures = json.loads(r"""${builtins.toJSON fixtures}""")
    models = json.loads(r"""${builtins.toJSON models}""")
    probe_pattern = re.compile(
        r"INTEGRATION_USB kind=(\w+) boot=(\S+) seq=(\d+) state=(present|absent)"
        r"(?: devnum=(\d+) config=(\d+))?\r?\n")

    def run_device(kind):
        assert host.qmp_client is not None
        outer_monitor = host.qmp_client
        runtime = f"${runtime}/{kind}"
        output = result_directory / kind
        output.mkdir(parents=True, exist_ok=True)
        records = []
        monitors = {}
        cleanup_diagnostics = []
        observation_diagnostics = []
        completed = {"migration": False, "disconnect": False, "reconnect": False}
        passed, failure = False, ""
        fixture = fixtures[kind]

        def unit(role):
            return f"qemu-same-host-migration-{role}@{kind}.service"

        def record(role, **data):
            line = f"[{len(records) + 1}] [{dt.datetime.now(dt.timezone.utc).isoformat()}] [{role}] {json.dumps(data)}\n"
            records.append((role, line))
            with (output / "migration.log").open("a") as logfile:
                logfile.write(line)

        def read_log(role, suffix):
            return host.succeed(f"cat {runtime}/{role}.{suffix} 2>/dev/null || true")

        def qmp(role, command, arguments=None):
            record(role, command=command, arguments=arguments)
            monitor = monitors[role]
            value = monitor.send(command, arguments or {})["return"]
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
                for role in monitors:
                    host.succeed(f"systemctl is-active --quiet {unit(role)}")
                found = predicate()
                return bool(found)

            with host.nested(description):
                retry(ready, 180)
            record("controller", phase=description)
            return found

        def probes(role, state, since=0):
            return [{"boot": m[2], "seq": int(m[3]), "devnum": int(m[5]) if m[5] else None}
                for m in probe_pattern.finditer(read_log(role, "serial")[since:])
                if m[1] == kind and m[4] == state and (state == "absent" or int(m[6] or 0) > 0)]

        def observe(description, action, default=None):
            try:
                value = action()
                record("observer", phase=description, status="recorded")
                return value
            except Exception as error:
                message = str(error) or type(error).__name__
                observation_diagnostics.append(f"{description}: {message}")
                record("observer", phase=description, status="observation unavailable", reason=message)
                return default

        def function_ready(role, probe):
            text = read_log(role, "serial")
            if kind == "block":
                expected = Path("${guest}/storage.sha256").read_text().strip()
                pattern = re.compile(r"INTEGRATION_STORAGE boot=(\S+) seq=(\d+) sha256=([0-9a-f]{64})")
                return any(m[1] == probe["boot"] and int(m[2]) >= probe["seq"] and m[3] == expected
                    for m in pattern.finditer(text))
            pattern = re.compile(r"INTEGRATION_FUNCTION kind=(\w+) boot=(\S+) seq=(\d+) status=ready")
            return any(m[1] == kind and m[2] == probe["boot"] and int(m[3]) >= probe["seq"]
                for m in pattern.finditer(text))

        def snapshot(role, phase):
            status = qmp(role, "query-status")
            record(role, phase=phase, status=status, migration=qmp(role, "query-migrate"),
                usb=qmp(role, "human-monitor-command", {"command-line": "info usb"}))
            return status

        def launch(role, port):
            host.succeed(f"systemctl start {unit(role)}")
            host.wait_until_succeeds(f"ss -ltn sport = :{port} | grep -q LISTEN", timeout=60)
            monitors[role] = connect_qmp(port)
            command = host.succeed(f"systemctl show -p ExecStart --value {unit(role)}")
            record(role, phase="systemd service started", command=command)
            assert qmp(role, "query-version")["qemu"] == {"major": 11, "minor": 1, "micro": 3}

        def usb_match():
            return f"grep -l '^integration-{kind}$' /sys/bus/usb/devices/*/serial 2>/dev/null"

        def remove_fixture(phase):
            assert host.qmp_client is not None
            children: Any = outer_monitor.send("qom-list", {"path": "/machine/peripheral"})["return"]
            if any(child["name"] == fixture["id"] for child in children):
                response = outer_monitor.send("device_del", {"id": fixture["id"]})
                host.wait_for_qmp_event(lambda e: e.get("event") == "DEVICE_DELETED" and
                    e.get("data", {}).get("device") == fixture["id"])
                record("simulator", phase=phase, command="device_del", response=response)
            host.wait_until_succeeds("! " + usb_match(), timeout=60)
            record("simulator", phase="fixture absent from host; controller port released")

        def stop_qemu(role):
            monitor = monitors.pop(role, None)
            try:
                if monitor is not None:
                    # QEMU can close its TCP monitor before the forwarded reply
                    # arrives. Confirm quit by the service's exit, not a QMP reply.
                    record(role, command="quit", confirmation="systemd service exit")
                    monitor.writer.write(json.dumps({"execute": "quit"}) + "\n")
                    monitor.writer.flush()
                    host.wait_until_succeeds(f"! systemctl is-active --quiet {unit(role)}", timeout=30)
            finally:
                if monitor is not None:
                    monitor.close()
                host.succeed(f"systemctl stop {unit(role)}")
            assert host.succeed(f"systemctl show -p ExecMainStatus --value {unit(role)}").strip() == "0"
            record(role, phase="service exited successfully")

        def cleanup_case():
            def report(role, message):
                cleanup_diagnostics.append(f"{role}: {message}")
                record(role, phase="cleanup diagnostic", reason=message)

            for role in ("destination", "source"):
                try:
                    stop_qemu(role)
                except Exception as error:
                    report(role, str(error) or type(error).__name__)
                    try:
                        status, text = host.execute(f"systemctl stop {unit(role)}", timeout=30)
                        if status != 0:
                            report(role, f"fallback stop returned {status}: {text.strip()}")
                    except Exception as error:
                        report(role, f"fallback stop: {error}")
            try:
                remove_fixture("cleanup before the next device")
            except Exception as error:
                report("simulator", str(error) or type(error).__name__)
            try:
                status, text = host.execute("pgrep -f '^/nix/store/[^ ]+/bin/qemu-system-x86_64 -name qemu-same-host-migration-'")
                if status == 0:
                    report("controller", "nested QEMU process still running")
                elif status != 1:
                    report("controller", f"process check returned {status}: {text.strip()}")
            except Exception as error:
                report("controller", f"process check: {error}")

        with subtest(f"same-host migration: {kind}"):
            try:
                record("simulator", phase="prepare selected USB fixture", command="device_add", arguments=fixture)
                response = outer_monitor.send("device_add", fixture)
                record("simulator", response=response)
                assert Path("${qemu}/share/qemu/experiment-revision").read_text().strip() == "005c61c0ef6f6ae615283440b4bb7be51b2c6ddd"
                host.wait_until_succeeds(usb_match(), timeout=60)
                devices = host.succeed(usb_match()).splitlines()
                assert len(devices) == 1, devices
                path = str(Path(devices[0]).parent)
                bus = host.succeed(f"cat {path}/busnum").strip()
                port = Path(path).name.split("-", 1)[1]
                vendor = host.succeed(f"cat {path}/idVendor").strip()
                product = host.succeed(f"cat {path}/idProduct").strip()
                environment = f"USB_BUS={bus}\nUSB_PORT={port}\nUSB_VENDOR={vendor}\nUSB_PRODUCT={product}\n"
                host.succeed(f"mkdir -p {runtime}")
                host.succeed(f"printf %s {shlex.quote(environment)} > {runtime}/device.env")
                record("controller", phase="selected NixOS-emulated USB fixture", bus=bus, port=port,
                    vendor=vendor, product=product)

                launch("source", 4444)
                before = wait_for("source guest configured USB", lambda: probes("source", "present"))[-1]
                wait_for("source device function ready", lambda: function_ready("source", before))
                assert all(event in read_log("source", "trace") for event in (
                    "usb_host_open_success", "usb_host_set_config"))
                snapshot("source", "before migration")
                launch("destination", 4445)
                uri = f"unix:{runtime}/migration.sock"
                qmp("destination", "migrate-incoming", {"uri": uri})
                host.wait_until_succeeds(f"test -S {runtime}/migration.sock", timeout=60)
                qmp("source", "migrate", {"uri": uri})

                def migrated():
                    value = qmp("source", "query-migrate")
                    assert value.get("status") not in ("failed", "cancelled"), value
                    return value.get("status") == "completed"

                wait_for("VM migration completed", migrated)
                assert snapshot("source", "after migration")["status"] == "postmigrate"
                wait_for("destination received migration", lambda:
                    qmp("destination", "query-migrate").get("status") == "completed")
                assert not snapshot("destination", "before handoff")["running"]
                assert "usb_host_open_success" not in read_log("destination", "trace")
                completed["migration"] = True
                stop_qemu("source")
                record("controller", phase="source exited; libusb device released")

                record("simulator", phase="SIMULATION: outer host USB unplug", command="device_del", id=f"simulated-{kind}")
                observe("simulated unplug", lambda: remove_fixture("DEVICE_DELETED during simulated unplug"))
                qmp("destination", "cont")

                def guest_disconnected():
                    absent = [p for p in probes("destination", "absent")
                        if p["boot"] == before["boot"] and p["seq"] > before["seq"]]
                    return absent if "USB disconnect" in read_log("destination", "serial") else []

                absent = observe("guest USB disconnect and absence", lambda:
                    wait_for("guest observed USB disconnect and absence", guest_disconnected), default=[])
                completed["disconnect"] = bool(absent)
                trace_before = len(read_log("destination", "trace"))
                record("simulator", phase="SIMULATION: outer host USB replug", command="device_add", arguments=fixture)
                response = observe("simulated replug", lambda: outer_monitor.send("device_add", fixture))
                observe("host USB enumeration", lambda: host.wait_until_succeeds(usb_match(), timeout=60))
                record("simulator", phase="replug command response", response=response)
                destination_offset = len(read_log("destination", "serial"))
                after = wait_for("destination guest has a configured USB device in the same boot", lambda: [
                    p for p in probes("destination", "present", since=destination_offset) if p["boot"] == before["boot"]
                    and p["seq"] > before["seq"]])[-1]
                completed["reconnect"] = after["devnum"] != before["devnum"]
                wait_for("destination device function ready", lambda: function_ready("destination", after))
                wait_for("guest continues running on destination", lambda: [
                    p for p in probes("destination", "present", since=destination_offset) if p["boot"] == after["boot"]
                    and p["devnum"] == after["devnum"] and p["seq"] >= after["seq"] + 2])
                trace = read_log("destination", "trace")
                record("observer", phase="USB removal and reconnection evidence", before=before, after=after,
                    disconnect_observed=completed["disconnect"], new_usb_address=completed["reconnect"],
                    detach_trace="usb_port_detach" in trace, fresh_attach_trace="usb_port_attach" in trace[trace_before:],
                    libusb_open_trace="usb_host_open_success" in trace, configuration_trace="usb_host_set_config" in trace)
                assert snapshot("destination", "after reconnect procedure")["running"]
                record("controller", phase="PASS: migration completed; destination running and device ready")
                passed = True
            except Exception as error:
                failure = str(error) or type(error).__name__
                record("controller", phase="failure", reason=failure)
            except KeyboardInterrupt:
                failure = "Interrupted"
                record("controller", phase="failure", reason=failure)
                raise
            finally:
                cleanup_case()
                for role in ("destination", "source"):
                    parts = ["=== QMP and orchestration ===\n" + "".join(line for peer, line in records if peer == role)]
                    for title, suffix in (("USB and migration trace", "trace"),
                        ("QEMU diagnostics", "stderr"), ("Guest kernel and USB observations", "serial")):
                        parts.append(f"=== {title} ===\n" + read_log(role, suffix))
                    (output / f"{role}.log").write_text("\n".join(parts))
                lines = [f"Result: {'PASS' if passed else 'FAIL'}", f"Device: {kind} ({models[kind]})",
                    "Passthrough: usb-host / libusb, backed by the outer VM's emulated USB device",
                    "Reconnect: simulated on outer host; destination usb-host rescans automatically",
                    f"VM migration: {'PASS' if completed['migration'] else 'NOT COMPLETED'}",
                    f"Guest USB disconnect observation: {'observed' if completed['disconnect'] else 'NOT OBSERVED'}",
                    f"New USB device number observation: {'observed' if completed['reconnect'] else 'NOT OBSERVED'}"]
                if passed:
                    lines.append("Device function: ready on source and destination")
                    if kind == "block":
                        lines.append("Read-only storage payload: verified on source and destination")
                if failure:
                    lines.append(f"Failure: {failure}")
                lines.extend(f"Observation diagnostic: {message}" for message in observation_diagnostics)
                lines.extend(f"Cleanup diagnostic: {message}" for message in cleanup_diagnostics)
                result = "\n".join(lines) + "\n"
                (output / "result.log").write_text(result)
                print(result, flush=True)
            assert passed, failure

    outcomes = {kind: "NOT RUN" for kind in device_order}
    failures = {}

    def write_summary():
        overall = "RUNNING" if "NOT RUN" in outcomes.values() else (
            "PASS" if all(value == "PASS" for value in outcomes.values()) else "FAIL")
        summary = ["Experiment: qemu-same-host-migration", f"Result: {overall}"]
        summary.extend(f"{kind}: {outcomes[kind]}" for kind in device_order)
        (result_directory / "result.log").write_text("\n".join(summary) + "\n")
        return "\n".join(summary)

    write_summary()
    for kind in device_order:
        try:
            run_device(kind)
            outcomes[kind] = "PASS"
        except Exception as error:
            outcomes[kind] = "FAIL"
            failures[kind] = str(error)
        finally:
            summary = write_summary()
    print(summary, flush=True)
    assert all(value == "PASS" for value in outcomes.values()), failures
  '';
}
