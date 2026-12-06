# Spec 05: the LSP's node

## Motivation

The first caller is an ldk-node client using LSPS2 on the LAN: a wallet
with one channel to its LSP, whose first receive opens that channel and
whose later receives grow it. `nixosModules.ldk-server` runs the LSP's
own Lightning node for it: LDK Server built from our fork, which serves
LSPS2 (bLIP-52) JIT channels and, once a client has a channel, splices
the LSP's funds into it instead of opening a second one. One instance
runs per network: mutinynet (a custom signet) and regtest.

The package is the fork's tag `tender-lsp-1` (86a22ab, branch
`wallet-0.3`, LDK 0.3), built with `experimental-lsps2-support`. Only
tagged revs are packaged.

Rejected:
- Upstream LDK Server: its ldk-node opens a channel per JIT buy and has
  no LSPS2 splice-in (Evidence).
- PostgreSQL storage: ldk-node's PostgreSQL store holds an exclusive
  lease and panics when renewing it fails, so every PostgreSQL restart
  would abort the node; and a restored backup older than the last
  channel update is spec 01's hazard for the LSP's own channels.
- The bitcoind cookie: it is shared through a Unix group on one machine,
  and rotated at each bitcoind start. An `rpc.users` entry with a
  password crosses a container or VM boundary unchanged and keeps the
  node to its calls.
- Electrum or Esplora as chain source: either puts another server
  between the node and the bitcoind beside it, and that server must
  itself submit packages for zero-fee commitments (Evidence).

## Behaviour

- `services.lsp.ldk-server.<network>.enable` runs
  `ldk-server-<network>.service` as user `ldk-server-<network>`, and
  enables `services.lsp.bitcoind.<network>`.
- The node reads the chain over bitcoind's RPC on loopback as RPC user
  `ldk-server-<network>`, whose `rpc.passwordHMAC` the host sets. The
  user may call `estimatesmartfee`, `getblock`, `getblockchaininfo`,
  `getblockheader`, `getmempoolentry`, `getmempoolinfo`,
  `getnetworkinfo`, `getrawmempool`, `getrawtransaction`,
  `sendrawtransaction` and `submitpackage`; without `rgsServerUrl`, also
  `getblockhash` and `gettxout`, which verify gossip taken from peers.
- The password is `rpc.passwordFile`, a path outside the Nix store. The
  unit loads it as a systemd credential and hands it to the node in its
  environment; it is in neither the configuration file nor the journal.
- The unit is `Type=notify`: it is active once the node has started and
  bound its admin API. It restarts 30 s after any exit. It does not
  restart with bitcoind: the node rides out a bitcoind restart and
  follows the chain again.
- The configuration file is generated from the options:
  - `[liquidity.lsps2_service]` from `lsps2.*`. The fee and size terms
    have no default: a schedule is the host's decision. The rest default
    to `min_channel_lifetime = 4320`, `max_client_to_self_delay = 1440`,
    `client_trusts_lsp = false`, `disable_client_reserve = true`,
    `inbound_splice_min_depth = 1` (splices the LSP adds nothing to),
    `outbound_splice_min_depth = 0` (splices the LSP adds inputs or
    outputs to) and
    `splice_fallback = "fail_payment"`. `advertise_service` is false and
    no token is required. Evaluation fails if `minPaymentSizeMsat` is
    above `maxPaymentSizeMsat`.
  - `enable_zero_fee_commitments = true`: a channel with a peer that
    supports zero-fee commitments uses them, others fall back to anchors.
  - `alias` (default unset) names the node in gossip, with
    `announcement_addresses = []`, so its announcement carries no address
    and the listening address never reaches gossip. Without an alias the
    node announces neither itself nor a channel.
  - `rgs_server_url` from `rgsServerUrl` (default unset).
  - Logs go to the journal at `Info`, not to a file.
- An LDK Node client that names the LSP finds LSPS2 over LSPS0 (bLIP-50
  `lsps0.list_protocols`, answered `[2]`). For a payment P within
  `minPaymentSizeMsat` and `maxPaymentSizeMsat` it gets a JIT invoice
  whose one route hint is the LSP, at a fee of
  max(`minOpeningFeeMsat`, ⌈P × `openingFeePpm` / 10⁶⌉) msat; outside
  that range it gets none.
- The node keeps its state in `/var/lib/ldk-server-<network>`, mode 0700:
  ldk-node's SQLite store, the admin API's TLS key and macaroons, and
  `keys_mnemonic`, the seed, written 0600 on first start. The seed's
  words are never logged; its path is, once.
- Core dumps are off (`LimitCORE=0`): one would hold the seed.
- P2P listens on `bindAddress` (default 127.0.0.1) and `port` (mutinynet
  39735, regtest 19735). The module opens `port` on
  `firewall.interfaces` alone (default none). Evaluation fails if
  interfaces are named while `bindAddress` is on loopback, or if
  `bindAddress` is beyond loopback with `networking.firewall.enable`
  off.
- The admin API (gRPC, TLS, macaroons) listens on 127.0.0.1 alone:
  mutinynet 33536, regtest 13536. `ldk-server-cli-<network>`, run as
  root, runs the CLI as the node's user with the node's configuration,
  so it finds the certificate and the admin macaroon.

## Boundaries

The module owns the node, its configuration and its state directory. It
does not own:
- bitcoind beyond enabling it and declaring the node's RPC user;
- the RPC password: the deployment supplies the file, from its secrets
  or generated on the machine, and sets the HMAC; a changed HMAC
  restarts bitcoind;
- the seed's backup: the host copies `keys_mnemonic` once, off the
  machine. Nothing else in the state directory is backed up;
- the RGS server, if one is named;
- the on-chain funds: the node opens and splices only with what its
  wallet holds, and keeps a per-channel reserve for fee bumping;
- the LSPS2 schedule, which the host sets.

## Failure modes

- bitcoind stops or restarts: the node's chain calls fail and it keeps
  running; it follows the chain again once bitcoind answers.
- The password file is missing at start: systemd fails the start before
  the node runs (status 243, `CREDENTIALS`), and retries every 30 s.
- The state directory is lost: the node comes back with the same identity
  and on-chain funds only from `keys_mnemonic`; channel state is gone,
  so its channels can only be closed by their peers (inferred).
- A restore of the state directory older than the last channel update
  broadcasts revoked state on a force-close, and the peer takes the
  channel's funds (spec 01's finding for VSS holds here).
- A zero-fee commitment confirms only with a fee-paying child: with no
  confirmed wallet coins the node broadcasts nothing for it.
- A splice the LSP adds to locks at 0 confirmations, so it cannot be
  fee-bumped by RBF: one that pays too little waits to confirm.
- bitcoind is down when the node starts: the node fails to build and
  systemd retries every 30 s (inferred).

## Constraints

- Mutinynet and regtest only. Mainnet needs its own milestone: ports,
  the schedule's capital, the seed's custody and announced reachability.
- LSPS2 support is the fork's experimental feature; the fork's maintainer
  cuts the tags this repository packages.
- The P2P port is plain Noise over TCP and authenticates peers by key;
  `firewall.interfaces` names the links clients come from.
- The admin macaroon grants everything; root on the host reads it.

## Evidence

Read 2026-12-05 unless stated; LDK Server fork at 86a22ab (LS), its
ldk-node fork at ed9f725a (LN), rust-lightning fork at 1040fee8 (RL),
pinned in LS Cargo.lock:1412-1414, 1585-1587.
- The LSPS2 splice-in is the fork's: LN 4fb8fc4 ("lsps2: Splice JIT
  buys into existing client channels", 2026-12-02), not in upstream
  ldk-node's main at 6a47fb1 (2026-11-23), whose log has no LSPS2 splice
  commit. Read 2026-12-06.
- `experimental-lsps2-support` gates the service; with it, a config
  without `[liquidity.lsps2_service]` fails "`liquidity.lsps2_service`
  must be defined in config if enabling `experimental-lsps2-support`
  feature." (ldk-server/src/util/config.rs:661-671) and exits 255
  (main.rs:89, `exit(-1)`). The package's check pins both.
- build.rs takes the commit from git, else `GIT_HASH`, else "unknown"
  (ldk-server/build.rs:35-38); `--version` prints it.
- The LSPS2 service keys, their types and which are optional:
  config.rs:1104-1120; `splice_fallback` defaults to `open_channel`
  (:1124-1129). The fork's example defaults:
  contrib/ldk-server-config.toml:117-170.
- `[bitcoind]` takes `rpc_address`, `rpc_user`, `rpc_password`
  (config.rs:835-843); `LDK_SERVER_BITCOIND_RPC_PASSWORD` overrides the
  file (config.rs:1311). LN reads no cookie: it sends `user:password`
  as basic auth (LN src/chain/bitcoind.rs:1616-1617).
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
  (RL lightning/src/ln/channel.rs:16893-16898).
- The opening fee: bLIP-52 "Computing The `opening_fee`" (bLIPs
  ca04f374) gives `opening_fee = ((payment_size_msat * proportional) +
  999999) / 10000000`, then at least `min_fee_msat`; its note says "the
  `+ 9999999` causes this to round up", its reference code divides by
  `1000000`, and `proportional` "is a parts-per-million number" (same
  document, "1. API Information"). RL computes `div_ceil(1_000_000)`,
  then the max (lightning-liquidity/src/lsps2/utils.rs:58-65).
- The client logs LSPS0's answer, "Discovered protocols for LSP {}: {:?}"
  (LN src/lib.rs:3182), skips a quote whose range excludes the payment
  (src/liquidity/client/lsps2/mod.rs:532), logs the fee of the one it
  chooses (:569), and fails with "Failed to request inbound liquidity."
  (src/error.rs:190) when none fits.
- `tests/ldk-server-lsps2.nix`, 2026-12-06: an LDK Node client (a second
  LDK Server, same build) naming the LSP logs "Discovered protocols for
  LSP <id>: [2]"; at 1,010,101 msat, under a 1,010,102 msat minimum, it
  logs the skip and the CLI fails with "Failed to request inbound
  liquidity."; at 1,010,102 msat it chooses the LSP's offer at 10,102
  msat and returns an invoice for the client, of that amount, whose one
  hop hint is the LSP.
- Splice depths: `inbound_splice_min_depth` counts "splices this node
  does not contribute inputs or outputs to", `outbound_` those it does
  (LN src/config.rs:384-395); at zero "the splice can be considered
  locked in before its funding transaction confirms, so RBFing splices
  will not be possible" (RL lightning/src/util/config.rs:650-665).
- Electrum and Esplora sources submit v3 packages too, and LN checks the
  server supports it (LN src/chain/electrum.rs:414,
  src/chain/esplora.rs:96-110, src/chain/mod.rs:714-731). Read
  2026-12-06.
- `tests/ldk-server.nix`, 2026-12-06: on regtest the unit becomes active
  and the node follows 101 mined blocks, then one more after bitcoind
  restarts, with the same PID, as RPC user `ldk-server-regtest` with its
  13 calls. The generated file holds the schedule, the defaults in
  Behaviour, `enable_zero_fee_commitments = true` and
  `announcement_addresses = []`, and no password. `keys_mnemonic` is
  0600 in a 0700 directory, both the node user's; neither its first three
  words nor the password appear in the boot's journal; "Generated new
  BIP39 mnemonic" does, once. The node listens on 127.0.0.1:19735 and
  127.0.0.1:13536 alone. `systemd-analyze security`: 1.1. With the
  password file gone, the start fails with status 243 and "Failed to set
  up credentials".

## Open questions

- Mutinynet's relay path for a zero-fee commitment package: every hop
  from our bitcoind to the block producer needs Core v29's policy, and
  the producer must mine it.
- The smallest payment the LSP and an LDK Node client both accept.
