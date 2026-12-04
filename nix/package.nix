# xsprof derivation: the host CLI plus the two static guest binaries.
#
# Zig comes from nix/zig.nix (pinned 0.17.0), never from nixpkgs. The build is
# offline: only the toolchain fetch is a network step. There are no runtime
# library wrappers and no service files; the product runs on demand.
{
  lib,
  stdenv,
  fetchurl,
  xz,
  stdenvNoCC,
  autoPatchelfHook,
  src,
}:

let
  zig = import ./zig.nix { inherit lib fetchurl xz stdenvNoCC; };
  version = let
    zon = builtins.replaceStrings [ "\n" ] [ " " ] (builtins.readFile ../build.zig.zon);
    matched = builtins.match ".*\\.version = \"([0-9]+\\.[0-9]+\\.[0-9]+)\".*" zon;
  in builtins.head matched;
in
stdenv.mkDerivation {
  pname = "xsprof";
  inherit version src;

  nativeBuildInputs = [ zig autoPatchelfHook ];
  buildInputs = [ stdenv.cc.cc.lib ];

  dontConfigure = true;

  buildPhase = ''
    runHook preBuild
    export HOME="$TMPDIR"
    export XSPROF_ZIG="${zig}/bin/zig"
    export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-global-cache"
    ./tools/zig build -Doptimize=ReleaseSafe --prefix "$out"
    runHook postBuild
  '';

  dontInstall = true;

  meta = {
    description = "Reproducible two-arm A/B lab for Linux scheduling changes";
    homepage = "https://github.com/meillaya/xsprof";
    license = lib.licenses.mit;
    mainProgram = "xsprof";
    platforms = [ "x86_64-linux" "aarch64-linux" "aarch64-darwin" ];
  };
}
