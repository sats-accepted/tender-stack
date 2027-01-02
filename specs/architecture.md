# Architecture and cross-service contracts

This document owns the cross-service contracts for `tender-stack`:
profile composition, trust and network boundaries, secret handling, backup and
migration safety, cross-service failure modes, rejected designs, and open
questions. Per-service NixOS options, default ports, and assertions live in
`nix/*/module.nix`. End-to-end and evaluation checks live in `tests/*.nix`.
Pinned upstream internals and protocol citations live in
`specs/upstream-evidence.md`.

## Profiles and service composition

Profiles live in `nix/profiles/module.nix` and stay off by default.
`nixosModules.profiles` works without `nixosModules.default`. No profile opens
a firewall port or moves a listener off loopback. Host definitions override
profile defaults, except local `bitcoind`. Dependent modules (`esplora`,
`fulcrum`, `rgs`, and `ldk-server`) enable local `bitcoind` at normal priority
unless `bitcoind.remote` is set. `privateNode`, `routingNode`, `walletBackend`,
and `fullLsp` each enable `services.tender-stack.status` (`nix/status/module.nix`).

- **Service profiles (`privateNode`, `routingNode`, `walletBackend`, `fullLsp`).**
  Every enabled service profile enables `networking.firewall.enable` via
  `mkDefault`, so a host's explicit `networking.firewall.enable = false`
  still wins.
- **`privateNode` and `routingNode`.** Enable `bitcoind` and bare upstream
  `ldk-server` without LSPS2 and with `rgsServerUrl` unset, so the node
  verifies live P2P gossip. `privateNode` stays unannounced. `routingNode`
  requires `alias` and forwards `announcementAddresses`. Both exclude `mainnet`
  until `ldk-server` adds mainnet support.
- **`walletBackend`.** A zero-sats server for self-custodial hardware and
  mobile `ldk-node` wallets. Runs `bitcoind`, the operator's own Esplora, VSS
  (which stores what the wallet encrypts), and RGS where public peers exist
  (default on for `mainnet` and `mutinynet`, optional with named peers on
  `signet` and `regtest`, absent on `testnet4`). `fulcrum.enable` defaults to
  `false`. `backupDir` enables PostgreSQL backups under `<backupDir>/<cluster>`
  for POSIX repositories, while S3 clusters keep their own repositories. It
  runs no Lightning node and holds no hot keys, so wallets pair it with manual
  channels or any LSPS2 LSP.
- **`fullLsp`.** Enables `walletBackend` plus LSPS2-enabled `ldk-server` on
  one network, excluding `mainnet` until the mainnet milestone. Forwards
  `alias` and `announcementAddresses` to `ldk-server`. Leaves
  `rgsServerUrl` unset even when local RGS runs, because the node sits beside
  an unpruned `bitcoind` and verifies live P2P gossip while RGS serves wallet
  clients. Enabling two of `privateNode`, `routingNode`, and `fullLsp` on one
  network, or setting a different `walletBackend.network`, fails evaluation.
  Disabling `lsps2.enable` or switching to a node profile on the same network
  is unsupported and blocked at runtime by `ldk-server-<network>-state-guard`
  before `ldk-server` starts (see `specs/ldk-server-fork.md`).
- **`hardenedHost`.** Enables `services.tender-stack.security.dbusHideProcessInformation`
  via `mkDefault`, and sets ten kernel sysctls (`nix/profiles/module.nix`) at
  priority 900 (above nixpkgs' `mkDefault`, below a host's plain setting).
  `kernel.core_pattern = "|/bin/false"` drops core dumps even when
  `systemd.coredump.enable = true`.
- **D-Bus process listing (`nix/security/module.nix`).**
  `services.tender-stack.security.dbusHideProcessInformation` (default `false`) creates
  group `proc` and loads a `dbus-broker` policy after systemd's own. That
  policy denies the seven `org.freedesktop.systemd1` process-listing methods
  (`Manager.GetUnitProcesses`, plus `GetProcesses` on `Service`, `Slice`,
  `Scope`, `Socket`, `Mount`, and `Swap`) to every caller except root and
  members of `proc`. `/proc` is not mounted with `hidepid`, so shell users
  still read `/proc`, and other D-Bus queries such as unit properties remain
  readable. If a future systemd release adds another process-listing method, it
  stays open until added here. Never place secrets on command lines.
- **`regtest` profile and `regtest-vm` (`nix/regtest/module.nix`).** Runs
  `bitcoind.regtest` (with wallet, `-fallbackfee=0.0001`, host `pkgs.bitcoind`),
  `esplora.regtest`, LSPS2 `regtest-lsp`, `regtest-payer`, `rgs.regtest`
  (taking gossip from the LSP), and `vss-server.regtest`. Public BIP39
  test-vector seeds and the `regtest` RPC password (`harness`, `payer`) stay
  isolated to regtest instances and never touch other networks. Admin APIs
  themselves bind loopback behind `regtest-*-grpc` forwarders, and
  `regtest-export` clears bitcoind IBD and exports `0600` TLS certificates and
  `0400` macaroons.
  - On a NixOS host, empty `services.tender-stack.regtest.firewall.interfaces` keeps
    every service on loopback. Setting it binds every regtest service,
    including the `regtest-*-grpc` forwarders, on `0.0.0.0`, opens every
    regtest port including `13537` and `23537` on those interfaces, and
    requires `rpcAllowFrom`.
  - `packages.regtest-vm` runs a rootless QEMU guest, restricts host ports to
    `1024-32767`, and keeps disk state across `down` and `up` only with
    `--keep` (kept bitcoind wallets restart unloaded and need `loadwallet`).
    `--client-bind IPV4` binds only the four client ports (`esplora`,
    `lsp_p2p`, `rgs`, `vss`), refuses `0.0.0.0`, and keeps all five admin ports
    (`bitcoind_rpc`, `lsp_grpc`, `payer_p2p`, `payer_grpc`, `ssh`) on
    `127.0.0.1`.

## Trust, network, and secret boundaries

### Closed by default, listeners, and package provenance

- **Listener and firewall invariants (`nix/listener.nix`, `nix/address.nix`).**
  Every service binds loopback by default and opens zero firewall ports unless
  `firewall.interfaces` names them, with one exception: `services.tender-stack.relay`
  (when enabled) binds `0.0.0.0:443` and optional `[::]:443` for public SNI
  passthrough while keeping `firewall.interfaces = [ ]` closed by default.
  `bindAddress` (not `firewall.interfaces`)
  decides what a service binds. Address options accept IPv4 and non-link-local
  IPv6, rejecting IPv4-mapped IPv6 (`::ffff:0:0/96`) and unscoped link-local
  (`fe80::/10`). Under `firewall.managed = true` (default), binding beyond
  loopback fails evaluation if `networking.firewall.enable` is off (even with
  standalone firewalld), and naming interfaces on loopback fails evaluation.
  Setting `firewall.managed = false` opts out for an external firewall and
  forbids `firewall.interfaces`.
- **`bitcoind` RPC and inbound P2P rules.** `bitcoind` `rpc.bind` has no
  firewall assertion. Evaluation requires only that `rpc.bind` and
  `rpc.allowFrom` are set together or neither. The module opens no RPC port, so
  the host must filter RPC in its own firewall. Inbound P2P is off by default
  (`-listen=0`). Opting in via `p2p.listen = true` passes
  `-listen=1 -listenonion=0 -natpmp=0` (disabling router port mapping), opens
  `p2p.port` only on `p2p.firewall.interfaces`, and enforces
  `p2p.firewall.managed` plus rejection of `p2p.bind` or interfaces while
  `p2p.listen` is off.
- **Address families and ephemeral ports.** Under Linux's default
  `net.ipv6.bindv6only = 0`, `electrs` binds `::` dual-stack (IPv6 and IPv4).
  Bitcoin Core (`IPV6_V6ONLY`), Fulcrum, and nginx (`rgs-*-http`) bind `::`
  IPv6-only and refuse IPv4. `bitcoind` and `proxy` therefore collapse
  wildcards per address family. Default ports inside Linux's `32768-60999`
  ephemeral range (`bitcoind` mutinynet, testnet4, and signet RPC and P2P
  ports, plus `vss-server`, `fulcrum`, `rgs`, `ldk-server`, and `relay`
  defaults) would otherwise risk ephemeral collisions. Every service module
  imports `nix/reserved-ports.nix` (via `nix/backups.nix`), which collects all
  unprivileged (`>= 1024`) listening ports of enabled `services.tender-stack.*`
  services (plus `services.tender-stack.reservedPorts.extraPorts`), sorts,
  deduplicates, collapses contiguous runs (e.g. `38332-38333`), and writes
  `boot.kernel.sysctl."net.ipv4.ip_local_reserved_ports"` with `mkDefault`
  whenever the set is non-empty and `services.tender-stack.reservedPorts.enable`
  is `true` (default). Linux applies `net.ipv4.ip_local_reserved_ports` to both
  IPv4 and IPv6 TCP/UDP ephemeral port allocation while permitting explicit
  binds. Setting `services.tender-stack.reservedPorts.enable = false` opts out
  (evaluation rejects non-empty `extraPorts` while disabled), and an explicit
  host `boot.kernel.sysctl."net.ipv4.ip_local_reserved_ports"` replaces the
  entire generated list without conflict (hosts migrating from manual sysctl
  entries should remove them or move extra ports to `reservedPorts.extraPorts`).
- **Package provenance (`nix/packages-option.nix`).**
  `services.tender-stack.useVersionLockedPkgs` defaults to `true`, using this flake's
  pinned `packages.<system>`. Setting it to `false` builds default service
  packages from host `pkgs`, with two exceptions. `blockstream-electrs` always
  builds from this flake's `electrs` input to keep its crate and RocksDB
  matched, and runtime helpers (`postgresql_18`, `nginx`, `pgbackrest`, and CLI
  helpers in `nix/packages-option.nix`) always follow host `pkgs`.

### Secret non-disclosure and VSS signature auth

- **Secret paths and delivery.** Operator secrets live outside `/nix/store`
  (typically under `/run/secrets` via `sops-nix`) and never enter `/nix/store`,
  unit files, CLI arguments, scrape configs, or logs. Every secret path loaded
  via `LoadCredential=` (types in `nix/postgresql.nix`, `nix/proxy/module.nix`,
  `nix/metrics/module.nix`, `nix/remote-bitcoind.nix`, `nix/wireguard.nix`, and
  `nix/ldk-server/module.nix`) also rejects `%` characters to prevent systemd
  specifier expansion; `nix/bitcoind/module.nix` (which reads `passwordFile`
  in `ExecStartPre` rather than `LoadCredential=`) enforces paths outside
  `/nix/store` without a `%` check. Units load secrets via `LoadCredential=` (backup passphrases and S3 keys, bitcoind RPC passwords,
  LDK Server LSPS2 require tokens, scoped `utxo-split.macaroon` and `tls.crt` for `tender-stack-utxo-pool-<net>`, proxy custom TLS keys, `vmagent` auth files) or privileged `ExecStartPre`
  writing `0600` runtime files in `/run` (`bitcoind` `passwordFile` to
  `rpcauth.conf`). By contrast, `bitcoind` `passwordHMAC` and `vmagent` URLs,
  usernames, and external labels enter `/nix/store`, so `passwordHMAC` needs a
  long random password.
- **VSS signature-auth boundary (`nix/vss-server/module.nix`).** VSS stores
  payloads verbatim and assumes clients (such as `ldk-node`) encrypt values and
  obfuscate keys. The module enforces signature auth alone:
  - `package` must declare `passthru.tender-stack.signatureAuth` to assert `sigs` is
    built. Without `sigs` and a JWT key, `--cfg noop_authorizer` serves
    unauthenticated and commingles storage by store id.
  - On every enabled network, evaluation forbids `VSS_JWT_RSA_PEM` across unit
    `environment`, `systemd.globalEnvironment` (unless masked `null`),
    `systemd.settings.Manager.DefaultEnvironment`, `Environment=`, and
    `PassEnvironment=`, and forbids `EnvironmentFile=`. Evaluation cannot
    inspect runtime `systemctl set-environment`.
  - Signature auth isolates storage by key but lets any key create storage, so
    `firewall.interfaces` is the gatekeeper. Signatures sign a constant, public
    key, and timestamp (not the request) and stay valid for 24 hours either
    side of now. Over plain HTTP, an observer can replay a header for a day to
    read ciphertext, list keys, overwrite or delete objects, or force a lease
    takeover and reject a running node's writes. Plain HTTP fits a mutinynet
    LAN only. `nixosModules.proxy` closes network replay, though not to the TLS
    terminator. At `debug`, `tokio-postgres` logs SQL parameters.

### Authentication boundaries, proxy security, and unit sandboxing

- **`bitcoind` RPC auth and wallet keys.** Local `__cookie__` (`rpc.group`)
  has no whitelist and allows every RPC including `stop`. Remote or restricted
  callers use `rpc.users` whitelists, where refused calls return HTTP 403.
  Remote Fulcrum requires 14 RPC calls and remote Esplora requires 12
  (`specs/upstream-evidence.md`). Remote RPC Basic Auth and `bitcoind` `/rest/`
  use cleartext HTTP for trusted private links only. With `wallet = true`,
  `bitcoind`'s data directory holds the only copy of wallet keys and the module
  does not back them up.
- **Unauthenticated endpoints.** `bitcoind` `/rest/` answers any local user or
  `rpc.allowFrom` host. Fulcrum Electrum TCP and Esplora REST HTTP have no auth
  and no transport encryption. Anyone on the path can observe queried scripts
  and transactions, broadcast, or withhold and rewrite replies, including a
  spend, so named firewall interfaces must reach trusted clients only. RGS HTTP
  snapshots have no auth and strip node signatures, so clients trust server
  verification and the transport. VSS `/metrics` answers without auth (blocked
  by the proxy allowlist). Electrs' Prometheus monitoring port stays on
  loopback. `node_exporter` `/metrics` and `/run/tender-stack-metrics/tender-stack.prom` have no
  auth and are readable by any local user, exposing channel counts and balances
  that `tender-stack status` hides from unprivileged users.
- **Reverse proxy boundaries (`nix/proxy/module.nix`).** Every service vhost is
  TLS-only (`onlySSL = true`), with separate port-80 redirect vhosts when
  `httpRedirect` is on. Backends must be enabled and bound to loopback unless
  `allowNonLoopbackBackend = true` (skipped for static RGS when
  `rgs.<net>.http.enable = false`). Rate limiting keys on IPv4 `/32` and IPv6
  `/64`, returning HTTP `429` (plus `limit_conn` on VSS). VSS vhosts require a
  non-null `maxRequestBodySize` mirrored into `client_max_body_size`. Esplora
  vhosts disable `access_log` and set `error_log /dev/null crit` by default.
  Opt-in `proxyProtocol` enables nginx `proxy_protocol` only on listed
  `proxyProtocol.bindAddresses` (non-wildcard members of `bindAddresses`, with
  no same-family wildcard in `bindAddresses`), scopes `set_real_ip_from` (exact
  `/32` or `/128` entries from `proxyProtocol.trustedProxies`) and
  `real_ip_header proxy_protocol` to the module's HTTPS `server {}` blocks,
  leaves direct listeners untouched, and opens TCP 80 on `firewall.interfaces`
  only when a direct non-loopback listener serves HTTP redirects. Enabling
  `proxyProtocol` forbids HTTP-01 ACME, and forbids `httpRedirect` when every
  `bindAddress` uses `proxyProtocol`. DNS-01 ACME wires `useACMEHost` so proxy-protocol-only
  listeners pass evaluation while keeping `webroot = null`, nginx group read
  access, and `serverAliases` forwarding. Whenever `acme.enable` is on, an
  hourly `tender-stack-proxy-cert-check` unit (watched by `tender-stack status`)
  checks each ACME vhost's `cert.pem` against `minica` placeholders past grace
  and minimum remaining validity.
- **VPS ingress relay and origin tunnel (`nix/relay/module.nix`,
  `nix/relay-client/module.nix`, `nix/wireguard.nix`).** Both modules stay off
  by default and manage their own WireGuard interface via dedicated
  `DynamicUser` units with `CAP_NET_ADMIN` and atomic `0700`/`0600` key
  generation (or an operator-supplied `privateKeyFile` loaded via
  `LoadCredential=`), adding the interface to `networking.dhcpcd.denyInterfaces`
  and emitting `systemd.network.networks` `Unmanaged = true`
  when `networking.useNetworkd` or `systemd.network.enable` is enabled so
  neither `dhcpcd` nor `systemd-networkd` touches tunnel addresses or routes. Each module installs a
  pubkey helper (`tender-stack-relay-pubkey` and
  `tender-stack-relay-client-pubkey`). Default tunnel MTU is `1280` bytes
  (range `1280` to `1420`) to clear PPPoE and LTE/CGNAT paths without PMTUD
  stalls.
  - **Relay trust model and routing.** The relay terminates no TLS and holds
    only its own WireGuard key. HAProxy inspects only cleartext TLS ClientHello
    SNI on separate IPv4 (`0.0.0.0:443`) and optional IPv6 (`[::]:443 v6only`,
    never dual-stack `v4v6`) frontends using one shared map file so SNI
    rejection and routing cannot drift, rejecting unknown SNI, bare-IP TLS, and
    non-TLS connections at the relay without crossing the tunnel. Matched HTTPS
    streams forward over WireGuard with `send-proxy-v2` and `source
    <tunnel.address>`. Raw `tcpForwards` forward without PROXY protocol (for
    BOLT #8 Lightning P2P, which mutually authenticates the origin's static
    `secp256k1` node key end-to-end) and default to IPv4-only (`enableIPv6 =
    false`) with per-`/32` caps to defend LDK's 250 unchanneled peer cap; when
    IPv6 is explicitly enabled on a raw TCP forward, a separate `v6only`
    frontend layers per-`/64`, per-`/48`, and aggregate `ipv6MaxConns` caps.
    Because DNS `A`/`AAAA` records point at the relay, passive relay privacy
    stops an observer from reading TLS payloads, while active relay MITM via
    HTTP-01 or TLS-ALPN-01 must be closed in DNS by publishing RFC 8657 CAA
    records (`validationmethods=dns-01`, pinned to the origin's `accounturi`)
    before pointing `A`/`AAAA` at the relay. Outbound connections initiated by
    the origin still leave via the origin's own WAN IP.
  - **Bidirectional `nftables` isolation and no-logging posture.** Both modules
    require `networking.nftables.enable = true`. On the relay,
    `inet tender-stack-relay` at `priority filter - 10` admits only
    `established,related` input from the tunnel interface, sets `forward`
    policy `drop`, and drops any output packet destined for a peer tunnel IP
    leaving any interface other than the tunnel (preventing PROXY v2 client-IP
    leaks off-tunnel when WireGuard is down); the relay also requires
    `networking.firewall.logRefusedConnections`, `logRefusedPackets`, and
    `logReversePathDrops` to stay `false`, omits HAProxy access logs, sets
    `hard-stop-after 30s` so old HAProxy workers do not outlive reloads on
    long-lived P2P sockets, opens public ports only on `firewall.interfaces`,
    and enables `net.ipv4.tcp_syncookies = 1`. On the origin, `inet tender-stack-relay-client`
    at `priority filter - 10` admits only `established,related` and declared
    `allowedTCPPorts` from `serverAddress` to the origin's tunnel `address` on
    the tunnel interface (dropping SSH, traffic addressed to LAN IPs, and any
    globally opened ports), and drops all forwarding to or from the tunnel
    interface even when `ip_forward = 1`; packets accepted there still traverse
    NixOS's `nixos-fw`, so services must still name the tunnel interface in
    `firewall.interfaces`. Evaluation rejects WireGuard UDP `tunnel.port`
    collisions with declared `networking.wireguard.interfaces`,
    `networking.wg-quick.interfaces`, or `systemd.network.netdevs` listeners,
    and rejects relay TCP ports colliding with `services.openssh`.
  - **Liveness checking.** Because the WireGuard setup unit uses
    `RemainAfterExit = true`, `relay-client` installs a per-minute
    `tender-stack-relay-client-check` timer and unit (watched by
    `tender-stack status` alongside the WireGuard and HAProxy helper units)
    that queries `wg show <iface> latest-handshakes` in the host network
    namespace with `CAP_NET_ADMIN` and `AF_NETLINK`, failing once no handshake
    occurs past `healthCheck.graceSeconds` (default `90` s, measured from a
    stamp file written in `/run/tender-stack-relay-client-wg/created_at` when
    the WireGuard unit starts) or the latest handshake ages past
    `healthCheck.maxHandshakeAge` (default `300` s, required to exceed
    `180 + persistentKeepalive`, WireGuard's `REJECT_AFTER_TIME` plus keepalive
    interval). Both WireGuard units require `nftables.service` (not merely
    want) and verify via `nft list table` that their isolation table referencing
    the tunnel interface is loaded before bringing up the link, so neither a
    failed start nor a failed `nftables.service` reload brings up an unfiltered
    tunnel. Both WireGuard units order after `network-online.target` (with
    `wants = [ "network-online.target" ]`) plus any scripted
    `network-addresses-<iface>.service` units when `networking.useNetworkd` is
    false so scripted static LAN and VPC routes are installed before pre-flight
    checks run at boot (`systemd-networkd` and `NetworkManager` wait-online
    ordering is wired through `network-online.target`, while `dhcpcd` caveats
    are noted under Failure modes). Before creating the WireGuard link, both
    units check every configured local and peer tunnel IPv4 address via
    `ip -4 -j route get` (and `ip -4 -j route show table <table> match` when a
    unicast match has no gateway or a `local` match reports `lo`), reporting
    every conflict and refusing startup before link creation if any address is
    already assigned locally, matches the next-hop gateway of the route
    selected for that address (such as an `onlink` default gateway), hits a
    non-unicast route such as broadcast, matches a non-default on-link route
    without a gateway on another interface, cannot be classified (for example
    `ip -4 -j route show` exits non-zero or returns no matching route), or
    fails `ip` with an unexpected error or unparseable output.
    Unreachable/no-route hosts (RTNETLINK exit `2`
    for `Network is unreachable`, `No route to host`, `Invalid argument`, or
    `Permission denied`), gateway-backed routes whose next hop differs from the
    tunnel address (IPv4 `gateway` or RFC 5549 `via.host`, so corporate or VPC
    hosts routing a broad RFC 1918 aggregate via an upstream router can still
    carve out `/32` tunnel endpoints), and gateway-less `default`, `0.0.0.0/1`,
    or `128.0.0.0/1` routes (point-to-point PPPoE and full-tunnel or
    split-default VPN links) are permitted.
- **Unit sandboxing and resolver masking (`nix/hardening.nix`,
  `nix/resolver-mask.nix`).** Service units inherit `nix/hardening.nix`
  (`ProtectSystem=strict`, `ProtectProc=invisible`, `ProcSubset=pid`,
  `PrivateIPC=true`, `LimitCORE=0`, `UMask=0077`, and read-only `/dev`
  including `/dev/shm`, `/dev/mqueue`, and `/dev/hugepages`, plus `/run`
  outside declared `RuntimeDirectory` and `ReadWritePaths`), with five explicit
  exceptions: `tender-stack-node-exporter` sets `ProcSubset=all`, `rgs-<net>` sets
  `UMask=0027`, `regtest-export` sets `UMask=0022`, `tender-stack-metrics-collect` runs
  as root with `PrivateTmp`, `ProtectHome`, and `ProtectSystem=full`, and
  `proxy` uses nixpkgs' `services.nginx` unit. Relay `haproxy.service` merges
  `nix/hardening.nix` while keeping `CAP_NET_BIND_SERVICE` and `AF_UNIX`, and
  the WireGuard interface, endpoint-refresh, and handshake-check units run as
  `DynamicUser` in the host network namespace with `CAP_NET_ADMIN` and
  `AF_NETLINK` (plus `AF_INET`, `AF_INET6`, and `AF_UNIX` where endpoint DNS
  resolution runs). Privileged `+` `ExecStartPre`
  commands export `HOME=/var/empty`, and PostgreSQL forces
  `dynamic_shared_memory_type = sysv` because `/dev/shm` is read-only. While
  any VSS or RGS network is enabled, `nix/resolver-mask.nix` masks `/run/nscd`,
  `/run/systemd/resolve`, `/run/dbus`, and (with Avahi) `/run/avahi-daemon` via
  `InaccessiblePaths` on VSS, RGS HTTP, and PostgreSQL plus backup units, using
  create-only `:` `tmpfiles.d` prefixes and `nscd`
  `RuntimeDirectoryPreserve=true`. Importing `nixosModules.default` with zero
  services enabled leaves `tmpfiles` and `nscd` untouched. Units that deny
  `AF_UNIX` (Fulcrum, Esplora, RGS freshness check,
  `tender-stack-proxy-cert-check`, regtest gRPC forwarders)
  need no mask. `vss-server` and `rgs-*-http` keep `AF_INET` and `AF_INET6`, so
  masking blocks Unix-socket resolvers and D-Bus alone. PostgreSQL and backup
  units set `PrivateNetwork=true` and `IPAddressDeny=any`, except under
  `backup.type = "s3"`.

## Backups, recovery, and migration

### Funds-safety rollback hazard

Backups are off by default on test networks. On `mainnet`,
`services.tender-stack.vss-server.mainnet` fails evaluation unless
`backup.enable` is `true` (for example via `walletBackend.backupDir`) or the
operator explicitly sets `acknowledgeNoBackup = true` for a disposable setup.
Losing a VSS cluster without backups loses every
client's state. With backups enabled, restoring recovers every write up to the
last archived WAL segment, and later writes are lost (up to `archiveTimeout`
when archiving is keeping up, plus any unarchived backlog if the repository is
unreachable or `archive_command` falls behind, and the open segment if `pg_wal`
is lost with the cluster).

Rolling back VSS PostgreSQL risks total channel loss under BOLT 5 (inferred
from `rust-lightning`). Because `ChannelMonitor` persists before sending
messages while `ChannelManager` persists lazily, a restored store can pair a
stale `ChannelManager` with a monitor holding an already-revoked commitment. On
startup, LDK force-closes and broadcasts that revoked commitment so the peer
can claim all channel funds (otherwise the client refuses to start or panics on
reconnect). Clients cannot detect rollback because `ldk-node` writes every key
with version `-1`. Never start a client that wrote past the restore point
against a restored store. Recover via LDK's procedure: an empty
`ChannelManager` and no monitors, after the peer force-closes.

### Point-in-time recovery and storage invariants

VSS and RGS clusters share `nix/postgresql.nix`. Each cluster runs a dedicated
Unix-socket PostgreSQL instance with peer auth, a major-version guard at
`/var/lib/<cluster>/<major>`, 1 MiB WAL segments (`initdb --wal-segsize=1`),
and explicit command-line `-c fsync=on -c synchronous_commit=on -c full_page_writes=on`
so `postgresql.conf` and `postgresql.auto.conf` (`ALTER SYSTEM`) cannot turn
these three off (per-role, per-database, client, and session
`synchronous_commit` overrides still apply).
With `backup.enable`, PostgreSQL archives zstd-compressed WAL via pgBackRest,
closes dirty segments after `backup.archiveTimeout` seconds (default 60), and
runs a post-start `CHECKPOINT` because PostgreSQL's checkpointer skips
`archive_timeout` on its first sleep. Scheduled backups take a full backup,
keep `backup.retention` (default 7) backups with WAL, and run `verify`. An
hourly `backup-check` takes a first backup if absent, forces a WAL switch, and
fails unless archiving succeeds. Both jobs share a lock and never start
PostgreSQL. `restore_command` calls `pgbackrest-<cluster>-cmd`, passing exit
`0` and `1` (absent WAL) and mapping other errors (including bad credentials)
to exit `255` so PostgreSQL aborts recovery with `FATAL` instead of promoting a
rolled-back store. Because PostgreSQL 18 signals systemd `READY=1` when
recovery enters hot standby rather than after promotion, `<cluster>.service`
polls `pg_is_in_recovery()` in `ExecStartPost` (exiting immediately if
`$MAINPID` dies) before creating roles/databases, running the post-start
`CHECKPOINT`, or releasing dependent units; this wait is bounded by
`TimeoutSec = 120` s (longer WAL replays need a temporary `TimeoutStartSec=`
drop-in, and point-in-time restores with `--type=time` need
`--target-action=promote` so recovery does not pause until timeout).

- **POSIX versus S3.** `backup.type = "posix"` writes to `backup.directory`
  (dir `0700`, files `0640`, subdirs `0750`) and requires `backup.s3 = null`.
  Host tools shipping a live POSIX repository off-site must skip
  `*.pgbackrest.tmp` files and avoid running across the backup schedule.
  `backup.type = "s3"`
  requires `backup.directory = null`, `backup.encryption.enable = true`
  (AES-256-CBC via `passphraseFile`), HTTPS-only endpoints with TLS
  verification always on, and `uriStyle = "path"` for IP endpoints or dotted
  bucket names. Each cluster needs its own S3 bucket or `path` prefix (an
  operator obligation, not checked by Nix evaluation). S3 drops
  `PrivateNetwork`, `IPAddressDeny`, and resolver-socket masking on PostgreSQL
  and its backup jobs, adds `network-online.target` to backup jobs, keeps
  `-/run/dbus` masked, and keeps PostgreSQL Unix-socket-only
  (`-c listen_addresses=`, `--auth-host=reject`). Enabling encryption on a
  plaintext repository fails with exit `95` (`CryptoError`). Losing
  `passphraseFile` makes backups unrecoverable.
- **Non-overlapping repositories (`nix/backups.nix`).** POSIX `backup.directory`
  forbids `.` and `..` and fails evaluation if it overlaps `/tmp`, `/var/tmp`,
  `/run`, another cluster's repository, or any enabled service's state or blocks
  directory (including `/var/lib/private/*`, `tender-stack-vmagent`,
  auto-generated `relay` and `relay-client` key directories,
  `tender-stack-utxo-pool-<net>`, and auto-generated
  `ldk-server` RPC password paths).
- **WAL conversion and disk mounts.** To convert a cluster made with another
  WAL segment size, stop PostgreSQL cleanly, run `pg_resetwal --wal-segsize=1`,
  and create a fresh repository because segment names may be reused. Declare
  POSIX backup disks in `fileSystems` with `nofail` (and
  `x-systemd.device-timeout`) so a missing disk does not halt boot and systemd
  binds backup jobs' `RequiresMountsFor=` to that disk rather than `/`.
  PostgreSQL uses `WantsMountsFor=` so it starts without the backup disk. Mount
  alternate disks for `DynamicUser` units (`fulcrum`, `esplora`) at
  `/var/lib/private/<service>-<net>`. Mounts at `/var/lib/<service>-<net>` or
  below the private directory fail evaluation.

### Restoring a PostgreSQL cluster

For VSS, never start `vss-server-<net>` until affected clients are held offline.

1. Stop `vss-server-<net>` and `vss-<net>-postgresql` (or RGS equivalents).
2. Move any damaged `/var/lib/<cluster>/<major>` aside.
3. Run `pgbackrest-<cluster> restore` as root to restore and replay WAL.
4. Start `<cluster>.service` (if WAL replay may exceed `TimeoutSec = 120` s, add a temporary `TimeoutStartSec=` drop-in first), then run `<cluster>-backup.service` (new timeline).
5. For VSS, start `vss-server-<net>` only after every instance of any store written or
   leased past the restore point stays stopped permanently (including previously
   fenced instances, because restore rolls back `lease_epoch` and writes check
   `lease_epoch` without `owner_id`). For RGS (whether snapshot pruning is
   enabled or disabled), always delete `/var/lib/rgs-<net>/network_graph.bin`
   before starting `rgs-<net>` so `node_announcements` are re-ingested into
   PostgreSQL (RGS's cached-graph backfill populates `channel_announcements` and
   `channel_updates` only, which is insufficient for incremental `/snapshot/v2`
   node-detail deltas after a database restore).

### RGS dual-endpoint snapshot pruning and rollback

RGS keeps its in-memory `NetworkGraph`, core PostgreSQL tables
(`channel_announcements`, `channel_updates`, `node_announcements`), and the
unpruned `/snapshot/v2/<timestamp>` endpoint (`symlinks/v2/`) unpruned beyond
LDK's 14-day stale-channel removal. Whenever pruning is enabled, RGS publishes
both endpoints from one `network_graph.read_only()` lock and one set of
PostgreSQL queries per scope: `/snapshot/v2/<timestamp>` serves the full
unpruned v2 graph for full-RAM `ldk-node` clients, and
`/snapshot/v2/pruned/<timestamp>` (`symlinks/v2/pruned/`) serves the bounded v2
graph selected by a pure two-stage filter for memory-bounded LDK/RGS clients.

- **Defaults and client-cap derivation.** `services.tender-stack.rgs.<net>.pruning.enable`
  defaults to `true` on `mainnet` and `mutinynet` (so staging exercises the
  dual-endpoint pipeline, persistence, publish-consistency guard, and
  observability paths before mainnet), with `maxChannels = 26,000`,
  `maxNodes = 6,500`, `hysteresisBps = 2000` (+20%), and
  `disableGraceSecs = 86400` (24 h), and defaults to `false` on `regtest` and
  `signet`. Under `hashbrown` 0.13.2 (`lightning/Cargo.toml`,
  `specs/upstream-evidence.md`), a memory-bounded LDK/RGS client that
  pre-reserves 65,536 channel buckets and 16,384 node buckets is guaranteed to
  rehash in place without reallocating while live counts stay at or below
  `65,536 * 7 / 8 / 2 - 1 = 28,671` channels and
  `16,384 * 7 / 8 / 2 - 1 = 7,167` nodes; the `26,000` / `6,500` defaults hold
  ~90.7% of both ceilings, leaving `2,671` channels and `667` nodes of
  delta-churn headroom. Evicted channels are omitted from `/snapshot/v2/pruned`
  rather than sent with synthetic `disable` updates (which would refresh client
  timestamps and delay LDK's `<= 7`-day stale expiry).
- **Two-stage selection, pinning, and capability checks.** Stage 1 bounds
  distinct endpoints in `/snapshot/v2/pruned` to `maxNodes` (ranking
  `pinnedNodes` first, then their 1-hop counterparties by pinned link capacity,
  then active capacity with incumbent hysteresis and 24-hour disable grace);
  Stage 2 bounds the induced subgraph to `maxChannels`, guaranteeing
  `|E| <= maxChannels`, `|V| <= maxNodes`, and zero isolated nodes.
  `pinnedNodes` defaults to `[ ]` in the public module; LSP operators add their
  bootstrapped node public key once known. `services.tender-stack.rgs.<net>.package`
  must declare both `passthru.tender-stack.snapshotPruning = true` and
  `passthru.tender-stack.dualEndpoints = true` while `pruning.enable` is on
  (blocking accidental deployment of single-endpoint `f9fa15d` or upstream
  `7958856` when dual endpoints are expected).
- **Client stream-switch rule and `/snapshot/v2` semantics.** `/snapshot/v2` and
  `/snapshot/v2/pruned` are independent snapshot streams. Because `ldk-node`
  with a persisted `NetworkGraph` resumes delta sync from its stored
  `last_rapid_gossip_sync_timestamp` when only the RGS URL changes, moving any
  persistent-graph client between `/snapshot/v2/pruned` and `/snapshot/v2`
  (especially pruned to unpruned) requires resetting its persisted graph and RGS
  sync timestamp to `0` so previously evicted channels are not permanently
  omitted from deltas; clients that do not persist their graph always sync from
  `0` on startup. `/snapshot/v2/pruned` retains full delta re-entry tracking
  (including channels silent for more than 14 days that return) and
  publish-consistency restamps on clock back-steps, missed slots, and metadata
  mismatches, whereas `/snapshot/v2` follows upstream RGS semantics without a
  second full-graph membership table (a full `T = 0` sync always delivers the
  complete current graph).
- **Delta continuity, lazy tables, cutover from `f9fa15d`, and toggle-off.**
  Pruning state lives in four lazily created tables (`rgs_pruning_meta` at
  `state_version = 2` with nullable `legacy_v2_drain_at`, `rgs_pruned_channels`,
  `rgs_pruned_nodes`, `rgs_pruning_events`), leaving upstream
  `SCHEMA_VERSION = 17` untouched and creating zero extra tables when pruning
  has never run. Each managed cycle records monotonic entry stamps
  (`stamp_ts = max(reference_timestamp, max_published_reference)`), commits
  state before swapping `snapshots/` and `symlinks/` via rename-aside with
  startup crash recovery, writes `symlinks/snapshot_stats.json` (non-sensitive
  aggregate counts plus `dual_endpoints` and `legacy_v2_drain_at`, not served by
  `rgs-<net>-http`), forces full announcements and both directional updates for
  re-entering channels in `/snapshot/v2/pruned` across coarsened symlink
  buckets, and forces full v2 node details at `T = 0` and on detail entry.
  - *Upgrading from single-endpoint `f9fa15d` (`state_version = 1`):* Switching
    `/snapshot/v2` from pruned to unpruned is a breaking endpoint change for
    memory-bounded clients still pointed at `/snapshot/v2`. Because an
    `f9fa15d` host with pruning enabled has no unpruned `/snapshot/v2/0` yet,
    check `candidate_channels` and `candidate_nodes` in
    `symlinks/snapshot_stats.json` (or Prometheus
    `tender_stack_rgs_channels_candidate` and `tender_stack_rgs_nodes_candidate`)
    before upgrading against client limits (`<= 28,671` channels and
    `<= 7,167` nodes; note that `candidate_nodes` is a lower bound because the
    v2 header `node_id_count` also includes announced nodes outside candidate
    channels, `specs/upstream-evidence.md`). If those counts already exceed a
    client's limits, hold affected memory-bounded clients offline (or accept
    rejected snapshots) until the upgrade completes and those clients are
    repointed to `/snapshot/v2/pruned`. After upgrading the server (which
    automatically arms a 42-day `legacy_v2_drain_at` anchor on `/snapshot/v2`
    deltas so full-RAM clients previously synced against pruned `/snapshot/v2`
    recover excluded channels without resetting), wait until
    `symlinks/snapshot_stats.json` reports `dual_endpoints: true` (or
    `tender_stack_rgs_dual_endpoints` is `1`), then inspect the live unpruned
    `/snapshot/v2/0` header counts and byte size against the client's own
    snapshot size limit and reconfigure memory-bounded clients to
    `/snapshot/v2/pruned`.
  - *Disabling pruning (`pruning.enable = false`):* Disabling pruning is a
    single-line toggle even while `pinnedNodes` remains set. On a pure
    dual-endpoint host (`legacy_v2_drain_at == null`), the next snapshot cycle
    omits `v2/pruned/` (so `/snapshot/v2/pruned/<timestamp>` returns HTTP `404`
    rather than serving an unbounded graph on a `/pruned` URL), truncates the
    pruning tables in one transaction before swapping, and writes
    `pruning_enabled: false`, `drain_active: false`, `dual_endpoints: false`.
    Re-enabling `pruning.enable = true` bootstraps with zero recorded churn and
    restamps all pruned channels at `max(R, max_published_reference)` so clients
    that stayed on `/snapshot/v2/pruned` recover seamlessly. On a host upgraded
    from `f9fa15d` within 42 days (`legacy_v2_drain_at` still set), disabling
    pruning still retires `/snapshot/v2/pruned` on the next snapshot cycle with
    HTTP `404` and clears `rgs_pruned_*`, while keeping `rgs_pruning_meta`
    (`drain_active: true`) alive until the 42-day legacy `/snapshot/v2` drain
    expires.
- **Rollback to `f9fa15d` or upstream `7958856`.**
  - *Impact on `/snapshot/v2/pruned` clients:* Downgrading to either `f9fa15d`
    or `7958856` causes HTTP `404` on `/snapshot/v2/pruned/<timestamp>` until
    upgraded back to a dual-endpoint build or clients move to `/snapshot/v2`
    with a graph reset to `0`.
  - *Rollback to single-endpoint `f9fa15d`:* Switch `package` to `f9fa15d`
    (with the single-endpoint NixOS module, since the dual-endpoint module
    asserts `passthru.tender-stack.dualEndpoints = true` while `pruning.enable`
    is on). `f9fa15d` reads its seven named columns from `rgs_pruning_meta`,
    sees `state_version = 2`, forces a restamp, and resumes publishing pruned
    snapshots at `/snapshot/v2` (meaning full-RAM clients on `/snapshot/v2`
    receive pruned snapshots again and `/snapshot/v2/pruned` returns `404`).
  - *Clean rollback to `7958856` (pure dual-endpoint host):* Set
    `pruning.enable = false`, wait one snapshot cycle until
    `symlinks/snapshot_stats.json` reports `pruning_enabled: false`,
    `drain_active: false`, and `dual_endpoints: false`, then switch `package`
    to `7958856` (zero 42-day wait because `/snapshot/v2` was never pruned).
  - *Rollback to `7958856` during a 42-day `f9fa15d` legacy drain:* Either wait
    until `drain_active: false`, or follow the emergency rollback procedure: set
    `pruning.enable = false`, stop `rgs-<net>.service`, drop database
    `rgs-<net>` as `rgs-<net>-postgresql`, delete
    `/var/lib/rgs-<net>/network_graph.bin`, restart
    `rgs-<net>-postgresql.service` (recreating the database owned by
    `rgs-<net>`), deploy `7958856`, and start `rgs-<net>.service`. Deleting both
    the database and `network_graph.bin` forces a full 2-week P2P gossip
    re-ingest with `seen = NOW()` across channels and `node_announcements`.
- **Nginx `0.bin` fallback rollback floor.** The default snapshot interval is
  `10,800` s (3 hours), with `3,600` s (1 hour) available as an opt-in
  where supported by the RGS package. Because `ldk-node` keeps its stored
  `last_rapid_gossip_sync_timestamp` on any non-200 HTTP response, rolling back
  to a `10,800` s server that returns HTTP `404` for missing timestamps while a
  persistent-graph client holds an `01:00` or `02:00` UTC timestamp strands that
  client on HTTP `404` until its graph is reset. On hosts served by
  `rgs-<net>-http` or `services.tender-stack.proxy`, deploying the nginx
  `0.bin` fallback at the default `10,800` s interval establishes a rollback
  floor before opting into a `3,600` s interval or enabling bounded symlinks: a
  NixOS generation rollback to that floor needs no config edits and serves
  `0.bin` to `01:00`/`02:00` clients so they self-heal onto the 3-hour grid on
  their next poll. Moving the flake ref directly back to that floor requires
  removing any newer Nix or TOML options before evaluating. Custom
  external-proxy hosts (neither `rgs-<net>-http` nor
  `services.tender-stack.proxy`) do not receive that nginx fallback and must
  configure `0.bin` fallback in their own proxy before opting into a `3,600` s
  interval, enabling bounded symlinks, or rolling back to a `10,800` s binary.
- **Threat model and publish-consistency residuals.**
  - *UTXO spentness:* By default, `rapid-gossip-sync-server` verifies channel
    funding against historical blocks only (`specs/upstream-evidence.md`), so
    honestly closed channels can occupy pruned-set slots until stale (up to 14
    days) and recycled spent funds can compete for non-pinned slots if any
    configured peer retains or relays updates for spent channels (LDK peers
    retain spent channels until update staleness, `rust-lightning` `db69ec7d4`).
    Setting `services.tender-stack.rgs.<net>.pruning.checkUtxoSpentness = true`
    (default `false`; active when `pruning.enable = true`, requiring
    `passthru.tender-stack.utxoSpentnessCheck = true`, and allowed while
    `pruning.enable = false` so disabling pruning stays a one-line edit)
    enables confirmed-only
    BIP-64 `/rest/getutxos/` checking against the configured local or remote
    `bitcoind` without `txindex`:
    - *Endpoint scope and `candidate_channels`:* Only `/snapshot/v2/pruned`
      excludes `Excluded` channels; `/snapshot/v2` stays unfiltered.
      `snapshot_stats.json.candidate_channels` and `candidate_nodes` remain
      pre-filter counts so existing alerts do not step down when enabling the
      check, while pruning eviction warnings compare `kept_channels` against the
      post-filter eligible count.
    - *72-block splice grace and `txid` refresh:* Channels newly observed
      absent stay eligible in `Absent` until freshly observed absent across at
      least `utxoExclusionDelayBlocks` (default `72`, matching BOLT #7 and
      `rust-lightning` `db69ec7d4`'s `splice_locked` propagation rationale) and
      re-verified by re-fetching the funding block for the same `txid` (a
      changed `txid` resets to `Unchecked`). Promotion compares
      `last_checked_height - first_absent_height`, never pre-flight tip height,
      so an outage cannot age an `Absent` row into exclusion.
    - *Cold backfill cost and Core HTTP limits:* One-time cold backfill on
      mainnet reads roughly 22.5 to 30 GB of raw blocks (inferred estimate,
      bounded at 2,000 blocks and 60 s per cycle). RGS opens one persistent
      HTTP/1.1 keep-alive connection per cycle against Bitcoin Core's shared
      default limits (`-rpcmaxconnections=16`, `-rpcthreads=16`); at 16 active
      connections Core stops polling listening sockets in `GenerateWaitSockets`,
      stalling new clients in the kernel backlog instead of returning HTTP
      `503`.
    - *Keep-alive desync invariant:* BIP-64 `.bin` responses do not echo the
      queried outpoints, so RGS drops the TCP socket immediately on any timeout,
      EOF, `Connection: close`, or incomplete or malformed response and never
      reuses it for a later batch.
    - *Cached-grace degradation and mass-spend breaker:* On preflight or genesis
      failures, sweep errors, backfill or refresh transport errors, or a
      mass-spend breaker trip, RGS keeps cached `Excluded` rows excluded, keeps
      unverified channels eligible, sets `utxo_check_degraded = true`, and
      continues publishing snapshots so `rgs-<net>-freshness-check` is
      unaffected. Per-block `/rest/block/` 404, 500, or timeout errors do not
      set `utxo_check_degraded`; they only back off `backfill_attempts`
      (visible via `utxo_needs_backfill_channels`). When a sweep sees more than
      10 and more than `utxoMaxNewAbsentPct` (default `5`, range `1` to `100`)
      percent of eligible channels newly absent, it persists only first-time
      `Unchecked -> Unspent` transitions, skips `txid` refresh, and sets
      `utxo_mass_spend_breaker_tripped = true`. Setting `utxoMaxNewAbsentPct = 100`
      disables the percentage breaker; to release a genuine wave, confirm the
      `bitcoind` endpoint and chain, set `100` until backfill drains and one
      `utxoRecheckSecs` window elapses, then restore `5`.
    - *Zero-burst rollback:* UTXO state lives in a separate lazy
      `rgs_channel_utxo_state` table and separate
      `symlinks/utxo_check_stats.json`, leaving `SCHEMA_VERSION = 17` and the
      24-field `symlinks/snapshot_stats.json` untouched. Rolling back to
      `e0152f7` causes no schema migration, no wipe, and no `force_restamp_all`
      full-delta resend.
  - *Pinned-node spam:* public channels opened to a pinned node bypass
    `minCapacitySats` and elevate their counterparty into the 1-hop
    pinned-neighbour priority tier; LSP nodes bound this via inbound channel
    policy, while Stage 1 still ranks 1-hop pinned neighbours by pinned link
    capacity and enforces both hard caps.
  - *Unrecoverable on-host rollback residuals:* the publish-consistency guard
    detects database-only PITR, missing or mismatched `snapshot_stats.json`,
    crash-before-rename, backward clock steps, and multi-slot forward gaps
    (`> snapshot_interval`), forcing a full re-entry restamp. Three compound
    cases remain undetectable from on-host state alone: (1) rolling back both
    PostgreSQL and `symlinks/` together within at most one snapshot interval,
    (2) disabling pruning while simultaneously restoring PostgreSQL to before
    pruning ever ran and wiping `symlinks/`, and (3) a backward clock step
    combined with losing `snapshot_stats.json` and restoring PostgreSQL to
    before the fast-clock period.

### Legacy VSS singleton orphan guard and migration

`services.vss-server` is removed via `mkRemovedOptionModule`. Before `makeRepo`
and `initdb`, a privileged `+` `ExecStartPre` checks whether
`/var/lib/vss-<net>-postgresql/<major>/PG_VERSION` is absent while any
`/var/lib/vss-postgresql/*/PG_VERSION` exists. If both hold, PostgreSQL exits
`1` without chowning backups or initialising an empty cluster, preventing
`vss-server-<net>` from binding or serving an empty store.

Migrate `/var/lib/vss-postgresql` to `/var/lib/vss-<net>-postgresql/<major>`
without rebooting anywhere between steps 1 and 7, and run `nixos-rebuild switch`
only at step 4:

1. Stop `vss-server.service` and leave it stopped.
2. While `vss-postgresql.service` still runs, dump `vss` with `umask 077` via
   peer auth using the running unit's binary, and confirm `pg_dump` exits `0`
   because a truncated dump can still load cleanly:
   `PG_BIN=$(dirname "$(readlink -f "/proc/$(systemctl show -P MainPID vss-postgresql)/exe")")`
   `(umask 077; runuser -u vss-postgresql -- "$PG_BIN/pg_dump" --host=/run/vss-postgresql --dbname=vss --no-owner --no-privileges > /root/vss-migration.sql)`
3. Stop `vss-postgresql.service` and keep `/var/lib/vss-postgresql` in place
   through step 4.
4. Switch config to `services.tender-stack.vss-server.<net>` (keeping port, bind, and
   firewall, with a fresh `backup.directory`) and run `nixos-rebuild switch`.
   Expect a non-zero exit from the orphan guard.
5. Stop `vss-server-<net>` and `vss-<net>-postgresql`, move
   `/var/lib/vss-postgresql` aside, run `systemctl reset-failed` on both, and
   start `vss-<net>-postgresql.service`.
6. Restore atomically as `vss-<net>` before `vss-server-<net>` creates `vss_db`
   and confirm exit `0`:
   `PG_BIN=$(dirname "$(readlink -f "/proc/$(systemctl show -P MainPID vss-<net>-postgresql)/exe")")`
   `runuser -u vss-<net> -- "$PG_BIN/psql" --host=/run/vss-<net>-postgresql --dbname=vss_<net> --single-transaction --set=ON_ERROR_STOP=1 < /root/vss-migration.sql`
7. Start `vss-server-<net>.service`, verify reads, and run
   `systemctl start vss-<net>-postgresql-backup-check.service` before retiring
   old backups.

Interrupted or multi-network migration recovery: if legacy `vss-server`
restarted before step 4, stop it and repeat from step 2. If a reboot or rebuild
happens after step 5 and **before step 6 finishes**, stop the new units and
backup timers, remove the empty `/var/lib/vss-<net>-postgresql`, move the fresh
backup directory contents aside (never the legacy repository), and resume at
step 5's `reset-failed`. Never delete `/var/lib/vss-<net>-postgresql` once step
6 has finished, because the restored cluster may already hold newer client
writes. For multiple networks, stop all new units, move
`/var/lib/vss-postgresql` aside once, and finish steps 5 and 6 for every
network before starting any `vss-server-<net>`.

## Cross-service failure modes and operational traps

- **VSS and PostgreSQL.** The schema upgrade from upstream `4063706`
  (`db_version = 7`) to fork `6b123c1` (`db_version = 9`, adding
  `vss_store_leases` and `vss_key_fences`) is forward-only: downgrading
  `vss-server` panics (`panic = "abort"`) whenever `db_version > 7`,
  exhausting `Restart=on-failure` (5 starts in 60 s) and leaving
  `vss-server-<net>` failed; resetting `db_version` to `7` by hand is unsafe
  because the older binary accepts unfenced writes and `CREATE TABLE IF NOT
  EXISTS` later revives stale lease rows. Within a single lease epoch,
  `vss_key_fences` grows without bound because stale fence rows are pruned
  only asynchronously after a new `AcquireLease` and deletes leave fence
  tombstones. Missing backup secrets fail PostgreSQL and backup jobs with
  `status=243/CREDENTIALS`. Repeated S3 recovery failures can exhaust
  `startLimitBurst = 5`, needing `systemctl reset-failed` after S3 returns. An
  unmounted POSIX backup disk lets VSS serve while `pg_wal` grows and hourly
  checks fail on dependency. Once remounted, the disk stays writable inside
  PostgreSQL's namespace until PostgreSQL restarts. Whenever an on-chain sync
  (every 80 s by default) modifies BDK's `tx_graph`, `ldk-node` rewrites the
  entire merged `tx_graph`, filling archived WAL with incompressible ciphertext.
- **`bitcoind`.** Unsetting `prune` never restores pruned blocks and needs a
  reindex with re-download, while `esplora`, `rgs`, and P2P-gossip `ldk-server`
  assertions check `prune == null` at evaluation time only. Remote `bitcoind`
  instances must also run unpruned (except for `ldk-server` with
  `rgsServerUrl` set), plus `txindex = true` for Fulcrum and
  `rest.enable = true` for RGS. Remote Fulcrum, Esplora, RGS, and
  `ldk-server` units drop local `bitcoind-<net>` ordering without adding
  `network-online.target`. If the endpoint is unreachable or refuses calls,
  Fulcrum (every 5 s on lost connection or 401; 2 s `polltime` on 403) and
  Esplora (every 3 s) retry in-process without opening their client ports
  until that process syncs. RGS stays up and verifies no new channels, so a
  fresh instance writes no snapshot; an unreachable `bitcoind` never makes
  RGS exit (losing PostgreSQL or connecting to no Lightning peer at startup
  does). All three units stay active and do not appear in
  `systemctl --failed`. On the fork (`packages.ldk-server`), `ldk-server`
  fails to build its node and systemd restarts it every 30 s; on upstream
  (`packages.ldk-server-upstream`), it also exits 255 and restarts every
  30 s with a fresh wallet, with `zeroFeeCommitments = true` (the default),
  with any existing zero-fee-commitment channel or monitor, or when a fee
  request times out after 10 s (a host that drops packets). Otherwise, if
  calls fail fast (refused, 401, 403), it starts on fallback fee rates
  (1 sat/vB on regtest and signet networks, `ldk-node`'s per-target defaults
  on testnet4) and retries sync in the background (cold-start port-closed and
  401/403 retries, RGS channel verification and fresh-start snapshot silence,
  and the fork's and the fallback-fee `ldk-server` paths remain inferred from
  source). On mutinynet,
  if the seed peer is down on first start (DNS seeds off, empty address
  book), `bitcoind` stays at height 0 until the seed returns. A missing `blocksDir`
  fails mount setup with `226/NAMESPACE`. Non-loopback `rpc.bind` or
  `p2p.bind` waits up to 60 s for assignment and IPv6 DAD, blocking the whole
  unit including RPC clients. Missing, unreadable, or empty `passwordFile`
  lets `bitcoind` start without that user and return HTTP 401 until
  `bitcoind` restarts after the file appears. Chain-load hangs have
  `TimeoutStartSec=infinity` and do not appear in `systemctl --failed`.
- **Fulcrum.** `ProcSubset=pid` hides `/proc/meminfo`, pinning default `db_mem`
  to 512 MiB regardless of host RAM (raise with `dbMem` on HDDs). Unknown
  config keys fail silently. Fulcrum opens its port only after `bitcoind`
  leaves IBD and Fulcrum catches up. Enabling `txindex` on an existing
  `bitcoind` builds it in the background, so older transaction lookups fail
  until built while Fulcrum checks `txindex` once and only logs if missing.
  Mount errors fail the dependency without `Restart=`.
- **Esplora.** First pass and full compaction peak memory (3.37 GiB and OOM
  kill on mutinynet light mode, with restarts redoing unfinished compaction;
  resuming a partially flushed block import before compaction remains inferred
  and untested).
  `--daemon-rpc-conn-max-age=20` prevents 3 s idle-timeout retry
  stalls against Core's 30 s `-rpcservertimeout` (lowering Core's timeout below
  20 s restores them). `lightMode` is immutable per database directory, so
  switching builds a new index beside the old one and leaves the old directory.
  HTTP `port` binds after the first pass, while `monitoringPort` binds at
  startup before opening the database (a bind conflict aborts startup before
  HTTP opens, and systemd retries on `RestartSec=30s` until the port clears).
- **RGS.** Core gossip tables (`channel_announcements`, `channel_updates`,
  `node_announcements`) grow without bound because RGS runs no `DELETE` on them
  (the four `rgs_prun*` state tables are bounded and truncated on the first
  pruning-off cycle on pure dual-endpoint hosts, or after a 42-day legacy
  `/snapshot/v2` drain on hosts upgraded from single-endpoint `f9fa15d`).
  Snapshots default to every `10,800` s (3 hours) to limit PostgreSQL full
  `channel_updates` scans and inferred `T = 0` temporary sort spill under
  default `work_mem`, with `snapshotInterval` accepting hourly divisors of
  `86,400` (`3,600` s opt-in to match `ldk-node`'s hourly poll interval).
  Whenever `package.tender-stack.configurableInterval` is `true`, the module
  emits `RAPID_GOSSIP_SYNC_SERVER_SYMLINK_GRANULARITY_INTERVAL = "3600"` so
  switching `3,600` s back to `10,800` s keeps hourly links across `R - i * 3600`
  (because symlinks are never emitted for timestamps `> R`, a mid-slot switch
  on an external static server without `0.bin` fallback can return HTTP `404`
  until the next 3-hour slot finishes swapping, then self-heals automatically).
  The scheduling loop loops immediately if a cycle crosses a slot boundary, and
  day-`5k` reminders cover `00:00`–`02:59 UTC` (`current_hour % 24 < 3`,
  matching 3-hour-interval behaviour). `enableV1` defaults to `false`
  (including when `http.enable = false`), saving one third of serialization
  CPU, snapshot writes, and symlink inodes; external HTTP servers serving
  legacy v1 clients must set `enableV1 = true`. `boundSymlinksToScope` defaults
  to `true` when served by `rgs-<net>-http` or
  `services.tender-stack.proxy.rgs.<net>` (`770` symlinks per variant at
  `10,800` s / `3,600` s granularity, `514` at `3,600` s / `3,600` s
  granularity, zero annual growth) and `false` for custom external proxies
  (which keep links back to `2022-01-01` even at the default `10,800` s interval
  because symlink granularity is always `3,600` s, reaching about 175k peak
  inodes across `v2/` and `v2/pruned/` with roughly 1.4M daily metadata ops at
  `10,800` s and 4.2M at `3,600` s until they add `0.bin` fallback and opt in). Setting a `snapshotInterval` not divisible
  by `10,800`, `enableV1 = false`, or `boundSymlinksToScope = true`
  requires `passthru.tender-stack.configurableInterval = true` (older packages
  must override to `snapshotInterval = 10800`, `enableV1 = true`, and
  `boundSymlinksToScope = false`).
  Live directories swap via rename-aside with startup crash recovery.
  `rgs-<net>-freshness-check.timer` runs on `OnCalendar = "*:0/30"`;
  `freshnessCheck.maxAge` must exceed `snapshotInterval` and defaults to
  `snapshotInterval + 3600` (`14,400` s at `10,800` s, `7,200` s at `3,600` s).
  The check retries 5 times, 3 s apart, requires `v2/pruned/0.bin` when
  `pruning.enable = true`, and keeps an `initial_sync_grace` floor of
  `max(maxAge, 14400)` s from `/run/rgs-<net>` mtime when `update_time.txt` is
  missing or during a dual-endpoint transition (checking both `update_time.txt`
  age and `/run/rgs-<net>` uptime against `initial_sync_grace` while
  `v2/0.bin` exists, `v2/pruned/0.bin` is absent, and `snapshot_stats.json`
  does not yet report `"dual_endpoints": true`). Log filtering avoids
  journald's 10,000 per 30 s rate limit dropping warnings (leaving per-cycle
  `Snapshot summary` and pruning `WARN` lines visible), but breaks if upstream
  rewords those lines. Rename-aside swap holds live and pending trees
  simultaneously before deleting `*_old/`, requiring headroom for ~2x
  steady-state symlink inodes during swap (about 3,080 peak at `10,800` s or
  2,056 peak at `3,600` s with `enableV1 = false` and bounded symlinks; about
  175,300 peak at `3,600` s granularity with v1 disabled and unbounded
  symlinks).
  `bitcoind.remote.address` rejects IPv6 because `lightning-block-sync` sends
  unbracketed `Host` headers. Both `rgs-<net>-http` and
  `services.tender-stack.proxy` match
  `location ~ "^/snapshot/v2/(?<variant>pruned/|)(?<ts>[0-9]{1,10})$"` and run
  `try_files /v2/$variant$ts.bin /v2/${variant}0.bin =404;`. Applying a full
  `0.bin` snapshot to an existing `NetworkGraph` is idempotent in
  `lightning-rapid-gossip-sync` and advances the client's sync timestamp, while
  rate limiting applies identically to `/0`. Paths with more than 10 digits and
  `/snapshot/v2/pruned/<timestamp>` when `v2/pruned/0.bin` is absent return HTTP
  `404` (never falling back to unpruned `v2/0.bin`). When `http.enable = false`,
  an external reverse proxy serving `/var/lib/rgs-<net>/symlinks` directly
  should map only 1-to-10-digit `/snapshot/v2/<timestamp>` to
  `v2/<timestamp>.bin` with fallback to `v2/0.bin`, and
  `/snapshot/v2/pruned/<timestamp>` to `v2/pruned/<timestamp>.bin` with fallback
  to `v2/pruned/0.bin` (returning `404` when `v2/pruned/0.bin` is absent);
  `snapshot_stats.json` holds non-sensitive aggregate counts only (zero secrets,
  pubkeys, or IPs). `utxo_check_stats.json` (written only when
  `pruning.checkUtxoSpentness = true` on a dual-endpoint cycle) likewise holds
  non-sensitive aggregate counts only and leaves `rgs-<net>-freshness-check`
  unaffected while degraded.
- **Proxy (`nix/proxy/module.nix`).** `proxy_request_buffering off` keeps large
  VSS bodies off disk, so large unauthenticated POSTs race between HTTP `401`
  and nginx `502` (`EPIPE`). Bodies over `maxRequestBodySize` return HTTP `413`.
  VSS's default `rateLimit = "10r/s"` per IPv4 `/32` saturates with roughly 100
  leased clients renewing every 10 s (for example) behind one CGNAT address;
  raise `rateLimit` for dense CGNAT deployments.
  `defaultServer = true` rejects unknown SNI at TLS handshake, closes HTTP/1.1
  unknown `Host` and port 80 with `444`, and returns HTTP/2 `421`. Disabling it
  weakens Esplora URL privacy unless the host adds a non-logging
  `default_server`. `RefreshOnReload = "extensions credentials"` refreshes
  `LoadCredential=` TLS keys on `systemctl reload nginx`. Non-loopback
  `bindAddresses` wait up to 60 s for IPv6 DAD before `nginx -t`. On
  `proxyProtocol` listeners, plain non-PROXY connections fail before TLS and
  claimed client IPs from sources outside `trustedProxies` are ignored.
  `tender-stack-proxy-cert-check` surfaces failed ACME issuance (which leaves
  `acme-<domain>.service` active on a `minica` placeholder while
  `acme-order-renew-<domain>.service` is not watched by `tender-stack status`)
  and failed renewals (which `acme-order-renew-<domain>.service` masks via
  `is_expiration_skippable` until expiry approaches).
- **VPS relay and origin tunnel (`nix/relay/module.nix`,
  `nix/relay-client/module.nix`).** After a relay reboot, the relay has no peer
  endpoint until the origin initiates the next WireGuard handshake (up to
  WireGuard's key-expiry plus `persistentKeepalive` window, bounded under
  `maxHandshakeAge = 300` s; restarting `tender-stack-relay-client-wg`
  reconnects immediately). Updating `services.tender-stack.relay.tunnels`
  restarts `tender-stack-relay-wg.service` (recreating the WireGuard link and
  dropping learned origin endpoints) and reloads `haproxy.service`
  (`hard-stop-after 30s`), leaving active origins disconnected until their next
  handshake (up to 180 s plus `persistentKeepalive`, or immediately on
  restarting `tender-stack-relay-client-wg`). Interface options require a `wg`
  prefix, setup and teardown refuse to replace a pre-existing link without the
  unit's interface alias, setup runs the pre-flight route-overlap guard before
  link creation (cold-boot ordering is verified for scripted static
  non-gateway interfaces when the device is present at boot, while
  `systemd-networkd` and `NetworkManager` cold-boot overlap refusal remains
  inferred; under `dhcpcd`, `networking.dhcpcd.wait` defaults to `"any"` and
  can release `network-online.target` on IPv6 before an IPv4 lease arrives;
  setting `networking.dhcpcd.wait = "ipv4"` mitigates single-NIC dual-stack
  races, though not multi-NIC leases; hotplugged NICs, late-starting VPN or
  container interfaces such as `wg-quick`, Tailscale, or container bridges, and
  dynamic post-boot route changes such as DHCP renewals are checked on the next
  WireGuard unit restart; on an origin whose `proxy.bindAddresses` includes the
  tunnel address, a refused `tender-stack-relay-client-wg` also prevents
  `nginx.service` from starting after `proxy-await-binds` times out at 60 s,
  leaving its LAN and loopback listeners down until resolved), and evaluation
  rejects naming a relay
  `firewall.interfaces` NIC, an existing `networking.interfaces`,
  `networking.wireguard.interfaces`, `networking.wg-quick.interfaces`, or
  `systemd.network.netdevs` entry, an origin `endpoint` matching inner tunnel
  addresses, any relay TCP port (`443` or `tcpForwards`) colliding with
  `services.openssh` (`ports` or `listenAddresses`), or enabling `relay`
  alongside `proxy` on the same host. Relay host `sshd` still logs admin connections and
  should be restricted to an admin interface or allowlist. `ldk-server` aborts
  startup if its bind address is missing, so origins behind `relay-client` must
  keep `ldk-server` bound to `0.0.0.0` (filtering via `firewall.interfaces`)
  rather than binding the tunnel IP directly. On origins whose `endpoint` uses
  a DNS hostname, `tender-stack-relay-client-wg` brings up the interface and
  peer once `network-online.target` settles without running DNS resolution (so
  DNS outages do not hang `nixos-rebuild switch` or block startup), while a
  separate `Type=simple` `tender-stack-relay-client-endpoint` unit resolves the
  hostname after `network-online.target` and retries indefinitely via systemd
  (`RestartSec=30`, `StartLimitIntervalSec=0`) on both transient and permanent
  DNS failures (since `wg`'s `WG_ENDPOINT_RESOLUTION_RETRIES` stops on
  `EAI_NONAME`, `EAI_FAIL`, and `EAI_NODATA`), re-resolving every
  `endpointRefreshSeconds` when positive.
- **Status and metrics (`nix/metrics/module.nix`).** `tender-stack-node-exporter`
  disables `timex` because `adjtimex` sits in `@clock` (`@privileged`).
  `tender-stack-vmagent` raises `maxDiskUsagePerUrl` below 512 MiB to its 512 MiB floor
  and drops oldest samples when full. `tender-stack status` excludes
  `tender-stack-metrics-collect.service` and its timer from `/etc/tender-stack/status.json` to
  avoid self-referential failures. Stopped collection appears through an ageing
  `tender_stack_status_scrape_timestamp_seconds`. `tender-stack status --check` judges units and
  monotonic timer triggers, not sync readiness; `tender-stack status --ready` adds operational sync
  and probe readiness checks (`specs/deployment-and-bootstrap.md`). `dependency_failed_trigger`
  stays until any run of the service completes (scheduled, or manual via
  `systemctl start <service>` after fixing the cause).
- **Regtest state traps.** Pre-per-network kept `regtest-vm` disks contain
  `/var/lib/vss-postgresql`, tripping the orphan guard and stalling
  `regtest-export` until `regtest-vm up` times out (run once without `--keep`).
  A host where `ldk-server-regtest` ran before the profile keeps its random
  seed, so `rgs-regtest` (dialling the fixed BIP39 id) takes no gossip until
  `/var/lib/ldk-server-regtest` is deleted. Regtest's LSP must keep
  `rgsServerUrl` unset. An LDK Server node on RGS relays no peer gossip and
  answers no gossip queries, so RGS would learn only the LSP's own channels
  (inferred, untested).

## Rejected alternatives

| Area | Rejected alternative | Reason |
| --- | --- | --- |
| VSS auth | JWT auth | `vss-server` verifies tokens but issues none. |
| PostgreSQL | Host `services.postgresql`, sharing VSS's cluster with RGS, `DynamicUser` | Couples versions, restarts, and RGS's unbounded growth. `DynamicUser` failed `initdb` uid lookup on first boot. |
| Backups | Nightly `pg_dump`, custom `archive_command` shell, nixpkgs `services.pgbackrest`, default-on unencrypted S3 | `pg_dump` risks BOLT 5 rollback loss. pgBackRest handles copy, retention, and verify. nixpkgs' module is singleton. S3 stays opt-in with mandatory TLS and AES-256-CBC. |
| `bitcoind` | Stock Core or Inquisition on mutinynet, default inbound P2P, custom unit, `-disablewallet` on mainnet, flavour options | Mutinynet 30 s blocks change consensus. Inquisition trails Core. Outbound-only needs no port. nixpkgs' unit keeps data dirs. No-wallet builds omit wallet code. `passthru` travels with the build. |
| Fulcrum | Fulcrum 1.12.0.1 and older, Electrum peering, local RPC users | Zero-fee commitments need Electrum 1.6 (`broadcast_package`). Peering dials testnet3 on signet. Local cookie avoids secrets. |
| Esplora | `mempool/electrs`, nixpkgs `blockstream-electrs`, `blk*.dat` import, `--cookie USER:PASS` | `mempool/electrs` skips confirmed history when 50 mempool txs fill page 1 (inferred from reading, not run). nixpkgs mismatches RocksDB 10.10.1 against 10.4.2. `blk*.dat` hardcodes signet magic. CLI flags leak secrets. |
| RGS | v1-only snapshots, `static-web-server`, host web server inside RGS, `testnet4`, channel-only pruning without a node cap, synthetic `disable` updates for evicted channels, bumping upstream `SCHEMA_VERSION` to 18 | v1 lacks BOLT 12 node details. nginx `try_files` rewrites `/<timestamp>` cleanly. Using the host web server inside RGS would mutate another service's config and make every host repeat the rewrite (solved opt-in by `nixosModules.proxy`). Pinned RGS panics on `testnet4`. Top-capacity channels alone can exceed a client's 7,167-node cap on large graphs. Synthetic `disable` updates refresh client timestamps and delay stale eviction. Lazy pruning tables avoid upstream schema-version collisions while `snapshotPruning` and `dualEndpoints` block downgrades while pruning is enabled. |
| Regtest | Named `ldk-server` instances for payer, mining to payer | Named instances complicate all `ldk-server` options for one test node. Clients fund via `bitcoind` wallet RPCs. |
| Proxy | Embedding nginx and ACME in service modules, shared port 80 and 443 blocks, disabling TLS or store TLS keys | Couples services, risks plaintext serving or Esplora URL logging, and exposes private keys. |
| VPS ingress | VPS TLS termination, Cloudflare Tunnel, L3 `nftables` DNAT for Lightning P2P, `networking.wireguard` with `generatePrivateKeyFile` | VPS or CDN TLS termination exposes Esplora queries and 24-hour-replayable VSS auth headers, and Cloudflare Tunnel cannot carry raw TCP Lightning P2P. L3 DNAT weakens `forward policy drop` and needs origin policy routing while LDK applies no per-IP peer limit. NixOS `networking.wireguard` forbids `generatePrivateKeyFile` under `networking.useNetworkd = true` and creates `0755` parent directories non-atomically. |
| Hardening | Mounting `/proc` with `hidepid` | Restricts the entire host, which is separate from unit sandboxing. |
| Status and metrics | `OnFailure=` unit alerting, HTTP listener in `tender-stack status`, Prometheus server on the host | No local alert consumer exists. `node_exporter` textfile collector serves host and LSP metrics. Storing history on the monitored host fails with that host. |

## Open questions

- **VSS mainnet durability and rollback detection.** Whether to add a
  synchronous PostgreSQL replica (losing zero committed writes) before VSS
  holds mainnet channel state, and whether `ldk-node` should persist
  `global_version` to detect rollback client-side. Also whether to reduce WAL
  growth from `tx_graph` rewrites or scope VSS `logLevel` to VSS crates alone.
- **Mainnet sizing and sync time.** Mainnet measurements still missing cover
  Esplora JSON-RPC indexing time, memory, and disk growth (`light` versus
  `full`). They also cover RGS memory, database growth, live mainnet pruning
  churn versus delta headroom, optional `bitcoind` `/rest/getutxos/` spentness
  checking, default-peer completeness, and Fulcrum `dbMem` impact on initial
  sync time.
- **Off-LAN TLS and test gaps.** Whether off-LAN Fulcrum, Esplora, or
  `node_exporter` deployments need built-in TLS and auth. Untested VM paths
  include live ACME HTTP-01/DNS-01 issuance.
