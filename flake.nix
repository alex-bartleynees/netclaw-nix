{
  description = "NetClaw - self-hosted AI operations agent (CLI + daemon)";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs = { self, nixpkgs }:
    let
      systems = [ "x86_64-linux" "aarch64-linux" "aarch64-darwin" ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems f;
    in
    {
      packages = forAllSystems (system:
        let pkgs = import nixpkgs { inherit system; };
        in {
          netclaw = pkgs.callPackage ./package.nix { };
          skillserver = pkgs.callPackage ./skillserver.nix { };
          default = self.packages.${system}.netclaw;
        });

      nixosModules.default = self.nixosModules.netclaw;
    };
}
