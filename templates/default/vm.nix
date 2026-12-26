# The local VM alone: flake.nix imports this under virtualisation.vmVariant.
{
  virtualisation = {
    graphics = false;
    memorySize = 8192;
    cores = 4;
    diskSize = 40960;
  };

  # Logs anyone at the console in as root: never import this on a real host.
  services.getty.autologinUser = "root";
}
