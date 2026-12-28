# Spec: specs/architecture.md: a TCP listener's options, host:port formatting, firewall rules, and assertions.
lib:
let
  inherit (lib)
    genAttrs
    mkOption
    types
    ;

  address = import ./address.nix lib;
in
{
  # `bindAddress` and `interfaces` are descriptions; `port` is the option's attributes, at least its default and description.
  options =
    {
      bindAddress,
      port,
      interfaces,
    }:
    {
      bindAddress = mkOption {
        type = address.ipType;
        default = "127.0.0.1";
        example = "0.0.0.0";
        description = bindAddress;
      };

      port = mkOption ({ type = types.port; } // port);

      firewall = {
        managed = mkOption {
          type = types.bool;
          default = true;
          description = "Whether this module manages firewall rules through `networking.firewall`. Set to `false` only when an external firewall or security group filters the port.";
        };

        interfaces = mkOption {
          type = types.listOf types.str;
          default = [ ];
          description = interfaces;
        };
      };
    };

  hostPort = cfg: address.formatHostPort cfg.bindAddress cfg.port;
  unbracketedHostPort = cfg: address.formatUnbracketedHostPort cfg.bindAddress cfg.port;

  # `path` is the options' path, `server` what listens, both as the messages name them.
  assertions =
    {
      cfg,
      path,
      server,
      firewallEnabled,
    }:
    [
      {
        assertion = cfg.firewall.interfaces == [ ] || !address.isLoopback cfg.bindAddress;
        message = "${path}.firewall.interfaces opens a port ${server} does not listen on: set ${path}.bindAddress to an address those interfaces reach, such as 0.0.0.0 or ::.";
      }
      {
        assertion = !cfg.firewall.managed || address.isLoopback cfg.bindAddress || firewallEnabled;
        message = "${path}.bindAddress is beyond loopback while networking.firewall.enable is off, so nothing the module can see filters ${server}'s port: enable the firewall, set ${path}.firewall.managed = false if an external firewall filters it, or bind to loopback.";
      }
      {
        assertion = cfg.firewall.managed || cfg.firewall.interfaces == [ ];
        message = "${path}.firewall.interfaces cannot be set while ${path}.firewall.managed is false: clear firewall.interfaces or set firewall.managed = true.";
      }
    ];

  # For networking.firewall.interfaces.
  rules =
    cfg:
    genAttrs cfg.firewall.interfaces (_: {
      allowedTCPPorts = [ cfg.port ];
    });
}
