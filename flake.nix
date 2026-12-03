{
  description = "WaylandCraft (NeoForge 1.21.1): native Rust library + mod jar";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";
    # Only used for its glibc 2.34: the native library is linked against it so
    # it runs on any distro with glibc >= 2.34 (see mkNative below).
    nixpkgs-glibc.url = "github:NixOS/nixpkgs/nixos-22.05";
  };

  outputs = { self, nixpkgs, flake-utils, nixpkgs-glibc }:
    flake-utils.lib.eachSystem [ "x86_64-linux" "aarch64-linux" ] (system:
      let
        pkgs = nixpkgs.legacyPackages.${system};
        lib = pkgs.lib;

        # ---------------------------------------------------------------
        # Native library (native/ -> libwaylandcraft.so)
        #
        # Built to run on ordinary (non-Nix) glibc Linux, like the CI release
        # builds: x264 is linked statically, the /nix/store RUNPATH is removed,
        # and the build fails if the library needs a glibc newer than
        # `maxGlibc`. Only libxkbcommon, glibc and libgcc_s are expected from
        # the host system.
        # ---------------------------------------------------------------
        maxGlibc = "2.34";

        mkNative = p:
          let
            triple = p.stdenv.hostPlatform.config;

            # glibc 2.34 for the same target as `p`
            oldGlibc = (import nixpkgs-glibc {
              localSystem = system;
              crossSystem = if p.stdenv.hostPlatform.system == system then null else { config = triple; };
            }).glibc;

            # The regular compiler, but headers and libc come from glibc 2.34,
            # so the linker never binds symbols to newer versions (e.g. the
            # glibc 2.43 `atan2f`).
            # (From buildPackages: the wrapper scripts run on the build machine,
            # even when `p` is a cross package set.)
            oldCC = p.buildPackages.wrapCCWith {
              cc = p.stdenv.cc.cc;
              libc = oldGlibc;
              bintools = p.buildPackages.wrapBintoolsWith {
                bintools = p.stdenv.cc.bintools.bintools;
                libc = oldGlibc;
              };
            };
            oldStdenv = p.overrideCC p.stdenv oldCC;

            # GNU ld follows a shared library's own dependencies when resolving
            # symbols, and libxkbcommon was built against a newer glibc, so
            # libm/libc symbols would bind to that one (e.g. glibc 2.43's
            # `atan2f`). Naming glibc 2.34's libm/libc first makes them win.
            linker = p.buildPackages.writeShellScript "link-against-glibc-2.34" ''
              exec ${oldCC}/bin/${oldCC.targetPrefix}cc \
                -Wl,--no-as-needed -lm -lc -Wl,--as-needed "$@"
            '';

            # Static, position-independent x264 so users don't need libx264
            # (Built with the regular toolchain; its C headers are new, so compile as
            # C17 to avoid glibc's C23 __isoc23_strtol/sscanf redirects, which don't
            # exist in glibc 2.34. Symbol versions are picked at link time, against
            # the old glibc.)
            x264Static = p.x264.overrideAttrs (old: {
              env = (old.env or { }) // { NIX_CFLAGS_COMPILE = "-std=gnu17 -U_ISOC23_SOURCE"; };
              configureFlags =
                (lib.filter (f: f != "--enable-shared") old.configureFlags)
                ++ [ "--enable-static" ];
              makeFlags =
                (lib.filter (f: f != "install-lib-shared") old.makeFlags)
                ++ [ "install-lib-static" ];
            });

          in
          (p.rustPlatform.buildRustPackage.override { stdenv = oldStdenv; }) {
            pname = "waylandcraft-native";
            version = "0.1.0";
            src = lib.cleanSource ./native;

            cargoLock = {
              lockFile = ./native/Cargo.lock;
              # Lets Nix fetch the git dependencies (smithay, freedesktop-icons)
              # without pinning hashes by hand. Swap for explicit
              # `outputHashes` if you need pure/restricted evaluation.
              allowBuiltinFetchGit = true;
            };

            nativeBuildInputs = [ p.pkg-config p.rustPlatform.bindgenHook p.patchelf ];
            buildInputs = [ p.libxkbcommon x264Static ];

            env = {
              SYSTEM_DEPS_X264_LINK = "static";
              # rustc defaults to its bundled rust-lld, which bypasses the linker
              # wrapper (and with it the glibc 2.34 library path), so use GNU ld
              # through our glibc 2.34 linker. (This has to be a RUSTFLAG: the
              # linker in .cargo/config.toml is not honoured here.)
              RUSTFLAGS = "-C force-frame-pointers=yes -C link-arg=-fuse-ld=bfd -C linker=${linker}";
            };

            # cdylib: there is no binary, just the .so
            doCheck = false;

            installPhase = ''
              runHook preInstall
              lib="$(find target -name libwaylandcraft.so -path '*release*' | head -n1)"
              install -Dm755 "$lib" $out/lib/libwaylandcraft.so
              runHook postInstall
            '';

            # Make the library usable outside Nix and prove it
            postFixup = ''
              so=$out/lib/libwaylandcraft.so
              patchelf --remove-rpath "$so"

              echo "NEEDED: $(patchelf --print-needed "$so" | tr '\n' ' ')"
              if patchelf --print-needed "$so" | grep -q x264; then
                echo "error: libx264 is still dynamically linked" >&2; exit 1
              fi
              if [ -n "$(patchelf --print-rpath "$so")" ]; then
                echo "error: library still has a RUNPATH" >&2; exit 1
              fi

              maxver="$(${p.stdenv.cc.bintools.targetPrefix}objdump -T "$so" \
                | grep -o 'GLIBC_[0-9.]*' | sed 's/GLIBC_//' | sort -V | tail -n1)"
              # fail closed: no version found means the tool didn't run, not "fine"
              [ -n "$maxver" ] || { echo "error: could not determine required glibc version" >&2; exit 1; }
              echo "highest glibc symbol version required: $maxver (limit ${maxGlibc})"
              if [ "$(printf '%s\n%s\n' "$maxver" "${maxGlibc}" | sort -V | tail -n1)" != "${maxGlibc}" ]; then
                echo "symbols newer than ${maxGlibc}:" >&2
                ${p.stdenv.cc.bintools.targetPrefix}objdump -T "$so" | grep -E 'GLIBC_2\.(3[5-9]|[4-9][0-9])' >&2 || true
                echo "error: library needs glibc $maxver, newer than ${maxGlibc}" >&2
                exit 1
              fi
            '';
          };

        # Portable libraries for both release architectures. Whichever one
        # isn't the host's is cross-compiled.
        native-x86_64 = mkNative (if system == "x86_64-linux" then pkgs else pkgs.pkgsCross.gnu64);
        native-aarch64 = mkNative (if system == "aarch64-linux" then pkgs else pkgs.pkgsCross.aarch64-multiplatform);

        # ---------------------------------------------------------------
        # Mod jar (Gradle / ModDevGradle)
        #
        # ModDevGradle downloads and decompiles Minecraft at build time with
        # its own HTTP client, which can't run in the Nix sandbox. So the jar
        # is built by an app (`nix run`) that uses the Nix-built native lib
        # and Nix's JDK/Gradle, but runs Gradle outside the sandbox.
        # ---------------------------------------------------------------
        jdk = pkgs.jdk21;
        gradle = pkgs.gradle_9.override { java = jdk; };

        build-jar = pkgs.writeShellApplication {
          name = "waylandcraft-build-jar";
          runtimeInputs = [ gradle jdk ];
          text = ''
            [ -f settings.gradle ] || { echo "run from the repo root" >&2; exit 1; }
            # Names build.gradle / WaylandCraftNativeLibLoader expect for release natives
            mkdir -p native-libs
            install -m644 ${native-x86_64}/lib/libwaylandcraft.so native-libs/libwaylandcraft-linux-gnu-x86_64.so
            install -m644 ${native-aarch64}/lib/libwaylandcraft.so native-libs/libwaylandcraft-linux-gnu-arm64.so
            # -PportableNatives: don't bundle a locally built native/target/debug library
            gradle build --no-daemon -PportableNatives -Dorg.gradle.java.home=${jdk} "$@"
            echo "jar: $PWD/build/libs/waylandcraft.jar"
          '';
        };
      in {
        packages = {
          inherit native-x86_64 native-aarch64 build-jar;
          # the host architecture's portable library
          native = if system == "x86_64-linux" then native-x86_64 else native-aarch64;
          default = if system == "x86_64-linux" then native-x86_64 else native-aarch64;
        };

        apps.default = {
          type = "app";
          program = "${build-jar}/bin/waylandcraft-build-jar";
        };

        devShells.default = pkgs.mkShell {
          packages = [ jdk gradle pkgs.cargo pkgs.rustc pkgs.clippy pkgs.rust-analyzer pkgs.pkg-config pkgs.xwayland-satellite pkgs.xwayland ];
          buildInputs = with pkgs; [ libxkbcommon x264 ];
          nativeBuildInputs = [ pkgs.rustPlatform.bindgenHook ];
          JAVA_HOME = "${jdk}";
          # Dev-run client needs GL etc. on the loader path
          LD_LIBRARY_PATH = lib.makeLibraryPath (with pkgs; [
            libGL libxkbcommon x264 wayland libx11 libxcursor libxrandr libxi libxext libxxf86vm
            openal libpulseaudio alsa-lib flite udev
          ]);
        };
      });
}
