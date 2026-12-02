{
  description = "leios-txgen: mainnet-shaped Cardano transaction workloads for Leios testnets (txgen, txflow, run-batch) and their images";

  inputs = {
    # Release channel rather than nixos-unstable: this is a long-lived shared
    # project. (26.05 was first chosen for its GHC 9.12.4, matching
    # cardano-cli's; the Haskell toolchain left with D24/D25, the channel
    # stayed.)
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";
    flake-utils.url = "github:numtide/flake-utils";
  };

  # STRATEGY (2026-11-24, design-history.md D24, D25). Everything we build is
  # Rust (txgen here, txflow from its repository plus our patches) and is
  # built with nixpkgs' rustPlatform from the Cargo.lock files; Cardano node
  # binaries are upstream's prebuilt static releases. There is no Haskell
  # toolchain, haskell.nix or CHaP any more: the Haskell txgen was retired
  # after the Rust port reproduced it byte for byte (D24), and with it the
  # iohk-nix input, whose crypto libraries only cardano-api needed.
  #
  # Outputs: packages txgen, txflow, cardano-cli, cardano-node-leios,
  # leios-txgen-scripts and the two images (image-leios-txgen,
  # image-musashi-node; streamed, so load with
  # `$(nix build --print-out-paths .#image-leios-txgen) | podman load`);
  # checks (`nix flake check`: lint, the Rust builds with txgen's tests, the
  # scripts package and the images).
  # Building happens on the host; the agent container cannot build.

  outputs =
    {
      self,
      nixpkgs,
      flake-utils,
      ...
    }:
    flake-utils.lib.eachDefaultSystem (
      system:
      let
        pkgs = import nixpkgs { inherit system; };
        inherit (pkgs) lib;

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
        # Musashi's cardano-node/cardano-cli (the weekly release pinned there): see the file's header
        # for why prebuilt, the version-matching rule and the bump recipe.
        cardano-node-leios = pkgs.callPackage ./nix/cardano-node-leios.nix { };

        cardano-node-bin = pkgs.stdenvNoCC.mkDerivation {
          pname = "cardano-node-bin";
          version = cardanoNodeVersion;
          src = pkgs.fetchurl {
            url = "https://github.com/IntersectMBO/cardano-node/releases/download/${cardanoNodeVersion}/cardano-node-${cardanoNodeVersion}-${
              cardanoNodeAssets.${system}.name
            }.tar.gz";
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
        # cardano-cli alone (a copy of the static binary), so the txgen image
        # does not carry cardano-node and the other tools.
        cardano-cli =
          pkgs.runCommand "cardano-cli-leios-${cardano-node-leios.version}"
            {
              meta = {
                description = "cardano-cli from the Leios-prototype release ${cardano-node-leios.version}";
                mainProgram = "cardano-cli";
                inherit (cardano-node-leios.meta) platforms;
              };
            }
            ''
              mkdir -p $out/bin
              cp ${cardano-node-leios}/bin/cardano-cli $out/bin/
            '';

        # txflow at the vendor/txflow submodule's commit; keep in step with
        # `git submodule status vendor/txflow` (scripts/check-packaging.sh).
        txflowRev = "5c0b0c2632ee98afe50ad79dc130b5ff3727e273";
        txflow = pkgs.callPackage ./nix/txflow.nix { rev = txflowRev; };
        txgen = pkgs.callPackage ./nix/txgen.nix { };
        leios-txgen-scripts = pkgs.callPackage ./nix/leios-txgen-scripts.nix {
          inherit cardano-cli txgen txflow;
        };
        images = pkgs.callPackage ./nix/images.nix {
          inherit
            cardano-node-leios
            cardano-cli
            txgen
            txflow
            leios-txgen-scripts
            ;
          revision = self.rev or self.dirtyRev or "unknown";
        };
        nodeAvailable = lib.elem system cardano-node-leios.meta.platforms;
      in
      {
        packages = {
          inherit txgen txflow;
          default = txgen;
        }
        // lib.optionalAttrs (cardanoNodeAssets ? ${system}) { inherit cardano-node-bin; }
        // lib.optionalAttrs nodeAvailable {
          inherit cardano-node-leios cardano-cli leios-txgen-scripts;
        }
        // lib.optionalAttrs (nodeAvailable && pkgs.stdenv.isLinux) {
          image-leios-txgen = images.leios-txgen;
          image-musashi-node = images.musashi-node;
        };

        # `nix flake check`: the lint (nix/checks.nix), txgen with its tests
        # (its build runs `cargo test`), txflow with our patches, and, where
        # they build, the scripts package and both images.
        checks = {
          inherit (pkgs.callPackage ./nix/checks.nix { }) lint;
          inherit txgen txflow;
        }
        // lib.optionalAttrs nodeAvailable { inherit leios-txgen-scripts; }
        // lib.optionalAttrs (nodeAvailable && pkgs.stdenv.isLinux) {
          image-leios-txgen = images.leios-txgen;
          image-musashi-node = images.musashi-node;
        };

        devShells.default = pkgs.mkShell {
          # Tools on PATH.
          packages =
            # --- Cardano ---
            # Leios-prototype (Musashi, Dijkstra era) cardano-cli and cardano-node,
            # at the release nix/cardano-node-leios.nix pins (bumped weekly by
            # scripts/bump-musashi-node.sh; D25): chain contexts, inclusion checks,
            # sweeps. Validate: `cardano-cli --version` shows the pinned rev.
            lib.optional nodeAvailable cardano-node-leios ++ [
              # --- db-sync extraction and data work ---
              pkgs.postgresql # psql client for running sql/ queries against cardano-db-sync
              pkgs.duckdb # fast ad-hoc analysis of the extracted characteristics tables (CSV/Parquet)
              (pkgs.python3.withPackages (
                ps: with ps; [
                  # Discovery-phase exploration of extracted distributions and
                  # fidelity plots, and the on-chain comparisons in analysis/.
                  numpy
                  pandas
                  pyarrow
                  scipy
                  matplotlib
                ]
              ))

              # --- Images and deployment (inspection only; building and running are host-side) ---
              pkgs.skopeo # inspect and copy OCI image archives without a daemon
              pkgs.yamllint # lints deploy/ kube YAML
              pkgs.kubeconform # schema-checks kube YAML before `podman kube play`

              # --- Rust: txgen (crates/txgen; D24) and txflow (vendor/txflow submodule; D15) ---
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

          shellHook = ''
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
