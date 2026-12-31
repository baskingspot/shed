{
  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    flake-parts.follows = "baskingspot/flake-parts";
    baskingspot = {
      url = "github:baskingspot/nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    inputs@{ flake-parts, ... }:
    flake-parts.lib.mkFlake { inherit inputs; } {
      # imports and inputsFrom below mirror each other, including the
      # toolchain version: pick that once, in the import.
      imports = with inputs.baskingspot.flakeModules; [
        base
        shed
        docs
        shell
        zig."0.17"
      ];

      perSystem =
        {
          pkgs,
          config,
          ...
        }:
        let
          # zigPackages and zigPackage, the package set and the derivation,
          # are in the org overlay.
          orgPkgs = pkgs.extend inputs.baskingspot.overlays.default;
        in
        {
          packages =
            let
              shed = orgPkgs.callPackage ./nix/package.nix { };
            in
            {
              shed = pkgs.lib.mkForce shed;
              default = shed;
            };

          devShells.default = pkgs.mkShell {
            inputsFrom = [
              config.devShells.base
              config.devShells.shed
              config.devShells.docs
              config.devShells.shell
              config.devShells."zig-0-17"
            ];
          };
        };
    };
}
