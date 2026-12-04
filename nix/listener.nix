# Specs 01, 03, 04: a TCP listener's options, the firewall rule for its port, and the two assertions that keep that rule meaningful.
lib:
let
  inherit (lib)
    genAttrs
    hasPrefix
    mkOption
    types
    ;

  onLoopback = cfg: hasPrefix "127." cfg.bindAddress;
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
        type = types.strMatching "((25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])\\.){3}(25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])";
        default = "127.0.0.1";
        example = "0.0.0.0";
        description = bindAddress;
      };

      port = mkOption ({ type = types.port; } // port);

      firewall.interfaces = mkOption {
        type = types.listOf types.str;
        default = [ ];
        description = interfaces;
      };
    };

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
        assertion = cfg.firewall.interfaces == [ ] || !onLoopback cfg;
        message = "${path}.firewall.interfaces opens a port ${server} does not listen on: set ${path}.bindAddress to an address those interfaces reach, such as 0.0.0.0.";
      }
      {
        assertion = onLoopback cfg || firewallEnabled;
        message = "${path}.bindAddress is beyond loopback while networking.firewall.enable is off, so nothing the module can see filters ${server}'s port: enable the firewall or bind to 127.0.0.1.";
      }
    ];

  # For networking.firewall.interfaces.
  rules =
    cfg:
    genAttrs cfg.firewall.interfaces (_: {
      allowedTCPPorts = [ cfg.port ];
    });
}
