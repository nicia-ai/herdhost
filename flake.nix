{
  description = "NixOS dev hosts with the latest coding harnesses, reachable with herdr --remote.";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";

    # Development tools move independently from the stable host OS.
    nixpkgs-unstable.url = "github:NixOS/nixpkgs/nixos-unstable";
    rust-overlay.url = "github:oxalica/rust-overlay";
    rust-overlay.inputs.nixpkgs.follows = "nixpkgs-unstable";

    # Rebuilt daily. Keeps its own nixpkgs so its binary cache stays valid.
    llm-agents.url = "github:numtide/llm-agents.nix";

    disko.url = "github:nix-community/disko";
    disko.inputs.nixpkgs.follows = "nixpkgs";

    nixos-anywhere.url = "github:nix-community/nixos-anywhere";
  };

  outputs =
    { self, nixpkgs, disko, nixos-anywhere, ... }@inputs:
    let
      inherit (nixpkgs) lib;

      nixFilesIn =
        directory:
        lib.optionalAttrs (builtins.pathExists directory) (
          lib.mapAttrs' (file: _: lib.nameValuePair (lib.removeSuffix ".nix" file) (directory + "/${file}")) (
            lib.filterAttrs (file: type: type == "regular" && lib.hasSuffix ".nix" file) (
              builtins.readDir directory
            )
          )
        );

      # Workers of `herdhost pool` live in pools/<pool>/, beside the pool.nix
      # they share. The folder is not committed: pools are temporary.
      poolWorkers = lib.concatMapAttrs (
        pool: type: lib.optionalAttrs (type == "directory") (removeAttrs (nixFilesIn (./pools + "/${pool}")) [ "pool" ])
      ) (lib.optionalAttrs (builtins.pathExists ./pools) (builtins.readDir ./pools));

      hostFiles = nixFilesIn ./hosts // poolWorkers;

      mkHost =
        modules:
        lib.nixosSystem {
          modules = [ self.nixosModules.default ] ++ modules;
        };
    in
    {
      nixosModules.default = {
        imports = [
          disko.nixosModules.disko
          ./modules
        ];
        _module.args = { inherit inputs; };
      };

      nixosConfigurations = lib.mapAttrs (
        name: file:
        mkHost [
          { networking.hostName = name; }
          file
        ]
      ) hostFiles;

      packages = lib.mapAttrs (_: packages: {
        inherit (packages) nixos-anywhere;
      }) nixos-anywhere.packages;

      checks = lib.genAttrs [ "x86_64-linux" "aarch64-linux" ] (system: {
        host =
          (mkHost [
            ./tests/example-host.nix
            { nixpkgs.hostPlatform = system; }
          ]).config.system.build.toplevel;
      });
    };
}
