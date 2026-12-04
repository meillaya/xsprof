{
  description = "xsprof - reproducible two-arm A/B lab for Linux scheduling changes";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs = { self, nixpkgs }:
    let
      inherit (nixpkgs) lib;
      systems = [ "x86_64-linux" "aarch64-linux" "aarch64-darwin" ];
      forAllSystems = f: lib.genAttrs systems (system: f {
        inherit system;
        pkgs = nixpkgs.legacyPackages.${system};
      });

      zigFor = pkgs: pkgs.callPackage ./nix/zig.nix { };

      # Only the build inputs; docs, QA, fixtures and evidence never enter the
      # installed store path.
      packageSrc = lib.fileset.toSource {
        root = ./.;
        fileset = lib.fileset.unions [
          ./build.zig
          ./build.zig.zon
          ./src
          ./tools/zig
          ./README.md
          ./LICENSE
        ];
      };

      xsprofFor = pkgs: pkgs.callPackage ./nix/package.nix { src = packageSrc; };
    in
    {
      packages = forAllSystems ({ pkgs, ... }: {
        xsprof = xsprofFor pkgs;
        default = xsprofFor pkgs;
        # Pinned toolchain output for offline prewarming.
        "zig-0.17.0" = zigFor pkgs;
      });

      devShells = forAllSystems ({ pkgs, ... }:
        let zig = zigFor pkgs;
        in {
          default = pkgs.mkShell {
            packages = [ zig pkgs.git pkgs.curl pkgs.xz pkgs.python3 pkgs.nixfmt pkgs.shellcheck ];
            env.XSPROF_ZIG = "${zig}/bin/zig";
            shellHook = ''
              echo "xsprof dev shell: Zig ${zig.version} (pinned by nix/zig.nix)"
              echo "gates: ./tools/zig build check | ./tools/zig build lab-smoke (KVM)"
            '';
          };
        });

      checks = forAllSystems ({ pkgs, ... }:
        import ./nix/checks.nix { inherit pkgs packageSrc; });

      formatter = forAllSystems ({ pkgs, ... }: pkgs.nixfmt);

      overlays.default = final: prev: {
        xsprof = final.callPackage ./nix/package.nix { src = packageSrc; };
      };
    };
}
