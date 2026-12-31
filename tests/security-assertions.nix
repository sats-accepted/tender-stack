# Spec: specs/architecture.md: the D-Bus process listing option, evaluated without a VM.
{ pkgs, module }:
let
  inherit (pkgs) lib;
  evalNixos = import ./eval-nixos.nix pkgs;

  eval =
    settings:
    (evalNixos [
      module
      settings
      { system.stateVersion = lib.trivial.release; }
    ]).config;

  default = eval { };
  hardened = eval { services.tender-stack.security.dbusHideProcessInformation = true; };

  isPolicy = p: lib.getName p == "tender-stack-hide-proc.conf";

  expectedRules =
    verb:
    map
      (
        method:
        ''<${verb} send_destination="org.freedesktop.systemd1" send_interface="org.freedesktop.systemd1.${lib.head method}" send_member="${lib.last method}"/>''
      )
      [
        [
          "Manager"
          "GetUnitProcesses"
        ]
        [
          "Service"
          "GetProcesses"
        ]
        [
          "Slice"
          "GetProcesses"
        ]
        [
          "Scope"
          "GetProcesses"
        ]
        [
          "Socket"
          "GetProcesses"
        ]
        [
          "Mount"
          "GetProcesses"
        ]
        [
          "Swap"
          "GetProcesses"
        ]
      ];

  wrong = lib.runTests {
    testDefaultAddsNothing = {
      expr = {
        option = default.services.tender-stack.security.dbusHideProcessInformation;
        group = default.users.groups ? proc;
        policy = lib.any isPolicy default.services.dbus.packages;
      };
      expected = {
        option = false;
        group = false;
        policy = false;
      };
    };
    testEnabledAddsGroupAndLastPolicy = {
      expr = {
        group = hardened.users.groups ? proc;
        policyIsLast = isPolicy (lib.last hardened.services.dbus.packages);
      };
      expected = {
        group = true;
        policyIsLast = true;
      };
    };
  };

  policy = lib.findFirst isPolicy (throw "no policy package") hardened.services.dbus.packages;

  expected = pkgs.writeText "expected-policy" (
    lib.concatLines (
      [
        ''<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-BUS Bus Configuration 1.0//EN" "https://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">''
        "<busconfig>"
        ''<policy context="default">''
      ]
      ++ expectedRules "deny"
      ++ [
        "</policy>"
        ''<policy group="proc">''
      ]
      ++ expectedRules "allow"
      ++ [
        "</policy>"
        "</busconfig>"
      ]
    )
  );
in
pkgs.runCommand "security-assertions" { } (
  if wrong == [ ] then
    ''
      diff ${expected} ${policy}/etc/dbus-1/system.d/tender-stack-hide-proc.conf
      touch $out
    ''
  else
    "echo ${lib.escapeShellArg (builtins.toJSON wrong)} >&2; exit 1"
)
