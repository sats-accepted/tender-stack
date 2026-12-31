{
  description = "A Lightning deployment described by tender-stack.toml";

  inputs = {
    tender-stack.url = "github:amackillop/lightning-service-provider";
    nixpkgs.follows = "tender-stack/nixpkgs";
  };

  outputs =
    {
      self,
      tender-stack,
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
          tender-stack.nixosModules.default
          { services.tender-stack.deployment.configFile = ./tender-stack.toml; }
          ./host.nix
          { virtualisation.vmVariant.imports = [ ./vm.nix ]; }
        ];
      };

      packages = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          vmSystem = lib.nixosSystem {
            inherit system;
            modules = [ self.nixosModules.node ];
          };
          stackCfg = vmSystem.config.virtualisation.vmVariant.services.tender-stack;
          proxyOn = stackCfg.proxy.enable or false;
          proxied = kind: net: proxyOn && (stackCfg.proxy.${kind}.${net}.enable or false);
          enabled = service: lib.filterAttrs (_: c: c.enable) stackCfg.${service};
          perNet = service: f: lib.concatLists (lib.mapAttrsToList f (enabled service));
          loopbackForwards =
            perNet "esplora" (
              net: c:
              lib.optional (!proxied "esplora" net) {
                label = "esplora-${net}";
                hostPort = c.port;
                guestPort = c.port;
              }
            )
            ++ perNet "fulcrum" (
              net: c: [
                {
                  label = "fulcrum-${net}";
                  hostPort = c.port;
                  guestPort = c.port;
                }
              ]
            )
            ++ perNet "vss-server" (
              net: c:
              lib.optional (!proxied "vss" net) {
                label = "vss-server-${net}";
                hostPort = c.port;
                guestPort = c.port;
              }
            )
            ++ perNet "rgs" (
              net: c:
              lib.optional (c.http.enable && !proxied "rgs" net) {
                label = "rgs-${net}-http";
                hostPort = c.port;
                guestPort = c.port;
              }
            )
            ++ perNet "ldk-server" (
              net: c: [
                {
                  label = "ldk-server-${net}-p2p";
                  hostPort = c.port;
                  guestPort = c.port;
                }
              ]
            )
            # Host 8443 avoids binding privileged port 443 in unprivileged QEMU.
            ++ lib.optional proxyOn {
              label = "proxy-https";
              hostPort = 8443;
              guestPort = 443;
            };
          hostfwdSpec = lib.concatMapStringsSep "," (
            f: "hostfwd=tcp:127.0.0.1:${toString f.hostPort}-:${toString f.guestPort}"
          ) loopbackForwards;
          forwardLines = lib.concatMapStringsSep "\n" (
            f:
            "tender-stack-vm: forwarding 127.0.0.1:${toString f.hostPort} -> guest:${toString f.guestPort} (${f.label})"
          ) loopbackForwards;
          mkVmWrapper =
            vmBin:
            pkgs.writeShellApplication {
              name = "tender-stack-vm";
              passthru = {
                inherit loopbackForwards;
                mkWrapper = mkVmWrapper;
              };
              # The disk holds the node's keys: owner only, and outside this repository.
              text = ''
                umask 077
                expose_loopback=0
                args=()
                while [ "$#" -gt 0 ]; do
                  case "$1" in
                    --expose-loopback)
                      expose_loopback=1
                      shift
                      ;;
                    --)
                      shift
                      args+=("$@")
                      break
                      ;;
                    *)
                      args+=("$1")
                      shift
                      ;;
                  esac
                done

                if [ "$expose_loopback" -eq 1 ]; then
                  forwards=${lib.escapeShellArg hostfwdSpec}
                  if [ -n "$forwards" ]; then
                    existing="''${QEMU_NET_OPTS:-}"
                    existing="''${existing%,}"
                    export QEMU_NET_OPTS="''${existing:+$existing,}$forwards"
                    printf '%s\n' ${lib.escapeShellArg forwardLines} >&2
                  else
                    printf '%s\n' "tender-stack-vm: no client-facing ports enabled to forward" >&2
                  fi
                fi

                state_dir="''${XDG_STATE_HOME:-$HOME/.local/state}/tender-stack-vm"
                mkdir -p "$state_dir"
                chmod 700 "$state_dir"
                export NIX_DISK_IMAGE="''${NIX_DISK_IMAGE:-$state_dir/node.qcow2}"
                exec ${vmBin} "''${args[@]}"
              '';
            };
        in
        {
          vm = mkVmWrapper (lib.getExe vmSystem.config.system.build.vm);
        }
      );

      nixosConfigurations = lib.optionalAttrs (builtins.pathExists ./hardware-configuration.nix) {
        node = lib.nixosSystem {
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
