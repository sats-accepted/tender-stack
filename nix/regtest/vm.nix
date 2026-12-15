# Spec 07: the regtest network as a QEMU guest on user networking, its export and SSH key shared with the launcher.
{ modulesPath, ... }:
{
  imports = [ "${modulesPath}/virtualisation/qemu-vm.nix" ];

  system.stateVersion = "26.05";
  networking.hostName = "regtest";

  services = {
    lsp = {
      regtest = {
        enable = true;
        firewall.interfaces = [ "eth0" ];
        rpcAllowFrom = [ "10.0.2.2" ];
        exportDirectory = "/export";
      };

      # The profile leaves VSS to its host (spec 07), which this guest is.
      vss-server = {
        enable = true;
        bindAddress = "0.0.0.0";
        firewall.interfaces = [ "eth0" ];
      };
    };

    openssh = {
      enable = true;
      settings.PasswordAuthentication = false;
    };
  };

  virtualisation = {
    graphics = false;
    memorySize = 2048;
    cores = 2;
    diskSize = 4096;
    sharedDirectories = {
      export = {
        source = ''"$REGTEST_EXPORT"'';
        target = "/export";
        securityModel = "none";
      };
      control = {
        source = ''"$REGTEST_CONTROL"'';
        target = "/control";
        securityModel = "none";
      };
    };
  };

  systemd.services.regtest-ssh-key = {
    wantedBy = [ "multi-user.target" ];
    before = [ "sshd.service" ];
    serviceConfig.Type = "oneshot";
    script = ''
      install -d -m 0700 /root/.ssh
      install -m 0600 /control/authorized_keys /root/.ssh/authorized_keys
    '';
  };
}
