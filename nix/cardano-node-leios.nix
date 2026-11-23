# Leios-prototype cardano-node and cardano-cli (plus upstream's tx-firehose and
# mempool-monitor) for the Musashi testnet, from upstream's prebuilt,
# musl-static release tarball rather than built from source.
#
# Adapted from bwbush/ouroboros-leios-exploration nix/cardano-node-leios.nix;
# input-output-hk/arc-leios-ha (baselining/runtime/bundle.nix) obtains the same
# tarballs. Building from source instead pulls a haskell.nix closure with
# import-from-derivation and, without cache.iog.io, a GHC build.
#
# Used by txgen work on Musashi: `cardano-cli dijkstra query …` for txflow's
# chain context (protocol parameters, tip, funding UTxOs) and
# `cardano-cli dijkstra transaction submit` for smoke tests. Note that
# `cardano-cli latest` is Conway; Musashi (Dijkstra era) needs `dijkstra`.
#
# MATCH THE WEEK TO THE NETWORK. `version` must satisfy Musashi's
# `MinNodeVersion` (https://book.play.dev.cardano.org/environments-pre/leios/config.json;
# "11.2.0.164-rc-2026w44" on 2026-11-23) and follow the Musashi Operations
# Book's recommendation (rc-2026w45 on 2026-11-23); a mismatched week can sync
# and later reject blocks. To bump:
#
#   TAG=rc-2026wNN
#   gh release view "$TAG" --repo input-output-hk/ouroboros-leios --json assets \
#     --jq '.assets[] | select(.name|endswith(".tar.gz")) | "\(.name) \(.digest)"'
#   python3 -c "import base64,sys; print('sha256-'+base64.b64encode(bytes.fromhex(sys.argv[1])).decode())" <hex>
#   gh api "repos/input-output-hk/ouroboros-leios/contents/flake.lock?ref=$TAG" \
#     -H "Accept: application/vnd.github.raw" | jq -r '.nodes["cardano-node-leios"].locked.rev'
#
# and update `version`, `rev` and both Linux hashes together.
{
  lib,
  stdenvNoCC,
  fetchurl,
}:
let
  version = "rc-2026w45";

  # The intersectmbo/cardano-node commit (branch leios-prototype) this release
  # was built from, per the release tag's flake.lock (checked 2026-11-23); the
  # install check confirms the binaries report it.
  rev = "7b8ca5a178ee47a6f34be88de299ce936588bf9d";

  # Upstream's published asset digests (they match its .sha256 files), as SRI.
  # x86_64-linux hex: 68cb77025be255cf46bee1686bdaaa7db633084a140263cbaec7b9fa7d5bb381
  srcs = {
    x86_64-linux = "sha256-aMt3AlviVc9GvuFoa9qqfbYzCEoUAmPLrse5+n1bs4E=";
    aarch64-linux = "sha256-9WoIKhgYKnuE/KFWgqkTV+VoAy4G52rJ6c6ADPzDEa0=";
  };

  inherit (stdenvNoCC.hostPlatform) system;
in
stdenvNoCC.mkDerivation {
  pname = "cardano-node-leios";
  inherit version;

  src = fetchurl {
    url = "https://github.com/input-output-hk/ouroboros-leios/releases/download/${version}/cardano-node-leios-${system}.tar.gz";
    hash =
      srcs.${system}
        or (throw "cardano-node-leios: no upstream release asset for ${system} (have: ${lib.concatStringsSep ", " (lib.attrNames srcs)})");
  };

  # The tarball holds only bin/.
  sourceRoot = ".";

  dontConfigure = true;
  dontBuild = true;

  # Static musl binaries: nothing for patchelf or strip to do.
  dontFixup = true;

  installPhase = ''
    runHook preInstall
    mkdir -p $out/bin
    cp -a bin/. $out/bin/
    runHook postInstall
  '';

  # The binary runs and is the build we think it is.
  doInstallCheck = true;
  installCheckPhase = ''
    runHook preInstallCheck
    $out/bin/cardano-cli --version | tee version.txt
    grep -q "${rev}" version.txt
    runHook postInstallCheck
  '';

  passthru = { inherit rev; };

  meta = {
    description = "Prebuilt Leios-prototype cardano-node, cardano-cli, tx-firehose and mempool-monitor (${version})";
    homepage = "https://github.com/input-output-hk/ouroboros-leios";
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    license = lib.licenses.asl20;
    platforms = lib.attrNames srcs;
    mainProgram = "cardano-cli";
  };
}
