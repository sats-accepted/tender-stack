{
  description = "A Lightning deployment described by lsp.toml";

  inputs = {
    lsp.url = "github:amackillop/lightning-service-provider";
    nixpkgs.follows = "lsp/nixpkgs";
  };

  outputs =
    {
      self,
      lsp,
      nixpkgs,
    }:
    let
      inherit (nixpkgs) lib;
      forAllSystems = lib.genAttrs [
        "x86_64-linux"
        "aarch64-linux"
      ];
    in
    {
      nixosModules.node = {
        imports = [
          lsp.nixosModules.default
          { services.lsp.deployment.configFile = ./lsp.toml; }
          ./host.nix
          { virtualisation.vmVariant.imports = [ ./vm.nix ]; }
        ];
      };

      packages = forAllSystems (system: {
        vm = nixpkgs.legacyPackages.${system}.writeShellApplication {
          name = "lsp-vm";
          # The disk holds the node's keys: owner only, and outside this repository.
          text = ''
            umask 077
            state_dir="''${XDG_STATE_HOME:-$HOME/.local/state}/lsp-vm"
            mkdir -p "$state_dir"
            chmod 700 "$state_dir"
            export NIX_DISK_IMAGE="''${NIX_DISK_IMAGE:-$state_dir/node.qcow2}"
            exec ${
              lib.getExe
                (lib.nixosSystem {
                  inherit system;
                  modules = [ self.nixosModules.node ];
                }).config.system.build.vm
            } "$@"
          '';
        };
      });

      nixosConfigurations = lib.optionalAttrs (builtins.pathExists ./hardware-configuration.nix) {
        node = lib.nixosSystem {
          system = "x86_64-linux";
          modules = [
            self.nixosModules.node
            ./hardware-configuration.nix
          ];
        };
      };

      devShells = forAllSystems (system: {
        default = nixpkgs.legacyPackages.${system}.mkShell {
          packages = with nixpkgs.legacyPackages.${system}; [
            deadnix
            just
            nixfmt
            statix
          ];
        };
      });
    };
}
