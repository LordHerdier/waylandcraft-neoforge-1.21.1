{
  description = "WaylandCraft (NeoForge 1.21.1): native Rust library + mod jar";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";
  };

  outputs = { self, nixpkgs, flake-utils }:
    flake-utils.lib.eachSystem [ "x86_64-linux" "aarch64-linux" ] (system:
      let
        pkgs = nixpkgs.legacyPackages.${system};
        lib = pkgs.lib;

        # ---------------------------------------------------------------
        # Native library (native/ -> libwaylandcraft.so)
        # ---------------------------------------------------------------
        native = pkgs.rustPlatform.buildRustPackage {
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

          nativeBuildInputs = with pkgs; [ pkg-config rustPlatform.bindgenHook ];
          buildInputs = with pkgs; [ libxkbcommon x264 ];

          # cdylib: there is no binary, just the .so
          doCheck = false;

          installPhase = ''
            runHook preInstall
            install -Dm755 "$(find target -name libwaylandcraft.so -path '*release*' | head -n1)" \
              $out/lib/libwaylandcraft.so
            runHook postInstall
          '';
        };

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
            mkdir -p native/target/debug
            install -m644 ${native}/lib/libwaylandcraft.so native/target/debug/libwaylandcraft.so
            gradle build --no-daemon -Dorg.gradle.java.home=${jdk} "$@"
            echo "jar: $PWD/build/libs/waylandcraft.jar"
          '';
        };
      in {
        packages = {
          inherit native build-jar;
          default = native;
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
