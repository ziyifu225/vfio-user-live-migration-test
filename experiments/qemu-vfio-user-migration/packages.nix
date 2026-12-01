{
  pkgs,
  qemuBase,
  qemuSource,
  spdkSource,
  libvfioUserSource,
  ipsecSource,
  spdkRevision ? "de53b8890817ffd46abfa9babfc8f882b7b4ccd5",
  spdkVersion ? "27.01-pre",
  isalSource ? null,
  namespaceMigrationPatch ? null,
}:
let
  qemuRevision = "bfc357efe8cbe80947f1a2ef850db95dde325493";
  spdkPatches = [
    "ef52ff8675a00b9039fc211ba4c67b1d6fd7c4ac"
    "8d4518833f7980935a4513b05f316b4e6ec8057c"
  ];
  spdkPatchManifest =
    spdkPatches
    ++ pkgs.lib.optional (namespaceMigrationPatch != null) (
      builtins.baseNameOf namespaceMigrationPatch
    );
  patchDirectory = "${qemuSource}/patches/vfio-user-live-migration-v2";
  series = builtins.filter (line: line != "") (
    pkgs.lib.splitString "\n" (builtins.readFile "${patchDirectory}/series")
  );
  qemu = qemuBase.overrideAttrs (old: {
    pname = "qemu-vfio-user-migration";
    src =
      assert qemuSource.rev == qemuRevision;
      qemuSource;
    patches = map (name: "${patchDirectory}/${name}") series;
    postInstall = ''
      printf '%s\n' '${qemuRevision}' > "$out/share/qemu/experiment-revision"
      cp ${patchDirectory}/series "$out/share/qemu/experiment-patches"
    '';
  });
  spdk = pkgs.stdenv.mkDerivation (
    {
      pname = "spdk-vfio-user-migration";
      version = "${spdkVersion}-${builtins.substring 0 7 spdkRevision}";
      src =
        assert spdkSource.rev == spdkRevision;
        spdkSource;
      patches =
        (map (revision: "${spdkSource}/patches/${revision}.patch") spdkPatches)
        ++ pkgs.lib.optional (namespaceMigrationPatch != null) namespaceMigrationPatch;
      nativeBuildInputs =
        (with pkgs; [
          (python3.withPackages (ps: [
            ps.pyyaml
            ps.jinja2
            ps.tabulate
          ]))
          pkg-config
          meson
          ninja
          nasm
        ])
        ++ pkgs.lib.optionals (isalSource != null) (
          with pkgs;
          [
            autoconf
            automake
            libtool
          ]
        );
      buildInputs = with pkgs; [
        dpdk
        libaio
        libbsd
        libuuid
        numactl
        openssl
        ncurses
        zlib
        zstd
        libpcap
        libnl
        elfutils
        json_c
        jansson
        cmocka
      ];
      postPatch = ''
        cp -r ${libvfioUserSource}/. libvfio-user/
        cp -r ${ipsecSource}/. intel-ipsec-mb/
        chmod -R u+w libvfio-user
        chmod -R u+w intel-ipsec-mb
        patchShebangs scripts configure
      ''
      + pkgs.lib.optionalString (isalSource != null) ''
        cp -r ${isalSource}/. isa-l/
        chmod -R u+w isa-l
        patchShebangs isa-l/autogen.sh
      '';
      configureFlags = [
        "--with-dpdk=${pkgs.dpdk}"
        "--with-vfio-user"
        "--enable-debug"
        "--disable-werror"
        "--disable-tests"
        "--disable-unit-tests"
      ]
      ++ pkgs.lib.optional (isalSource == null) "--without-isal"
      ++ [
        "--without-isal-crypto"
        "--without-crypto"
        "--without-vhost"
        "--without-virtio"
        "--without-fsdev"
        "--without-nvme-cuse"
      ];
      enableParallelBuilding = true;
      hardeningDisable = [ "fortify" ];
      dontUseMesonConfigure = true;
      configurePhase = ''
        runHook preConfigure
        ./configure --prefix="$out" $configureFlags
        runHook postConfigure
      '';
      buildPhase = ''
        runHook preBuild
        make -j "$NIX_BUILD_CORES"
        runHook postBuild
      '';
      installPhase = ''
        runHook preInstall
        install -Dm755 build/bin/nvmf_tgt "$out/bin/nvmf_tgt"
        mkdir -p "$out/python" "$out/scripts" "$out/share/spdk"
        cp -r python/spdk "$out/python/"
        cp scripts/rpc.py "$out/scripts/rpc.py"
        printf '%s\n' '${spdkRevision}' > "$out/share/spdk/experiment-revision"
        printf '%s\n' ${pkgs.lib.escapeShellArgs spdkPatchManifest} > "$out/share/spdk/experiment-patches"
        runHook postInstall
      '';
      env.NIX_CFLAGS_COMPILE =
        "-mssse3" + pkgs.lib.optionalString (isalSource != null) " -Wno-error=deprecated-declarations";
    }
    // pkgs.lib.optionalAttrs (isalSource != null) {
      # ISA-L must select NASM itself rather than inherit Nix's GNU assembler.
      preConfigure = "unset AS";
    }
  );
in
{
  inherit qemu spdk;
}
