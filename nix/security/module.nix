# Spec: specs/architecture.md: host hardening options.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.tender-stack.security;

  rules =
    verb:
    lib.concatMapStrings
      (method: ''
        <${verb} send_destination="org.freedesktop.systemd1" send_interface="org.freedesktop.systemd1.${method.interface}" send_member="${method.member}"/>
      '')
      (
        [
          {
            interface = "Manager";
            member = "GetUnitProcesses";
          }
        ]
        ++
          map
            (interface: {
              inherit interface;
              member = "GetProcesses";
            })
            [
              "Service"
              "Slice"
              "Scope"
              "Socket"
              "Mount"
              "Swap"
            ]
      );

  policy = pkgs.writeTextDir "etc/dbus-1/system.d/tender-stack-hide-proc.conf" ''
    <!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-BUS Bus Configuration 1.0//EN" "https://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
    <busconfig>
    <policy context="default">
    ${rules "deny"}</policy>
    <policy group="proc">
    ${rules "allow"}</policy>
    </busconfig>
  '';
in
{
  options.services.tender-stack.security.dbusHideProcessInformation = lib.mkOption {
    type = lib.types.bool;
    default = false;
    description = ''
      Whether to deny systemd's D-Bus process listing methods to all but root
      and members of the `proc` group. `/proc` itself is not restricted.
    '';
  };

  config = lib.mkIf cfg.dbusHideProcessInformation {
    users.groups.proc = { };
    # Later rules win: this file must follow every package that carries systemd's allows.
    services.dbus.packages = lib.mkAfter [ policy ];
  };
}
