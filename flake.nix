{
  description = "leanin-llm — LeanIn-native LLM provider client and inference gateway library for Lean 4";

  inputs = {
    # nixpkgs tracks `nixos-unstable`; no revision is written here. flake.lock records the
    # revision actually resolved, and `nix flake update nixpkgs` advances it.
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

    flake-parts.url = "github:hercules-ci/flake-parts";

    treefmt-nix.url = "github:numtide/treefmt-nix";
    treefmt-nix.inputs.nixpkgs.follows = "nixpkgs";
  };

  outputs =
    inputs@{ flake-parts, ... }:
    flake-parts.lib.mkFlake { inherit inputs; } {
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];

      imports = [ inputs.treefmt-nix.flakeModule ];

      perSystem =
        { config, pkgs, ... }:
        let
          # The official binary release of Lean v4.35.0, the version `lean-toolchain` names. The
          # nixpkgs derivation along this line is a release candidate; overriding it to the final
          # tag would compile Lean from source. This tarball is the exact build, so a store that
          # lacks it downloads the release rather than building a toolchain.
          #
          # Each system has its own release tarball, named by the suffix below.
          leanRelease =
            {
              x86_64-linux = {
                suffix = "linux";
                hash = "sha256-colZekRUMkbJInuMrlAXZ+CVzhf21Ei5X8So3Jcmj20=";
              };
              aarch64-linux = {
                suffix = "linux_aarch64";
                hash = "sha256-yPD4o5IOg5cYsTQ+Z4H9gKPpsQJPvNcHjrMPVOgGsCg=";
              };
            }
            .${pkgs.stdenv.hostPlatform.system};
          lean4 = pkgs.stdenv.mkDerivation {
            pname = "lean4";
            version = "4.35.0";
            src = pkgs.fetchurl {
              url = "https://releases.lean-lang.org/lean4/v4.35.0/lean-4.35.0-${leanRelease.suffix}.tar.zst";
              inherit (leanRelease) hash;
            };
            nativeBuildInputs = [
              pkgs.autoPatchelfHook
              pkgs.zstd
            ];
            buildInputs = [
              pkgs.stdenv.cc.cc.lib
              pkgs.zlib
            ];
            sourceRoot = "lean-4.35.0-${leanRelease.suffix}";
            unpackPhase = ''
              tar --zstd -xf $src
            '';
            dontStrip = true;
            installPhase = ''
              mkdir -p $out
              cp -a ./. $out/
            '';
          };

          # `nice -n 19` cannot be spelled as a PATH entry, so each pinned tool is
          # wrapped by its own store package. `nix develop` puts the shell's own
          # entries ahead of the caller's PATH, which comes last, so a wrapper listed
          # here wins over both the toolchain's binary and any host `lean`/`lake`.
          niceLean = pkgs.writeShellScriptBin "lean" ''
            if [ "''${LEANIN_LEAN_NICE:-1}" = "0" ]; then exec ${lean4}/bin/lean "$@"; fi
            exec ${pkgs.coreutils}/bin/nice -n 19 ${lean4}/bin/lean "$@"
          '';
          niceLake = pkgs.writeShellScriptBin "lake" ''
            if [ "''${LEANIN_LEAN_NICE:-1}" = "0" ]; then exec ${lean4}/bin/lake "$@"; fi
            exec ${pkgs.coreutils}/bin/nice -n 19 ${lean4}/bin/lake "$@"
          '';
        in
        {
          treefmt = {
            projectRootFile = "flake.nix";

            programs = {
              deadnix.enable = true;
              mdformat.enable = true;
              nixfmt.enable = true;
              shellcheck.enable = true;
              shfmt.enable = true;
              statix.enable = true;
              taplo.enable = true;
            };
          };

          # The dev shell carries the pinned Lean toolchain, a C compiler, OpenSSL and libuv's
          # headers and libraries (for the LeanIn transport and TLS-backed server packages), Bun
          # for scripted native-client and upstream-stub checks, and the formatting wrapper.
          devShells.default = pkgs.mkShell {
            name = "leanin-llm";

            packages = [
              # The wrappers must precede `lean4`: the shell's PATH is built in
              # `packages` order, and that ordering is what makes `nice -n 19` win
              # over the toolchain's own binaries.
              niceLean
              niceLake
              lean4
              pkgs.stdenv.cc
              pkgs.git
              pkgs.bash
              pkgs.coreutils
              pkgs.zstd
              pkgs.bun
              config.treefmt.build.wrapper
            ];

            buildInputs = [
              pkgs.openssl
              pkgs.openssl.dev
              pkgs.libuv
              pkgs.libuv.dev
              pkgs.pkg-config
            ];

            shellHook = ''
              # A function beats a PATH entry, so an exported `lean`/`lake` function
              # inherited from the caller's environment would shadow the wrappers, in
              # this shell and in every child shell that re-imports it.
              unset -f lake lean

              # Say so if a change to the PATH order ever puts the toolchain's own
              # `lean` first, rather than silently dropping the priority wrapping.
              case "$(command -v lean)" in
                ${niceLean}/bin/lean) ;;
                *) printf 'leanin-llm: lean resolves to %s, not the wrapper %s\n' \
                     "$(command -v lean)" "${niceLean}/bin/lean" >&2 ;;
              esac

              printf 'leanin-llm: %s\n' "$(lean --version)"
            '';
          };
        };
    };
}
