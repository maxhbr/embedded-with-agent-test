{
  description = "ESP32-C6 / Zephyr bring-up bench: build+debug inside the sandbox, flashing and the webcam on the host";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";

  outputs =
    {
      self,
      nixpkgs,
      ...
    }:
    let
      inherit (nixpkgs) lib;

      # The tooling talks to the host kernel (udev, /dev/ttyACM*,
      # /dev/video*), so Linux only.
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      eachSystem = f: lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});

      # Plain userland for shell glue. writeShellApplication puts these
      # in front of the inherited PATH, so `nix run` behaves the same on
      # every host while host tools still resolve as a fallback.
      shell =
        pkgs: with pkgs; [
          bash
          coreutils
          findutils
          gnused
          gnugrep
          gawk
          diffutils
          util-linux
          procps
          psmisc
        ];

      # ffmpeg-headless, not ffmpeg: only the v4l2 demuxer and the mjpeg
      # encoder are used, so the X11/SDL closure is dead weight here.
      #
      # v4l-utils with the Qt GUIs (qv4l2/qvidcap) and the BPF loader off:
      # only v4l2-ctl is used here, and the Qt closure is ~900 MB against
      # ~60 MB without it.
      v4lUtils =
        pkgs:
        pkgs.v4l-utils.override {
          withGUI = false;
          withBPF = false;
        };

      webcamTools =
        pkgs:
        shell pkgs
        ++ [
          pkgs.ffmpeg-headless
          (v4lUtils pkgs)
        ];

      # probe-rs drives the C6's on-chip USB-Serial-JTAG directly (no
      # external probe, see scripts/gdb-server.sh).
      probeTools = pkgs: shell pkgs ++ [ pkgs.probe-rs-tools ];

      flashTools = pkgs: shell pkgs ++ [ pkgs.esptool ];

      # fetch-zephyr-sdk.sh assembles the SDK with curl/tar and patchelfs
      # the prebuilt binaries onto the nix glibc; `nix` itself is taken
      # from the caller's PATH (it must be the nix that owns the store).
      sdkTools =
        pkgs:
        shell pkgs
        ++ [
          pkgs.curl
          pkgs.xz
          pkgs.file
          pkgs.gnutar
          pkgs.patchelf
        ];

      # Sandbox-side Zephyr build: west plus every python dependency the
      # Zephyr cmake package needs, so no PYTHONPATH pinning is required
      # once this environment is in PATH.
      pythonEnv =
        pkgs:
        pkgs.python3.withPackages (ps: [
          ps.west
          ps.pyelftools
          ps.pykwalify
          ps.pyyaml
          ps.packaging
          ps.anytree
          ps.psutil
          ps.dtschema
        ]);

      zephyrTools =
        pkgs:
        shell pkgs
        ++ [
          (pythonEnv pkgs)
          pkgs.cmake
          pkgs.ninja
          pkgs.dtc
          pkgs.gperf
          pkgs.gnumake
          pkgs.git
        ];

      packagesFor =
        pkgs:
        let
          # bashOptions = [ ]: every script carries its own `set` line
          # (some deliberately run without errexit, e.g. the webcam
          # capture loop), so do not impose errexit/nounset from here.
          #
          # Each script finds the checkout itself ($PWD when it runs as a
          # store-path app, the parent of scripts/ when run in place), so
          # nothing has to be injected into its text — `--help` keeps
          # printing the script's own doc block unchanged.
          mkScript =
            {
              name,
              runtimeInputs,
              text,
            }:
            pkgs.writeShellApplication {
              inherit name runtimeInputs;
              bashOptions = [ ];
              text = text;
              # Keep the check useful: only lint findings these scripts
              # always trip for structural reasons. -e/-f on a glob is
              # how they test for /dev/ttyACM*, ls is how they list
              # things a human reads, and shellcheck cannot follow
              # `source scripts/zephyr-env.sh`.
              excludeShellChecks = [
                "SC1091" # source of a non-constant path
                "SC2012" # ls instead of find
                "SC2034" # variables written for a later reader, not this script
                "SC2144" # -e on a glob: deliberate device-presence test
                "SC2164" # cd without || exit
              ];
            };
        in
        {
          # ---- webcam (host, /dev/video*) -----------------------------
          recordWebcamToJpg = mkScript {
            name = "recordWebcamToJpg";
            runtimeInputs = webcamTools pkgs;
            text = builtins.readFile ./scripts/recordWebcamToJpg.sh;
          };

          # ---- device path (host, /dev/ttyACM*) -----------------------
          flash = mkScript {
            name = "flash";
            runtimeInputs = flashTools pkgs;
            text = builtins.readFile ./scripts/flash.sh;
          };

          gdb-server = mkScript {
            name = "gdb-server";
            runtimeInputs = probeTools pkgs;
            text = builtins.readFile ./scripts/gdb-server.sh;
          };

          probe-check = mkScript {
            name = "probe-check";
            runtimeInputs = probeTools pkgs;
            text = builtins.readFile ./scripts/probe-check.sh;
          };

          gdb-probe = mkScript {
            name = "gdb-probe";
            runtimeInputs = [ (pythonEnv pkgs) ];
            text = ''
              exec python3 ${./scripts/gdb-probe.py} "$@"
            '';
          };

          device-watch = mkScript {
            name = "device-watch";
            runtimeInputs = probeTools pkgs ++ [ pkgs.esptool ];
            text = builtins.readFile ./scripts/device-watch.sh;
          };

          # v4l2-ctl as its own app: `nix run .#v4l2-ctl -- --list-ctrls
          # -d /dev/video2`, useful for reading the focus range before
          # picking an explicit --focus value. (writeShellScriptBin, not
          # the bare package: `nix run` needs a main program name.)
          v4l2-ctl = pkgs.writeShellScriptBin "v4l2-ctl" ''
            exec ${pkgs.lib.getExe' (v4lUtils pkgs) "v4l2-ctl"} "$@"
          '';

          # ---- Zephyr build (sandbox) --------------------------------
          build = mkScript {
            name = "build";
            runtimeInputs = zephyrTools pkgs;
            text = builtins.readFile ./scripts/build.sh;
          };

          fetch-zephyr-sdk = mkScript {
            name = "fetch-zephyr-sdk";
            runtimeInputs = sdkTools pkgs;
            text = builtins.readFile ./scripts/fetch-zephyr-sdk.sh;
          };
        };
    in
    {
      packages = eachSystem packagesFor;

      apps = eachSystem (
        pkgs:
        let
          p = packagesFor pkgs;
        in
        lib.mapAttrs (_: drv: {
          type = "app";
          program = lib.getExe drv;
        }) p
        // {
          # the one that runs most often
          default = {
            type = "app";
            program = lib.getExe p.recordWebcamToJpg;
          };
        }
      );

      devShells = eachSystem (pkgs: {
        default = pkgs.mkShell {
          packages =
            webcamTools pkgs
            ++ probeTools pkgs
            ++ [ pkgs.esptool ]
            ++ zephyrTools pkgs
            ++ sdkTools pkgs
            ++ [
              pkgs.shellcheck
              pkgs.shfmt
              pkgs.nixfmt-rfc-style
            ];
          shellHook = ''
            echo "zephyr-rail bench shell: scripts/ on PATH as nix apps (nix run .#<app>)"
          '';
        };
      });

      formatter = eachSystem (pkgs: pkgs.nixfmt-rfc-style);
    };
}
