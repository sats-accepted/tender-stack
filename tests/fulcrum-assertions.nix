# Spec 03: Fulcrum, the module's assertions, evaluated without a VM.
{ pkgs, module }:
let
  inherit (pkgs) lib;

  # The option named first by each services.lsp.fulcrum assertion that fails.
  failing =
    settings:
    let
      inherit
        (pkgs.nixos [
          module
          {
            services.lsp.fulcrum.mutinynet.enable = true;
            system.stateVersion = lib.trivial.release;
          }
          settings
        ])
        config
        ;
    in
    # Conditions first: other modules' messages may not evaluate while their assertions hold.
    map (a: lib.head (lib.splitString " " a.message)) (
      lib.filter (a: !a.assertion && lib.hasPrefix "services.lsp.fulcrum." a.message) config.assertions
    );

  wrong = lib.runTests {
    testLoopbackWithoutFirewall = {
      expr = failing { networking.firewall.enable = false; };
      expected = [ ];
    };
    testBeyondLoopbackWithoutFirewall = {
      expr = failing {
        # RFC 5737's documentation range: any address outside 127/8 counts.
        services.lsp.fulcrum.mutinynet.bindAddress = "192.0.2.1";
        networking.firewall.enable = false;
      };
      expected = [ "services.lsp.fulcrum.mutinynet.bindAddress" ];
    };
    testInterfaceOnLoopback = {
      expr = failing { services.lsp.fulcrum.mutinynet.firewall.interfaces = [ "eth1" ]; };
      expected = [ "services.lsp.fulcrum.mutinynet.firewall.interfaces" ];
    };
    testInterfaceBeyondLoopback = {
      expr = failing {
        services.lsp.fulcrum.mutinynet = {
          bindAddress = "0.0.0.0";
          firewall.interfaces = [ "eth1" ];
        };
      };
      expected = [ ];
    };
    testMountOverSymlink = {
      expr = failing {
        fileSystems."/var/lib/fulcrum-mutinynet" = {
          device = "/mnt/hdd/fulcrum";
          fsType = "none";
          options = [ "bind" ];
        };
      };
      expected = [ "services.lsp.fulcrum.mutinynet:" ];
    };
    testMountOverPrivate = {
      expr = failing {
        fileSystems."/var/lib/private/fulcrum-mutinynet" = {
          device = "/mnt/hdd/fulcrum";
          fsType = "none";
          options = [ "bind" ];
        };
      };
      expected = [ ];
    };
  };
in
pkgs.runCommand "fulcrum-assertions" { } (
  if wrong == [ ] then
    "touch $out"
  else
    "echo ${lib.escapeShellArg (builtins.toJSON wrong)} >&2; exit 1"
)
