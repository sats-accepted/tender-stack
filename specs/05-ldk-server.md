# Spec 05: The LSP's node

## Motivation

The first caller is an ldk-node client that uses LSPS2 on the LAN: a wallet
with one channel to its LSP whose first receive opens that channel and whose
later receives grow it. `nixosModules.ldk-server` runs one LDK Server
Lightning node per network (`mutinynet`, `signet`, `testnet4`, and
`regtest`).

By default (`lsps2.enable = false`), the node runs
`packages.ldk-server-upstream`, an upstream LDK Server build without
`experimental-lsps2-support` for a plain or routing node. Because upstream
has no tags, it is pinned to commit `fa329db` (2026-12-09) on upstream's
`main` branch, whose `ldk-server`, `ldk-server-cli`, and `Cargo.lock` match
the fork's base (`d7e7a2e`).

With `lsps2.enable = true`, the node runs our fork, `packages.ldk-server`,
at tag `tender-lsp-5` (`7da514d`, branch `wallet-0.3`, LDK 0.3) built with
`experimental-lsps2-support`. The flake packages only tagged revisions of
the fork. It serves LSPS2 (bLIP-52) JIT channels and splices LSP funds into
an existing client channel rather than opening a second one. Both packages
share one recipe and declare `passthru.lsp.{lsps2Service, lsps2Splice}`. The
LSPS2 rules below apply while `lsps2.enable` is on; all other rules apply to
both builds.

Rejected:
- A separate module option naming the build flavour (fork or upstream). The
  claim could drift from `package`; `passthru.lsp` travels with the
  derivation through `override` and `overrideAttrs`.
- Upstream LDK Server for the LSP. Its ldk-node opens a new channel for each
  JIT buy and has no LSPS2 splice-in (External evidence).
- PostgreSQL storage. ldk-node's PostgreSQL store holds an exclusive lease
  and panics when lease renewal fails, aborting the node on every PostgreSQL
  restart. A restored backup older than the last channel update also creates
  spec 01's revoked-state hazard for the LSP's own channels.
- bitcoind cookie authentication. It relies on a local Unix group and
  rotates on every bitcoind start; an `rpc.users` password works unchanged
  across a container or VM boundary and limits the node to its own RPC
  calls.
- Esplora as the chain source. It adds another server between the node and
  the bitcoind beside it, and that server must submit v3 packages for
  zero-fee commitments (External evidence). This build's ldk-node also has
  no Electrum source (LN `a030ec3`).

## Behaviour

### Unit, package, and bitcoind wiring

- `services.lsp.ldk-server.<network>.enable` runs
  `ldk-server-<network>.service` as user `ldk-server-<network>`.
- By default (`bitcoind.remote = null`), the module enables local
  `services.lsp.bitcoind.<network>`. Evaluation fails if
  `services.lsp.bitcoind.<network>.prune` is set while `rgsServerUrl` is
  unset.
- With `bitcoind.remote` set (`address`, `port`, `user`), the module omits
  local `services.lsp.bitcoind.<network>`, the auto-password generator unit,
  ordering after `bitcoind-<network>`, and the local `prune` assertion, and
  writes `[bitcoind].rpc_user = user` and
  `[bitcoind].rpc_address = "<addr>:<port>"`. Evaluation fails if `address`
  is IPv6 (vendored `bitreq 0.3.7` breaks on IPv6 literals) or a wildcard
  (`0.0.0.0`, `::`), or if `rpc.passwordFile` is unset. The remote bitcoind
  must whitelist the RPC calls below and be unpruned when `rgsServerUrl` is
  unset. Because HTTP Basic Auth is cleartext, use a remote bitcoind only
  over a trusted private link.
- `package` defaults to `packages.ldk-server` when `lsps2.enable` is on and
  `packages.ldk-server-upstream` when it is off. When
  `services.lsp.useVersionLockedPkgs` is `false`, the default builds from
  the host's `pkgs`. The unit runs `bin/ldk-server` and the CLI wrapper runs
  `bin/ldk-server-cli`; the wrapper's `util-linux` (`runuser`) always
  follows the host's `pkgs`. A package without `passthru.lsp` counts as
  upstream (`lsps2Service = false`, `lsps2Splice = false`).
- `lsps2.enable` defaults to `false`. Evaluation fails if it disagrees with
  `package.passthru.lsp.lsps2Service`, because a build with LSPS2 refuses a
  config lacking `[liquidity.lsps2_service]`, while a build without it
  parses and silently ignores the section.
- When `lsps2.enable` is `false`:
  - The generated config has no `[liquidity]` table.
  - Any package declaring `lsps2Service` fails evaluation, advising existing
    LSPS2 nodes to set `lsps2.enable = true` and warning that switching an
    existing fork state directory to `packages.ldk-server-upstream` is
    untested and unsafe.
  - Setting any other `lsps2.*` option fails evaluation, even when set
    explicitly to its default (checked via
    `highestPrio < mkOptionDefault.priority`), advising existing LSPS2 nodes
    to set `lsps2.enable = true` or to remove the option if the node has
    never run the fork, with the same state-directory warning.
- `lsps2.inboundSpliceMinDepth` and `lsps2.existingClientBuys` are fork
  keys. With a package declaring both `lsps2Service` and `lsps2Splice`, they
  default to `1` and `"splice_or_fail"`; otherwise they default to `null`
  (omitted from the file). While `lsps2.enable` is on, evaluation fails
  (naming the option) if:
  - either key is set with a package not declaring both capabilities;
  - `existingClientBuys` is `null` with a package declaring both;
  - `existingClientBuys` is `"splice_or_fail"` with `clientTrustsLsp = true`
    (no buy could be spliced, so every existing-client buy would fail).
- Allowed bitcoind RPC calls (as `ldk-server-<network>` locally or
  `bitcoind.remote.user` remotely): `estimatesmartfee`, `getblock`,
  `getblockchaininfo`, `getblockheader`, `getmempoolentry`,
  `getmempoolinfo`, `getnetworkinfo`, `getrawmempool`, `getrawtransaction`,
  `sendrawtransaction`, and `submitpackage`; plus `getblockhash` and
  `gettxout` when `rgsServerUrl` is unset (peer gossip verification).
- `rpc.passwordFile` (default `null`) must be a path outside the Nix store.
  - When `bitcoind.remote` and `rpc.passwordFile` are both `null`, the
    module creates `ldk-server-<network>-rpc-password.service`: a
    `DynamicUser` oneshot with `RemainAfterExit=true`,
    `restartIfChanged=false`, `PrivateUsers`, `PrivateNetwork`,
    `IPAddressDeny=any`, `RestrictAddressFamilies=none`, and `~@resources`.
    If `/var/lib/ldk-server-<network>-rpc-password/password` is missing or
    empty, it writes a 32-byte random hex password (64 chars, mode `0600` in
    a `0700` `StateDirectory`); it leaves an existing non-empty regular file
    untouched and fails on a non-regular file or unexpected length. The
    generator is ordered `Before=` both `bitcoind-<network>` and
    `ldk-server-<network>`, with `WantedBy=` `bitcoind-<network>` (soft, so
    cookie clients still run on generator failure) and `RequiredBy=`
    `ldk-server-<network>` (hard, so stopping or restarting the generator
    stops or restarts a running `ldk-server-<network>` but not
    `bitcoind-<network>`, inferred from `systemd.unit(5)`).
  - When `rpc.passwordFile` or `bitcoind.remote` is set, no generator unit
    is created.
  - In all modes, `ldk-server` loads the password via systemd
    `LoadCredential=`, refuses to start if empty, and passes it only in its
    environment (never in the config file or journal). Local `bitcoind`
    derives the user's HMAC from the same file at each start (spec 02).
- `ldk-server-<network>.service` is `Type=notify`, active once the node has
  started and bound its admin API. It restarts 30 s after any exit and does
  not restart with `bitcoind` (the node survives bitcoind restarts and
  resumes syncing).

### Configuration and network listeners

- `[liquidity.lsps2_service]` (written only when `lsps2.enable = true`):
  - Fee and size terms have no default. Evaluation fails if
    `minPaymentSizeMsat > maxPaymentSizeMsat`.
  - Defaults: `min_channel_lifetime = 4320`,
    `max_client_to_self_delay = 1440`, `client_trusts_lsp = false`,
    `disable_client_reserve = true`, `advertise_service = false`
    (`lsps2.advertiseService`, no token required); with fork keys,
    `inbound_splice_min_depth = 1` (client-contributed splices) and
    `existing_client_buys = "splice_or_fail"` (buys from a client with a
    non-shutting-down channel splice into it or fail back; never opens a
    second channel).
  - `contribute_only_to_own_splices` is omitted so the build default `true`
    applies (a buy waits for the client's own pending splice to lock).
  - LSP-only splices on client channels lock at 0 confirmations (hardcoded,
    no key); the LSP sends `splice_locked` at once for LSP-only splices and
    after `inbound_splice_min_depth` confirmations for any splice the client
    adds inputs or outputs to (client-contributed path inferred from source;
    see Failure modes).
- `zeroFeeCommitments` (default `true`) sets `enable_zero_fee_commitments`.
  Peers without zero-fee commitment support fall back to anchor channels.
- `alias` (default unset) names the node in gossip. `announcementAddresses`
  (default `[]`, so the listening address never leaks into gossip) writes
  `announcement_addresses`. Its option type is stricter than
  `SocketAddress::from_str`: it rejects `_`, port `0`, and numeric-TLD
  hostnames (such as `999.0.0.1:9735`) across `ipv4:port`, `[ipv6]:port`,
  56-char base32 v3 `.onion:port`, and `hostname:port`. Evaluation fails if
  `announcementAddresses` is non-empty without `alias`, or if it names more
  than one DNS hostname (BOLT #7 forbids >1 `type 5` DNS hostname; IPv4,
  IPv6, and `.onion` v3 entries do not count). Without `alias`, the node
  announces neither itself nor any channel.
- `rgsServerUrl` (default unset) writes `rgs_server_url`.
- Logs go to the journal only (never to a file) at `logLevel` (`"Off"`,
  `"Error"`, `"Warn"`, `"Info"`, `"Debug"`, `"Trace"`; default `"Info"`).
- `grpc.tlsHosts` (default `[]`, omitted when empty) writes `tls.hosts`. It
  accepts IPv4, non-link-local IPv6 (excluding `::ffff:0:0/96` and
  `fe80::/10`), or RFC 1123/3696 DNS hostnames, rejecting all-numeric final
  labels. When non-empty and `/var/lib/ldk-server-<network>/tls.crt` already
  exists, `ExecStartPre` (`ldk-server-<network>-tls-check`) verifies every
  configured host as a whole SAN token (case-insensitive DNS, uncompressed
  8-group IPv6 matching OpenSSL).
- P2P listens on `bindAddress` (default `127.0.0.1`; IPv4 or non-link-local
  IPv6 excluding `::ffff:0:0/96` and `fe80::/10`, spec 02) and `port`. The
  admin API (gRPC, TLS, macaroons) listens only on `127.0.0.1` at
  `grpc.port`.

| Network   | Default P2P `port` | Default `grpc.port` |
| --------- | ------------------ | ------------------- |
| mutinynet | 39735              | 33536               |
| testnet4  | 49735              | 43536               |
| signet    | 59735              | 53536               |
| regtest   | 19735              | 13536               |

- The firewall opens `port` only on `firewall.interfaces` (default `[]`).
  Evaluation fails if:
  - `firewall.interfaces` is non-empty while `bindAddress` is on loopback;
  - `bindAddress` is beyond loopback with `firewall.managed = true`
    (default) and `networking.firewall.enable = false`;
  - `firewall.interfaces` is set with `firewall.managed = false`.

### LSPS2, force-close, state, hardening, and CLIs

- An ldk-node client discovers LSPS2 via LSPS0 (`lsps0.list_protocols` ->
  `[2]`). For payment P in `[minPaymentSizeMsat, maxPaymentSizeMsat]`, it
  receives a JIT invoice whose sole route hint is the LSP and whose fee is
  max(`minOpeningFeeMsat`, ⌈P × `openingFeePpm` / 10⁶⌉) msat; outside that
  range, it receives no invoice.
- Let A be P less the fee. With no channel to the client, the LSP opens one
  at 0 confirmations of size
  ⌊A × (1 + `overProvisioningPpm` / 10⁶) / 1000⌋ sat (zero-fee commitments
  if the client supports them) and forwards A.
- With an existing channel whose client-advertised
  `max_htlc_value_in_flight_msat` fits A alongside in-flight HTLCs, the LSP
  splices that amount of its own coins into the channel, sends
  `splice_locked` at once, and forwards A once the client sends its own
  `splice_locked` (at the client's `inbound_splice_min_depth`). A splice
  grows the channel by a few extra sat on the LSP's side due to BDK vs LDK
  fee rounding, and more at higher feerates or when change is dust
  (External evidence; higher-feerate/no-change excess inferred). A client on
  the fork's `rust-lightning` (`tender-lsp-2` or later) advertises no limit
  beyond channel value, so each splice raises what its channel carries.
- Each LSPS2 buy emits an `Info` log line in two cases:
  - When its on-chain coins are committed (`served`). The line reports the
    needed sats and the remaining confirmed unlocked coins: total, count,
    and largest. The `open` path logs before the funding transaction's facts
    are recorded and the transaction is handed to LDK; the `splice` path
    logs at `funding_contributed`, before negotiation completes (both points
    inferred from source).
  - When it fails for lack of on-chain coins (`failed for coins`). The line
    adds unconfirmed internal change and the anchor reserve (current plus
    the new channel's reserve on `open` pre-checks; current reserve on an
    `open` funding-generation failure and on `splice`). The `open`
    coin-shortage path is inferred from source and untested (External
    evidence).
- On force-close, the LSP broadcasts its zero-fee commitment (v3, 0 fee,
  0-sat P2A output) via `submitpackage` with a CPFP child from confirmed
  wallet coins, then sweeps its output after the client's `to_self_delay`
  (144 blocks default on an ldk-node client, capped at
  `maxClientToSelfDelay`).
- State lives in `/var/lib/ldk-server-<network>` (mode `0700`): ldk-node's
  SQLite store (`<network>/ldk_node_data.sqlite`), admin TLS key/cert and
  macaroons, and `keys_mnemonic` (mode `0600` on first start; seed words
  never logged, path logged once).
- `<network>/ldk_node_data.sqlite` runs in `WAL` mode with
  `synchronous=FULL` (durable across abrupt power-off, External evidence),
  creating `-wal` and `-shm` sidecars and upgrading an existing
  `DELETE`-mode database to `WAL` in place on first start. The node refuses
  to start if SQLite reports a different effective `journal_mode` or
  `synchronous` level (inferred from source, untested). Superseded
  channel-monitor updates are pruned lazily past 100 updates in one
  background SQLite transaction per batch, queueing concurrent removals for
  the next batch (transaction batching and next-batch queueing inferred from
  source, untested).
- Hardening: neither `/run` nor `/dev` (including `/dev/shm`, `/dev/mqueue`,
  and `/dev/hugepages`) is writable inside the unit; core dumps are disabled
  (`LimitCORE=0` from `nix/hardening.nix`) so the seed cannot leak; local
  resolver socket directories remain unmasked for peer address resolution.
- `ldk-server-cli-<network>` runs the CLI with the node's config (finding
  the cert and admin macaroon). As root, it clears the environment except
  `HOME=/var/empty` and runs as `ldk-server-<network>`; as that user, it
  runs directly; any other user gets exit `1` naming both.
- `ldk-server-export-seed-<network>` takes no arguments (exit `2`
  otherwise), requires root (exit `1`), refuses a terminal stdout (exit
  `1`), scrubs the environment (`env -i HOME=/var/empty`), and drops
  privileges via `runuser -u ldk-server-<network>` to stream
  `/var/lib/ldk-server-<network>/keys_mnemonic`. No channel-state backup
  helper is shipped.

## Failure modes

- `bitcoind` stops or restarts. Chain calls fail, the node stays running,
  and it resumes syncing once `bitcoind` answers.
- `bitcoind` is unreachable at start (including a remote `bitcoind` at boot,
  as remote units drop local `bitcoind-<network>` ordering without adding
  `network-online.target`, or HTTP 401/403 from wrong credentials or missing
  RPC whitelist entries). The node fails to build and systemd retries every
  30 s (inferred).
- Explicit `rpc.passwordFile` is missing at start. systemd fails before the
  node runs (status 243, `CREDENTIALS`) and retries every 30 s. If local
  `bitcoind` started while the file was missing, it skipped the RPC user
  (spec 02) and refuses the node until `bitcoind` restarts after the file
  appears; restarting only `ldk-server` does not help.
- Auto-password generator fails (e.g. password path is a directory or other
  non-regular file). `bitcoind-<network>` still starts (`WantedBy=`) and
  serves cookie clients. `ldk-server-<network>` fails with a `Requires=`
  dependency failure; `Restart=always` does not retry dependency failures
  (inferred from `systemd.service(5)` and `systemd.unit(5)`). Recovery: fix
  the path, run `systemctl reset-failed ldk-server-<network>-rpc-password`
  if needed, start the generator, restart `bitcoind-<network>`, and start
  `ldk-server-<network>`.
- Auto-generated password file is deleted while the generator is active.
  Because `RemainAfterExit=true` keeps the generator active, it does not
  re-run, and `ldk-server-<network>` fails with status 243 (`CREDENTIALS`)
  on restart until both the generator and `bitcoind-<network>` are restarted
  (inferred from `systemd.service(5)`).
- Password changes or is regenerated, and only one of `bitcoind-<network>`
  and `ldk-server-<network>` restarts. The un-restarted service keeps the
  stale password or HMAC, so every chain call fails until it restarts too.
  If only `bitcoind` restarted, the running node stays up blind to the chain
  (inferred).
- `package` switches between builds on an existing state directory.
  Cross-store compatibility between the fork and upstream (`ldk-node`
  `179b4b26`) is untested and unsafe. Forward upgrades on a node with a
  spliced JIT channel, an ordinary channel, and nothing pending preserve
  channels, balances, and forwarding for `tender-lsp-2` to `tender-lsp-3`,
  `tender-lsp-3` to `tender-lsp-4`, and `tender-lsp-3` to `tender-lsp-5`;
  direct `tender-lsp-4` to `tender-lsp-5` upgrades and any downgrade are
  untested.
- State-directory backup restored after a channel update, or
  `ldk_node_data.sqlite` restored without its `-wal`. Dropping
  uncheckpointed commits or rolling back past a channel update broadcasts
  revoked state on force-close, and the peer takes the channel's funds (spec
  01). A clean pre-upgrade copy is safe to roll back to only while no
  channel has updated since.
- State directory is lost. Identity and on-chain funds recover only from
  `keys_mnemonic`; channel state is gone, so only peers can close the node's
  channels (inferred).
- Another process holds `ldk_node_data.sqlite` locked at start (including on
  the first-start `DELETE` to `WAL` switch). SQLite waits the 5 s
  `sqlite-thin` busy timeout (inferred to cover `journal_mode=wal`), fails
  with `database is locked`, exits 255, and systemd retries every 30 s
  (inferred, untested).
- State directory is on a filesystem lacking shared-memory `mmap` for
  `-shm`, or SQLite falls back from `WAL` / `synchronous=FULL`. The node
  fails to build (`BuildError::KVStoreSetupFailed` on unix-VFS `xShmMap` I/O
  error, or `BuildError::KVStoreDurabilityModeUnsupported` on mode fallback)
  and exits 255 rather than running below `WAL` + `synchronous=FULL`
  (inferred, untested).
- Zero-fee commitment with no confirmed wallet coins. A zero-fee commitment
  confirms only with a fee-paying CPFP child; with no confirmed coins, the
  node broadcasts nothing for it.
- The LSP opens and splices only with confirmed coins. A buy that arrives
  before the LSP's last open or splice confirms fails back unless the wallet
  holds another confirmed coin; holding several UTXOs lets it carry several
  buys per block. (The `open` coin-shortage log path is inferred from source
  and untested.)
- LSP-only splice on an LSPS2 client channel cannot be fee-bumped by RBF
  (inferred from source, untested). Because the build locks LSP-only splices
  at 0 confirmations, `rust-lightning` refuses RBF both to initiate and on
  peer request.
- Client-contributed splice (client-only or dual-funded) locks on the LSP's
  side at `inbound_splice_min_depth` (inferred from source, untested). Above
  0, the LSP accepts client RBF (and the client may initiate if its own
  depth is > 0) until either side sends `splice_locked` or a candidate
  confirms. At `inbound_splice_min_depth = 0`, a client adding unconfirmed
  inputs could double-spend them after both sides lock, voiding the splice
  the channel runs on (inferred, untested, untraced beyond cited lines).
- JIT splice-in arrives while another splice is pending (inferred from
  source, untested). Behind a single-sided splice, the buy waits for that
  splice to lock, so an under-funded client splice stalls it. Behind a
  dual-funded splice, the buy may become an RBF of it instead (untraced,
  including whether ldk-node's feerate clears the RBF minimum).
- Client whose advertised `max_htlc_value_in_flight_msat` does not follow
  splices (an LDK client set below 100% on an unannounced channel, a client
  without the fork's `rust-lightning` change, or a channel opened on
  `tender-lsp-1` keeping its stored cap). The channel stays capped at the
  advertised limit (a share of the opening value below 100%, otherwise the
  opening value), and any buy whose A exceeds it fails back
  (`existing_client_buys = "splice_or_fail"`) before splicing.
- Client waits more blocks before `splice_locked` than its JIT invoice's
  CLTV padding absorbs. The LSP splices in, holds the HTLC until the client
  locks, and the client then rejects the HTLC (`IncorrectPaymentDetails`,
  inferred to be its CLTV check) while the spliced coins remain on the LSP's
  side of the channel. An ldk-node client enforces its invoice's
  `min_final_cltv_expiry_delta` (including bLIP-52's +2) and adds nothing
  for splice depth, so only payer padding absorbs mined blocks (inferred).
  From `tender-lsp-3`'s ldk-node onward, a client that trusts the LSP for
  zero-conf channels and leaves its own depth unset locks LSP splices at
  once (External evidence), avoiding the wait.
- `rgsServerUrl` is set with `services.lsp.bitcoind.<network>.prune`
  enabled. A node offline longer than `bitcoind`'s prune window cannot catch
  up from pruned blocks (inferred).
- Host added to `grpc.tlsHosts` while `/var/lib/ldk-server-<network>/tls.crt`
  already exists. `ldk-server` does not regenerate existing `tls.crt` and
  `tls.key`, so `ldk-server-<network>-tls-check` fails start naming missing
  SANs. Removing a host passes and leaves the old SAN in place. Recovery:
  stop `ldk-server-<network>.service`, remove `tls.crt` and `tls.key`, and
  start the unit.

## Boundaries & constraints

The module owns the node, its configuration, and its state directory. It
does not own:
- `bitcoind`, beyond enabling it and declaring the node's RPC user.
- Explicit `rpc.passwordFile`. In both explicit and auto-generated modes,
  `bitcoind` and `ldk-server` read the file only at start and neither
  restarts when it changes; after rotating or regenerating the password,
  restart both `bitcoind-<network>` and `ldk-server-<network>`.
- Seed backup and pre-upgrade DB snapshots. The host exports `keys_mnemonic`
  once off-machine via `ldk-server-export-seed-<network>` piped to
  encryption with `set -o pipefail` (or redirected under `umask 077`) and
  verifies it decrypts to 24 words. Nothing else in the state directory is
  backed up. To copy `ldk_node_data.sqlite` before an upgrade, stop
  `ldk-server` cleanly so SQLite checkpoints and unlinks `-wal`, then verify
  `ldk_node_data.sqlite-wal` is absent; if `-wal` remains or the node is
  running, copy both files together as a consistent snapshot or use SQLite's
  online backup API.
- The RGS server, if named.
- On-chain funds (the node opens and splices only with what its wallet holds
  and keeps a per-channel anchor reserve).
- The LSPS2 fee and size schedule.

Constraints:
- Supported networks are `mutinynet`, `signet`, `testnet4`, and `regtest`
  only. Mainnet requires its own milestone covering ports, schedule capital,
  seed custody, and announced reachability.
- Default P2P (`39735`, `49735`, `59735`) and gRPC (`33536`, `43536`,
  `53536`) ports fall inside Linux's default ephemeral port range
  (`32768-60999`, `net.ipv4.ip_local_port_range`). Reserve them in
  `net.ipv4.ip_local_reserved_ports` or override them.
- LSPS2 support is an experimental upstream feature and the splice keys are
  fork-specific; `packages.ldk-server` tracks tagged revisions of the fork.
- The P2P port is plain Noise over TCP authenticating peers by key;
  `firewall.interfaces` defines which links may reach it.
- The admin macaroon grants full control; root on the host can read it.
- The host's schedule must keep the opening fee (including any minimum)
  below 2% of the payment at every quoted size, or clients with a 2% cap
  refuse quotes. Met when `openingFeePpm < 20000`, `minOpeningFeeMsat` is
  below 2% of `minPaymentSizeMsat`, and `minPaymentSizeMsat >= 1000000` (so
  1 msat ceiling rounding cannot reach 2%). Not enforced by the module.
- `lsps2.inboundSpliceMinDepth` must remain >= 1. At 0, client-only splices
  lock immediately on the LSP's side: `rust-lightning` refuses RBF
  (preventing clients from fee-bumping their own deposits and sends), and
  double-spending unconfirmed client inputs after both sides lock would void
  the channel's active splice (Failure modes; External evidence). Not
  enforced by the module.
- `/var/lib/ldk-server-<network>` must reside on a local filesystem
  supporting shared-memory `mmap` for SQLite's `-shm` sidecar.

## External evidence

### ldk-server (fork)

Current pin: tag `tender-lsp-5` (`7da514d196ef`, branch `wallet-0.3`),
pinning `ldk-node` `04b9ad35a2a2`, `rust-lightning` `8653ce2e1`
(`0.3.0-rc5`), `bdk_wallet` `3.2.0`, `libsqlite3-sys` `0.28.0` (bundled
SQLite `3.45.0`), `sqlite-thin` `0.1.0`, `bitcoin` `0.32.10`, and `bitreq`
`0.3.7` (`ldk-server/Cargo.toml:16`, `Cargo.lock:220-221, 264-265, 357-358,
1352-1354, 1510-1512, 1521-1523, 2568-2570`; checked 2026-12-25 and
2026-12-28). `ldk-server/src/` is
unchanged between `3c4a656` (`tender-lsp-3`), `a691f31` (`tender-lsp-4`),
and `7da514d` (`tender-lsp-5`); entries last checked against `ba5c446` are
marked with that commit.

- `ldk-server/Cargo.toml:16` (at `3c4a656`/`7da514d`, checked 2026-12-20):
  enables `storage-sqlite-bundled` and `aws-lc-rs` on `ldk-node`.
- `experimental-lsps2-support` requires `[liquidity.lsps2_service]`
  (`ldk-server/src/util/config.rs:641-652` at `3c4a656`/`7da514d`, checked
  2026-12-20); exits 255 (`exit(-1)`, `main.rs:89` at `ba5c446`, checked
  2026-12-07).
- Config schema at `3c4a656`/`7da514d` (`ldk-server/src/util/config.rs`,
  every struct `deny_unknown_fields`; checked 2026-12-20 and 2026-12-25):
  - `[node]` (`:779-791`): `network` (`:780`), `listening_addresses`
    (`:781`), `announcement_addresses` (`:782`, parsed `:465-480`),
    `grpc_service_address` (`:783`; default `127.0.0.1:3536`, `config.rs:34`
    at `ba5c446`, checked 2026-12-07), `alias` (`:784`),
    `enable_zero_fee_commitments` (`:787`), `rgs_server_url` (`:790`).
  - `[storage.disk]`: `dir_path` (`:803`).
  - `[bitcoind]`: `rpc_address`, `rpc_user` (`:818-819`); `rpc_password`
    (`:835-843`) and `LDK_SERVER_BITCOIND_RPC_PASSWORD` env override
    (`:1311`) at `ba5c446` (checked 2026-12-07).
  - `[log]` (`:835-842`): `level` (`:836`, `LevelFilter::from_str` at
    `:563-572`), `log_to_file` (`:841`).
  - `[tls]` (`:246-252` and `TomlTlsConfig` at `:844-850` at `7da514d`,
    `:253` and `TomlTlsConfig` at `:865` at upstream `fa329db`, checked
    2026-12-25 and 2026-12-28): `main.rs:323` at `7da514d` (`:328` at
    `fa329db`) passes `storage_dir` to `get_or_generate_tls_config`
    (`ldk-server/src/util/tls.rs:53-73, 116-120, 268-298`), which generates
    `tls.crt` and `tls.key` only when missing.
  - `[liquidity.lsps2_service]` (`:1078-1101`): ten upstream keys
    (`advertise_service`, `channel_opening_fee_ppm`,
    `channel_over_provisioning_ppm`, `min_channel_opening_fee_msat`,
    `min_channel_lifetime`, `max_client_to_self_delay`,
    `min_payment_size_msat`, `max_payment_size_msat`, `client_trusts_lsp`,
    `disable_client_reserve`, `:1081-1090`), plus fork keys
    `inbound_splice_min_depth` (`:1091`, LDK default when unset,
    `:1223-1224`), `contribute_only_to_own_splices` (`:1092`, `true` when
    unset, `:1227`), and required `existing_client_buys` (`:1094`, `open` /
    `splice_or_fail` / `splice_or_open`, `:1104-1109, 1186-1198`). Refuses
    `client_trusts_lsp` with `"splice_or_fail"` (`:1200-1207`), removed keys
    `outbound_splice_min_depth` (`:1138-1143`) and `splice_fallback`
    (`:1155-1160`), and `[electrum]` (`:766, 1146-1152`). Example config at
    `3c4a656`: `contrib/ldk-server-config.toml:112-175`;
    `anchor_per_channel_reserve_sats = 25,000` at `ba5c446`
    (`contrib/ldk-server-config.toml:12`, checked 2026-12-07).
- Network parsing at `7da514d` (checked 2026-12-25):
  `network: ldk_node::bitcoin::Network` (`config.rs:63, 151, 780`), storage
  subdirs (`main.rs:109-113`), protobuf mapping (`proto_adapter.rs:732-736`),
  and vendored `bitcoin 0.32.10` (`src/network.rs:71-88, 272-286`, lowercase
  `"testnet4"` and `"signet"`).
- Lifecycle and CLI:
  - At `a691f31`/`7da514d` (checked 2026-12-25): retries
    `BuildError::KVStoreAlreadyInUse` every 2 s up to 60 s (`main.rs:57-58,
    292-302`) and exits 255 on other build errors or timeout (`:303-306`);
    on `SIGTERM`, breaks the event loop, notifies `shutdown_tx` and
    `systemd::notify_stopping()`, and calls `node.stop()` (`:773-786`).
  - At `3c4a656`/`7da514d` (checked 2026-12-20): `git grep splice_min_depth`
    in `ldk-server/src` finds only the LSPS2 section and
    `update-channel-config` defaults (`api/mod.rs:138-139`), leaving
    ldk-node's global splice depths unset.
  - At `ba5c446` (checked 2026-12-05 and 2026-12-13): `build.rs:35-38`
    embeds git commit, else `GIT_HASH`, else `"unknown"` for `--version`;
    `keys_mnemonic` writes 24 BIP39 words mode `0600` at the storage root on
    first start and logs its path (`ldk-server/src/util/entropy.rs:20-44`);
    refuses to switch storage backends while another store's file exists
    (`main.rs:807-836`); exits 255 on failed build (`main.rs:321-322`);
    sends `READY=1` after binding gRPC (`main.rs:421-423`); leaves global
    splice depths unset (`main.rs:156-170`) and `update-channel-config`
    keeps current depths (`api/update_channel_config.rs:31-41`);
    `ldk-server-client/src/config.rs:22-26, 67-73, 96-126` reads
    `node.grpc_service_address`, `node.network`, and `storage.disk.dir_path`
    from `--config`, then `<dir>/tls.crt` and
    `<dir>/<network>/macaroons/admin.macaroon`.

### ldk-server (upstream)

Current pin: `fa329db` (2026-12-09, `main`; no upstream tags, verified via
`git ls-remote --tags`; checked 2026-12-13). Diff from fork base `d7e7a2e`
touches only `e2e-tests/` and `ldk-server-mcp/`.

- `experimental-lsps2-support` is off by default
  (`ldk-server/Cargo.toml:36-40`). Without it, `[liquidity.lsps2_service]`
  is still parsed under `deny_unknown_fields` (`config.rs:773-787,
  1080-1110`, pinned by
  `test_config_allows_unused_lsps2_service_config_without_feature`
  `:2680-2716`) and ignored as `None` (`:670-671`), while fork-only keys
  fail parsing as unknown fields (checked 2026-12-13).
- Upstream `ldk-node` (`179b4b26`, `main` `6a47fb1`) has no LSPS2 splice-in
  commit (checked 2026-12-06).

### ldk-node (fork)

Current pin: `04b9ad35a2a2` (`04b9ad3`). Entries checked against earlier
revisions in the same fork lineage (`681da29`, `8902f239`, `af4574f`) are
labelled with the commit checked.

- Buy funding `Info` logs (at `04b9ad3`, checked 2026-12-25):
  `FundingCoinsSummary` / `Wallet::funding_coins_summary`
  (`src/wallet/mod.rs:87-92, 2359-2393`) counts unlocked confirmed coins
  (excluding immature coinbase under `COINBASE_MATURITY`) and unlocked
  unconfirmed `KeychainKind::Internal` change under one wallet lock.
  `BuyAction`, `format_buy_served_log`, and
  `format_buy_failed_for_coins_log`
  (`src/liquidity/service/lsps2.rs:1748-1791`): `open` served logs in
  `handle_channel_open_initiated` (`:382-402`, called from
  `FundingGenerationReady` in `src/event.rs:1337-1346` after locking inputs
  and before `record_own_funding_tx_facts` `:1361` and
  `funding_transaction_generated*` `:1412-1422`); `splice` served logs after
  `funding_contributed` (`:1613-1622, 1681-1693`, before negotiation
  completes). Coin-shortage lines log on `open` pre-checks (`:1329-1347,
  1369-1379, 1390-1400`, logging current + new channel reserve),
  `FundingGenerationReady` `InsufficientFunds` (`:425-447`, called from
  `src/event.rs:1456-1462`, current reserve), and
  `SpliceStartError::is_insufficient_coins` (`:1572-1586, 1738-1744`,
  current reserve).
- LSPS2 service & splice-in:
  - Splice-in comes from fork commit `4fb8fc4` (not in upstream `main`
    `6a47fb1`; checked 2026-12-06).
  - At `8902f239` (checked 2026-12-20): applies `inbound_splice_min_depth`,
    `contribute_only_to_own_splices`, and constant outbound depth `0` to
    every LSPS2 client channel at open and at startup for existing channels
    (`src/liquidity/service/lsps2.rs:197, 227-235, 1353-1356`, startup hook
    `src/lib.rs:447` checked at `681da29`). `existing_client_buys` controls
    buys for existing clients (`open` never splices; `splice_or_fail` fails
    back un-spliceable buys; `splice_or_open` opens a parallel channel,
    `:1851-1859`) and ranks channels with a negotiated splice below those
    without (`:1873-1875`).
  - At `681da29` (checked 2026-12-07): splices only when counterparty's
    advertised `max_htlc_value_in_flight_msat` carries A, else fails with
    `AboveMaxHtlcValueInFlight` (`src/liquidity/service/lsps2.rs:1221-1223,
    1697, 1753-1758, 1781-1786, 1839-1857, 1865`).
- LSPS2 client & zero-conf splice depths:
  - At `8902f239` (checked 2026-12-20): for a 0-conf channel whose node
    config leaves splice depths unset, sets outbound depth `0` and (when
    peer is in `trusted_peers_0conf` or LSP `trust_peer_0conf`,
    `src/lib.rs:3474-3479`) inbound depth `0` (`src/config.rs:949-982`) at
    `ChannelPending` (`src/event.rs:2591-2610`) and startup
    (`src/lib.rs:379-395`), skipping channels owned by its own LSPS2 service
    (`src/lib.rs:3486-3492`, fork exception).
  - At `681da29` (checked 2026-12-07, 2026-12-11, and 2026-12-13): logs
    LSPS0 discovery (`src/lib.rs:3182`), skips out-of-range quotes
    (`src/liquidity/client/lsps2/mod.rs:532`), fails with
    `LiquidityFeeTooHigh` above `lsps2_max_total_lsp_fee_limit_msat` (unset
    by default, `src/config.rs:338, 408`, or payment size if lower,
    `mod.rs:551-558, 1028-1030`), and fails with `"Failed to request inbound
    liquidity."` when none fits (`src/error.rs:190`). Accepts LSPS2 channels
    at LDK's 100% unannounced in-flight default (`src/event.rs:2268-2279`).
    Sets JIT invoice `min_final_cltv_expiry_delta` to
    `MIN_FINAL_CLTV_EXPIRY_DELTA + 2` (44) and stores that same value in the
    payment secret (`mod.rs:55, 1096-1103, 1141`), adding nothing for splice
    depth. Node-wide `inbound_splice_min_depth` is unset by default
    (`src/config.rs:384-395, 623-624`). The LSP splices a buy only into a
    channel whose outbound splice depth is 0 (`681da29`
    `src/liquidity/service/lsps2.rs:1764-1766, 1839-1857`, checked
    2026-12-13; explains why a buy can fail back on a channel opened by
    the client or operator, `3c4a656`
    `contrib/ldk-server-config.toml:162-164`).
- Chain sources & announcements:
  - At `681da29` (checked 2026-12-07): uses HTTP Basic Auth
    (`user:password`, no cookie auth, `src/chain/bitcoind.rs:1616-1617`),
    refuses bitcoind below v29 (`:250-254`), calls `getnetworkinfo`,
    `sendrawtransaction`, `submitpackage`, `estimatesmartfee`,
    `getmempoolinfo`, `getrawtransaction`, `getrawmempool`, and
    `getmempoolentry` (`bitcoind.rs:914, 946, 976, 1016, 1046, 1086, 1135,
    1177`), plus `lightning-block-sync` calls (with `getblockhash` and
    `gettxout` built only without RGS, `src/builder.rs:2391-2403`). Without
    `announcement_addresses`, announces listening addresses
    (`src/lib.rs:745-751`); accepts an explicit empty list
    (`src/builder.rs:647-656`); channel announcement requires alias and
    listening address (`src/config.rs:599-609`); announcement addresses
    without alias fail build (`src/builder.rs:1573-1581`).
  - Electrum support removed (`a030ec3`). At `8902f239` (checked
    2026-12-23): Esplora source submits v3 packages and probes for
    `submitpackage` when zero-fee commitments are required
    (`src/chain/esplora.rs:98-121, 487-495`, `src/chain/mod.rs:606-623`).
- Storage, SQLite durability, lazy removals, and shutdown:
  - At `681da29` (checked 2026-12-07): PostgreSQL store panics on lease
    renewal failure (`src/io/postgres_store/mod.rs:247-267`).
  - At `af4574f` (checked 2026-12-25): `configure_durability`
    (`src/io/sqlite_store/mod.rs:54-80, 114-169, 496, 502`) sets
    `PRAGMA journal_mode=wal` and `PRAGMA synchronous=FULL` (`2`) before
    migrations, verifies both effective values, and maps mismatches to
    `BuildError::KVStoreDurabilityModeUnsupported` (`src/builder.rs:256-263,
    318-322, 804, 2906-2935`); open/lock failures map to
    `BuildError::KVStoreSetupFailed` (`:2934`).
    `PERSISTER_MAX_PENDING_UPDATES = 100` (`src/builder.rs:124, 2147`).
    `SqliteStore::remove(..., lazy = true)` queues into `lazy_removals`
    (`src/io/sqlite_store/mod.rs:235-262, 343-344`) and runs
    `run_lazy_removals` -> `remove_batch` -> `delete_in_transaction`
    (`:707-809`) in one transaction per batch, starting a follow-up task for
    removals queued mid-batch (`:707-725`) and asserting `is_autocommit()`
    (`:786`); non-lazy removals remain synchronous. `node.stop()` stops
    peers, background tasks (5 s timeout, `src/config.rs:196`), and
    background processor (30 s timeout, `src/config.rs:193`,
    `src/lib.rs:1047-1096`). Dropping `SqliteStore` sets `is_closed = true`
    and synchronises on `connection.lock()` so any active batch finishes
    while queued ones drop (`src/io/sqlite_store/mod.rs:274-281`);
    `StoreRuntime::drop` calls `shutdown_background()`
    (`src/runtime.rs:370-376`); `SqliteStoreInner` and its `Connection` drop
    when the last `Arc` drops.

### rust-lightning

Current pin: fork `8653ce2e1` (`0.3.0-rc5`). Entries last checked against
the earlier pin `d94367cb` (`0.3.0-rc4`) are marked with that commit.

- At `8653ce2e1` (`0.3.0-rc5`, checked 2026-12-20 and 2026-12-25):
  - Without RGS, gossip funding verification fetches historical blocks via
    `source.get_block(&block_hash)`
    (`lightning-block-sync/src/gossip.rs:208-213`; checked 2026-12-25),
    failing once a pruned bitcoind drops the block.
  - Splice depths and per-splice RBF eligibility (RL `24fb1e247`, checked
    2026-12-20): `contribute_only_to_own_splices` defaults `false`
    (`util/config.rs:737`). A splice candidate's depth is the max of the
    contributing sides' depths (0 if neither contributes,
    `channel.rs:5224-5239`), and an RBF round's depth is at least 1
    (`:10121-10130`, `util/config.rs:656-673`). `is_rbf_compatible`
    (`channel.rs:13703-13725`) refuses RBF on `option_zeroconf` channels and
    on any pending splice having a depth-0 candidate at this end, checked in
    both `can_initiate_rbf` (`:13767-13768`) and peer `tx_init_rbf`
    (`:14552-14553`); both also refuse once either side sends
    `splice_locked` or a candidate confirms (`:13793-13811, 14571-14587`).
    RL never proposes `option_zeroconf` (`:17029-17061`), so JIT channels
    lack it: depth-0 LSP-only splices cannot be RBF'd while
    client-contributed splices at depth >= 1 can.
  - Queued splice contributions and inputs (checked 2026-12-28 at
    `8653ce2e1`): a contribution arriving during a pending splice that
    cannot RBF is queued to wait for that splice to lock (`WaitingOnLock`),
    or failed if it reuses an input or output committed to the pending
    splice (`channel.rs:3532`, `:7791-7803`, `:13947` onwards). With client
    `contribute_only_to_own_splices = false`, a queued client contribution
    joins the LSP's splice (`:14392-14398, 14431`), and a JIT splice-in
    queued behind a dual-funded splice may become an RBF (`:13739-13765`;
    feerate check untraced). RL sends `require_confirmed_inputs: None` in
    `splice_init` (`channel.rs:14057-14063`) and `splice_ack`
    (`:14511-14515`). *Inference (untested):* a client can add unconfirmed
    inputs; at `inbound_splice_min_depth = 0`, double-spending them after
    both sides lock would void the active splice; depth `1` narrows this to
    a confirming-block reorg.
  - `SocketAddress` & `Hostname` (`src/ln/msgs.rs:1285-1309, 1344-1369`,
    `src/util/ser.rs:1768-1771`, permits `_`, so the module's Nix option
    type is stricter; checked 2026-12-25).
  - `MonitorUpdatingPersisterAsync` (`lightning/src/util/persist.rs:1798-1840,
    1922`; checked 2026-12-25): writes a full monitor every 100 updates and
    calls `KVStore::remove(..., lazy = true)` only after the full write
    completes.
- At `d94367cb` (`0.3.0-rc4`):
  - Chain sync RPCs: `lightning-block-sync/src/rpc.rs:162-179, 189, 201`
    (checked 2026-12-07).
  - Zero-fee commitments & sweeps (checked 2026-12-07): proposes zero-fee
    commitments only to peers supporting them, else anchors
    (`lightning/src/ln/channel.rs:16917-16922`). CPFP children are built
    from confirmed wallet coins; nothing is broadcast if none exist
    (`lightning/src/events/bump_transaction/mod.rs:323-547`, `:401-417`).
    Confirmed closure sweeps stay in `pending_balances_from_channel_closures`
    for `PRUNE_DELAY_BLOCKS = 4,037` blocks
    (`lightning/src/util/sweep.rs:46-47, 628-640`).
  - LSPS2 fees & CLTV checks: `div_ceil(1_000_000)` floored at `min_fee`
    (`lightning-liquidity/src/lsps2/utils.rs:58-65`; checked 2026-12-07).
    `MIN_FINAL_CLTV_EXPIRY_DELTA = 42` (`channelmanager.rs:3296`,
    `channelmonitor.rs:277-330`), kept in the payment secret
    (`inbound_payment.rs:312-315, 478-482`); HTLC expiry below
    `height + delta` fails with `IncorrectPaymentDetails`
    (`channelmanager.rs:9256-9262`, distinct from `PaymentClaimBuffer` at
    `onion_payment.rs:405`; checked 2026-12-13).
  - In-flight HTLC limit & default splice depth: at 100% unannounced default
    advertises `u64::MAX` (`channel.rs:7243-7247`), enforced capped at each
    funding's value (`:5498-5503`, `channel_state.rs:279-289`,
    `util/config.rs:85-88`). Below 100%, it stays a share of the channel's
    value at open (`channel.rs:7246`); on channels opened before RL
    `b0f7f31e`, the limit stays clamped at the opening value
    (`channel_state.rs:284-285`; checked 2026-12-07). Default
    `inbound_splice_min_depth` is `6` (`util/config.rs:718`; checked
    2026-12-13). Client's 1,000 sat reserve on the LSP's side
    (`channel.rs:7290, 5966-5967`, basis for Open questions; checked
    2026-12-07).

### BDK (`BW`)

Current pin: `bdk_wallet 3.2.0` (`Cargo.lock:220-221` at `7da514d`,
checked 2026-12-28); cross-referenced with `ldk-node` (`LN`) `681da29` and
`rust-lightning` (`RL`) `d94367cb` (checked 2026-12-11).

- Splice value excess: LDK computes added channel value as
  `inputs - outputs (including change) - LDK_fee` (RL `d94367cb`
  `channel.rs:13792`, `funding.rs:1391-1420, 2035-2042`), while `ldk-node`
  sizes change from BDK's fee (LN `681da29` `src/wallet/mod.rs:2697-2790`,
  feerate `:2743`, change `:2783`). At LDK's `253 sat/kWU` floor (RL
  `d94367cb` `chaininterface.rs:373`, LN `681da29` regtest floor
  `bitcoind.rs:645-655, fee_estimator.rs:82-86`):
  - LDK subtracts 1 WU per input for low-R signatures (RL `d94367cb`
    `funding.rs:482-530`, `wallet_utils.rs:214-223`) and rounds up once
    (992 WU -> 251 sat for 1 wallet input + change).
  - BDK keeps the 1 WU/input and rounds up three parts separately (`BW
    src/wallet/mod.rs:1492`, `coin_selection.rs:303-304, 348`: 214 + 656 +
    124 = 994 WU -> 55 + 166 + 32 = 253 sat), putting +2 sat into the
    channel on the LSP's side (+3 sat inferred with 4 P2WPKH inputs: LDK
    1,805 WU -> 457 sat vs BDK 1,810 WU -> 460 sat).
- *Inference:* with a change output, excess is 1 WU per input at feerate
  plus `< 3 sat` rounding (~50 sat at 100 sat/vB for 1 wallet input, +25 sat
  per additional input). Without change (dust `< 294 sat`, `BW
  coin_selection.rs:300-319`), the leftover (`< 294 sat + change output
  fee`) also enters the channel.

### SQLite and sqlite-thin

Bundled SQLite `3.45.0` (`libsqlite3-sys 0.28.0`, `sqlite3/sqlite3.h:149`)
and `sqlite-thin 0.1.0` (checked 2026-12-25).

- `sqlite-thin` sets `DEFAULT_BUSY_TIMEOUT_MS = 5000` on `Connection::open`
  (`src/connection.rs:22, 158-163, 200`, `raw.rs:371`) and finalises cached
  statements before `sqlite3_close` (`connection.rs:132-136`,
  `raw.rs:392-399`), reaching `sqlite3WalClose` (`sqlite3.c:66969-67033`) to
  passively checkpoint and unlink `-wal` and `-shm` on clean close of the
  last connection.
- SQLite `PRAGMA synchronous` docs
  (`https://www.sqlite.org/pragma.html#pragma_synchronous`): "FULL is
  atomic, consistent, isolated, and durable (ACID) in WAL mode and is
  atomic, consistent, and isolated with a rollback journal"; rollback mode
  is not necessarily durable across power loss without `EXTRA`.
- SQLite WAL docs (`https://www.sqlite.org/wal.html`, §§1, 3.1, 4, 7): WAL
  requires shared-memory `mmap` of `-shm` (unsupported over network
  filesystems), runs an automatic checkpoint on clean close of the last
  connection, and separating the database file from its `-wal` loses
  committed transactions or corrupts the database.

### BOLTs and bLIPs

- **BOLT #2** (master, checked 2026-12-14 via `bkb`):
  - `tx_init_rbf`, Rationale: "Since splice transactions always spend the
    current channel funding output, the RBF attempts automatically
    double-spend each other. We thus disallow RBF when `option_zeroconf` has
    been negotiated, because that creates a risk of losing funds."
  - `tx_add_input`, Requirements: "If the receiver set
    `require_confirmed_inputs` in `splice_init`, `splice_ack`, `tx_init_rbf`
    or `tx_ack_rbf`: MUST NOT send a `tx_add_input` that contains an
    unconfirmed input".
  - `splice_locked`: "Once a node has sent and received `splice_locked`", a
    node stops signing for the splice's RBF attempts and ancestors.
- **BOLT #3 & BOLT #9** (`444805d1`, `lightning/bolts#1228`, merged
  2026-05-04; checked 2026-12-05):
  - BOLT #9 feature table: `40/41 | zero_fee_commitments | Zero-fee
    commitment and HTLC transactions | IN | option_channel_type`.
  - BOLT #3 Commitment Transaction: `version: 3 when using
    zero_fee_commitments, otherwise 2`.
  - BOLT #3 `shared_anchor` Output (`zero_fee_commitments`): P2A output
    `OP_1 <0x4e73>`, "spent by anyone to provide incentive to mine the
    transaction, using child-pays-for-parent", worth `240 sat` or less, in
    which case "the commitment transaction doesn't pay any on-chain fees".
- **BOLT #7** (`node_announcement`, Requirements; checked 2026-12-25): the
  origin node "MUST NOT create an address descriptor with `port` equal to 0"
  and "MUST NOT announce more than one `type 5` DNS hostname."; a receiving
  node, "if more than one `type 5` address is announced: SHOULD ignore the
  additional data. MUST not forward the `node_announcement`."
- **bLIP-52** (`ca04f374`; checked 2026-12-05 and 2026-12-13):
  - "Computing The `opening_fee`" / "1. API Information": `proportional` is
    parts-per-million; reference code rounds up via division by `1000000`
    (prose formula has a `/ 10000000` typo), floored at `min_fee_msat`.
  - §3 "Invoice Generation": a client's invoice "contains a
    `min_final_cltv_expiry_delta` that is at least +2 higher than its normal
    setting"; "The client MUST impose its normal setting on actual received
    payment"; if waiting for confirmations on a new channel ("when
    `client_trusts_lsp` is not specified or is `false`"), "it MUST increase
    the margin to 2 plus the number of confirmations it intends to wait"
    (covers new-channel funding, not splice locks).
  - §4 "Payment": the LSP "MAY ignore new blocks being mined", since "+2 to
    the `c` / `min_final_cltv_expiry_delta` gives enough protection for up
    to two blocks being mined, from the time the payer sent out the payment,
    to the time the LSP is able to deliver the HTLCs inside a new JIT
    channel".

### nixpkgs, bitreq, and OpenSSL

- `nixpkgs` `lib/modules.nix:1257, 1324, 1423, 1630, 1634` (checked
  2026-12-25): exposes `highestPrio` on options (`9999` undefined, `1500`
  `mkOptionDefault`, `100` plain definition), used to reject explicitly set
  `lsps2.*` options even at default values.
- Vendored `bitreq 0.3.7` (`src/url.rs:171-181, 306`,
  `src/request.rs:429-437, 548`, `src/connection.rs:321`; checked
  2026-12-25): includes `[` and `]` in `url.base_url()` and passes them
  verbatim to `tokio::net::lookup_host((host, port))` (failing with `Name or
  service not known` on bracketed IPv6), while unbracketed IPv6 emits a
  malformed `Host:` header.
- `openssl x509 -noout -ext subjectAltName` (checked 2026-12-25): prints
  IPv6 SANs as eight uncompressed hex groups without leading zeros (e.g.
  `FD00:0:0:0:0:0:0:1`, `0:0:0:0:0:0:0:1`).

### systemd and kernel

- `systemd.unit(5)` / `systemd.service(5)` (*inferred*): `RequiredBy=` on
  the auto-password generator propagates stop/restart to
  `ldk-server-<network>` (not `bitcoind-<network>`, which uses `WantedBy=`);
  `Restart=always` does not retry a `Requires=` dependency failure;
  `RemainAfterExit=true` keeps the generator active if the password file is
  deleted afterward.
- Hardening pattern (`LimitCORE=0`, read-only `/run` and `/dev` submounts):
  adapted from `bitcoinix/bitcoinix` `85ad9aa4` (`pkgs/lib.nix:27-32`, MIT).
- Linux's default ephemeral port range (`32768-60999`,
  `net.ipv4.ip_local_port_range`) overlaps the default mutinynet, testnet4,
  and signet P2P and gRPC ports.

### LND

Observed against a remote mutinynet LND peer (version unknown; checked
2026-12-13 and 2026-12-14):

- LND does not advertise zero-fee commitments, so an announced channel
  negotiates anchor outputs (bits 12/22).
- LND's CLTV padding on a routed payment does not cover a 6-block splice
  wait against the client's 44-block `min_final_cltv_expiry_delta`, causing
  the client to fail the HTLC back with `IncorrectPaymentDetails` while
  spliced coins stay on the LSP's side (inferred from a 6-block failure vs
  0-block success where bLIP-52's +2 margin was not exercised).

## Open questions

- Whether a payment below `1,010,102` msat fails at the channel, as the
  client's 1,000 sat reserve on the LSP's side implies (inferred: RL
  `d94367cb` `lightning/src/ln/channel.rs:7290, 5966-5967`). `1,010,102`
  msat is known sufficient, not necessary.
