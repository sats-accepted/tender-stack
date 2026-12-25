# Spec 09: Profiles and host hardening

## Motivation

The services' units set `ProtectProc = "invisible"`, which hides other
users' processes in the unit's own `/proc`. systemd also lists a unit's
processes, with their command lines, over D-Bus to any caller, so a unit
that can reach the system bus gets around that. Hosts that run the services
need a way to close the second path.

The option is off by default because it changes what every local user and
program may ask systemd, not only the services.

Rejected: mounting `/proc` with `hidepid`, which restricts the whole host
and is a separate decision from what a sandboxed unit may see.

## Behaviour

- With `services.lsp.security.dbusHideProcessInformation = false`, the
  default, the module must add no D-Bus policy and no group.
- With it `true`, the module must create the group `proc` and load a system
  bus policy after systemd's own.
- That policy must deny these methods of `org.freedesktop.systemd1` to
  every caller: `Manager.GetUnitProcesses`, and `GetProcesses` on
  `Service`, `Slice`, `Scope`, `Socket`, `Mount` and `Swap`.
- It must allow the same seven to members of `proc`. systemd's policy
  already allows root every call to it.

## Boundaries

The module owns the policy file and the `proc` group. It puts nobody in the
group: a host adds a user, or a unit takes `SupplementaryGroups = [ "proc" ]`.

It assumes systemd's bus policy and NixOS's default bus, `dbus-broker`.

`/proc` is not mounted with `hidepid`, so a user with a shell on the host
still reads every command line in `/proc`. The option restricts the seven
methods only; other things systemd answers over D-Bus, such as unit
properties, stay as they were.

It matters for a unit that both sets `ProtectProc = "invisible"` and can
open the system bus socket, which takes `AF_UNIX` and a visible
`/run/dbus`. A unit without either has no such path to begin with.

## Failure modes

- A monitoring program that lists processes through systemd, run as neither
  root nor a member of `proc`, gets `AccessDenied`. Add it to `proc`.
- A systemd release that adds another process listing method leaves it open
  until it is added here.

## Constraints

Never put a secret on a command line on the strength of this option: it
does not hide `/proc` from the host's users.

## Evidence

Checked 2026-12-26 against nixpkgs `d33083e70a19`, which this flake locks.

- systemd 262.2 denies `org.freedesktop.systemd1` by default and then
  allows all seven methods to any caller:
  `share/dbus-1/system.d/org.freedesktop.systemd1.conf`, lines 30-31,
  75-77 and 167-201.
- The same file allows root every message to `org.freedesktop.systemd1`:
  lines 18-23.
- NixOS defaults `services.dbus.implementation` to `broker`:
  `nixos/modules/services/system/dbus.nix:66-71`.
- The bus configuration includes each package in `services.dbus.packages`
  in list order:
  `pkgs/by-name/ma/makeDBusConf/make-system-conf.xsl:31-35`, wired from
  `nixos/modules/services/system/dbus.nix:14-19`.
- NixOS mounts `/proc` with `nosuid`, `noexec` and `nodev` only:
  `nixos/modules/tasks/filesystems.nix:567-573`.
- `tests/security.nix`, with the option off: a `DynamicUser` unit with
  `ProtectProc = "invisible"` and only `AF_UNIX` cannot see PID 1 in
  `/proc`, and all seven methods answer it.
- The same test with the option on: all seven return
  `org.freedesktop.DBus.Error.AccessDenied` to that unit, and answer it
  once it has `SupplementaryGroups = [ "proc" ]`, and answer root.
- The same test: a call that names no interface is denied to that unit. It
  matches neither the deny rules here nor systemd's allows, which are all
  scoped by `send_interface`, so systemd's baseline
  `<deny send_destination="org.freedesktop.systemd1"/>`
  (`org.freedesktop.systemd1.conf:31`) applies. systemd answers root's
  with `UnknownObject`, so it lists nothing. That the rules fail to match
  is an inference; the two answers are what the test shows.

## Open questions

None.
