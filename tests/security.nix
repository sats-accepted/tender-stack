# Spec: specs/architecture.md: who may list processes over D-Bus, with the option off and on.
{ module }:
let
  node =
    hide:
    { pkgs, ... }:
    {
      imports = [ module ];
      services.tender-stack.security.dbusHideProcessInformation = hide;
      # Gives the test a loaded .swap unit.
      zramSwap.enable = true;
      environment.systemPackages = [
        (pkgs.writers.writePython3Bin "list-processes" { libraries = [ pkgs.python3Packages.jeepney ]; } ''
          import json
          import sys

          from jeepney import DBusAddress, MessageType, new_method_call
          from jeepney.io.blocking import open_dbus_connection

          PREFIX = "/org/freedesktop/systemd1"
          JOURNALD = "systemd_2djournald"
          CALLS = [
              ("Manager", "", "GetUnitProcesses"),
              ("Service", f"/unit/{JOURNALD}_2eservice", "GetProcesses"),
              ("Slice", "/unit/system_2eslice", "GetProcesses"),
              ("Scope", "/unit/init_2escope", "GetProcesses"),
              ("Socket", f"/unit/{JOURNALD}_2esocket", "GetProcesses"),
              ("Mount", "/unit/_2d_2emount", "GetProcesses"),
              ("Swap", "/unit/dev_2dzram0_2eswap", "GetProcesses"),
          ]

          # These units always have a process, so an empty list is wrong.
          POPULATED = {"Manager", "Service", "Scope"}

          named = sys.argv[1] == "named"
          results = {}
          with open_dbus_connection(bus="SYSTEM") as bus:
              for interface, path, member in CALLS:
                  address = DBusAddress(
                      PREFIX + path,
                      bus_name="org.freedesktop.systemd1",
                      interface=f"org.freedesktop.systemd1.{interface}"
                      if named else None,
                  )
                  args = ()
                  if interface == "Manager":
                      args = ("s", ("systemd-journald.service",))
                  reply = bus.send_and_get_reply(
                      new_method_call(address, member, *args), timeout=30
                  )
                  if reply.header.message_type == MessageType.error:
                      results[interface] = reply.header.fields[4]
                  elif interface in POPULATED and len(reply.body[0]) == 0:
                      results[interface] = "empty"
                  else:
                      results[interface] = "ok"
          print(json.dumps(results))
        '')
      ];
    };
in
{
  name = "security";

  nodes = {
    default = node false;
    hardened = node true;
  };

  testScript = ''
    import json

    INTERFACES = ["Manager", "Service", "Slice", "Scope", "Socket", "Mount", "Swap"]
    ALLOWED = dict.fromkeys(INTERFACES, "ok")
    DENIED = dict.fromkeys(INTERFACES, "org.freedesktop.DBus.Error.AccessDenied")
    UNKNOWN = dict.fromkeys(INTERFACES, "org.freedesktop.DBus.Error.UnknownObject")

    SANDBOX = (
        "systemd-run --quiet --wait --pipe -p DynamicUser=yes "
        "-p ProtectProc=invisible -p RestrictAddressFamilies=AF_UNIX "
    )
    PROC_GROUP = SANDBOX + "-p SupplementaryGroups=proc "
    LIST = "/run/current-system/sw/bin/list-processes "


    def calls(machine, runner, form="named"):
        return json.loads(machine.succeed(runner + LIST + form))


    start_all()
    for machine in [default, hardened]:
        machine.wait_for_unit("multi-user.target")
        machine.wait_for_unit("dev-zram0.swap")
        machine.succeed("systemctl is-active dbus-broker.service")
        machine.succeed("test -e /proc/1/cmdline")
        machine.succeed(SANDBOX + "/run/current-system/sw/bin/test ! -e /proc/1/cmdline")

    with subtest("off: a sandboxed unit lists other units' processes"):
        t.assertEqual(calls(default, SANDBOX), ALLOWED)
        t.assertEqual(calls(default, ""), ALLOWED)
        t.assertEqual(default.execute("getent group proc")[0], 2)

    with subtest("on: only root and the proc group list processes"):
        t.assertEqual(calls(hardened, SANDBOX), DENIED)
        t.assertEqual(calls(hardened, PROC_GROUP), ALLOWED)
        t.assertEqual(calls(hardened, ""), ALLOWED)

    with subtest("a call that names no interface does not slip past"):
        t.assertEqual(calls(hardened, SANDBOX, "unnamed"), DENIED)
        # systemd 262 does not dispatch these even for root.
        t.assertEqual(calls(hardened, "", "unnamed"), UNKNOWN)
  '';
}
