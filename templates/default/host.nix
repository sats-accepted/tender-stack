# What tender-stack.toml does not say about this host.
{
  # The release this host was first installed with; do not raise it on upgrade.
  system.stateVersion = "26.11";

  # On bare metal or a cloud machine:
  # - copy the machine's hardware-configuration.nix beside this file and
  #   `git add` it: the flake does not see untracked files;
  # - set the bootloader, which that file leaves out, for example
  #   boot.loader.systemd-boot.enable = true;
  # - let yourself in:
  #   services.openssh.enable = true;
  #   users.users.root.openssh.authorizedKeys.keys = [ "ssh-ed25519 AAAA..." ];
}
