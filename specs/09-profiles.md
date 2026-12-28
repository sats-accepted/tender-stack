# Spec 09: Profiles and host hardening

## Motivation

Without profiles, every host that runs the services repeats the same
settings: which services a node, a wallet backend, or an LSP needs, how
they reach each other, and how the host under them is hardened. Profiles
provide those settings as defaults, so a host states only its network and
its own choices. They are defaults and never assertions about taste. A
host changes a profile setting by setting the same option itself.

The services' units set `ProtectProc = "invisible"`, which hides other
users' processes in the unit's own `/proc`. systemd also lists a unit's
processes, with their command lines, over D-Bus to any caller. A unit that
can reach the system bus therefore gets around `ProtectProc`. Hosts that
run the services need a way to close this second path.

The option is off by default because it changes what every local user and
program may ask systemd, not only the services.

Rejected: mounting `/proc` with `hidepid`. That restricts the whole host,
and it is a separate decision from what a sandboxed unit may see.

## Behaviour

Every profile is off by default, and `nixosModules.profiles` works without
`nixosModules.default`. No profile opens a firewall port or moves a
listener off loopback. A host's plain definition of an option overrides
what a profile sets, with the exception under Boundaries.

`privateNode`, `routingNode`, `walletBackend`, and `fullLsp` also set
`services.lsp.status.enable` (spec 10).

`privateNode`, `routingNode`, and `fullLsp` each configure the one
`ldk-server` of their network, so enabling two of them on the same network
fails evaluation. On different networks they coexist. Any of them may
share a network with `walletBackend`, except that `fullLsp` sets
`walletBackend` itself.

### hardenedHost

With `services.lsp.profiles.hardenedHost.enable`, the module must enable
the firewall, set `services.lsp.security.dbusHideProcessInformation`, and
set these sysctls:

| sysctl | value |
| ------ | ----- |
| `net.mptcp.enabled` | 0 |
| `kernel.yama.ptrace_scope` | 2 |
| `fs.protected_fifos` | 2 |
| `fs.protected_regular` | 2 |
| `fs.suid_dumpable` | 0 |
| `kernel.core_pattern` | `\|/bin/false` |
| `net.ipv4.tcp_rfc1337` | 1 |
| `dev.tty.ldisc_autoload` | 0 |
| `kernel.kptr_restrict` | 2 |
| `kernel.dmesg_restrict` | 1 |

`kernel.core_pattern` discards core dumps even with
`systemd.coredump.enable = true`. NixOS applies it after systemd's
`50-coredump.conf`, so `systemd-coredump` receives none.

### privateNode

With `privateNode.enable`, the module must enable `bitcoind` and
`ldk-server` on `privateNode.network`, which has no default, and no other
chain or wallet service. It sets neither `alias` nor `lsps2.enable`. Their
defaults leave the node unannounced, without LSPS2, and on upstream's
package. It sets no `rgsServerUrl`, so the node takes gossip from its
peers.

- mainnet is not offered: `ldk-server` has no mainnet instance.

### routingNode

With `routingNode.enable`, the module must enable `bitcoind` and
`ldk-server` on `routingNode.network`, which has no default, and no other
chain or wallet service. It leaves `lsps2.enable` and `rgsServerUrl` at
their defaults, as `privateNode` does.

- `alias` is required and forwards to
  `services.lsp.ldk-server.<network>.alias`.
- `announcementAddresses` forwards to
  `services.lsp.ldk-server.<network>.announcementAddresses`. It is empty by
  default.
- mainnet is not offered.

### walletBackend

`walletBackend` is a zero-sats server for self-custodial hardware and
mobile `ldk-node` wallets. It provides:

- an Esplora of its operator's own,
- VSS, which holds what the wallet encrypts, and
- RGS where available. RGS is on by default on mainnet and mutinynet,
  optional with named peers on signet and regtest, and absent on testnet4.

It runs no Lightning node and holds no hot keys, so a wallet pairs it with
manual channels or any LSPS2 LSP.

With `walletBackend.enable`, the module must enable `bitcoind`, `esplora`,
and `vss-server` on `walletBackend.network`, which has no default.

- `rgs.enable` adds `rgs`. It defaults to on for mainnet and mutinynet,
  whose `rgs` has default peers. testnet4 has no `rgs`, and turning it on
  there fails evaluation.
- On regtest and signet, an enabled `rgs` needs peers from `rgs.peers` or
  `services.lsp.rgs.<network>.peers`, or evaluation fails.
- `fulcrum.enable` adds `fulcrum`. It is off by default.
- `backupDir` enables the backups of the profile's clusters and puts each
  POSIX repository in its own directory under it,
  `<backupDir>/vss-<network>-postgresql` and
  `<backupDir>/rgs-<network>-postgresql`. A cluster whose `backup.type`
  is `s3` is enabled and keeps its own repository.

### fullLsp

With `fullLsp.enable`, the module must enable `walletBackend` on
`fullLsp.network`, passing on `rgs.enable`, `rgs.peers`, and `backupDir`,
and `ldk-server` on that network with LSPS2.

- mainnet is not offered: `ldk-server` has no mainnet instance.
- `rgs.enable` defaults to on for mutinynet only.
- `alias`, when set, forwards to `services.lsp.ldk-server.<network>.alias`.
- `lsps2` takes the fee terms of spec 05, which have no defaults, and
  `advertiseService`.
- The profile must leave
  `services.lsp.ldk-server.<network>.rgsServerUrl` unset, also when it runs
  `rgs`. The node is always online beside an unpruned `bitcoind`, so it
  takes gossip from its peers and verifies it (spec 05). `rgs` serves
  wallet clients. A host may still set `rgsServerUrl`.
- With `services.lsp.ldk-server.<network>.lsps2.enable = false`, the
  profile must leave every other `lsps2` option undefined.
- Setting `walletBackend.network` to another network fails evaluation.

### D-Bus process listing

- With `services.lsp.security.dbusHideProcessInformation = false`, the
  default, the module must add no D-Bus policy and no group.
- With it `true`, the module must create the group `proc` and load a system
  bus policy after systemd's own.
- That policy must deny these methods of `org.freedesktop.systemd1` to
  every caller: `Manager.GetUnitProcesses`, and `GetProcesses` on
  `Service`, `Slice`, `Scope`, `Socket`, `Mount`, and `Swap`.
- It must allow the same seven to members of `proc`. systemd's policy
  already allows root every call to it.

## Boundaries

Profiles only set options of other modules. What a service does belongs to
its own spec. `esplora`, `fulcrum`, `rgs`, and `ldk-server` each enable
their network's local `bitcoind` at normal priority unless
`bitcoind.remote` is set. A host therefore cannot turn that `bitcoind` off
while one of them uses it.

The security module owns the policy file and the `proc` group. It puts
nobody in the group. A host adds a user, or a unit takes
`SupplementaryGroups = [ "proc" ]`.

The module assumes systemd's bus policy and NixOS's default bus,
`dbus-broker`.

`/proc` is not mounted with `hidepid`, so a user with a shell on the host
still reads every command line in `/proc`. The option restricts the seven
methods only. Other things systemd answers over D-Bus, such as unit
properties, stay as they were.

The option matters for a unit that sets `ProtectProc = "invisible"` and can
also open the system bus socket. Opening the socket takes `AF_UNIX` and a
visible `/run/dbus`. A unit that lacks `ProtectProc = "invisible"` or
cannot open the socket has no such path to begin with.

## Failure modes

- A host that debugs from core dumps finds none under `hardenedHost`. Set
  `boot.kernel.sysctl."kernel.core_pattern"` to restore them.
- Turning `lsps2.enable` off under `fullLsp` moves the node to upstream's
  package. On a node that has already run the fork, that is unsafe
  (spec 05).
- Replacing `fullLsp` with `privateNode` or `routingNode` on the same
  network is unsafe in the same way. Both run upstream's package over the
  same state directory.
- A monitoring program that lists processes through systemd, and runs as
  neither root nor a member of `proc`, gets `AccessDenied`. Add it to
  `proc`.
- If a systemd release adds another process listing method, that method
  stays open until it is added here.

## Constraints

Never put a secret on a command line on the strength of this option. It
does not hide `/proc` from the host's users.

## Evidence

Checked 2026-12-26 against nixpkgs `d33083e70a19`, which this flake locks.

- systemd 262.2 denies `org.freedesktop.systemd1` by default and then
  allows all seven methods to any caller:
  `share/dbus-1/system.d/org.freedesktop.systemd1.conf`, lines 30-31,
  75-77, and 167-201.
- The same file allows root every message to `org.freedesktop.systemd1`:
  lines 18-23.
- NixOS defaults `services.dbus.implementation` to `broker`:
  `nixos/modules/services/system/dbus.nix:66-71`.
- The bus configuration includes each package in `services.dbus.packages`
  in list order:
  `pkgs/by-name/ma/makeDBusConf/make-system-conf.xsl:31-35`, wired from
  `nixos/modules/services/system/dbus.nix:14-19`.
- NixOS mounts `/proc` with `nosuid`, `noexec`, and `nodev` only:
  `nixos/modules/tasks/filesystems.nix:567-573`.
- `boot.kernel.sysctl` entries take one definition per priority:
  `nixos/modules/config/sysctl.nix:17`.
- NixOS sets `kernel.kptr_restrict` with `mkDefault`
  (`nixos/modules/config/sysctl.nix:114`). It sets `kernel.core_pattern`
  the same way when `systemd.coredump.enable` is off
  (`nixos/modules/system/boot/systemd/coredump.nix:87`). The profile's
  priority 900 is above those and below a plain definition.
- NixOS writes its sysctls to `60-nixos.conf` and systemd's coredump
  settings to `50-coredump.conf`: `sysctl.nix:98`, `coredump.nix:60-73`.
- `tests/profiles.nix`: a host with both profiles on regtest, with coredump
  enabled, shows every value in the table above under `/proc/sys`. Its
  services run and listen on loopback only, and a backup check passes.
- `tests/security.nix`, with the option off: a `DynamicUser` unit with
  `ProtectProc = "invisible"` and only `AF_UNIX` cannot see PID 1 in
  `/proc`, and all seven methods answer it.
- The same test with the option on: all seven return
  `org.freedesktop.DBus.Error.AccessDenied` to that unit. They answer it
  once it has `SupplementaryGroups = [ "proc" ]`, and they answer root.
- The same test: a call that names no interface is denied to that unit. It
  matches neither the deny rules here nor systemd's allows, which are all
  scoped by `send_interface`, so systemd's baseline
  `<deny send_destination="org.freedesktop.systemd1"/>`
  (`org.freedesktop.systemd1.conf:31`) applies. systemd answers root's
  call with `UnknownObject`, so it lists nothing. That the rules fail to
  match is an inference. The test shows the two answers.

## Open questions

None.
