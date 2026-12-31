# The local VM alone: flake.nix imports this under virtualisation.vmVariant.
{ config, lib, ... }:
let
  stack = config.services.tender-stack;
  proxyOn = stack.proxy.enable or false;
  proxied = kind: net: proxyOn && (stack.proxy.${kind}.${net}.enable or false);
  exposeOnVmNic =
    cond:
    lib.mkIf cond {
      bindAddress = lib.mkVMOverride "0.0.0.0";
      firewall = {
        managed = lib.mkVMOverride true;
        interfaces = lib.mkVMOverride [ "eth0" ];
      };
    };
in
{
  virtualisation = {
    graphics = false;
    memorySize = 8192;
    cores = 4;
    diskSize = 40960;
  };

  # Forwarded QEMU traffic arrives on the guest NIC, not guest loopback.
  networking.firewall.enable = lib.mkVMOverride true;

  services = {
    # Logs anyone at the console in as root: never import this on a real host.
    getty.autologinUser = "root";
    firewalld.enable = lib.mkVMOverride false;
    tender-stack = {
      esplora = lib.mapAttrs (net: c: exposeOnVmNic (c.enable && !proxied "esplora" net)) stack.esplora;
      vss-server = lib.mapAttrs (net: c: exposeOnVmNic (c.enable && !proxied "vss" net)) stack.vss-server;
      rgs = lib.mapAttrs (
        net: c: exposeOnVmNic (c.enable && c.http.enable && !proxied "rgs" net)
      ) stack.rgs;
      fulcrum = lib.mapAttrs (_: c: exposeOnVmNic c.enable) stack.fulcrum;
      ldk-server = lib.mapAttrs (_: c: exposeOnVmNic c.enable) stack.ldk-server;
      proxy = lib.mkIf proxyOn {
        bindAddresses = lib.mkVMOverride [ "0.0.0.0" ];
        firewall = {
          managed = lib.mkVMOverride true;
          interfaces = lib.mkVMOverride [ "eth0" ];
        };
        proxyProtocol = {
          enable = lib.mkVMOverride false;
          trustedProxies = lib.mkVMOverride [ ];
        };
        acme.certCheckGraceSeconds = lib.mkVMOverride (365 * 86400);
      };
      relay-client.enable = lib.mkVMOverride false;
    };
  };
}
