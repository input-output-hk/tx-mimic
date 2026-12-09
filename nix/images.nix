# The two OCI images of design/design-history.md D25, built with
# dockerTools.streamLayeredImage (no image tarball in the Nix store). Load one
# with:
#
#   $(nix build --print-out-paths .#image-tx-mimic) | podman load
#   $(nix build --print-out-paths .#image-musashi-node) | podman load
#
# Both are self-contained: unlike claude-env, PATH comes from the image, not
# from a host /nix/store mount. They are stateless: keys, the node's database,
# the socket and run output are volumes (deploy/tx-mimic.yaml).
{
  dockerTools,
  buildEnv,
  runCommand,
  writeTextDir,
  writeShellApplication,
  bashInteractive,
  coreutils,
  findutils,
  gnugrep,
  gnused,
  gawk,
  less,
  procps,
  jq,
  cacert,
  cardano-node-leios,
  cardano-cli,
  tx-mimic,
  txflow,
  tx-mimic-scripts,
  revision,
}:
let
  # Root in the container is the invoking user on the host (rootless Podman).
  etcFiles = [
    (writeTextDir "etc/passwd" "root:x:0:0:root:/root:${bashInteractive}/bin/bash\n")
    (writeTextDir "etc/group" "root:x:0:\n")
    # Placeholders: Podman bind-mounts the real files over these.
    (writeTextDir "etc/resolv.conf" "")
    (writeTextDir "etc/hosts" "")
    (writeTextDir "etc/hostname" "")
  ];

  baseTools = [
    bashInteractive
    coreutils
    findutils
    gnugrep
    gnused
    gawk
    less
    procps
    jq
  ];

  # No source URL or license label: the repository declares neither yet.
  labels =
    extra:
    {
      "org.opencontainers.image.revision" = revision;
    }
    // extra;

  baseEnv = [
    "PATH=/bin"
    "LANG=C.UTF-8"
    "SSL_CERT_FILE=${cacert}/etc/ssl/certs/ca-bundle.crt"
  ];

  # Musashi's network files (nix/musashi, refreshed by
  # scripts/bump-musashi-node.sh) at /config. Mounting /config overrides them.
  musashiConfig = runCommand "musashi-config" { } ''
    mkdir -p $out/config
    cp ${./musashi}/*.json $out/config/
  '';

  # The node's command: everything it writes goes under /state (the chain
  # database, its ledger snapshots included) and the socket to /ipc. All of it
  # can be changed by environment variable; extra arguments go to `cardano-node
  # run`.
  musashiNodeRun = writeShellApplication {
    name = "musashi-node-run";
    runtimeInputs = [
      coreutils
      cardano-node-leios
    ];
    text = ''
      config_dir="''${CONFIG_DIR:-/config}"
      state_dir="''${STATE_DIR:-/state}"
      socket="''${CARDANO_NODE_SOCKET_PATH:-/ipc/node.socket}"
      mkdir -p "$state_dir/db" "$(dirname "$socket")"
      # A socket left by an unclean stop would make the node fail to bind.
      rm -f "$socket"
      exec cardano-node run \
        --config "$config_dir/config.json" \
        --topology "$config_dir/topology.json" \
        --database-path "$state_dir/db" \
        --socket-path "$socket" \
        --host-addr "''${NODE_HOST_ADDR:-0.0.0.0}" \
        --port "''${NODE_PORT:-3001}" \
        "$@"
    '';
  };
in
{
  tx-mimic = dockerTools.streamLayeredImage {
    name = "tx-mimic";
    tag = "latest";
    contents = [
      (buildEnv {
        name = "tx-mimic-env";
        paths = baseTools ++ [
          tx-mimic-scripts
          tx-mimic
          txflow
          cardano-cli
        ];
      })
    ]
    ++ etcFiles;
    extraCommands = ''
      mkdir -p work keys ipc tmp root
      chmod 1777 tmp
    '';
    config = {
      User = "0";
      WorkingDir = "/work";
      Env = baseEnv ++ [
        "HOME=/root"
        "TX_MIMIC_WORK=/work"
        "KEYS_DIR=/keys"
        "CARDANO_NODE_SOCKET_PATH=/ipc/node.socket"
      ];
      # A toolbox: work happens through `podman exec` (run-batch, tx-mimic, txflow).
      # As PID 1, a bare `sleep infinity` ignores SIGTERM, so every
      # `kube play --replace` or `kube down` waited 10 s for SIGKILL; bash
      # exits on TERM.
      Cmd = [
        "/bin/bash"
        "-c"
        "trap 'exit 0' TERM INT; sleep infinity & wait"
      ];
      Volumes = {
        "/work" = { };
        "/keys" = { };
        "/ipc" = { };
      };
      Labels = labels {
        "org.opencontainers.image.title" = "tx-mimic";
        "org.opencontainers.image.description" =
          "Mainnet-shaped Cardano workloads for Leios testnets: tx-mimic, txflow, cardano-cli and run-batch";
        "org.opencontainers.image.version" = tx-mimic.version;
        "io.tx-mimic.txflow" = txflow.version;
        "io.tx-mimic.musashi-release" = cardano-node-leios.version;
      };
    };
  };

  musashi-node = dockerTools.streamLayeredImage {
    name = "musashi-node";
    tag = "latest";
    contents = [
      (buildEnv {
        name = "musashi-node-env";
        paths = baseTools ++ [
          cardano-node-leios
          musashiNodeRun
          musashiConfig
        ];
      })
    ]
    ++ etcFiles;
    extraCommands = ''
      mkdir -p state ipc tmp root
      chmod 1777 tmp
    '';
    config = {
      User = "0";
      # The network files name each other relatively (genesis files, the peer
      # snapshot); working from /config resolves them either way.
      WorkingDir = "/config";
      Env = baseEnv ++ [
        "HOME=/root"
        "CARDANO_NODE_SOCKET_PATH=/ipc/node.socket"
      ];
      Cmd = [ "/bin/musashi-node-run" ];
      ExposedPorts."3001/tcp" = { };
      Volumes = {
        "/state" = { };
        "/ipc" = { };
      };
      Labels = labels {
        "org.opencontainers.image.title" = "musashi-node";
        "org.opencontainers.image.description" =
          "Leios-prototype cardano-node for the Musashi testnet, with Musashi's network files";
        "org.opencontainers.image.version" = cardano-node-leios.version;
        "io.tx-mimic.node-rev" = cardano-node-leios.rev;
      };
    };
  };
}
