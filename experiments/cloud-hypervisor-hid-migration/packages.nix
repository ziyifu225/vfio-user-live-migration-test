{
  pkgs,
  cloudHypervisorSource,
  protocolSource,
  hidSource,
}:
let
  chvRevision = "96bd3afd6d618102dcd4ca4782276468bb62f3ab";
  protocolRevision = "9bbfb58eda399c2eb58a794ba1e97d862cdf2ace";
  hidRevision = "4ee643fc020b23a2287c893406c4acbbdabf41ad";
  protocol =
    pkgs.runCommand "vfio-user-pr156-source"
      {
        nativeBuildInputs = [
          pkgs.python3
          pkgs.patch
        ];
      }
      ''
        cp -r ${
          assert protocolSource.rev == protocolRevision;
          protocolSource
        }/. "$out"
        chmod -R u+w "$out"
        cd "$out"
        # The archived PR predates this fork's coverage score. Apply all its
        # vfio-user changes, leaving the unrelated coverage threshold intact.
        python3 - <<'PY'
        from pathlib import Path
        text = Path("vfio-user/draft-pr/pr-156.patch").read_text()
        parts = text.split("diff --git ")[1:]
        Path("protocol.patch").write_text("".join("diff --git " + part
            for part in parts if part.startswith("a/vfio-user/")))
        for member in ("vfio-user", "vfio-bindings", "vfio-ioctls"):
            path = Path(member) / "Cargo.toml"
            path.write_text(path.read_text().replace("[package]", '[package]\nworkspace = ".."', 1))
        PY
        patch --batch -p1 --fuzz=1 < protocol.patch
        cp ${./locks/protocol.lock} Cargo.lock
      '';
  withProtocol =
    name: source: lock:
    pkgs.runCommand name { nativeBuildInputs = [ pkgs.python3 ]; } ''
      cp -r ${source}/. "$out"
      chmod -R u+w "$out"
      cp -r ${protocol} "$out/vfio-protocol"
      cd "$out"
      cat >> "$out/Cargo.toml" <<'TOML'

      [patch.crates-io]
      vfio_user = { path = "vfio-protocol/vfio-user" }
      vfio-bindings = { path = "vfio-protocol/vfio-bindings" }
      TOML
      python3 - <<'PY'
      from pathlib import Path
      path = Path("Cargo.toml")
      path.write_text(path.read_text().replace('vfio-bindings = { version = "0.6.2",',
          'vfio-bindings = { version = "0.7.0",'))
      PY
      cp ${lock} "$out/Cargo.lock"
    '';
  audit = ''
    cargo metadata --offline --locked --format-version 1 > cargo-metadata.json
    python3 - <<'PY'
    import hashlib, json
    from pathlib import Path
    meta = json.loads(Path("cargo-metadata.json").read_text())
    crates = [p for p in meta["packages"] if p["name"] == "vfio_user"]
    assert len(crates) == 1, crates
    bindings = [p for p in meta["packages"] if p["name"] == "vfio-bindings"]
    assert len(bindings) == 1 and bindings[0]["version"] == "0.7.0" and bindings[0]["source"] is None, bindings
    crate = crates[0]
    assert crate["version"] == "0.1.8" and crate["source"] is None, crate
    path = Path(crate["manifest_path"])
    assert path.as_posix().endswith("/vfio-protocol/vfio-user/Cargo.toml"), path
    root = path.parent
    lib = (root / "src/lib.rs").read_text()
    assert "pub fn query_migration(" in lib and "fn migration_v2_roundtrip(" in lib
    proof = dict(name=crate["name"], version=crate["version"], source=crate["source"],
        manifest="vfio-protocol/vfio-user/Cargo.toml", protocol_revision="${protocolRevision}",
        draft_pr=156, draft_commit="5d3da4d0fba667171439c413eafdaf5a0f6a0ef9",
        patch_sha256=hashlib.sha256((root / "draft-pr/pr-156.patch").read_bytes()).hexdigest(),
        library_sha256=hashlib.sha256((root / "src/lib.rs").read_bytes()).hexdigest())
    Path("protocol-dependency.json").write_text(json.dumps(proof, indent=2) + "\n")
    PY
    cargo tree --offline --locked -i vfio_user > protocol-dependency-tree.txt
  '';
  installProof = revision: ''
    mkdir -p "$out/share/experiment"
    cp protocol-dependency.json protocol-dependency-tree.txt "$out/share/experiment/"
    printf '%s\n' '${revision}' > "$out/share/experiment/source-revision"
  '';
in
{
  cloudHypervisor = pkgs.rustPlatform.buildRustPackage {
    pname = "cloud-hypervisor-hid-pr156";
    version = "55.0";
    src = withProtocol "chv-hid-pr156-source" (
      assert cloudHypervisorSource.rev == chvRevision;
      cloudHypervisorSource
    ) ./locks/chv.lock;
    cargoHash = "sha256-iWodtWbdLkwRrypmjkWdkcfuVLxG6Otvg8Y56mn/sB0=";
    cargoBuildFlags = [
      "-p"
      "cloud-hypervisor"
    ];
    nativeBuildInputs = [
      pkgs.pkg-config
      pkgs.cmake
      pkgs.perl
      pkgs.python3
    ];
    buildInputs = [ pkgs.openssl ];
    env.OPENSSL_NO_VENDOR = true;
    doCheck = false;
    postConfigure = audit;
    postInstall = installProof chvRevision;
  };
  hid = pkgs.rustPlatform.buildRustPackage {
    pname = "vfio-display-hid-pr156";
    version = "0.1.0";
    src = withProtocol "hid-pr156-source" (
      assert hidSource.rev == hidRevision;
      hidSource
    ) ./locks/hid.lock;
    cargoHash = "sha256-Vk7CxlbUSU0bIBa2gJheS1q99dynQO+UCtbgAZU8H5Q=";
    nativeBuildInputs = [ pkgs.python3 ];
    doCheck = true;
    postConfigure = audit;
    postInstall = installProof hidRevision;
  };
  protocolControl = pkgs.rustPlatform.buildRustPackage {
    pname = "vfio-user-pr156-control";
    version = "0.1.8";
    src = protocol;
    cargoHash = "sha256-c7ljkMjTMxaVd4Cf8LridZTztRQG9ytGw+vBGDKqSw8=";
    cargoBuildFlags = [
      "-p"
      "vfio_user"
    ];
    doCheck = true;
    checkPhase = ''
      runHook preCheck
      cargo test --offline --locked -p vfio_user migration_v2_roundtrip -- --nocapture > protocol-test.log 2>&1
      cat protocol-test.log
      grep -F '1 passed; 0 failed' protocol-test.log
      runHook postCheck
    '';
    installPhase = ''
      mkdir -p "$out/share/experiment"
      cp protocol-test.log "$out/share/experiment/"
      printf '%s\n' '${protocolRevision}' > "$out/share/experiment/source-revision"
    '';
  };
}
