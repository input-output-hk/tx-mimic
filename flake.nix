{
  description = "leios-txgen: Haskell generator of Cardano-mainnet-like transaction workloads, sampled from cardano-db-sync extracts";

  inputs = {
    # Release channel rather than nixos-unstable: this is a long-lived shared
    # project, and 26.05 is the nixpkgs that IntersectMBO/cardano-cli
    # (cardano-cli-11.7.0.0) builds against, so its GHC 9.12.4 is present here.
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";
    flake-utils.url = "github:numtide/flake-utils";

    # Supplies the pinned crypto C libraries every cardano-api build links
    # against: libsodium-vrf, libblst, secp256k1 (overlays.crypto). Same source
    # cardano-cli's flake uses.
    iohkNix = {
      url = "github:input-output-hk/iohk-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  # STRATEGY (2026-11-23). The dev shell is plain nixpkgs GHC + cabal, with
  # Hackage and CHaP (Cardano Haskell Packages) fetched by cabal into
  # $HOME, rather than a haskell.nix shell. Reasons: haskell.nix's shell
  # requires an existing cabal project (none yet), relies on
  # import-from-derivation (IFD), and makes every dependency change a host-side
  # rebuild plus a container session restart. When the package and OCI image
  # outputs are added, they will use haskell.nix with the CHaP inputMap and
  # the iohk-nix haskell-nix-crypto overlay, on cardano-cli's model; the GHC
  # version here must then match `compiler-nix-name` there.
  # DELIBERATE OMISSION: no haskell.nix / CHaP inputs yet (see above).

  outputs = { nixpkgs, flake-utils, iohkNix, ... }:
    flake-utils.lib.eachDefaultSystem (system:
      let
        pkgs = import nixpkgs {
          inherit system;
          overlays = [ iohkNix.overlays.crypto ];
        };
        inherit (pkgs) lib;

        # GHC 9.12.4 = cardano-cli's `defaultCompiler` ("ghc9124") at
        # cardano-cli-11.7.0.0, which depends on cardano-api ^>=11.12.
        # Keep the compiler and haskell-language-server on the same package set;
        # bump both together.
        #
        # WORKAROUND (2026-11-23): ghcide 2.13.0.0 fails to build on nixpkgs
        # 26.05's GHC 9.12.4 with a compiler panic (pprPanic from
        # GHC/Core/Subst.hs:196; the dropped binders are implicit-parameter
        # dictionaries, $dIP_*). The panic occurs while compiling *profiling*
        # objects (.p_o); the vanilla pass had already finished. It resembles
        # GHC #26451 ("shadowing bug in implicit parameters"), which the 9.12.4
        # release notes list as fixed, so this may be a variant that fix missed.
        # No upstream nixpkgs or HLS fix was found. Remedy: build ghcide without
        # profiling libraries; HLS does not need them.
        # Wrong turn, by name: disabling profiling on ghcide ALONE builds ghcide
        # but then breaks every package built on top of it. hls-test-utils
        # failed with "Perhaps you haven't installed the profiling libraries for
        # package ghcide-2.13.0.0" (second host build, 2026-11-23). So profiling
        # is disabled for ghcide and for each of its reverse dependencies in
        # HLS's closure, listed in `noProfiling`. If a new "profiling libraries
        # for package ghcide" error names another package, add it there.
        # Validate: `haskell-language-server-wrapper --version` in the shell.
        # Fallback if this still fails: drop haskell-language-server from
        # `packages` below and record that omission here.
        # Remove the override when nixpkgs moves past GHC 9.12.4 or ghcide 2.13.
        noProfiling = [
          "ghcide"
          "hls-test-utils" # depends on ghcide; used by HLS's test suite
          "haskell-language-server" # depends on ghcide
        ];
        hsPkgs = pkgs.haskell.packages.ghc9124.override {
          overrides = _hself: hsuper:
            lib.genAttrs noProfiling
              (name: pkgs.haskell.lib.compose.disableLibraryProfiling hsuper.${name});
        };

        # Prebuilt, statically linked cardano-node and cardano-cli from the
        # cardano-node GitHub release, rather than a cardano-node flake input:
        # that input would drag haskell.nix plus IFD into this flake for two
        # binaries. The sha256 values are the release asset digests that GitHub
        # publishes. To recompute them:
        #   gh api repos/IntersectMBO/cardano-node/releases/tags/<tag> \
        #     --jq '.assets[] | "\(.name) \(.digest)"'
        # 11.1.3 is the latest non-prerelease as of 2026-11-23. It is a mainnet
        # node, NOT the Leios prototype, so it is NOT on the dev shell's PATH
        # (Musashi needs cardano-node-leios below, and both provide
        # `cardano-cli`); kept as `packages.cardano-node-bin` for mainnet or
        # local-devnet work: `nix build .#cardano-node-bin`.
        # Validate: `result/bin/cardano-cli --version`.
        cardanoNodeVersion = "11.1.3";
        cardanoNodeAssets = {
          x86_64-linux = {
            name = "linux-amd64";
            sha256 = "530fb99986fbdccc46f9ee0dd86cabb1393b015feac9173cb731d89fa748365f";
          };
          aarch64-linux = {
            name = "linux-arm64";
            sha256 = "3b638c87448bf08d3680f9116ca92e876579b865c0540f8f33b5c586a02ebf8a";
          };
        };
        # Musashi's cardano-node/cardano-cli (rc-2026w45): see the file's header
        # for why prebuilt, the version-matching rule and the bump recipe.
        cardano-node-leios = pkgs.callPackage ./nix/cardano-node-leios.nix { };

        cardano-node-bin = pkgs.stdenvNoCC.mkDerivation {
          pname = "cardano-node-bin";
          version = cardanoNodeVersion;
          src = pkgs.fetchurl {
            url = "https://github.com/IntersectMBO/cardano-node/releases/download/${cardanoNodeVersion}/cardano-node-${cardanoNodeVersion}-${cardanoNodeAssets.${system}.name}.tar.gz";
            inherit (cardanoNodeAssets.${system}) sha256;
          };
          sourceRoot = ".";
          dontConfigure = true;
          dontBuild = true;
          # The release binaries are static; there is nothing to patch.
          dontPatchELF = true;
          dontStrip = true;
          installPhase = ''
            runHook preInstall
            mkdir -p $out/bin
            # Install every executable in the tarball's bin/ directory, wherever
            # it sits in the tree, so a tarball layout change fails loudly below
            # instead of silently installing nothing.
            find . -path '*/bin/*' -type f -perm -u+x -exec install -m755 -t $out/bin {} +
            if [ -d share ]; then cp -r share $out/; fi
            test -x $out/bin/cardano-node
            test -x $out/bin/cardano-cli
            runHook postInstall
          '';
          meta = {
            description = "cardano-node and cardano-cli release binaries";
            homepage = "https://github.com/IntersectMBO/cardano-node";
            license = lib.licenses.asl20;
            platforms = builtins.attrNames cardanoNodeAssets;
            mainProgram = "cardano-cli";
          };
        };
      in
      {
        packages =
          lib.optionalAttrs (cardanoNodeAssets ? ${system}) { inherit cardano-node-bin; }
          // lib.optionalAttrs (lib.elem system cardano-node-leios.meta.platforms) {
            inherit cardano-node-leios;
          };

        devShells.default = pkgs.mkShell {
          # Tools on PATH.
          packages = [
            # --- Haskell toolchain ---
            hsPkgs.ghc
            pkgs.cabal-install
            hsPkgs.haskell-language-server # must share hsPkgs' GHC; may build from source on the host if not in the binary cache
            pkgs.haskellPackages.fourmolu # formatter (AGENTS.md § Haskell); the version is set by nixpkgs, so formatting changes when nixpkgs is bumped
            pkgs.haskellPackages.hlint # linter
            pkgs.haskellPackages.cabal-gild # .cabal file formatter, as cardano-cli uses
            pkgs.ghcid # fast recompile loop
            pkgs.pkg-config # cabal locates libsodium-vrf, libblst, secp256k1 through pkg-config

            # --- Cardano ---
          ]
          # Leios-prototype (Musashi, Dijkstra era) cardano-cli and cardano-node:
          # txflow chain contexts (`cardano-cli dijkstra query …`), smoke-test
          # submission, keys. Validate: `cardano-cli --version` shows rev 7b8ca5a.
          ++ lib.optional (lib.elem system cardano-node-leios.meta.platforms) cardano-node-leios
          ++ [
            # --- db-sync extraction and data work ---
            pkgs.postgresql # psql client for running sql/ queries against cardano-db-sync
            pkgs.duckdb # fast ad-hoc analysis of the extracted characteristics tables (CSV/Parquet)
            (pkgs.python3.withPackages (ps: with ps; [
              # Discovery-phase exploration of extracted distributions and
              # fidelity plots. The generator itself stays in Haskell.
              numpy
              pandas
              pyarrow
              scipy
              matplotlib
            ]))

            # --- Images and deployment (inspection only; building and running are host-side) ---
            pkgs.skopeo # inspect and copy OCI image archives without a daemon
            pkgs.yamllint # lints deploy/ kube YAML
            pkgs.kubeconform # schema-checks kube YAML before `podman kube play`

            # --- Rust: build, test and patch txflow (vendor/txflow submodule; D15) ---
            # Toolchain from nixpkgs, not rustup/fenix: txflow pins no
            # rust-toolchain file and its CI uses plain `stable`, so one
            # nixpkgs-pinned stable toolchain is enough. Bump with nixpkgs.
            pkgs.rustc
            pkgs.cargo
            pkgs.rustfmt # txflow CI: cargo fmt --all --check
            pkgs.clippy # txflow CI: cargo clippy --workspace --all-targets -D warnings
            pkgs.rust-analyzer
            # DELIBERATE OMISSIONS: the wasm32-unknown-unknown target (only for
            # txflow-wasm, the browser build of its spec check) and Node 22 (only
            # for txflow's relay bridge and its tests); we use neither. Adding
            # wasm needs a toolchain with that target's std (rust-overlay or
            # fenix), not nixpkgs' rustc.

            # --- General ---
            pkgs.git
            pkgs.gh # read related repositories (txflow, leios-tools, cardano-cli) without cloning
            pkgs.jq
            pkgs.yq-go
            pkgs.curl
            pkgs.gnumake
            pkgs.shellcheck # scripts in this repository
            pkgs.statix # Nix lint: the only in-container flake verification (AGENTS.md § Environment)
            pkgs.deadnix # unused Nix bindings
            pkgs.nixfmt # Nix formatter
          ];

          # C libraries that cardano-api's dependency closure links against.
          # These are build inputs, not tools, so pkg-config's setup hook adds
          # them to PKG_CONFIG_PATH.
          buildInputs = [
            pkgs.libsodium-vrf # cardano-crypto-praos (VRF); from iohk-nix, not nixpkgs' libsodium
            pkgs.libblst # BLS12-381, cardano-crypto-class
            pkgs.secp256k1 # iohk-nix-pinned secp256k1, cardano-crypto-class (Plutus builtins)
            pkgs.zlib
            pkgs.gmp
            pkgs.openssl
            pkgs.lmdb # lmdb bindings in the ouroboros-consensus closure
          ]
          # liburing: blockio-uring (lsm-tree, ouroboros-consensus closure) on
          # Linux. Remove it if the first cardano-api build shows it is not
          # needed.
          ++ lib.optional pkgs.stdenv.isLinux pkgs.liburing;

          shellHook = ''
            # GHC and cabal misbehave with non-UTF-8 locales; C.UTF-8 is built into glibc.
            export LANG="''${LANG:-C.UTF-8}"
            # Cargo's registry and build caches go to $HOME (writable in the
            # container); an existing CARGO_HOME is kept.
            export CARGO_HOME="''${CARGO_HOME:-$HOME/.cargo}"
            export PS1=$(printf '\n\001\033[1;32m\002[nix develop:\\w]\\$\001\033[0m\002 ')
          '';
        };
      }
    );
}
