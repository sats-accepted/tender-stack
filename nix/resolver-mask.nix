# Spec: specs/architecture.md: create-only mount points and nscd runtime preservation for local resolver masking.
{
  key = "tender-stack#resolver-mask";
  _file = ./resolver-mask.nix;
  imports = [
    (
      {
        config,
        lib,
        pkgs,
        ...
      }:
      let
        inherit (lib)
          getExe'
          mkDefault
          mkIf
          mkOption
          optional
          types
          ;

        enabled = config.services.tender-stack.internal.maskLocalResolvers;
        nscdUser = if config.services.nscd.enable then config.services.nscd.user else "root";
        nscdGroup = if config.services.nscd.enable then config.services.nscd.group else "root";
        resolveUser = if config.services.resolved.enable then "systemd-resolve" else "root";
        resolveGroup = if config.services.resolved.enable then "systemd-resolve" else "root";
      in
      {
        options.services.tender-stack.internal = {
          maskLocalResolvers = mkOption {
            type = types.bool;
            default = false;
            internal = true;
            description = "Whether any enabled services.tender-stack unit masks local resolver Unix sockets.";
          };

          localResolverPaths = mkOption {
            type = types.listOf types.str;
            readOnly = true;
            internal = true;
            default = [
              "/run/nscd"
              "/run/systemd/resolve"
              "/run/dbus"
            ]
            ++ optional config.services.avahi.enable "/run/avahi-daemon";
            description = "Local resolver Unix socket directories masked inside AF_UNIX non-DNS units.";
          };
        };

        config = mkIf enabled {
          # Create-only `:` prefixes keep existing nscd and systemd-resolved ownership intact (tmpfiles.d(5), systemd 262.2).
          systemd.tmpfiles.rules = [
            "d /run/nscd :0755 :${nscdUser} :${nscdGroup} -"
            "d /run/systemd/resolve :0755 :${resolveUser} :${resolveGroup} -"
            "d /run/dbus :0755 :root :root -"
          ];

          systemd.services.nscd = mkIf config.services.nscd.enable {
            serviceConfig = {
              # Removing /run/nscd on restart would drop the mask in running units.
              RuntimeDirectoryPreserve = mkDefault true;
              ExecStartPre = mkIf (!config.services.nscd.enableNsncd) [
                "+${getExe' pkgs.coreutils "env"} HOME=/var/empty ${getExe' pkgs.coreutils "rm"} -f /run/nscd/nscd.pid"
              ];
            };
          };
        };
      }
    )
  ];
}
