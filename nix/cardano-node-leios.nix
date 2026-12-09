# Leios-prototype cardano-node and cardano-cli (plus upstream's tx-firehose and
# mempool-monitor) for the Musashi testnet, from upstream's prebuilt,
# musl-static release tarball rather than built from source.
#
# Adapted from bwbush/ouroboros-leios-exploration nix/cardano-node-leios.nix;
# input-output-hk/arc-leios-ha (baselining/runtime/bundle.nix) obtains the same
# tarballs. Building from source instead pulls a haskell.nix closure with
# import-from-derivation and, without cache.iog.io, a GHC build.
#
# Used by tx-mimic work on Musashi: `cardano-cli dijkstra query …` for txflow's
# chain context (protocol parameters, tip, funding UTxOs) and
# `cardano-cli dijkstra transaction submit` for smoke tests. Note that
# `cardano-cli latest` is Conway; Musashi (Dijkstra era) needs `dijkstra`.
#
# THE LATEST WEEKLY RELEASE (design/design-history.md D25, superseding D17's rule of
# following the Operations Book's recommended week). The pin moves with
# `bash scripts/bump-musashi-node.sh`, which picks the newest rc-YYYYwNN
# release, refuses one below Musashi's `MinNodeVersion`
# (https://book.play.dev.cardano.org/environments-pre/leios/config.json),
# rewrites `version`, `rev` and both Linux hashes below, refreshes the network
# files in nix/musashi/, and prints the release notes: look for "respin" or
# "resync" before committing a bump. The same pin is the dev shell's
# cardano-cli, the tx-mimic image's cardano-cli and the musashi-node image's
# node.
{
  lib,
  stdenvNoCC,
  fetchurl,
}:
let
  version = "rc-2026w49a";

  # The intersectmbo/cardano-node commit (branch leios-prototype) this release
  # was built from, per the release tag's flake.lock (set by the bump script); the
  # install check confirms the binaries report it.
  rev = "e03416909feecf583004640c7b914b40f780f95c";

  # Upstream's published asset digests (they match its .sha256 files), as SRI.
  # x86_64-linux hex: 10ecd2cd8a862b4a7a3540fec13d4ba50d0cdf0736372353a4df05255576907c
  srcs = {
    x86_64-linux = "sha256-EOzSzYqGK0p6NUD+wT1LpQ0M3wc2NyNTpN8FJVV2kHw=";
    aarch64-linux = "sha256-kzSDJ9ZRzbgraXzVQUWTg0/FkxOKJY4tU3ks9imlDXY=";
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
