# Spec 05: the LSP's node

## Motivation

The first caller is an ldk-node client that uses LSPS2 on the LAN. It is a
wallet with one channel to its LSP. Its first receive opens that channel,
and its later receives grow it. `nixosModules.ldk-server` runs an LDK
Server Lightning node per network (mutinynet, signet, testnet4 and
regtest). By default the node is `packages.ldk-server-upstream`, a plain or
routing node with `lsps2.enable = false`. With `lsps2.enable = true` the
node is our fork, `packages.ldk-server`. The fork serves LSPS2 (bLIP-52)
JIT channels. Once a client has a channel, it splices the LSP's funds into
that channel instead of opening a second one.

The LSPS2 package (`packages.ldk-server`) is the fork's tag `tender-lsp-5`
(7da514d, branch `wallet-0.3`, LDK 0.3), built with
`experimental-lsps2-support`. The flake packages only tagged revisions of
the fork.

`packages.ldk-server-upstream` is upstream LDK Server built without
`experimental-lsps2-support`. It is for a node that serves no LSPS2, such
as a private or routing node. Upstream has no tags, so the package is
pinned at a commit on upstream's main branch, fa329db (2026-12-09). The
`ldk-server` and `ldk-server-cli` crates and `Cargo.lock` at that commit
are the same as those at the fork's base, d7e7a2e. Both builds come from
one recipe. Each declares in `passthru.lsp` whether it serves LSPS2
(`lsps2Service`) and whether it takes the fork's splice keys
(`lsps2Splice`).

The module runs either build. The LSPS2 rules below apply while
`lsps2.enable` is on. The other rules apply to both builds.

We rejected these alternatives:
- An option in which the deployment names the flavour of its build, fork or
  upstream. The claim would be separate from the build, and nothing would
  check that the two agree. `passthru.lsp` travels with the derivation
  through `override` and `overrideAttrs`.
- Upstream LDK Server for the LSP. Its ldk-node opens a channel for each
  JIT buy and has no LSPS2 splice-in (Evidence).
- PostgreSQL storage. ldk-node's PostgreSQL store holds an exclusive lease
  and panics when it fails to renew the lease, so every PostgreSQL restart
  would abort the node. Also, a restored backup that is older than the last
  channel update creates spec 01's hazard for the LSP's own channels.
- The bitcoind cookie. It is shared through a Unix group on one machine,
  and bitcoind rotates it at each start. An `rpc.users` entry with a
  password works unchanged across a container or VM boundary, and it limits
  the node to its own calls.
- Esplora as the chain source. It puts another server between the node and
  the bitcoind beside it, and that server must itself submit packages for
  zero-fee commitments (Evidence). The build's LDK Node has no Electrum
  source (LN a030ec3, "Drop support for Electrum chain syncing").

## Behaviour

- `services.lsp.ldk-server.<network>.enable` runs
  `ldk-server-<network>.service` as user `ldk-server-<network>`. By default
  (`bitcoind.remote = null`), it enables
  `services.lsp.bitcoind.<network>`. In that case evaluation fails if
  `services.lsp.bitcoind.<network>.prune` is set while `rgsServerUrl` is
  unset.
- With `bitcoind.remote` set (`address`, `port`, `user`), the module:
  - does not enable the local `services.lsp.bitcoind.<network>`,
  - omits the local auto-password generator unit and the ordering after the
    `bitcoind-<network>` unit,
  - skips the local `prune` assertion,
  - sets `[bitcoind].rpc_user = user`, and
  - sets `[bitcoind].rpc_address = "<addr>:<port>"`.
- With `bitcoind.remote` set, evaluation fails if `address` is IPv6
  (vendored `bitreq 0.3.7` breaks on IPv6 literals) or a wildcard
  (`0.0.0.0`, `::`). It also fails if `rpc.passwordFile` is unset, because
  an auto-generated password cannot reach a remote bitcoind. The password
  arrives through `LoadCredential=`, as in local mode. The remote bitcoind
  must whitelist the calls listed below. It must be unpruned when
  `rgsServerUrl` is unset. HTTP Basic Auth is cleartext, so use a remote
  bitcoind only over a trusted private link.
- `package` defaults to `packages.ldk-server` when `lsps2.enable` is on and
  to `packages.ldk-server-upstream` when it is off. When
  `services.lsp.useVersionLockedPkgs` is `false`, the default is built from
  the host's `pkgs`. The unit runs the package's `bin/ldk-server`, and the
  CLI wrapper runs its `bin/ldk-server-cli`. The CLI wrapper's `util-linux`
  (`runuser`) always follows the host's `pkgs`. A package without
  `passthru.lsp` counts as upstream's, with neither the LSPS2 service nor
  the fork's splice keys.
- `lsps2.enable` defaults to `false`. Evaluation fails if it disagrees with
  the `lsps2Service` of `package`, because a build with the LSPS2 service
  refuses a config without `[liquidity.lsps2_service]`, and a build without
  it parses the section and ignores it.
- When `lsps2.enable` is off:
  - The file has no `[liquidity]` table.
  - A package that declares `lsps2Service` fails evaluation. The message
    says to set `lsps2.enable = true` for an existing LSPS2 node. It warns
    that switching an existing fork state directory to
    `packages.ldk-server-upstream` is untested and unsafe.
  - Setting any other `lsps2.*` option fails evaluation, even if the value
    is explicitly the default (detected through
    `highestPrio < mkOptionDefault.priority`). The message says to set
    `lsps2.enable = true` for an existing LSPS2 node, or to remove the
    option if the node has never run the fork. It gives the same warning
    about the state directory.
- `lsps2.inboundSpliceMinDepth` and `existingClientBuys` are the fork's
  keys. With a package that declares `lsps2Service` and `lsps2Splice`, they
  default to the values below. With any other package they default to null.
  Null leaves the key out of the file. While `lsps2.enable` is on,
  evaluation fails, and the message names the option, in these cases:
  - Either key is set with a package that does not declare both.
  - `existingClientBuys` is null with a package that declares both, because
    that build requires the key.
  - `existingClientBuys` is `"splice_or_fail"` with `clientTrustsLsp` on.
    The build refuses that pair, because no buy could be spliced, so every
    buy from a client with a channel would fail.
- When `bitcoind.remote` is unset (the default), the node reads the chain
  over bitcoind's RPC on loopback as RPC user `ldk-server-<network>`. With
  `bitcoind.remote` set, it connects to that IPv4 endpoint as
  `bitcoind.remote.user`. The user may call `estimatesmartfee`, `getblock`,
  `getblockchaininfo`, `getblockheader`, `getmempoolentry`,
  `getmempoolinfo`, `getnetworkinfo`, `getrawmempool`, `getrawtransaction`,
  `sendrawtransaction` and `submitpackage`. Without `rgsServerUrl`, the
  user may also call `getblockhash` and `gettxout`, which verify gossip
  taken from peers.
- The password is `rpc.passwordFile` (default `null`), a path outside the
  Nix store. When `bitcoind.remote` is `null` and `rpc.passwordFile` is
  `null`, the module creates `ldk-server-<network>-rpc-password.service`.
  It is a `DynamicUser` oneshot with `RemainAfterExit=true`,
  `restartIfChanged=false`, `PrivateUsers`, `PrivateNetwork`,
  `IPAddressDeny=any`, `RestrictAddressFamilies=none` and `~@resources`.
  - If `/var/lib/ldk-server-<network>-rpc-password/password` is missing or
    empty, it generates a 32-byte random hex password there (64 chars,
    stored 0600 in a 0700 `StateDirectory`, as `keys_mnemonic` is).
  - It leaves an existing non-empty regular file untouched.
  - It fails on a non-regular file or an unexpected length.
  - The RPC password is a same-host, call-whitelisted, regenerable
    credential that never leaves the machine.
  - The generator is ordered `Before=` both `bitcoind-<network>` and
    `ldk-server-<network>`.
  - It has `WantedBy=` `bitcoind-<network>`. That is a soft dependency, so
    a generator failure leaves cookie clients running.
  - It has `RequiredBy=` `ldk-server-<network>`. That is a hard dependency,
    so stopping or restarting the generator also stops or restarts a
    running `ldk-server-<network>`, but not `bitcoind-<network>` (inferred
    from `systemd.unit(5)`).
- The module creates no generator unit when `rpc.passwordFile` is set
  explicitly (for example, to a sops file), or when `bitcoind.remote` is
  set, which requires a non-null `rpc.passwordFile`. In both local and
  remote modes, `ldk-server` loads the file as a systemd credential. It
  refuses to start if the credential is empty. It passes the password in
  its environment, never in the configuration file or the journal. When
  `bitcoind.remote` is `null`, the local `bitcoind` derives the user's HMAC
  from the same file at each of its starts (spec 02).
- The unit is `Type=notify`. It is active once the node has started and
  bound its admin API. It restarts 30 s after any exit. It does not restart
  with bitcoind, because the node survives a bitcoind restart and follows
  the chain again.
- The configuration file is generated from the options:
  - `[liquidity.lsps2_service]` comes from `lsps2.*`, while `lsps2.enable`
    is on. The fee and size terms have no default, because a schedule is the
    host's decision. The other keys have these defaults:
    - `min_channel_lifetime = 4320`
    - `max_client_to_self_delay = 1440`
    - `client_trusts_lsp = false`
    - `disable_client_reserve = true`
    - with the fork's keys, `inbound_splice_min_depth = 1`, which applies
      to splices the client adds inputs or outputs to
    - with the fork's keys, `existing_client_buys = "splice_or_fail"`. A
      buy from a client with a channel that is not shutting down is spliced
      into that channel or failed back. The LSP never opens a channel beside
      it.
  - `contribute_only_to_own_splices` is left out, so the build's default of
    true applies. A buy then waits for the client's own pending splice to
    lock.
  - The build locks the LSP's own splices on its client channels at 0
    confirmations, and no key sets that depth. So the LSP sends
    `splice_locked` at once after a splice that only it adds to (Evidence).
    It sends it after one confirmation for any splice the client adds inputs
    or outputs to (inferred from the code in Evidence). The depth of 1 keeps
    the LSP from locking a splice on the client's unconfirmed inputs. If the
    client also locks at once, a double-spend of those inputs would void the
    splice that the channel then runs on (inferred, untested; Evidence).
  - `lsps2.advertiseService` (default `false`) writes `advertise_service`,
    and no token is required.
  - Evaluation fails if `minPaymentSizeMsat` is above `maxPaymentSizeMsat`.
  - `enable_zero_fee_commitments` comes from `zeroFeeCommitments` (default
    `true`). A channel with a peer that supports zero-fee commitments uses
    them. Other channels fall back to anchors.
  - `alias` (default unset) names the node in gossip.
    `announcement_addresses` comes from `announcementAddresses` (default
    `[]`, so the announcement carries no address and the listening address
    never reaches gossip). The option type is stricter than
    `SocketAddress::from_str`: it rejects `_`, port 0, and numeric-TLD
    hostnames such as `999.0.0.1:9735`, across `ipv4:port`, `[ipv6]:port`,
    56-char base32 v3 `.onion:port` and `hostname:port`.
  - Evaluation fails if `announcementAddresses` is non-empty without
    `alias`, or if it names more than one DNS hostname. BOLT #7 forbids
    announcing more than one `type 5` DNS hostname. IPv4, IPv6, and `.onion`
    v3 entries do not count toward this cap. Without an alias the node
    announces neither itself nor a channel.
  - `rgs_server_url` comes from `rgsServerUrl` (default unset).
  - Logs go to the journal, not to a file, at `logLevel` (`"Off"`,
    `"Error"`, `"Warn"`, `"Info"`, `"Debug"` or `"Trace"`, default
    `"Info"`).
  - `tls.hosts` comes from `grpc.tlsHosts` (default `[]`, omitted when
    empty). It accepts IPv4, non-link-local IPv6 (excluding
    `::ffff:0:0/96` and `fe80::/10`), or RFC 1123/3696 DNS hostnames, and
    rejects all-numeric final labels. When the list is non-empty and
    `/var/lib/ldk-server-<network>/tls.crt` already exists, an
    `ExecStartPre` guard (`ldk-server-<network>-tls-check`) runs before the
    start. It checks every configured host as a whole SAN token
    (case-insensitive DNS, uncompressed 8-group IPv6 matching OpenSSL).
- An LDK Node client that names the LSP finds LSPS2 over LSPS0 (bLIP-50
  `lsps0.list_protocols`, answered `[2]`). For a payment P within
  `minPaymentSizeMsat` and `maxPaymentSizeMsat`, the client gets a JIT
  invoice. The invoice's one route hint is the LSP, and the fee is
  max(`minOpeningFeeMsat`, ⌈P × `openingFeePpm` / 10⁶⌉) msat. For a payment
  outside that range, the client gets no invoice.
- Let A be P less the fee. When the payment arrives and the LSP has no
  channel to the client, the LSP opens one at 0 confirmations. Its size is
  ⌊A × (1 + `overProvisioningPpm` / 10⁶) / 1000⌋ sat, with zero-fee
  commitments if the client supports them. The LSP then forwards A.
- When the LSP has a channel to the client, and the client advertises a
  `max_htlc_value_in_flight_msat` with room for A beside the HTLCs already
  in flight to it, the LSP splices that much of its own coins into the
  channel. It sends `splice_locked` at once. It forwards A once the client
  has sent its own `splice_locked`, at the client's
  `inbound_splice_min_depth`.
- A splice grows the channel by more than the LSP's amount. The excess, on
  the LSP's side, is a few sat of its own coins (Evidence). It is more if
  the feerate rises or if the splice leaves no change (inferred).
- An LDK Node client built on the fork's rust-lightning (that of
  `tender-lsp-2` or later) advertises no limit beyond the channel's value,
  so each splice raises what its channel carries.
- Each LSPS2 buy emits an `Info` log line in two cases:
  - When its on-chain coins are committed (`served`). The line reports the
    needed sats and the remaining confirmed unlocked coins: total, count,
    and largest. The `open` path logs before the funding transaction's facts
    are recorded and the transaction is handed to LDK. The `splice` path
    logs at `funding_contributed`, before negotiation completes. Both points
    are inferred from source.
  - When it fails for lack of on-chain coins. The line adds unconfirmed
    internal change and the anchor reserve. The reserve is the current
    reserve plus the new channel's reserve on `open` pre-checks, and the
    current reserve on an `open` funding-generation failure and on `splice`.
    The `open` coin-shortage path is inferred from source and untested
    (Evidence).
- A force-close by the LSP broadcasts its zero-fee commitment (version 3,
  no fee, a 0-sat P2A output) through bitcoind's `submitpackage`, with a
  child that pays for both from the wallet's confirmed coins. Once the
  client's `to_self_delay` on the LSP's output has passed, the node sweeps
  that output to its wallet. The delay is 144 blocks from an LDK Node client
  by default, and at most `maxClientToSelfDelay`.
- The node keeps its state in `/var/lib/ldk-server-<network>`, mode 0700.
  The directory holds ldk-node's SQLite store, the admin API's TLS key and
  macaroons, and `keys_mnemonic`, the seed, written 0600 on first start. The
  seed's words are never logged. Its path is logged once.
- ldk-node's SQLite store (`<network>/ldk_node_data.sqlite`) runs in `WAL`
  mode with `synchronous=FULL`, which is durable across abrupt power-off
  (Evidence). It creates `-wal` and `-shm` sidecar files beside the store.
  On the first start against an existing `DELETE`-mode database, SQLite
  switches the database to `WAL` in place. The node refuses to start if
  SQLite reports a different effective `journal_mode` or `synchronous` level
  (inferred from source, untested; Evidence).
- Superseded channel-monitor updates are pruned lazily past 100 updates
  (Evidence). Pruning runs in one background SQLite transaction per batch,
  and removals queued during a batch go into the next batch (transaction
  batching and next-batch queueing inferred from source, untested;
  Evidence).
- Neither `/run` nor `/dev` (including `/dev/shm`, `/dev/mqueue` and
  `/dev/hugepages`) is writable inside the unit. Core dumps are off
  (`LimitCORE=0`, inherited from `nix/hardening.nix`), because a core dump
  would hold the seed. Local resolver socket directories are not masked,
  because the node resolves peer addresses.
- P2P listens on `bindAddress` and `port`. `bindAddress` defaults to
  127.0.0.1. It accepts IPv4 or non-link-local IPv6, excluding IPv4-mapped
  IPv6 `::ffff:0:0/96` and unscoped link-local `fe80::/10` (spec 02
  Evidence). `port` defaults to 39735 on mutinynet, 49735 on testnet4,
  59735 on signet and 19735 on regtest.
- The module opens `port` only on `firewall.interfaces` (default none).
  Evaluation fails in these cases:
  - Interfaces are named while `bindAddress` is on loopback.
  - `bindAddress` is beyond loopback with `firewall.managed` on (default
    `true`) and `networking.firewall.enable` off.
  - `firewall.interfaces` is set with `firewall.managed = false`.
- The admin API (gRPC, TLS, macaroons) listens only on 127.0.0.1 at
  `grpc.port` (defaults: mutinynet 33536, testnet4 43536, signet 53536,
  regtest 13536).
- `ldk-server-cli-<network>` runs the CLI with the node's configuration, so
  it finds the certificate and the admin macaroon. Run as root, it clears
  the environment except `HOME=/var/empty` and runs as
  `ldk-server-<network>`. Run as that user, it runs directly. Any other user
  gets exit `1` and a message that names both.
- `ldk-server-export-seed-<network>`:
  - takes no arguments (exit `2` otherwise),
  - requires root (exit `1`),
  - refuses a terminal stdout (exit `1`),
  - scrubs the environment with `env -i HOME=/var/empty`, and
  - drops privileges with `runuser -u ldk-server-<network>` to stream
    `/var/lib/ldk-server-<network>/keys_mnemonic`.
- Pipe the export to `age`/`gpg` with `set -o pipefail` (or redirect it
  under `umask 077`), and verify that the backup decrypts to 24 words. No
  helper to copy channel state is shipped.

## Boundaries

The module owns the node, its configuration and its state directory. It does
not own:
- bitcoind, beyond enabling it and declaring the node's RPC user.
- The RPC password when `rpc.passwordFile` is set explicitly. The
  deployment supplies the file from its secrets or another tool. In both
  explicit and auto-generated modes, `bitcoind` and the node each read the
  file only at their own start, and the module restarts neither when its
  contents change. So after you rotate or regenerate the password, restart
  both `bitcoind-<network>` and `ldk-server-<network>`, so that neither
  keeps a stale password or HMAC.
- The seed's backup. The host copies `keys_mnemonic` once, off the machine,
  with `ldk-server-export-seed-<network>` piped to encryption with
  `set -o pipefail` (or redirected under `umask 077`), and verifies that the
  backup decrypts to 24 words. Nothing else in the state directory is backed
  up. To copy `ldk_node_data.sqlite` (for example, before an upgrade), first
  stop `ldk-server` cleanly, so that SQLite checkpoints and unlinks `-wal`
  once the last store reference drops (Evidence). Then verify that
  `ldk_node_data.sqlite-wal` is absent. If `-wal` remains, or while the node
  is running, copy `ldk_node_data.sqlite` and `ldk_node_data.sqlite-wal`
  together as a consistent snapshot, or use SQLite's online backup API.
- The RGS server, if one is named.
- The on-chain funds. The node opens and splices only with what its wallet
  holds, and it keeps a per-channel reserve for fee bumping.
- The LSPS2 schedule, which the host sets.

## Failure modes

- bitcoind stops or restarts. The node's chain calls fail and the node keeps
  running. It follows the chain again once bitcoind answers.
- An explicit password file is missing at start. systemd fails the start
  before the node runs (status 243, `CREDENTIALS`), and retries every 30 s.
  A bitcoind start while the file is missing skips the node's RPC user and
  serves its other clients (spec 02). bitcoind then refuses the node until
  bitcoind itself starts again after the file appears. Restarting only the
  node does not help.
- In auto-generated mode, the generator fails (for example, the password
  path is a directory or other non-regular file). `bitcoind-<network>` still
  starts and serves cookie clients, because its dependency is `WantedBy=`.
  The start job of `ldk-server-<network>` fails as a `Requires=` dependency
  failure. `Restart=always` does not retry a dependency failure (inferred
  from `systemd.service(5)` and `systemd.unit(5)`). To recover, the operator
  does these steps:
  1. Fix the path.
  2. Run `systemctl reset-failed ldk-server-<network>-rpc-password` if
     needed.
  3. Start the generator.
  4. Restart `bitcoind-<network>`.
  5. Start `ldk-server-<network>`.
- The password file is deleted while the generator is already active.
  Because the generator sets `RemainAfterExit=true`, it does not run again.
  `ldk-server-<network>` then fails with status 243 (`CREDENTIALS`) on
  restart until the generator and `bitcoind-<network>` are restarted
  (inferred from `systemd.service(5)`).
- The password changes or is regenerated, and only one of
  `bitcoind-<network>` and `ldk-server-<network>` restarts. The other
  service keeps the old password or HMAC, so every chain call fails until it
  restarts too. While only `bitcoind` has restarted, the running node stays
  up but cannot see the chain (inferred from the first failure mode: a
  failed call does not stop it).
- `package` moves between builds on an existing state directory. The LDK
  Node of the fork and that of upstream (179b4b26) are different revisions,
  and whether each reads the other's store is unknown (untested). These
  moves keep both channels, the balances, and forwarding on a node with a
  spliced JIT channel and an ordinary one and nothing pending (Evidence):
  `tender-lsp-2` to `tender-lsp-3`, `tender-lsp-3` to `tender-lsp-4`, and
  `tender-lsp-3` to `tender-lsp-5`. Moving directly from `tender-lsp-4` to
  `tender-lsp-5`, and the move back, are untested.
- A copy of the state directory, taken with the unit stopped before the new
  build starts, is a way back only while no channel has updated since. After
  that it is the stale restore below. Restoring `ldk_node_data.sqlite`
  without its `-wal` drops uncheckpointed commits and is the same stale
  restore.
- The state directory is lost. The node recovers the same identity and
  on-chain funds only from `keys_mnemonic`. Channel state is gone, so only
  the peers can close the node's channels (inferred).
- A restore of the state directory that is older than the last channel
  update broadcasts revoked state on a force-close, and the peer takes the
  channel's funds (spec 01's finding for VSS applies here).
- Another process holds `ldk_node_data.sqlite` locked at start, including on
  the first-start switch from `DELETE` to `WAL`. SQLite waits for the 5 s
  busy timeout of `sqlite-thin` (inferred to cover the `journal_mode=wal`
  switch) and fails with `database is locked`. The node exits 255, and
  systemd retries every 30 s (inferred, untested; Evidence).
- The state directory is on a filesystem without shared-memory `mmap`
  support for `-shm`. SQLite cannot run `WAL`, and the node fails to build,
  with `BuildError::KVStoreSetupFailed` on a unix-VFS `xShmMap` I/O error,
  or `BuildError::KVStoreDurabilityModeUnsupported` if a VFS falls back to
  another `journal_mode`. It exits 255 instead of running below `WAL` with
  `synchronous=FULL` (inferred, untested; Evidence).
- A zero-fee commitment confirms only with a fee-paying child. With no
  confirmed wallet coins, the node broadcasts nothing for it.
- A splice that only the LSP adds inputs or outputs to, on an LSPS2 client
  channel, cannot be fee-bumped by RBF (inferred from the code in Evidence,
  untested). The build locks those splices at 0 confirmations, and
  rust-lightning refuses RBF of a pending splice that locks at 0, both to
  start one and when the peer asks.
- A splice the client adds to, alone or with the LSP, locks on the LSP's
  side at `inbound_splice_min_depth` (inferred from the code in Evidence,
  untested). Above 0, the LSP accepts the client's RBF of it. The client may
  start one if its own depth for the splice is also above 0, until either
  side sends `splice_locked` or a candidate confirms.
- A JIT splice-in arrives while a splice that only one side adds to is
  pending (inferred from the code in Evidence, untested). The splice-in
  waits for that splice to lock, so a client's splice that pays too little a
  fee holds the buy back until it locks. Behind a splice that both sides add
  to, the splice-in may become an RBF of it instead (untraced).
- The LSP opens and splices only with confirmed coins. A buy that arrives
  before the LSP's last open or splice confirms fails back, unless the
  wallet holds another confirmed coin. If the LSP's coins are in several
  outputs, it can carry several buys per block.
- A client whose advertised `max_htlc_value_in_flight_msat` does not follow
  splices caps its channel at that value. Two clients do this: an LDK client
  set below 100% of an unannounced channel, which advertises a share of the
  opening value, and a client on an LDK without the fork's change (RL
  d94367cb), which advertises the opening value at 100%. Every channel the
  LSP opened on `tender-lsp-1` is also capped, because it keeps the limit it
  stored then. A buy whose A exceeds the limit fails back
  (`existing_client_buys = "splice_or_fail"`) before anything is spliced.
- A client waits more blocks before `splice_locked` than its JIT invoice's
  CLTV leaves room for. The buy then fails after the LSP has spliced its
  coins in. The LSP forwards the HTLC only once the client has locked, and
  the client then refuses it (`IncorrectPaymentDetails`, inferred to be its
  CLTV check). An LDK Node client checks the HTLC against its invoice's own
  `min_final_cltv_expiry_delta`, with bLIP-52's +2 included, and adds nothing
  for its splice depth. So only the payer's padding absorbs the blocks mined
  while the HTLC is held (inferred from the code in Evidence). The spliced
  coins stay in the client's channel, on the LSP's side. Observed cases:
  - An LDK Server client on `tender-lsp-2` waited for LDK's default
    `inbound_splice_min_depth` of 6, which it could not change. Paid by an
    LND node on mutinynet, it refused the HTLC. Paid by an LDK node, on
    mutinynet and in the VM test, it took the HTLC after the same six
    blocks.
  - From the LDK Node of `tender-lsp-3` on, a client that trusts the LSP for
    zero-conf channels and sets no depth of its own locks the LSP's splices
    on a zero-conf channel at once (Evidence).
  - An LDK Node client with `inbound_splice_min_depth = 0`, paid by the same
    LND node on mutinynet, locked as the splice was signed, before it
    confirmed, and took the HTLC. No block reached the LSP's bitcoind while
    the HTLC was held (Evidence).
- bitcoind is down when the node starts. This includes a remote bitcoind
  that is unreachable at boot, because remote units drop the local
  `bitcoind-<network>` ordering without adding `network-online.target`. It
  also includes a remote bitcoind that returns HTTP 401/403 on wrong
  credentials or missing RPC whitelist entries. The node fails to build and
  systemd retries every 30 s (inferred).
- `rgsServerUrl` is set and `services.lsp.bitcoind.<network>.prune` is
  enabled. A node that is offline longer than the prune window of `bitcoind`
  cannot catch up from pruned blocks (inferred).
- A host is added to `grpc.tlsHosts` while
  `/var/lib/ldk-server-<network>/tls.crt` already exists. `ldk-server` does
  not regenerate an existing certificate while both `tls.crt` and `tls.key`
  exist (`ldk-server/src/util/tls.rs:59-61`), so
  `ldk-server-<network>-tls-check` fails the start and names the missing
  SANs. Removing a host passes and leaves the old SAN in the certificate. To
  regenerate, stop `ldk-server-<network>.service`, remove `tls.crt` and
  `tls.key`, and start the unit.

## Constraints

- Mutinynet, signet, testnet4 and regtest only. Mainnet needs its own
  milestone, which covers ports, the schedule's capital, the seed's custody
  and announced reachability.
- The default P2P ports 39735 (mutinynet), 49735 (testnet4) and 59735
  (signet), and the gRPC ports 33536 (mutinynet), 43536 (testnet4) and 53536
  (signet), fall inside Linux's default ephemeral port range (32768-60999,
  `net.ipv4.ip_local_port_range`). You can reserve both the P2P (`port`) and
  gRPC (`grpc.port`) ports in `net.ipv4.ip_local_reserved_ports`, or
  override them.
- LSPS2 support is an experimental upstream feature, and the splice keys are
  the fork's. The fork's maintainer cuts the tags that `packages.ldk-server`
  packages.
- The P2P port is plain Noise over TCP and authenticates peers by key.
  `firewall.interfaces` names the links that clients come from.
- The admin macaroon grants everything. Root on the host can read it.
- The host's schedule keeps the opening fee, including any minimum, under 2%
  of the payment at every size it quotes. A client that limits the fee to 2%
  of the payment refuses a quote above the limit, and its receive fails. A
  schedule meets this constraint with `openingFeePpm` below 20,000,
  `minOpeningFeeMsat` below 2% of `minPaymentSizeMsat`, and
  `minPaymentSizeMsat` at least 1,000,000. From that size up, rounding the
  fee up to a msat cannot raise it to 2%. The module does not check this
  constraint.
- `lsps2.inboundSpliceMinDepth` stays at 1 or more. At 0, a splice that only
  the client adds inputs or outputs to locks at once on the LSP's side, and
  rust-lightning then refuses its RBF, so the client could not fee-bump its
  own deposits and sends (Evidence). The module does not check this
  constraint.
- `/var/lib/ldk-server-<network>` must be on a local filesystem that
  supports shared-memory `mmap` for SQLite's `-shm` sidecar beside
  `ldk_node_data.sqlite`.

## Evidence

Read 2026-12-05 unless stated, at LDK Server fork 86a22ab
(`tender-lsp-1`), its ldk-node fork ed9f725a and rust-lightning fork
1040fee8; re-checked 2026-12-07 at `tender-lsp-2`: LDK Server fork
ba5c446 (LS), its ldk-node fork 681da29 (LN), rust-lightning fork
d94367cb (RL), pinned in LS Cargo.lock:1412-1414, 1585-1587. Among the
files cited, LS changes between the two tags only a comment in
contrib/ldk-server-config.toml, at the same lines. LN changes only
src/liquidity/service/lsps2.rs, whose citations below were re-read at
681da29. RL changes lightning/src/ln/channel.rs and
lightning/src/util/config.rs, which are cited below at their new lines.
- The LSPS2 splice-in comes from the fork: LN 4fb8fc4 ("lsps2: Splice
  JIT buys into existing client channels", 2026-12-02), not in upstream
  ldk-node's main at 6a47fb1 (2026-11-23), whose log has no LSPS2 splice
  commit. Read 2026-12-06.
- `experimental-lsps2-support` gates the service. With it, a config
  without `[liquidity.lsps2_service]` fails "`liquidity.lsps2_service`
  must be defined in config if enabling `experimental-lsps2-support`
  feature." (ldk-server/src/util/config.rs:661-671) and exits 255
  (main.rs:89, `exit(-1)`). The package's check pins both.
- Upstream at fa329db, read 2026-12-13: `experimental-lsps2-support` is
  upstream's feature, off by default (ldk-server/Cargo.toml:36-40).
  Without it the service config is `None` (ldk-server/src/util/
  config.rs:670-671), but the section is still parsed, under
  `deny_unknown_fields` (:773-787, :1080-1110). Between the fork's base
  d7e7a2e (`git merge-base` with ba5c446) and fa329db, `git diff --stat`
  touches only `e2e-tests/` and `ldk-server-mcp/`, neither of which the
  package builds. Upstream has no tags (`git ls-remote --tags`). The
  `ldk-server-upstream` check, 2026-12-13, with bitcoind unreachable:
  given only `[node]` and `[bitcoind]`, and again with an upstream
  `[liquidity.lsps2_service]`, the build gets past the config and exits
  255 with "Failed to build LDK Node: Failed to determine the current
  chain tip on first startup"; with the fork's `existing_client_buys`
  added it exits 255 on "unknown field `existing_client_buys`" (re-run
  2026-12-20).
- build.rs takes the commit from git, else `GIT_HASH`, else "unknown"
  (ldk-server/build.rs:35-38); `--version` prints it.
- Every key the module writes, read 2026-12-13 in ldk-server/src/util/
  config.rs at LS ba5c446 and upstream fa329db, every struct
  `deny_unknown_fields` (upstream :773-900, :1080-1110). In both:
  `[node]` `network` (LS :798, upstream :793), `listening_addresses`
  (:799, :794), `announcement_addresses` (:800, :795),
  `grpc_service_address` (:801, :796), `alias` (:802, :797),
  `enable_zero_fee_commitments` (:805, :800), `rgs_server_url` (:808,
  :803); `[storage.disk]` `dir_path` (:821, :816); `[bitcoind]`
  `rpc_address` (:836, :831), `rpc_user` (:837, :832); `[log]` `level`
  (:860, :855), `log_to_file` (:865, :860); `[liquidity.lsps2_service]`
  `advertise_service`, `channel_opening_fee_ppm`,
  `channel_over_provisioning_ppm`, `min_channel_opening_fee_msat`,
  `min_channel_lifetime`, `max_client_to_self_delay`,
  `min_payment_size_msat`, `max_payment_size_msat`, `client_trusts_lsp`,
  `disable_client_reserve` (LS :1105-1114, upstream :1099-1108). The
  fork's keys at `tender-lsp-3` are in the next entry. With LSPS2 built
  in, the section is required (LS :661-671, upstream :657-667); without
  it, its config is `None` (LS :674-675, upstream :670-671), and
  upstream's test
  `test_config_allows_unused_lsps2_service_config_without_feature`
  (:2680-2716) parses one. `tests/ldk-server-assertions.nix` pins the
  `lsps2.enable` and splice assertions with stand-in packages.
- At `tender-lsp-3`, read 2026-12-20: LS 3c4a656 pins LN 8902f239 and
  RL 8653ce2e1, 0.3.0-rc5 (LS Cargo.lock:1352-1354, 1521-1523,
  1586-1588). In ldk-server/src/util/config.rs, every struct
  `deny_unknown_fields`: `[node]` `network`, `listening_addresses`,
  `announcement_addresses`, `grpc_service_address`, `alias` (:780-784),
  `enable_zero_fee_commitments` (:787), `rgs_server_url` (:790);
  `[storage.disk]` `dir_path` (:803); `[bitcoind]` `rpc_address`,
  `rpc_user` (:818-819); `[log]` `level` (:836), `log_to_file` (:841);
  `[liquidity.lsps2_service]` (:1078-1101) the ten keys above
  (:1081-1090) and the fork's `inbound_splice_min_depth` (:1091, LDK's
  default when unset, :1223-1224), `contribute_only_to_own_splices`
  (:1092, true when unset, :1227) and `existing_client_buys` (:1094),
  one of `open`, `splice_or_fail`, `splice_or_open` (:1104-1109) and
  required: "`liquidity.lsps2_service` must set
  `existing_client_buys`" (:1186-1198). `outbound_splice_min_depth`
  fails the load, "LSPS2 client channels now lock the service's splices
  at 0 confirmations" (:1138-1143); `splice_fallback` fails it, naming
  "fail_payment" as "splice_or_fail" (:1155-1160); so does `[electrum]`
  (:766, 1146-1152). `client_trusts_lsp` with `"splice_or_fail"` fails
  it too (:1200-1207). With LSPS2 built in the section is still required
  (:641-652). The ldk-node dependency takes `storage-sqlite-bundled` and
  `aws-lc-rs` (ldk-server/Cargo.toml:16).
- LN at 8902f239 gives each LSPS2 client channel the service's
  `inbound_splice_min_depth` and `contribute_only_to_own_splices` and an
  outbound depth of 0, a constant, at open and at start for channels
  already open (LN src/liquidity/service/lsps2.rs:197, 227-235,
  1353-1356). `existing_client_buys` decides a buy from a client with a
  channel: `open` never splices; with the others, a buy that cannot be
  spliced fails back at `splice_or_fail` and opens a channel beside at
  `splice_or_open` (:1851-1859).
- `tests/ldk-server-upgrade.nix`, 2026-12-20: on regtest the module runs
  `tender-lsp-2`, built by nix/ldk-server/package.nix and declaring no
  splice keys, which it would refuse in `tender-lsp-3`'s form, with the
  schedule of `tests/ldk-server-lsps2.nix`. Two LDK Server nodes of that
  build take part: a client trusting it for zero-conf channels and a
  payer with a 1,000,000 sat channel to it. A JIT receive of 20,000,000
  msat opens a 39,600 sat channel, and the LSP's `splice-in` of 59,400
  sat grows it to 99,002 sat. The system then switches to a
  specialisation whose only option change is `package =
  packages.ldk-server`, which also brings the splice keys into the
  generated file. The unit restarts: a new main PID runs
  `tender-lsp-3`'s binary and logs its version, on the same state
  directory and node id. Once its wallet has synced, the LSP lists the
  same two channels, with the same ids, values, outbound and inbound
  capacity and usability, and the same on-chain (4,999,900,591 sat) and
  Lightning (99,202 sat) balances. A 1,000,000 msat invoice of the
  client's, paid by the payer, then routes through the LSP, and the
  client's outbound capacity reaches 20,800,000 msat.
- `tests/ldk-server-upstream.nix`, 2026-12-13: with
  `packages.ldk-server-upstream` on regtest, the unit runs its
  `bin/ldk-server` and becomes active, the generated file has no
  `liquidity` table, and the node follows 101 mined blocks as RPC user
  `ldk-server-regtest`, bitcoind logging no refused password or call.
- The fork's example defaults, at `tender-lsp-3`:
  contrib/ldk-server-config.toml:112-175.
- `[bitcoind]` takes `rpc_address`, `rpc_user`, `rpc_password`
  (config.rs:835-843); `LDK_SERVER_BITCOIND_RPC_PASSWORD` overrides the
  file (config.rs:1311). LN does not read a cookie. It sends
  `user:password` as basic auth (LN src/chain/bitcoind.rs:1616-1617).
- LN's RPC calls: `getblockchaininfo`, `getblockheader`, `getblock` (RL
  lightning-block-sync/src/rpc.rs:162-179); `getnetworkinfo`,
  `sendrawtransaction`, `submitpackage`, `estimatesmartfee`,
  `getmempoolinfo`, `getrawtransaction`, `getrawmempool`,
  `getmempoolentry` (LN src/chain/bitcoind.rs:914,946,976,1016,1046,
  1086,1135,1177); `getblockhash` and `gettxout` for gossip verification
  (RL rpc.rs:189,201), built only without an RGS source (LN
  src/builder.rs:2391-2403). LN refuses bitcoind below v29
  (bitcoind.rs:250-254).
- Without `announcement_addresses` LN announces its listening addresses
  (LN src/lib.rs:745-751); LS passes the list through (main.rs:158) and
  LN accepts an empty one (src/builder.rs:647-656). Announcing a channel
  needs an alias and a listening address (LN src/config.rs:599-609);
  announcement addresses without an alias fail the build, "Announcement
  addresses were set but some required configuration options for node
  announcement are missing: Node alias is not configured" (LN
  src/builder.rs:1573-1581), and LS exits 255 on a failed build
  (main.rs:321-322). Seen in `tests/ldk-server.nix`,
  2026-12-06, with the empty list and no alias: the unit exited 255 at
  each start.
- `keys_mnemonic`: 24 BIP39 words, written 0600 at the storage root on
  first start, its path logged (ldk-server/src/util/entropy.rs:20-44).
- READY=1 after the gRPC bind (main.rs:421-423); the admin API defaults
  to 127.0.0.1:3536 (config.rs:34).
- The CLI reads `node.grpc_service_address`, `node.network` and
  `storage.disk.dir_path` from `--config`, then the certificate at
  `<dir>/tls.crt` and the macaroon at
  `<dir>/<network>/macaroons/admin.macaroon`
  (ldk-server-client/src/config.rs:22-26,67-73,96-126).
- PostgreSQL: LN's store panics when its lease renewal fails (LN
  src/io/postgres_store/mod.rs:247-267); LS refuses to switch stores
  while the other's file exists (main.rs:807-836).
- Zero-fee commitments, BOLTs at 444805d1 (lightning/bolts#1228, merged
  2026-05-04): BOLT 9's feature table, "40/41 | `zero_fee_commitments` |
  Zero-fee commitment and HTLC transactions | IN | `option_channel_type`";
  BOLT 3 "Commitment Transaction": "version: 3 when using
  `zero_fee_commitments`, otherwise 2"; BOLT 3 "`shared_anchor` Output
  (zero_fee_commitments)": a P2A output, `OP_1 <0x4e73>`, "spent by
  anyone to provide incentive to mine the transaction, using
  child-pays-for-parent", worth `240 sat` or less, in which case "the
  commitment transaction doesn't pay any on-chain fees". The child
  that pays for a commitment is built from confirmed wallet coins (RL
  lightning/src/events/bump_transaction/mod.rs:323-547); with none,
  nothing is broadcast (:401-417). `anchor_per_channel_reserve_sats`
  defaults to 25,000 (contrib/ldk-server-config.toml:12). RL proposes
  zero-fee commitments only to a peer that supports them, else anchors
  (RL lightning/src/ln/channel.rs:16917-16922).
- The opening fee: bLIP-52 "Computing The `opening_fee`" (bLIPs
  ca04f374) gives `opening_fee = ((payment_size_msat * proportional) +
  999999) / 10000000`, then at least `min_fee_msat`; its note says "the
  `+ 9999999` causes this to round up", its reference code divides by
  `1000000`, and `proportional` "is a parts-per-million number" (same
  document, "1. API Information"). RL computes `div_ceil(1_000_000)`,
  then the max (lightning-liquidity/src/lsps2/utils.rs:58-65).
- An LDK Node client fails a receive of a set amount with
  `LiquidityFeeTooHigh` when the cheapest quote's fee is above its limit
  (LN src/liquidity/client/lsps2/mod.rs:551-558). LN's own limit is an
  amount, `lsps2_max_total_lsp_fee_limit_msat`, unset by default (src/
  config.rs:338, 408), or the payment if that is less (mod.rs:1028-1030).
  Read 2026-12-11.
- The client logs LSPS0's answer, "Discovered protocols for LSP {}: {:?}"
  (LN src/lib.rs:3182), skips a quote whose range excludes the payment
  (src/liquidity/client/lsps2/mod.rs:532), logs the fee of the one it
  chooses (:569), and fails with "Failed to request inbound liquidity."
  (src/error.rs:190) when none fits.
- Splices, read 2026-12-07: LN plans one only into a channel whose
  client's `max_htlc_value_in_flight_msat`, as the client advertised it,
  carries A (LN src/liquidity/service/lsps2.rs:1697, 1781-1786,
  1839-1857); else `fail_payment` fails the buy back,
  `AboveMaxHtlcValueInFlight` (:1753-1758, 1865), logging "Failing LSPS2
  buy {} of {} back rather than opening a channel beside its channel:
  {:?}" (:1221-1223). RL reports the advertised value as
  `ChannelCounterparty::outbound_max_htlc_value_in_flight_msat`
  (lightning/src/ln/channel_state.rs:279-289) and enforces it capped at
  each funding's value (channel.rs:5498-5503). At 100% it advertises
  `u64::MAX` (channel.rs:7243-7247), where 1040fee8 advertised the
  opening value (its channel.rs:7225): "the limit follows the channel's
  value across splices. Below `100`, the limit is a share of the
  channel's value at open, which splices do not change"
  (util/config.rs:85-88). A channel opened before keeps the value it
  stored, capped at the opening value (channel_state.rs:284-285; RL
  commit b0f7f31e, "Channels opened before this change keep the clamped
  value they stored"). The client accepts LSPS2 channels at LDK's 100%
  unannounced in-flight default (LN src/event.rs:2268-2279). LDK
  Server sets the depths only for the LSP's own client channels
  (ldk-server/src/util/config.rs:1171-1174); at `tender-lsp-2` a client
  node built on it kept LDK's default of 6.
- `tests/ldk-server-lsps2.nix`, 2026-12-06, re-run 2026-12-07 at
  `tender-lsp-2` and 2026-12-12 with only the password file: an LDK Node
  client (a second LDK Server, same build) naming the LSP logs
  "Discovered protocols for LSP <id>: [2]"; at 1,010,101 msat, under a
  1,010,102 msat minimum, it logs the skip and the CLI fails with
  "Failed to request inbound liquidity."; at 1,010,102 msat it chooses
  the LSP's offer at 10,102 msat and returns an invoice for the client,
  of that amount, whose one hop hint is the LSP. A payer with a
  confirmed channel to the LSP pays it: the LSP opens a 2,000 sat
  channel, unconfirmed and usable, of channel type bit 40
  (`AnchorZeroFeeCommitments`) and feerate 0; the client holds 1,000,000
  msat, its payment of 1,000,000 msat records 10,102 msat skimmed, and
  the LSP's HTLC maximum to it is 1,000,000 msat. A second buy before a
  block fails back: "Failed to select confirmed UTXOs: Insufficient
  funds", because the LSP's only coin is the unconfirmed change of the
  open. After one block it splices 2,000 sat in; the LSP sends
  `splice_locked` on exchanging `tx_signatures`, the client "Waiting for
  enough confirmations to send splice_locked"; six blocks later the
  payment succeeds. Run 2026-12-07 at `tender-lsp-2`: the channel is
  then 4,002 sat, and the LSP's HTLC maximum to the client 3,648,000
  msat, the value less the 354 sat the client requires the LSP to keep.
  A receive of 3,030,304 msat (A = 3,000,000, above the first channel's
  value) splices 6,000 sat in; the client claims 3,000,000 msat, 30,304
  skimmed, and the channel reaches 10,004 sat with an HTLC maximum of
  9,650,000 msat. Re-run 2026-12-20 at `tender-lsp-3`: the client, whose
  node trusts the LSP for zero-conf channels, sends `splice_locked` on
  exchanging `tx_signatures` too, and the first splice's payment
  succeeds before any block is mined; every figure above holds.
- The extra 2 sat of each splice, from the same run. The test logs, per
  splice, the LSP's amount ("Splicing {}sats into channel") and the
  channel's growth: 2,000 and 2,002 sat, then 6,000 and 6,002. Each
  splice transaction pays 251 sat; the second takes the first's change
  and leaves 6,253 sat less of it, 6,000 + 253. The 2 sat belong to the
  LSP. The client holds 5,000,000 msat of the 10,004 sat channel, and
  the LSP's force-close output below is 5,004 sat.
- Where the 2 sat come from, read 2026-12-11 at the pins, with
  bdk_wallet 3.2.0 (BW, LS Cargo.lock:230-231). Found in the source. LDK
  adds to the channel its contribution's inputs less its outputs, change
  included, less its own fee estimate (RL
  lightning/src/ln/channel.rs:13792,
  lightning/src/ln/funding.rs:1391-1420, the estimate :2035-2042), while
  LN's coin selection sets that change from BDK's fee for the same
  transaction (LN src/wallet/mod.rs:2697-2790, the feerate :2743, the
  change :2783). The feerate is 253 sat/kWU, LDK's floor (RL
  lightning/src/chain/chaininterface.rs:373), to which LN raises its
  regtest fallback of 250 (LN src/chain/bitcoind.rs:645-655,
  src/fee_estimator.rs:82-86). For one wallet input and a change output:
  - LDK counts 992 WU and rounds up once, to 251 sat (RL funding.rs:
    482-530). It takes 1 WU off each input, the channel's included, for a
    low-R signature (:521-525, lightning/src/util/wallet_utils.rs:
    214-223).
  - BDK counts 994 WU, without that, and rounds up three parts: 214 WU
    of common fields and funding output (55 sat, BW src/wallet/
    mod.rs:1492), 656 of inputs (166, src/wallet/coin_selection.rs:348)
    and 124 of change (32, :303-304), 253 sat.

  Inferred from those formulas: with a change output, the excess is 1 WU
  per input at the feerate, plus under 3 sat of rounding. At 100 sat/vB
  that is 50 sat with one wallet input, 0.2% of the fee, and 25 more
  with each further one. When BDK makes no change output, because it
  would be dust (under 294 sat; BW coin_selection.rs:300-319), the
  leftover goes into the channel too: under 294 sat plus the fee of that
  output.
- Splice depths. `inbound_splice_min_depth` counts "splices this node
  does not contribute inputs or outputs to", `outbound_` those it does
  (LN src/config.rs:384-395). At 8653ce2e1, at zero "the splice can be
  considered locked in before its funding transaction confirms, so
  RBFing a splice whose resulting depth is zero will not be possible. An
  RBF of a splice locks after at least one confirmation, whatever this
  setting." (RL lightning/src/util/config.rs:656-673).
- What the depths do on a client channel, read 2026-12-14. Found:
  - RL takes a splice's depth before `splice_locked` as the larger of
    the settings for each side that contributes: outbound if this node
    adds inputs or outputs, inbound if the peer does, 0 if neither (RL
    lightning/src/ln/channel.rs:5188-5203).
  - LN writes the service's depths into each LSPS2 client channel's
    config, at open (LN src/liquidity/service/lsps2.rs:1327-1328) and
    at start for channels already open (:197-235, called at LN
    src/lib.rs:447), and splices a buy only into a client channel at
    outbound depth 0 (:1681-1682, 1839-1857), else falls back
    (`OutboundSpliceRequiresConfirmations`, :1764-1766, 1827-1832). It
    ranks a channel with a negotiated splice below one without, and
    still picks it (:1834-1835, 1859-1860). At 8902f239 the outbound
    depth it writes is always 0 (:197, 232, 1354), so every LSPS2 client
    channel qualifies, and the ranking is unchanged (:1873-1875).
  - At d94367cb (`tender-lsp-2`) RL refused RBF on a channel opened at
    0 confirmations, "has option_zeroconf, cannot RBF" (RL channel.rs:
    13602-13607), and on any channel whose inbound or outbound splice
    depth was 0 (:13608-13615). Upstream's checks: RL ed992d1e, on
    upstream's `0.3`, is a "Backport of 17f682e1" from rust-lightning's
    main, and says "Any zero-conf setting (the channel's own
    `minimum_depth` or either splice knob) still does" disable RBF.
  - At 8653ce2e1 (`tender-lsp-3`), read 2026-12-20, the fork decides RBF
    per splice (RL 24fb1e247, "Decide splice RBF eligibility per
    splice"). `is_rbf_compatible` refuses it on a channel of the
    `option_zeroconf` channel type, and on a pending splice any of whose
    candidates has a depth of 0 at this end, "has a pending splice that
    locks at zero confirmations, cannot RBF" (RL lightning/src/ln/
    channel.rs:13703-13725). Both starting one (`can_initiate_rbf`,
    :13767-13768) and the peer's `tx_init_rbf` (:14552-14553) check it,
    and both refuse once either side has sent `splice_locked` or a
    candidate has confirmed (:13793-13811, 14571-14587). A candidate's
    depth is that of the sides contributing (:5224-5239), and an RBF
    round's is at least 1 (:10121-10130). The channel's own
    `minimum_depth` no longer counts: a JIT channel the LSP opens at 0
    confirmations lacks `option_zeroconf`, which RL never proposes
    (:17029-17061); the JIT channels on mutinynet below were of bits
    40/46. So on an LSPS2 client channel, at the module's defaults, a
    splice only the LSP adds to locks at 0 and cannot be bumped, and one
    the client adds to locks at 1 on the LSP's side and can. With a
    client's own `contribute_only_to_own_splices` off, LDK's default
    (RL lightning/src/util/config.rs:737), a client's queued
    contribution joins the LSP's splice as acceptor (channel.rs:
    14392-14398, 14431); a JIT splice-in queued behind a splice both
    sides add to may then be made an RBF of it (:13739-13765), whether
    LN's feerate clears the RBF minimum untraced. BOLT 2 (master, read
    2026-12-14 in bkb),
    "The `tx_init_rbf` Message", Rationale: "Since splice transactions
    always spend the current channel funding output, the RBF attempts
    automatically double-spend each other. We thus disallow RBF when
    `option_zeroconf` has been negotiated, because that creates a risk
    of losing funds."
  - A contribution that arrives while a splice is pending, and cannot
    RBF it, is queued to wait for that splice to lock, or failed if it
    reuses an input or output committed to it (RL channel.rs:
    13826-13867, 3504-3510); RL reports the queued one as
    `WaitingOnLock` (:7722-7736).
  - RL asks no peer for confirmed inputs: it sends
    `require_confirmed_inputs: None` in `splice_init` (RL channel.rs:
    13936-13942) and `splice_ack` (:14384-14388). BOLT 2, "The
    `tx_add_input` Message", Requirements: "If the receiver set
    `require_confirmed_inputs` in `splice_init`, `splice_ack`,
    `tx_init_rbf` or `tx_ack_rbf`: MUST NOT send a `tx_add_input` that
    contains an unconfirmed input". Its "The `splice_locked` Message":
    "Once a node has sent and received `splice_locked`", a node stops
    signing for the splice's RBF attempts and ancestors.
  Inferred, untested, and untraced in code beyond these lines: a client
  may add unconfirmed inputs to a splice; at an inbound depth of 0 the
  LSP would lock it at once, and once a client that locks at once has
  locked too, a double-spend of one of those inputs would void the
  splice the channel now runs on. The 1 narrows that to a reorg of the
  confirming block.
- An Esplora source submits v3 packages too, and where zero-fee
  commitments are required LN probes the server for `submitpackage`
  support (LN src/chain/esplora.rs:98-121, 487-495,
  src/chain/mod.rs:606-623 at 8902f239, read 2026-12-23).
- `tests/ldk-server.nix`, 2026-12-06, re-run 2026-12-07 at
  `tender-lsp-2`, 2026-12-12 with bitcoind deriving the user's HMAC from
  the password file and 2026-12-20 at `tender-lsp-3`: on regtest the
  unit becomes active and the node follows 101 mined blocks, then one
  more after bitcoind restarts, with the same PID, as RPC user
  `ldk-server-regtest` with its 13 calls. The generated file holds the
  schedule, the defaults in Behaviour, `enable_zero_fee_commitments =
  true` and `announcement_addresses = []`, and no password.
  `keys_mnemonic` is 0600 in a 0700 directory, both the node user's;
  neither its first three words nor the password appear in the boot's
  journal. "Generated new BIP39 mnemonic" appears once. The node listens
  on only 127.0.0.1:19735 and 127.0.0.1:13536. `systemd-analyze
  security`: 1.1. With the password file gone, the start fails with
  status 243 and "Failed to set up credentials".
- `tests/ldk-server-lsps2.nix`, force-close, run 2026-12-07 at
  `tender-lsp-2`, re-run 2026-12-12 with only the password file and
  2026-12-20 at `tender-lsp-3`: the LSP's bitcoind peers only with a
  second Core v32.1 node, which mines every block from here on. With a
  confirmed coin in the LSP's wallet, its force-close of the 10,004 sat
  channel reaches that node by P2P: a version 3 commitment spending the
  funding output, with base fee 0 and outputs of 0 sat to `OP_1
  <0x4e73>`, 5,000 to the client and 5,004 to the LSP, and a child,
  spending the anchor, that pays the fee. One block mined there holds
  both. The wallet's anchor reserve falls from 50,000 sat (two channels)
  to 25,000. The LSP's 5,004 sat becomes claimable 143 blocks after the
  confirmation, when the node broadcasts a sweep of it. Once the sweep
  has six confirmations, the channel has left `lightning_balances` and
  the wallet holds the sweep's output;
  `pending_balances_from_channel_closures` still lists the sweep, which
  LDK prunes only 4,037 blocks after it confirms (`PRUNE_DELAY_BLOCKS`,
  RL lightning/src/util/sweep.rs:46-47,628-640).
- `tests/ldk-server-lan.nix`, 2026-12-06, re-run 2026-12-07 at
  `tender-lsp-2`, 2026-12-12 with only the password file and 2026-12-20
  at `tender-lsp-3`: with `bindAddress = "0.0.0.0"` and
  `firewall.interfaces = [ "eth1" ]`, the node listens on only
  0.0.0.0:19735 and 127.0.0.1:13536. A VM on eth1's network connects to
  the P2P port; a VM on eth2's network reaches the node by ping, and its
  connection to the P2P port is dropped until it times out.
- On mutinynet, 2026-12-13, at `tender-lsp-2`, an LSP node run by this
  module with the schedule of `lsps2` 10,000 ppm, minimum fee 0,
  payments 1,010,102 to 250,000,000 msat, 100% over-provisioning, its
  bitcoind on Core v32.1 with mutinynet's patch. Its own clients and
  payers were LDK Server nodes of the same build, run beside it on
  loopback, with bitcoind's cookie as their chain source; the outside
  peer and payer was mutinynet's faucet node, an LND; the public
  explorer is mutinynet.com's API.
  - Sync and LSPS0/LSPS2. The node's best block (height and hash)
    equalled bitcoind's, which equalled the explorer's tip. A client
    naming the LSP logged "Discovered protocols for LSP <id>: [2]"; it
    skipped the offer at 1,010,101 and at 250,000,001 msat ("doesn't
    meet LSP limits (min: 1010102msat, max: 250000000msat)") and chose
    it at 1,010,102 msat for 10,102 msat and at 250,000,000 msat for
    2,500,000 msat, each invoice's one hop hint the LSP.
  - The package path. A version 3 transaction paying no fee, with a
    0-sat P2A output, and a version 3 child paying 400 sat spending it,
    both built with no key (the parent spent a P2A output the node had
    paid 5,000 sat to, and kept 5,000 sat at P2A beside the anchor),
    went to the node's bitcoind through `submitpackage`: "success"; the
    explorer listed the parent unconfirmed 1 s later, and both were
    mined in one block 28 s after the submit. The bitcoind's
    transaction-relaying peers were eight Bitcoin Inquisition 29.1 nodes
    and one MutinyNet 29.2 node; no `addnode` beyond the module's seed.
  - Force-close. A 20,000 sat channel the LSP opened to a client pushing
    5,000 sat was of channel type bits 40/46 with feerate 0. The LSP's
    force-close put in bitcoind's mempool, within 5 s, a version 3
    commitment paying no fee with outputs of 0 sat to `OP_1 <0x4e73>`,
    5,000 to the client and 15,000 to the LSP, and a child paying 349
    sat, spending the anchor and a confirmed wallet coin; both were
    mined in one block, which the explorer reports too. The LSP's 15,000
    sat was claimable 143 blocks after it, the client's `to_self_delay`
    of 144; the sweep, 14,879 sat at a 121 sat fee, was mined the block
    after. The wallet's anchor reserve was 25,000 sat for the one
    channel.
  - JIT receives. A client (`trust_peer_0conf`) paid by a second node
    over its own 100,000 sat channel to the LSP. At 1,010,102 msat the
    LSP opened a 2,000 sat channel at 0 confirmations, bits 40/46,
    feerate 0, and the client received 1,000,000 msat, 10,102 skimmed.
    At 3,030,304 msat the LSP logged "Splicing 6000sats into channel"
    and the channel grew 6,002 sat, to 8,002; the payment completed 183
    to 188 s later, after the client's six confirmations, and the client
    received 3,000,000 msat, 30,304 skimmed, with an HTLC maximum from
    the LSP of 7,648,000 msat. Two runs gave the same figures.
  - Announced channel. With an alias set, a 50,000 sat announced channel
    the LSP opened to an LND peer (mutinynet's faucet node) was of
    channel type bits 12/22 (anchors): the peer offered no zero-fee
    commitments. It was usable six confirmations after the open, and an
    RGS server run by this repository's module (spec 04) on the same
    network served it from its next snapshot, within the hour. A channel
    opened to the LSP by the same peer was announced too, and accepted.
  - From the network. The same LND peer, paying a client's JIT invoice
    of 5,000,000 msat, reached the client through the LSP over that
    peer's channel to the LSP; the LSP opened a 9,900 sat channel at 0
    confirmations, bits 40/46, and the client received 4,950,000 msat,
    50,000 skimmed. A second invoice of 15,000,000 msat from the same
    client: the LSP logged "Splicing 29700sats into channel" at once;
    the client, an LDK Server node at LDK's default depth of 6, sent
    `splice_locked` six blocks later, the LSP forwarded, and 1 s later
    the client logged "Failed back inbound payment with hash … Other
    (LDK: Some(Local { reason: IncorrectPaymentDetails }))". The channel
    kept the 29,700 sat on the LSP's side.
- On mutinynet, 2026-12-14, the same node, build and schedule, its
  depths the defaults in Behaviour. The client, by its own report an
  LDK Node client on the forks this spec pins at splice depths inbound 0
  and outbound 0, taking 0-conf channels from the LSP, was paid by
  mutinynet's faucet node, an LND, through its LNURL-withdraw. Found in
  the LSP's journal, its bitcoind and its channel list unless marked;
  the client's build, settings and receipts are the client's report.
  - At 20,000,000 msat the LSP opened a 39,600 sat channel, bits 40/46,
    ready at 0 confirmations, and forwarded 19,800,000 msat, 200,000
    kept. The client reported receiving 19,800,000 msat.
  - At 30,000,000 msat the LSP logged "Splicing 59400sats into channel"
    and "new channel value: 99003 sats (old: 39600 sats)". It sent
    `splice_locked` "upon exchanging tx_signatures", the client's arrived
    225 ms later, and the LSP forwarded 29,700,000 msat, 300,000 kept,
    1.8 s after that. The next block, which reached the LSP's bitcoind
    28 s after both had locked, confirmed the splice. The channel then
    held 49,500,000 msat on the client's side and 49,503 sat on the
    LSP's.
  - No block reached the LSP's bitcoind while either HTLC was held, about
    3 and 4 s from the monitor update on the payer's channel to the
    forward, so bLIP-52's +2 margin was not exercised.
  - The channel grew 59,403 sat, 3 more than the LSP's 59,400, and the 3
    are on the LSP's side. The splice spends the channel and four P2WPKH
    wallet coins, and has a change output and a fee of 457 sat for
    1,804 WU. The LSP's coins less its change come to 59,860 sat: the
    59,400 and BDK's fee of 460, of which the transaction pays 457 and
    the channel takes 3. Inferred from the regtest finding above, taking
    272 WU per P2WPKH input (41 bytes of input and 108 WU of witness),
    so 384 of its 656 for the channel's: BDK counts 214, 1,472 and
    124 WU, 1,810, and rounds each up at 253 sat/kWU, 55 + 373 + 32 =
    460; LDK counts 1 WU less per input, 1,805, and rounds up once, 457.
    The feerate is inferred too: 457 sat is 253 sat/kWU on 1,805 WU
    rounded up, and 254 would give 459.
- The CLTV budget of a JIT receive, bLIP-52 (read 2026-12-13): section
  3, "Invoice Generation", a client's invoice "contains a
  `min_final_cltv_expiry_delta` that is at least +2 higher than its
  normal setting"; "The client MUST impose its normal setting on
  actual received payment"; and a client that "intends to wait for
  confirmation before sending the preimage (when `client_trusts_lsp`
  is not specified or is `false`), it MUST increase the margin to 2
  plus the number of confirmations it intends to wait", which covers
  the new channel's funding, not a splice's lock. Section 4, "Payment": the LSP "MAY ignore new
  blocks being mined", since "the requirement to add +2 to the `c` /
  `min_final_cltv_expiry_delta` gives enough protection for up to two
  blocks being mined, from the time the payer sent out the payment, to
  the time the LSP is able to deliver the HTLCs inside a new JIT
  channel".
- LN's JIT invoice and its check, at RL 0.3.0-rc4 (LS Cargo.lock
  :1585-1587). LN sets the invoice's `min_final_cltv_expiry_delta` to
  RL's `MIN_FINAL_CLTV_EXPIRY_DELTA` + 2 (LN src/liquidity/client/
  lsps2/mod.rs:55, 1141), 42 + 2 (RL lightning/src/ln/
  channelmanager.rs:3296, lightning/src/chain/channelmonitor.rs:
  277-330), and creates the payment with that same value (LN mod.rs:
  1096-1103), which RL keeps in the payment secret and returns on
  receipt (RL lightning/src/ln/inbound_payment.rs:312-315, 478-482). RL
  fails a received HTLC with `IncorrectPaymentDetails` when its CLTV
  expiry is below the current height plus that value
  (channelmanager.rs:9256-9262); its other final-hop expiry check fails
  with `PaymentClaimBuffer` instead (lightning/src/ln/onion_payment.rs:
  405). So the client enforces 44, not its normal 42, and adds nothing
  for a splice it waits to lock (inferred from these lines). Inferred:
  the refusal on mutinynet is that check, once six blocks had used the
  LND payer's padding; LDK payers padded enough for the same six.
- An LDK Server node's own splice depths: LN's node config has
  `inbound_splice_min_depth`, unset by default and applied to every
  channel when set (LN src/config.rs:384-389, 623-624); LS leaves it unset
  (ldk-server/src/main.rs:156-170), so its channels take RL's default
  of 6 (RL lightning/src/util/config.rs:718). LS's
  `[liquidity.lsps2_service]` depths reach only the channels it serves
  as an LSP (LN src/liquidity/service/lsps2.rs:202, 1327), and its
  `update-channel-config` keeps a channel's current depths (ldk-server/
  src/api/mod.rs:138, api/update_channel_config.rs:31-41). Read
  2026-12-13.
- A client's depths on a zero-conf channel, at `tender-lsp-3`, read
  2026-12-20: LN 8902f239 (from upstream ldk-node cedbb62, "Bump LDK to
  v0.3.0-rc5") gives a channel that needs no confirmations, and whose
  depths the node's config leaves unset, an outbound depth of 0 and, if
  the node trusts the peer for zero-conf channels, an inbound depth of 0
  (LN src/config.rs:949-982). It applies this at `ChannelPending` and at
  start (src/event.rs:2591-2610, src/lib.rs:379-395), except to a
  channel whose depths its own LSPS2 service sets (src/lib.rs:3486-
  3492), an exception the fork adds: cedbb62's
  `apply_zero_conf_splice_min_depths` (its src/lib.rs:3250) has none.
  The node trusts a peer named in `trusted_peers_0conf` or an LSP
  configured with `trust_peer_0conf` (src/lib.rs:3474-3479). LS sets
  neither depth in ldk-node's config: in ldk-server/src at 3c4a656, `git
  grep splice_min_depth` finds the LSPS2 section and
  `update-channel-config`'s defaults (api/mod.rs:138-139), and nothing
  else. So an LDK Server client with `trust_peer_0conf` locks the LSP's
  splices on a JIT channel at once.
- At `tender-lsp-4` (`a691f31`), read 2026-12-25: LS pins LN `af4574f`
  (`ldk-server/Cargo.toml:16`, `Cargo.lock:1352-1354`) and RL
  `8653ce2e1` (`Cargo.lock:1521-1523`), with bundled SQLite 3.45.0
  (`libsqlite3-sys` 0.28.0, `Cargo.lock:1510-1512`,
  `sqlite3/sqlite3.h:149`) and `sqlite-thin` 0.1.0
  (`Cargo.lock:2568-2570`). The diff from `3c4a656` touches only
  `ldk-server/Cargo.toml`, `e2e-tests/Cargo.toml`, root `Cargo.lock`,
  `e2e-tests/Cargo.lock`, and `docs/operations.md:56-58` (root
  `Cargo.toml` is untouched); there are no config key changes in
  `ldk-server/src/`.
- SQLite durability pragmas in LN `af4574f`, read 2026-12-25:
  `configure_durability` (`src/io/sqlite_store/mod.rs:54-57, 114-169`,
  called at `:502` before `user_version` or migrations) sets
  `PRAGMA journal_mode=wal` and `PRAGMA synchronous=FULL` (code `2`,
  overriding any `SQLITE_DEFAULT_WAL_SYNCHRONOUS=1` compile default) and
  verifies both effective values, returning `DurabilityModeError`
  (`:62-80`) on mismatch. `map_sqlite_setup_error` maps that to
  `BuildError::KVStoreDurabilityModeUnsupported` (`src/builder.rs:256-263,
  318-322, 804, 2906-2935`); LS retries
  `BuildError::KVStoreAlreadyInUse` every 2 s up to 60 s
  (`ldk-server/src/main.rs:57-58, 292-302`) and exits 255 on any other
  build error or once that deadline passes (`:303-306`).
  `Connection::open` (LN `src/io/sqlite_store/mod.rs:496`) applies
  `sqlite-thin`'s `DEFAULT_BUSY_TIMEOUT_MS = 5000`
  (`sqlite-thin-0.1.0/src/connection.rs:22, 158-163, 200`, `raw.rs:371`);
  a locked DB fails after 5 s and maps to
  `BuildError::KVStoreSetupFailed` (`src/builder.rs:2934`). SQLite's
  `PRAGMA synchronous` documentation
  (`https://www.sqlite.org/pragma.html#pragma_synchronous`, read
  2026-12-25) states: "FULL is atomic, consistent, isolated, and durable
  (ACID) in WAL mode and is atomic, consistent, and isolated with a
  rollback journal" and "FULL is not necessarily durable across a power
  loss in rollback mode"; without `EXTRA`, a transaction committed just
  before power loss can roll back if the journal unlink has not reached
  disk. SQLite's WAL documentation (`https://www.sqlite.org/wal.html`,
  read 2026-12-25) states in section 1 ("Overview", Disadvantages) and
  section 7 ("Implementation Of Shared-Memory For The WAL-Index") that
  WAL does not work over a network filesystem because processes share
  memory by `mmap`ing a `-shm` file in the database directory; section
  3.1 ("Automatic Checkpoint") states that an automatic checkpoint runs
  when the last connection closes cleanly, and section 4 ("The WAL
  File") states that separating the database file from its `-wal` can
  lose committed transactions or corrupt the database.
- Batched lazy removals in LN `af4574f`, read 2026-12-25:
  `MonitorUpdatingPersisterAsync` writes a full monitor every
  `PERSISTER_MAX_PENDING_UPDATES = 100` updates (LN
  `src/builder.rs:124, 2147`; RL `lightning/src/util/persist.rs:1798-1840, 1922`)
  and calls `KVStore::remove(..., lazy = true)` only after the
  full-monitor write completes. `SqliteStore::remove` with `lazy = true`
  queues into `lazy_removals` (LN `src/io/sqlite_store/mod.rs:235-262,
  343-344`) and executes `run_lazy_removals` -> `remove_batch` ->
  `delete_in_transaction` (`:707-809`) on `StoreRuntime` in one SQLite
  transaction per batch (removals queued while a batch runs start a new
  task for the next batch, `:707-725`), asserting `is_autocommit()`
  afterward (`:786`); non-lazy removals remain synchronous.
- Shutdown and checkpoint path, read 2026-12-25 (clean-stop checkpoint
  verified in `tests/ldk-server-upgrade.nix` below): on `SIGTERM`, LS
  breaks its event loop, notifies
  `shutdown_tx` and `systemd::notify_stopping()`, and calls
  `node.stop()` (`ldk-server/src/main.rs:773-786`), which stops peers,
  background tasks (5 s timeout, LN `src/config.rs:196`) and LDK's
  background processor (30 s timeout, LN `src/config.rs:193`,
  `src/lib.rs:1047-1096`). Dropping `Node` at exit drops `SqliteStore`
  (LN `src/io/sqlite_store/mod.rs:274-281`), setting `is_closed = true`
  and synchronizing on `connection.lock()` so any active batch finishes
  and queued ones are dropped; `StoreRuntime::drop` calls
  `shutdown_background()` (`src/runtime.rs:370-376`). `SqliteStoreInner`
  (and thus `Connection` and `sqlite3_close`) drops only when the last
  `Arc<SqliteStoreInner>` drops. `Connection` finalizes cached
  statements before calling `sqlite3_close`
  (`sqlite-thin-0.1.0/src/connection.rs:132-136`, `raw.rs:392-399`),
  which reaches `sqlite3WalClose`
  (`libsqlite3-sys-0.28.0/sqlite3/sqlite3.c:66969-67033`) to passively
  checkpoint the WAL and unlink `-wal` and `-shm` on clean close of the
  last connection.
- `tests/ldk-server-upgrade.nix`, 2026-12-25: `package` (`tender-lsp-4`,
  `a691f31`, LN `af4574f`) is the base configuration and `previous`
  (`tender-lsp-3`, `3c4a656`, LN `8902f23`, setting no `journal_mode`
  pragma; `lsps2Splice = true`) is a specialisation whose helper peers
  set `existing_client_buys = "open"`, under full module hardening.
  - Pre-upgrade (`tender-lsp-3`): after opening the JIT channel and
    splicing `59,400` sat in, `ldk_node_data.sqlite` header bytes 18-19
    are `(1, 1)` (rollback/`DELETE` mode), with no `-wal` or `-shm`.
  - Post-upgrade (`tender-lsp-4`): switching to the base config restarts
    the unit on `a691f31320f4d91ed2d2e90f843dfd7bbeb59ec2`, flips header
    bytes 18-19 to `(2, 2)` (`WAL` mode) in place with `-wal` and `-shm`
    present, keeps both channels (`1,000,000` and `99,002` sat,
    identical ids, capacities and usability) and balances
    (`4,999,900,591` sat on-chain, `99,202` sat Lightning), and routes
    `1,000,000` msat to the client (outbound `20,800,000` msat).
  - Past `PERSISTER_MAX_PENDING_UPDATES = 100`. Routing 19 payments of
    `10,000` msat pushed `update_id` to `107` on the client channel and
    `105` on the payer channel with zero lazy-removal or cleanup errors.
  - Abrupt power-off. After one more settled `10,000` msat payment
    (client outbound `21,000,000` msat), stopping `ldk-client`,
    `ldk-payer`, and `bitcoind-regtest` flushed regtest chainstate while
    `ldk-server-regtest` remained running on the same PID with a
    `4,124,152`-byte `-wal`. Calling `server.crash()` then
    `server.start()` recovered identical channel state, balances, and
    client outbound (`21,000,000` msat), and routed another `10,000`
    msat payment (client outbound `21,010,000` msat).
  - Clean stop. `systemctl stop ldk-server-regtest` exited in 0.07 s
    with both `-wal` and `-shm` unlinked, header bytes 18-19 still `(2,
    2)`, and `PRAGMA integrity_check` returning `ok`. Read-only
    inspection of `monitor_updates` showed only post-100 rows left:
    `07b821cb42b11eb785dbd524069e76646f7a7c527e79248f1b15ee22a672440c_1`
    had 17 rows (`101..=117`) and
    `d0c0cb80dad4d490a4e891be7943ca8077b7abcddb054a0eb87030af0c961b21_0`
    had 15 rows (`101..=115`), showing `0..=100` were pruned.
- `tests/ldk-server.nix`, 2026-12-25: verifies `LimitCORE == 0` and
  `"Read-only file system"` on `/run`, `/dev/shm`, `/dev/mqueue` and
  `/dev/hugepages` (when present) inside `ldk-server-regtest`'s mount
  namespace via `nsenter`. Hardening pattern adapted from
  `bitcoinix/bitcoinix` `85ad9aa4` (`pkgs/lib.nix:27-32`, MIT).
- `tests/ldk-server-assertions.nix`, 2026-12-25: verifies
  `rpc.passwordFile` accepts `null`, default `null` creates
  `ldk-server-mutinynet-rpc-password` with `wantedBy`, `requiredBy`,
  `before`, and `restartIfChanged = false` wired into `LoadCredential`
  and bitcoind's RPC user, and explicit `rpc.passwordFile` omits the
  generator unit.
- `tests/ldk-server.nix`, 2026-12-25: `server` leaves `rpc.passwordFile`
  unset and verifies the generated 64-hex-char password (mode `600` in a
  `700` state directory, unreadable by `nobody`, absent from config TOML
  and journal), `systemd-analyze security --threshold=2` on the
  generator unit, idempotency (restarting the generator leaves the
  existing password unchanged), empty-file regeneration with a new
  password (also absent from the journal) followed by sync after
  restarting `bitcoind-regtest` and `ldk-server-regtest`, and fault
  isolation when the password path is replaced with a directory
  (generator fails logging `is not a regular file`, `bitcoind-regtest`
  restarts and serves `bitcoin-cli-regtest getblockchaininfo`,
  `systemctl start ldk-server-regtest` fails with `A dependency job for
  ldk-server-regtest.service failed`, and recovery after `rmdir` +
  `reset-failed` syncs a new block). A second node `explicit` sets
  `rpc.passwordFile` explicitly, confirming no generator unit exists and
  a missing file fails with `ExecMainStatus=243` and `Failed to set up
  credentials`.
- At `tender-lsp-5` (`7da514d196ef`, branch `wallet-0.3`), read
  2026-12-25: LS `7da514d196ef` pins LN `04b9ad35a2a2` (`04b9ad3`,
  `ldk-server/Cargo.toml:16`, `Cargo.lock:1352-1354`) and keeps RL
  `8653ce2e1` (`Cargo.lock:1521-1523`). The diff from `a691f31` touches
  only `ldk-server/Cargo.toml`, `e2e-tests/Cargo.toml`, root
  `Cargo.lock`, and `e2e-tests/Cargo.lock`; there are no config key
  changes in `ldk-server/src/`.
  - LN `04b9ad3` adds `FundingCoinsSummary` (`src/wallet/mod.rs:87-92`)
    and `Wallet::funding_coins_summary` (`src/wallet/mod.rs:2359-2393`),
    which under one wallet lock counts unlocked confirmed coins (sum,
    count, and largest, excluding immature coinbase outputs under
    `COINBASE_MATURITY`) and unlocked unconfirmed
    `KeychainKind::Internal` change.
  - LN `src/liquidity/service/lsps2.rs` formats `Info` lines with
    `BuyAction` (`:1748-1760`), `format_buy_served_log` (`:1762-1774`:
    `LSPS2 buy {} served ({}): needed={}sats, confirmed_unlocked={}sats (count={}, largest={}sats)`),
    and `format_buy_failed_for_coins_log` (`:1776-1791`: adding
    `, unconfirmed_change={}sats, anchor_reserve={}sats`). Served lines
    are logged in `handle_channel_open_initiated` (`:382-402`, called
    from `FundingGenerationReady` in `src/event.rs:1337-1346` after
    inputs are locked and before `record_own_funding_tx_facts` at
    `:1361` and `funding_transaction_generated*` at `:1412-1422`) and
    after `initiate_splice` calls `funding_contributed` (`:1613-1622,
    1681-1693`, before splice negotiation completes). Coin-shortage
    lines are logged on open pre-checks (`:1329-1347, 1369-1379,
    1390-1400`, logging `total_anchor_reserve_sats`, the current reserve
    plus the new channel's reserve), `Error::InsufficientFunds` during
    `FundingGenerationReady` via `log_buy_open_funding_failed`
    (`:425-447`, called from `src/event.rs:1456-1462`, logging current
    `total_anchor_channels_reserve_sats`), and splice
    `SpliceStartError::is_insufficient_coins` (`InsufficientFunds` or
    `Unfunded(FundingContributionError::CoinSelectionFailed)`,
    `:1738-1744`, logged at `:1572-1586` with current
    `total_anchor_channels_reserve_sats`).
- `tests/ldk-server-lsps2.nix`, 2026-12-25 at `tender-lsp-5`
  (`7da514d196ef`): asserts four `INFO` buy funding log lines (one open
  served, one splice coin-shortage failure, and two splice served; open
  coin-shortage path untested) from `ldk-server-regtest`'s journal:
  - JIT open: `LSPS2 buy 110570492604548364941623445536343576293 served (open): needed=2000sats, confirmed_unlocked=0sats (count=0, largest=0sats)`
    (`LN src/liquidity/service/lsps2.rs:392`);
  - Splice coin shortage before confirmation: `LSPS2 buy 311058895585225901843516605927809236982 failed for coins (splice): needed=2000sats, confirmed_unlocked=0sats (count=0, largest=0sats), unconfirmed_change=4999997844sats, anchor_reserve=50000sats`
    (`LN src/liquidity/service/lsps2.rs:1575`);
  - First splice: `LSPS2 buy 106640439111474511260264761037856479313 served (splice): needed=2000sats, confirmed_unlocked=0sats (count=0, largest=0sats)`
    (`LN src/liquidity/service/lsps2.rs:1613`);
  - Second splice: `LSPS2 buy 63022417328495839165822340453789980834 served (splice): needed=6000sats, confirmed_unlocked=0sats (count=0, largest=0sats)`
    (`LN src/liquidity/service/lsps2.rs:1613`).
- `tests/ldk-server-upgrade.nix`, 2026-12-25 at `tender-lsp-5`
  (`7da514d196ef`): `previous` stays at `tender-lsp-3` (`3c4a656`) to
  preserve the rollback-journal `(1, 1)` to WAL `(2, 2)` upgrade
  regression test. All seven subtests (two pre-upgrade on `tender-lsp-3`
  and five post-upgrade on `tender-lsp-5`) passed upgrading to
  `7da514d196ef0473b9eb95e853821262e0b8f5de`: identical channels
  (`1,000,000` and `99,002` sat) and balances (`4,999,900,591` sat
  on-chain, `99,202` sat Lightning); 19 routed payments pushing
  `update_id` to `107` (client) and `105` (payer) without lazy-removal
  errors; abrupt power-off with a `4,140,632`-byte `-wal` recovering
  client outbound `21,000,000` msat and routing to `21,010,000` msat;
  and clean stop unlinking `-wal` and `-shm` with header `(2, 2)`,
  `PRAGMA integrity_check` `ok`, and only post-100 `monitor_updates`
  rows left (`047bc3f85e73755079b648cf4af4cb9bd494c18926cd36b87fed310274bf5290_0`:
  17 rows, `101..=117`;
  `3ab80502e91ec449ae91ca70f519b4adbffe3a1478cd91358dc698d0bd86fb38_1`:
  15 rows, `101..=115`).
- `tests/ldk-server-assertions.nix` (2026-12-25) pins
  `listening_addresses = ["[::1]:19735"]`. `tests/ipv6-listeners.nix`
  (2026-12-25) verifies `ldk-server-regtest` on `[::1]:19735`, and on
  `bindAddress = "::"` observes a dual-stack socket (`*:19735`,
  accepting both `[::1]` and `127.0.0.1`).
- Checked 2026-12-25: `ldk-server` (`7da514d`) parses
  `network: ldk_node::bitcoin::Network`
  (`ldk-server/src/util/config.rs:63,151,780`), maps `Network::Testnet4`
  and `Network::Signet` to storage subdirectories
  (`ldk-server/src/main.rs:109-113`) and protobuf networks
  (`ldk-server/src/util/proto_adapter.rs:732-736`). Vendored `bitcoin`
  `0.32.10` defines `Network::Testnet4` and `Network::Signet` with
  `#[serde(rename_all = "lowercase")]` and `FromStr` accepting
  `"testnet4"` and `"signet"` (`src/network.rs:71-88,272-286`).
  `tests/ldk-server-assertions.nix` pins `testnet4` and `signet`
  default ports, rendered TOML `network` fields, and `mainnet`
  omission; `checks/flake-assertions.nix` verifies zero TCP port
  collisions across all enabled modules.
- Checked 2026-12-25: nixpkgs `lib/modules.nix:1257,1324,1423,1630,1634`
  exposes `highestPrio` on options (`9999` when undefined, `1500` for
  `mkOptionDefault`, `100` for plain definitions). In `ldk-server`
  (`7da514d` and upstream `fa329db`), `ldk-server/src/main.rs:323`
  passes `storage_dir` to `get_or_generate_tls_config`
  (`ldk-server/src/util/tls.rs:53-73,116-120,268-298`), which generates
  `tls.crt`/`tls.key` only when missing;
  `ldk-server/src/util/config.rs:246-252`, `:465-480`, `:563-572`,
  `:779-791`, and `:835-850` parse `[tls]`, `announcement_addresses`,
  `log.level` (`LevelFilter::from_str`), `enable_zero_fee_commitments`,
  and `grpc_service_address`. Vendored `lightning` `0.3.0-rc5` parses
  `SocketAddress` (`src/ln/msgs.rs:1285-1309,1344-1369`) and checks
  hostnames with `Hostname::str_is_valid_hostname`
  (`src/util/ser.rs:1768-1771`, allowing `_`). BOLT #7, "The
  `node_announcement` Message", "Requirements" (checked 2026-12-25):
  the origin node "MUST NOT create an address descriptor with `port`
  equal to 0" and "MUST NOT announce more than one `type 5` DNS
  hostname."; a receiving node, "if more than one `type 5` address is
  announced: SHOULD ignore the additional data. MUST not forward the
  `node_announcement`." `openssl x509 -noout -ext subjectAltName`
  prints IPv6 SANs as eight uncompressed hex groups without leading
  zeros (`FD00:0:0:0:0:0:0:1`, `0:0:0:0:0:0:0:1`).
  `checks/address-tests.nix` pins `expandIPv6` and `dnsHostnameType`;
  `tests/ldk-server-assertions.nix` pins the bare upstream default,
  anti-downgrade assertions, `announcementAddresses`/`tlsHosts` types,
  the BOLT #7 DNS cap, and rendered TOML keys; `tests/ldk-server.nix`
  verifies the `bare` node and whole-token SAN-mismatch
  refusal/regeneration on `tls`.
- Checked 2026-12-25: `tests/ldk-server-assertions.nix` pins that
  setting `services.lsp.bitcoind.<network>.prune` fails evaluation when
  `rgsServerUrl` is unset and passes when `rgsServerUrl` is set. Without
  an RGS source, LDK Node verifies P2P gossip funding outputs by
  fetching the historical funding block through
  `lightning-block-sync/src/gossip.rs:208-213`
  (`source.get_block(&block_hash)`, vendored rust-lightning
  `8653ce2e17a32b679326e2e181c2318968190385`), which fails once a pruned
  bitcoind drops that block.
- Verified 2026-12-25: vendored `bitreq 0.3.7`
  (`src/url.rs:171-181,306`, `src/request.rs:429-437,548`,
  `src/connection.rs:321`) includes `[` and `]` in `url.base_url()` and
  passes it verbatim to `tokio::net::lookup_host((host, port))` (a
  one-off VM run with the IPv4 assertion absent observed
  `Name or service not known` for `[fd00:1::1]:18443`), while
  unbracketed IPv6 emits a malformed `Host:` header.
  `tests/ldk-server-assertions.nix` pins decoupling, omitted
  auto-password unit, required `rpc.passwordFile`, IPv6 and wildcard
  rejection, IPv4 `rpc_address`, `rpc_user`, and option type checks;
  `tests/remote-bitcoind.nix` verifies `ldk-server-regtest` syncing
  over IPv4 remote RPC with no local bitcoind, no secret leaks in unit
  scripts, configs, unit files, or `argv`, and empty-credential
  rejection.
- Checked 2026-12-25: `tests/ldk-server-assertions.nix` pins
  `ldk-server-export-seed-regtest` in `environment.systemPackages`
  (absent when disabled) reading `/var/lib/ldk-server-regtest/keys_mnemonic`
  via `runuser -u ldk-server-regtest`; `checks/shellcheck-services.nix`
  scans `ldk-server-export-seed-mutinynet`; `tests/ldk-server.nix`
  verifies exit `2` on unexpected arguments, exit `1` for non-root,
  exit `1` with zero seed output on a PTY stdout, a piped export
  returning all 24 words matching `keys_mnemonic`, and privilege drop
  refusing a symlink to a `0600 root:root` file with `Permission denied`.
- Checked 2026-12-26: `tests/ldk-server.nix` verifies
  `ldk-server-cli-regtest` for root (with a bogus `HOME`) and for
  `ldk-server-regtest`, exit `1` for `nobody`, and that root cannot read
  a `0600 root:root` certificate copy through it.

## Open questions

- Whether a payment below 1,010,102 msat fails at the channel, as the
  client's 1,000 sat reserve on the LSP's side implies (inferred: RL
  lightning/src/ln/channel.rs:7290, 5966-5967). The test shows 1,010,102
  msat sufficient, not necessary.
