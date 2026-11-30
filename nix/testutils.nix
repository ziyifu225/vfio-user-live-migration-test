{ pkgs }:
{
  # Common NixOS host and standard-driver helpers for nested QEMU tests.
  mkQemuTest =
    {
      name,
      qemu,
      experimentDirectory,
      hostConfig ? { },
      testScript,
      memorySize ? 2048,
      cores ? 2,
      globalTimeout ? 1200,
    }:
    pkgs.testers.runNixOSTest {
      inherit name globalTimeout;
      nodes.host = {
        imports = [ hostConfig ];
        virtualisation = { inherit memorySize cores; };
        environment.systemPackages = [ qemu ];
        system.stateVersion = "26.05";
      };
      testScript = ''
        import datetime as dt
        from pathlib import Path
        import socket
        import tempfile
        from test_driver.driver import in_nix_sandbox
        from test_driver.machine.qmp import QMPSession

        if in_nix_sandbox() or host.out_dir != Path.cwd():
            result_directory = host.out_dir
        else:
            repository = next((p for p in (Path.cwd(), *Path.cwd().parents)
                if (p / "${experimentDirectory}" / "test.nix").is_file()), None)
            assert repository is not None, "Run nix run from the repository, or pass --output_directory"
            results = repository / "${experimentDirectory}" / "results"
            results.mkdir(parents=True, exist_ok=True)
            result_directory = Path(tempfile.mkdtemp(
                prefix=dt.datetime.now().strftime("%Y%m%d-%H%M%S-"), dir=results))
        result_directory.mkdir(parents=True, exist_ok=True)
        print(f"Integration logs: {result_directory}", flush=True)

        host.start()
        host.wait_for_unit("multi-user.target")
        assert host.qmp_client is not None

        def connect_qmp(guest_port):
            # Allocate a loopback forwarding port and use the test driver's
            # own QMP implementation for the nested QEMU monitor.
            assert host.qmp_client is not None
            host.wait_until_succeeds("ip -4 addr show dev eth0 | grep -q 'inet '", timeout=60)
            with socket.socket() as reservation:
                reservation.bind(("127.0.0.1", 0))
                host_port = reservation.getsockname()[1]
            response = host.qmp_client.send("human-monitor-command", {
                "command-line": f"hostfwd_add tcp:127.0.0.1:{host_port}-:{guest_port}"})
            assert response["return"] == "", response
            connection = socket.create_connection(("127.0.0.1", host_port), timeout=10)
            connection.settimeout(None)
            return QMPSession(connection)
      ''
      + testScript;
    };
}
