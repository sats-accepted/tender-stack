# Spec: specs/architecture.md: remote bitcoind option schema for RPC and REST consumers.
lib:
let
  inherit (lib)
    mkOption
    optionalAttrs
    types
    ;

  address = import ./address.nix lib;

  rpcUserType = types.addCheck (types.strMatching "[A-Za-z0-9_-]+") (u: u != "__cookie__") // {
    description = "Bitcoin Core RPC username (letters, digits, _ and -, not __cookie__)";
  };

  remoteAddressType = types.addCheck address.ipType (a: !address.isWildcard a) // {
    description = "non-wildcard IPv4 or non-link-local IPv6 address";
  };
in
{
  option =
    {
      withUser,
      withPasswordFile,
      description,
    }:
    mkOption {
      type = types.nullOr (
        types.submodule {
          options = {
            address = mkOption {
              type = remoteAddressType;
              description = "Non-wildcard IPv4 or non-link-local IPv6 address of the remote bitcoind.";
            };
            port = mkOption {
              type = types.ints.between 1 65535;
              description = "TCP port of the remote bitcoind endpoint.";
            };
          }
          // optionalAttrs withUser {
            user = mkOption {
              type = rpcUserType;
              description = "RPC username configured on the remote bitcoind.";
            };
          }
          // optionalAttrs withPasswordFile {
            passwordFile = mkOption {
              type = types.pathWith {
                inStore = false;
                absolute = true;
              };
              description = "Path outside the Nix store holding the RPC password, loaded via systemd `LoadCredential`.";
            };
          };
        }
      );
      default = null;
      inherit description;
    };
}
