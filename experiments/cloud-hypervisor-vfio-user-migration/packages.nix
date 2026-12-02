{ pkgs, cloudHypervisorSource }:
let
  revision = "96bd3afd6d618102dcd4ca4782276468bb62f3ab";
in
pkgs.rustPlatform.buildRustPackage {
  pname = "cloud-hypervisor-vfio-user-migration";
  version = "55.0";
  src =
    assert cloudHypervisorSource.rev == revision;
    cloudHypervisorSource;
  cargoHash = "sha256-oLn2l4v0tXwnYn0OjjWNTrGO4HSsiMfMrQ+mDbMGB4I=";
  cargoBuildFlags = [
    "-p"
    "cloud-hypervisor"
  ];
  nativeBuildInputs = with pkgs; [
    pkg-config
    cmake
    perl
  ];
  buildInputs = [ pkgs.openssl ];
  env.OPENSSL_NO_VENDOR = true;
  doCheck = false;
  postInstall = ''
    mkdir -p "$out/share/cloud-hypervisor"
    printf '%s\n' '${revision}' > "$out/share/cloud-hypervisor/experiment-revision"
  '';
}
