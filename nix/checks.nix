# Flake checks: deterministic and offline. The KVM A/B gate is not here; it
# must be run on a KVM host via `./tools/zig build lab-smoke`.
{ pkgs, packageSrc }:

let
  xsprof = pkgs.callPackage ./package.nix { src = packageSrc; };
in
{
  package = pkgs.runCommand "xsprof-package-check" { } ''
    ${xsprof}/bin/xsprof version | grep -q '^xsprof '
    ${xsprof}/bin/xsprof help | grep -q 'xsprof ab'
    ${xsprof}/bin/xsprof ab --help > /dev/null
    test -f ${xsprof}/bin/xsprof-guest
    test -f ${xsprof}/bin/xsprof-workload
    touch $out
  '';
}
