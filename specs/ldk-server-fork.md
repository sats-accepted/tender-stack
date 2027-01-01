# LDK Server LSPS2 fork contract

This document owns the invariants, funds-safety rules, SQLite durability
contract, and upgrade hazards for `services.tender-stack.ldk-server` on `mutinynet`,
`signet`, `testnet4`, and `regtest`. Mainnet needs its own milestone
covering ports, schedule capital, seed custody, and announced reachability.
The LSPS2 section and the fork's SQLite WAL/lazy-batching rules apply
while `lsps2.enable` is `true` (fork `packages.ldk-server`); every other
section applies to both builds. See `nix/ldk-server/module.nix` for
per-option wiring and NixOS assertions, and `specs/upstream-evidence.md`
for pinned upstream source citations and protocol quotes.

## Package boundary and upgrades

By default (`lsps2.enable = false`), the module runs
`packages.ldk-server-upstream` for a plain or routing node. That build omits
`experimental-lsps2-support` and pins upstream `main` at commit `fa329db`
because upstream publishes no tags. With `lsps2.enable = true`, the module
runs our fork, `packages.ldk-server`, at tag `tender-lsp-6-coins-2` (`31df35a` on
branch `wallet-0.3`, LDK 0.3), built with `experimental-lsps2-support`. The
flake packages only tagged revisions of the fork.

Both packages share one recipe and declare `passthru.tender-stack`
capabilities (`lsps2Service`, `lsps2Splice`, `lsps2FundingCoins`,
`lsps2RequireToken`, and `stateGeneration`). A package without
`passthru.tender-stack` counts as upstream (all booleans `false`,
`stateGeneration = 0`). `packages.ldk-server` at `tender-lsp-6-coins-2`
declares `stateGeneration = 6`; `packages.ldk-server-upstream` declares
`stateGeneration = 0`.

- `lsps2.enable` must match `package.passthru.tender-stack.lsps2Service`. A build
  with LSPS2 refuses a configuration lacking `[liquidity.lsps2_service]`,
  while a build without LSPS2 parses and silently ignores that section.
- When `lsps2.enable` is `false`, the config omits `[liquidity]`. A package
  declaring `lsps2Service` fails evaluation and tells existing LSPS2 nodes
  to set `lsps2.enable = true`. Defining any other `lsps2.*` option also
  fails evaluation, even at its default (`highestPrio` below
  `mkOptionDefault.priority`), telling existing LSPS2 nodes to set
  `lsps2.enable = true` or to remove the option if the node has never run
  the fork. Both assertions warn that switching an existing fork state
  directory to `packages.ldk-server-upstream` is untested and unsafe.
- Fork splice keys (`lsps2.inboundSpliceMinDepth` and
  `lsps2.existingClientBuys`) require both `lsps2Service` and `lsps2Splice`.
  A `null` `inboundSpliceMinDepth` omits the key (LDK default). A `null`
  `existingClientBuys` fails evaluation on a splice-capable package with
  `lsps2.enable = true`, because the fork requires `existing_client_buys`.
- `lsps2.requireTokenFile` loads a non-empty authentication token through
  `LoadCredential=` and exports `LDK_SERVER_LSPS2_REQUIRE_TOKEN` (refusing an
  empty file before exec). It requires `lsps2.enable = true` and
  `passthru.tender-stack.lsps2RequireToken = true`, and rejects unauthenticated
  LSPS2 clients while admitting clients presenting the token. Inferred from
  source (untested in VM), when set the fork mixes the token into the LSPS2
  `promise_secret` so rotating `requireTokenFile` and restarting invalidates
  unbought quotes immediately while already-accepted buys remain payable until
  their `valid_until`.
- `utxoPool.enable` renders `[wallet.utxo_split]` in `ldk-server-<network>.toml`,
  mints least-privilege `<ldk-network>/macaroons/utxo-split.macaroon`
  (`node:read`, `onchain:split`), and installs the hardened `DynamicUser`
  `tender-stack-utxo-pool-<network>.{service,timer}` (`utxoPool.interval`,
  default `5m`; `utxoPool.dryRun`, default `false`) loading only
  `utxo-split.macaroon` and `tls.crt` through `LoadCredential=` with
  `ConditionPathExists` on both files. It requires `lsps2.enable = true`,
  `passthru.tender-stack.lsps2FundingCoins = true`, explicit
  `utxoPool.targetUtxoSats` and `utxoPool.maxFeeRateSatPerVb`,
  `targetUtxoCount > minUtxoCount`, and `maxDailyFeeSats >= maxTotalFeeSats`.
  `utxoPool.allowSplitLastConfirmedCoin` defaults to `false` so steady-state
  splits preserve a separate confirmed anchor-reserve coin set (steady-state
  reserve-set preservation under `false` remains inferred from source, untested
  in VM).

Switching between `packages.ldk-server` and `packages.ldk-server-upstream`
remains unsupported, and downgrading between fork tags is unsupported.
Eval-time assertions block switching to upstream while an LSPS2 package or
any `lsps2.*` option remains configured, and reject fork builds without a
positive `stateGeneration` (bounded to `0..=999999999`) or upstream builds
with a non-zero `stateGeneration`. Overriding `src` with `overrideAttrs`
preserves `passthru.tender-stack.stateGeneration` unless also overridden. At
runtime, before `ldk-server` starts, `ldk-server-<network>-state-guard`
(`ExecStartPre`, running as `ldk-server-<network>`) maintains an atomic
`0600` marker at `/var/lib/ldk-server-<network>/.tender-stack-state-guard`
recording `flavour=fork|upstream` and `generation=<int>`, and fails closed
before launching `ldk-server` when:

- the marker path is a symlink, non-regular file, unreadable, oversized, or
  malformed (including `upstream` with a non-zero state generation or `fork`
  with state generation `0`);
- the marker's `flavour` differs from the configured package (`fork` to
  `upstream` or `upstream` to `fork`);
- both are `fork` and `configured_generation < recorded_generation`;
- the marker is absent (pre-marker state directory) and any inspected
  network subdirectory (`<ldk-network>`, `macaroons`, or `macaroons/roots`)
  exists as a symlink, non-directory, or without read/search permissions,
  or `<ldk-network>/ldk_node_data.sqlite` exists as a symlink or
  non-regular/unreadable file (refused for any configured package); or
- the marker is absent and unambiguous fork-only artifacts already exist
  (`<ldk-network>/macaroons/roots/utxo-split.toml`,
  `<ldk-network>/macaroons/utxo-split.macaroon`,
  `<ldk-network>/macaroons/.utxo-split-revoked` requiring `fork`
  `stateGeneration >= 6`, or `<ldk-network>/ldk_node_data.sqlite` carrying
  SQLite WAL header bytes `18..19 == 02 02` requiring `fork`
  `stateGeneration >= 4`) while the configured package is `upstream` or a
  fork build below that minimum state generation.

Fresh state directories, normal restarts with matching flavour and state
generation, forward fork upgrades (`configured_generation >=
recorded_generation`), and pre-marker upgrades onto a compatible build pass
and stamp the marker atomically. Pre-marker rollback-journal `(1, 1)`
databases without `utxo-split` artifacts remain indistinguishable between
upstream `fa329db` and `tender-lsp-3` until their first start stamps the
marker, so switching a pre-marker upstream `(1, 1)` node directly to the
fork stamps `flavour=fork` rather than refusing; deploy the guard under the
current profile first so the marker is stamped before any later change.
Pre-marker WAL `(2, 2)` databases without `utxo-split` artifacts
prove only `stateGeneration >= 4` and cannot distinguish `tender-lsp-4`,
`tender-lsp-5`, and `tender-lsp-6` (when `utxoPool` was never enabled)
until their first start stamps the marker. Rolling back to a NixOS system
generation built before `ldk-server-<network>-state-guard` existed runs a
unit without the guard.

To recover from an invalid or corrupt `.tender-stack-state-guard` marker
without weakening downgrade checks:

1. Find the newest build that ran on the state directory via
   `journalctl -u ldk-server-<network>.service | grep 'Starting ldk-server version'`
   (if the journal rotated, check your flake lock or deployment history).
2. Configure that exact build (or a newer fork build if it was the fork)
   and run `nixos-rebuild switch` (the unit stays failed until step 4 while
   the invalid marker remains).
3. Only after step 2, move the marker alone aside
   (`mv /var/lib/ldk-server-<network>/.tender-stack-state-guard /var/lib/ldk-server-<network>/.tender-stack-state-guard.invalid`).
   Without a marker, the guard falls back to the weaker pre-marker artifact
   checks, so step 2 must precede moving it aside.
4. Run `systemctl start ldk-server-<network>.service` so the guard writes a
   fresh marker. Never delete or restore an older copy of the database.

Rolling back from `tender-lsp-6-coins-2` to any build without
`onchain:split` (`tender-lsp-5`, `tender-lsp-3`, or upstream `fa329db`) is
unsupported; rolling back to `tender-lsp-5`, or from any node that has ever
had `utxoPool` enabled, is also untested. Inferred from source, once
`utxoPool.enable` has minted `utxo-split`, starting an older build would fail
startup unless `[wallet.utxo_split]` is removed from the config and
`<ldk-network>/macaroons/roots/utxo-split.toml` (plus any other macaroon root
granting `onchain:split`) and `<ldk-network>/macaroons/utxo-split.macaroon`
are deleted, because older builds reject unknown config fields and validate
stored macaroon permissions on load. Separately, older builds ignore
`LDK_SERVER_LSPS2_REQUIRE_TOKEN` rather than failing startup (only the Nix
`lsps2RequireToken` assertion stops deploying `requireTokenFile` onto them),
so rolling back removes LSPS2 token protection (inferred from source). Tracked
self-splits write `tx_type: None` and the SQLite schema stays at
`user_version = 3` (inferred from source). Re-upgrading after such a
downgrade (`tender-lsp-6-coins-2` -> `tender-lsp-5` -> `tender-lsp-6-coins-2`)
is unsafe (inferred from source) because `tender-lsp-5` ignores `wallet-0.3`'s
`input_owners` and `prepared_onchain_txs` stores, which can reload stale lock
owners on re-upgrade. On a cleanly stopped regtest node with an ordinary funded channel,
`utxoPool` never enabled, and no pending operations, three transitions
preserve node identity,
channels, and balances, and complete a subsequent payment: `tender-lsp-6-coins-2`
(`31df35a`, WAL `(2, 2)`) to upstream `fa329db` (which keeps the `(2, 2)`
WAL header without LSPS2, startup durability checks, or lazy-removal
batching), upstream `fa329db` (rollback `(1, 1)`) to `tender-lsp-6-coins-2` (which
switches the database to WAL `(2, 2)` in place), and downgrading
`tender-lsp-6-coins-2` to `tender-lsp-3` (`3c4a656`, which keeps the `(2, 2)` WAL
header without startup durability checks or lazy-removal batching). Forward
upgrades on a node with a spliced JIT channel, an ordinary channel, and no
pending operations preserve channels, balances, and forwarding for
`tender-lsp-2` to `tender-lsp-3`, `tender-lsp-3` to `tender-lsp-4`,
`tender-lsp-3` to `tender-lsp-5`, and `tender-lsp-3` to
`tender-lsp-6-coins-2`. Direct `tender-lsp-5` to `tender-lsp-6-coins-2`
upgrades, switches or downgrades carrying LSPS2 JIT channels, `utxoPool`
macaroons, or pending operations, and all other downgrades remain untested.

## Funds safety, reserves, and closures

The LSP opens and splices only with confirmed coins. The node also plans and
quotes LSPS2 buys against confirmed unlocked coins. Holding several UTXOs lets
the node serve several buys per block; `[wallet.utxo_split]` (via
`utxoPool.enable`) configures server-side policy for internal self-splits via
`SplitUtxos`, mints least-privilege `<ldk-network>/macaroons/utxo-split.macaroon`
(`node:read` and `onchain:split`, which denies `onchain-send`), and schedules
`tender-stack-utxo-pool-<network>.{service,timer}` to call
`tender-stack utxo-pool` without access to `keys_mnemonic` or `admin.macaroon`.
Self-splits enforce server-side output size, coin count, per-tx fee rate and
total fee caps (client caps above server policy are rejected), the
persisted rolling 24-hour fee budget (`maxDailyFeeSats`), confirmed-only
inputs, and at most one tracked pending split at a time
(`PendingSplitInFlight`), while revoking the least-privilege `utxo-split` root
removes `utxo-split.macaroon` and writes `.utxo-split-revoked` so restarts do
not re-mint it until the marker is removed. Refusal of automatic RBF on tracked
splits and name-collision handling (if an operator already created a root named
`utxo-split` with different permissions, startup logs an error, removes any
stale `utxo-split.macaroon`, and skips minting without stopping live channels)
remain inferred from source (untested in VM).

- `zeroFeeCommitments` defaults to `true` (`enable_zero_fee_commitments`).
  Peers supporting zero-fee commitments negotiate v3 commitments with 0 fee
  and a 0-sat P2A output. Peers without support, such as LND, fall back to
  anchor channels.
- Each anchor channel holds an uncapped 25,000 sat wallet reserve
  (`anchor_per_channel_reserve_sats = 25,000`).
- On force-close, the node broadcasts a zero-fee commitment through
  `submitpackage` with a CPFP child funded from confirmed wallet coins. With
  no confirmed wallet coins, the node broadcasts nothing for that commitment.
- After force-close, the node sweeps its output once the peer's
  `to_self_delay` expires (144 blocks by default on an `ldk-node` client,
  capped at `maxClientToSelfDelay` on LSPS2 channels). Confirmed closure
  sweeps stay in `pending_balances_from_channel_closures` for 4,037 blocks
  (`PRUNE_DELAY_BLOCKS`).
- Splice transactions put a small excess on the funding side. LDK computes
  added value as inputs minus outputs (including change) minus LDK's fee,
  while `ldk-node` sizes change from BDK's fee. At LDK's `253 sat/kWU`
  floor, LDK subtracts 1 WU per input for low-R signatures and rounds up
  once, while BDK keeps that weight unit and rounds up three parts
  separately. That adds +2 sat for one input with change, and +3 sat is
  inferred for four P2WPKH inputs. Higher feerates are inferred to add 1 WU
  per input at feerate plus under 3 sat of rounding (about 50 sat at 100
  sat/vB for one input, plus 25 sat per extra input), and dust change under
  294 sat leaves `< 294 sat + change output fee` in the channel (inferred).

## LSPS2 JIT open and splice-in invariants

### Channel opening, splicing, and fee schedule

The first caller is an `ldk-node` client that discovers LSPS2 through LSPS0
(`lsps0.list_protocols` returning `[2]`). Its first receive opens one
channel to the LSP, and later receives grow that channel by splicing.

- For a payment `P` within `[minPaymentSizeMsat, maxPaymentSizeMsat]`, the
  client receives a JIT invoice whose sole route hint is the LSP whenever the
  LSP's confirmed unlocked coins, reserve floor, per-peer reservation caps,
  and unestablished-peer caps can fund the buy. A peer counts as established
  when it has a ready, non-shutting-down channel and either a persisted
  fee-bearing forward (`skimmed_fee_msat > 0`) or a confirmed client-funded
  channel (zero-fee terms never mark a peer established through forwarding
  alone). Per-peer active reservations are capped at 1 for an unestablished
  peer and 3 for an established or token-authenticated peer (inferred from
  source, untested in VM). Without `lsps2.requireTokenFile` set, once at least
  one established LSPS2 channel exists, unestablished peers are also capped at
  `floor(n_total / 4)` confirmed coins and `floor(s_total / 4)` sats of the
  pool: with 1 to 3 confirmed coins that quota is 0 and new peers receive an
  empty menu until the pool holds at least 4 confirmed coins or
  `lsps2.requireTokenFile` is set (token-authenticated pools exempt peers from
  the unestablished cap; exemption inferred from source, untested in VM).
  `lsps2.get_info` dynamically lowers `max_payment_size_msat`
  (quantised downward in power-of-two steps from the configured maximum) or
  returns an empty `opening_fee_params_menu` (`[]`) when no confirmed coin
  fits. `lsps2.buy` pins concrete confirmed coins per reservation for up to
  600 s while unpaid (`DEFAULT_BUY_RESERVATION_TTL`; after 600 s the invoice
  remains payable until `valid_until` without pinned coins, inferred from
  source, untested in VM), excludes pinned coins at spend time from sibling
  LSPS2 opens and splices, and rejects unfunded or over-cap buys before
  invoice creation with bLIP-50 `001 Client rejected` (`code = 1`, omitting
  `data` on the wire). Payments outside the quoted range receive no invoice.
- The opening fee is `max(minOpeningFeeMsat, div_ceil(P * openingFeePpm,
  1_000_000))` msat.
- Let `A` be `P` minus the opening fee, and let the provisioned channel
  amount be `⌊A × (1 + overProvisioningPpm / 10⁶) / 1000⌋` sat. With no
  channel to the client, the LSP opens a zero-confirmation channel of that
  size and forwards `A`. With an eligible existing channel, the LSP splices
  that same amount of its own coins into the channel, sends `splice_locked`
  at once, and forwards `A` only once the client sends its own
  `splice_locked` at the client's `inbound_splice_min_depth`.
- The module defaults `client_trusts_lsp = false`, `advertise_service =
  false` (no token required), and `existing_client_buys = "splice_or_fail"`
  so a client keeps one channel. Under `"splice_or_fail"`, buys with a
  non-shutting-down channel splice into it or fail back. The module also
  accepts `"splice_or_open"` (splices when possible and opens a parallel
  channel only as fallback) and `"open"` (never splices). Both the module
  and binary reject `"splice_or_fail"` with `client_trusts_lsp = true`,
  because no buy can be spliced, and the assertion recommends
  `"splice_or_open"` or `"open"` when `clientTrustsLsp` is `true`.
- Keep the opening fee, including any minimum, below 2% of every quoted
  payment so clients with a 2% cap accept quotes. Set `openingFeePpm <
  20000`, keep `minOpeningFeeMsat` below 2% of `minPaymentSizeMsat`, and
  set `minPaymentSizeMsat >= 1000000` so 1 msat ceiling rounding cannot
  reach 2% (not enforced by the module).
- At channel open, the client requires the LSP to keep a 1,000 sat reserve
  on the LSP's side (after a splice the reserve is `max(1%, dust limit)`),
  which raises the `1,010,102` msat minimum payment question under Open
  questions.

### Splice depth, RBF, queuing, and HTLC caps

- The LSP splices a buy only into a channel whose outbound splice depth is
  `0`. For LSPS2 client channels, the fork sets constant outbound depth `0`
  (hardcoded, with no configuration key), `inbound_splice_min_depth`, and
  `contribute_only_to_own_splices` at open and on startup for existing
  channels. It ranks channels with a negotiated splice below those without.
  A buy fails back (under `splice_or_fail`, or opens a parallel channel
  under `splice_or_open`) on a client-opened or operator-opened channel
  whose outbound depth is not `0`.
- LSP-only splices on client channels lock at 0 confirmations. The LSP sends
  `splice_locked` at once, so `rust-lightning` refuses RBF on LSP-only
  splices both to initiate (and an LDK peer refuses after receiving
  `splice_locked`) and on a peer's raw `tx_init_rbf` request (the raw wire
  request is inferred from source and untested).
- Any splice the client adds inputs or outputs to (client-only or
  dual-funded, including client splice-outs) locks on the LSP's side at
  `inbound_splice_min_depth`, which defaults to `1` and must remain `>= 1`.
  The module does not enforce this floor, and dual-funded splices remain
  inferred from source and untested. Above `0`, the LSP accepts client RBF,
  and the client may initiate RBF if its own depth is above `0`, until
  either side sends `splice_locked` or a candidate confirms.
- At `inbound_splice_min_depth = 0`, `rust-lightning` refuses RBF on
  client-only splices, so clients cannot fee-bump their own deposits and
  sends. Because `rust-lightning` sends `require_confirmed_inputs: None` in
  `splice_init` and `splice_ack`, a client adding unconfirmed inputs at
  depth `0` could double-spend them after both sides lock and void the
  active splice, whereas depth `1` narrows that risk to a confirming-block
  reorg (both inferred from source and untested).
- The module omits `contribute_only_to_own_splices` so the build default
  `true` applies on the LSP. A JIT buy arriving while a client-only splice
  is pending at the LSP's `inbound_splice_min_depth = 1` is deferred by the
  LSPS2 service (`InvalidState`: channel already has a negotiated splice)
  and splices in once the pending splice locks. Lower-level `rust-lightning`
  queuing (`WaitingOnLock`) for a non-RBFable contribution, failure on
  reused pending inputs or outputs, a dual-funded splice becoming an RBF
  instead (feerate check untraced), and an under-funded client splice
  stalling a deferred buy remain inferred from source and untested.
- An `ldk-node` client sets `min_final_cltv_expiry_delta` to 44 blocks (42
  plus bLIP-52's +2 margin), enforces all 44 blocks on received payments,
  and adds nothing for splice depth, so the +2 margin absorbs nothing and
  only payer CLTV padding absorbs blocks mined before `splice_locked`
  (inferred). Against a remote LND peer of unknown version, routed CLTV
  padding did not cover a 6-block splice wait (LDK's default
  `inbound_splice_min_depth = 6`) against those 44 blocks (inferred from a
  6-block failure versus a 0-block success where +2 was not exercised). When
  blocks exceed padding, the LSP splices in and holds the HTLC, and the
  client rejects it with `IncorrectPaymentDetails` (inferred CLTV check)
  while spliced coins stay on the LSP's side. From `tender-lsp-3`'s
  `ldk-node` onward, a client trusting the LSP for zero-conf channels with
  unset depths locks LSP splices at 0 confirmations and avoids this wait.
- When `A` fits the counterparty's advertised `max_htlc_value_in_flight_msat`
  cap, the LSP splices (or waits via `WaitFor` if only in-flight HTLCs
  temporarily block it). Inferred from source (untested in VM), pre-signing
  deferrals and peer stalls (`WaitFor`,
  offline clients, awaiting `accept_channel` or `funding_signed`, and
  pre-signing splices awaiting `splice_ack` or `tx_complete`) are bounded at
  120 s so a stalled or offline peer cannot hold confirmed funding coins
  indefinitely: at 120 s, buys waiting on a client's negotiated splice to
  confirm release only their soft coin pin (preserving the client-splice
  deferral contract above), while other stalled or offline buys fail back with
  `TemporaryChannelFailure` and free their coins. Once `ldk-node` signs a
  splice (`funding_transaction_signed`), withheld `commitment_signed` or
  `tx_signatures` can no longer be cancelled at 120 s; exposure stays bounded
  by per-peer and unestablished caps (defined above) and is surfaced via
  `oldest_signed_unnegotiated_splice_age_secs`
  (`tender_stack_lsps2_signed_splice_age_secs`, inferred from source). When `A` exceeds the
  advertised cap itself, the LSP
  does not splice and falls back (`splice_or_fail` fails the buy back;
  `splice_or_open` opens a parallel channel). A client on the fork's
  `rust-lightning` (`tender-lsp-2` or later) at the 100% unannounced default
  advertises `u64::MAX`, capped by each funding's value, so each splice
  raises what the channel carries. Below 100%, the cap stays a share of the
  opening value. Channels opened before `rust-lightning` commit `b0f7f31e`
  (including `tender-lsp-1`), or with clients lacking that change, keep
  their stored opening cap.

### Buy funding logs

Each LSPS2 buy emits one `Info` log line in two cases.

- On `served`, the line reports needed sats and remaining confirmed unlocked
  coins (total, count, and largest, excluding immature coinbase). The `open`
  path logs after locking inputs and before recording funding facts and
  handing the transaction to LDK. The `splice` path logs at
  `funding_contributed` before negotiation completes (both timings inferred
  from source).
- On `failed for coins`, the line adds unconfirmed internal change and the
  anchor reserve (current plus the new channel's reserve on `open`
  pre-checks, or current reserve on `open` funding-generation failure and on
  `splice`). Reserve shortfalls caught earlier during paid-promotion
  admission fail back before reaching `open` or `splice` (logging
  `Failing LSPS2 buy ... back on paid promotion: InsufficientSpendableReserve`).
  For `open` and `splice`, the `failed for coins` branches remain inferred
  from source when funding-aware quote and admission checks gate earlier.

## SQLite durability, persistence, and admin access

State lives in `/var/lib/ldk-server-<network>` (mode `0700`). Inside it,
LDK stores network data under `<ldk-network>/`, where `<ldk-network>` equals
`<network>` except on `mutinynet` (which maps to `signet`, so the database is
`/var/lib/ldk-server-mutinynet/signet/ldk_node_data.sqlite`). The directory
holds `<ldk-network>/ldk_node_data.sqlite`, `tls.crt`, `tls.key`,
`<ldk-network>/macaroons/admin.macaroon` (mode `0400`), and `keys_mnemonic`
(mode `0600` on first start, seed words never logged, path logged once).

- **Fork-only SQLite durability (`packages.ldk-server`, `sqlite-thin`):**
  The filesystem must support shared-memory `mmap` for SQLite's `-shm`
  sidecar. `<ldk-network>/ldk_node_data.sqlite` runs with `journal_mode=wal`
  and `synchronous=FULL` (durable across abrupt power loss), creating `-wal`
  and `-shm` sidecars and upgrading an existing `DELETE`-mode database in
  place. Startup verifies both effective pragmas before migrations. Fallback
  from `WAL` or `synchronous=FULL`
  (`BuildError::KVStoreDurabilityModeUnsupported`) or `-shm` map failure
  (`BuildError::KVStoreSetupFailed`) exits `255` (inferred from source,
  untested). Upstream `packages.ldk-server-upstream` uses `rusqlite` without
  explicit WAL/`synchronous=FULL` pragma checks or lazy-removal batching.
- **SQLite lock timeout (both builds):** If another process holds a
  conflicting lock on `ldk_node_data.sqlite` at start (including on the
  fork's `DELETE` to `WAL` switch), SQLite waits the 5 s busy timeout
  (`sqlite-thin` on the fork, inferred to cover `journal_mode=wal`;
  `rusqlite 0.31.0` on upstream), fails with `database is locked`, and
  exits `255`, with systemd retrying every 30 s (`Restart=always`,
  `RestartSec=30`; the 5 s timeout and 30 s cadence durations,
  `DELETE`-to-`WAL` lock contention, and upstream `rusqlite` remain
  inferred).
- **Monitor updates and fork-only lazy removal:** Both builds run
  `MonitorUpdatingPersisterAsync` (writing a full channel monitor every 100
  updates, `PERSISTER_MAX_PENDING_UPDATES = 100`). Only the fork batches
  superseded updates into a lazy-removal queue (`SqliteStore` deletes each
  batch in one background SQLite transaction and queues concurrent removals
  for the next batch — batching and queueing inferred from source, untested;
  on clean stop, any active batch finishes, queued removals drop, and
  closing the last connection passively checkpoints and unlinks `-wal` and
  `-shm`). Upstream's `SqliteStore::remove` ignores `_lazy`.
- Never restore `/var/lib/ldk-server-<network>` from a snapshot older than
  the latest channel update, and never restore
  `<ldk-network>/ldk_node_data.sqlite` without any `-wal` or hot `-journal`
  sidecar present alongside it (a database in WAL mode keeps creating `-wal`
  even if later opened by upstream or `tender-lsp-3`; hot `-journal`
  behaviour on rollback-mode databases is inferred). A stale snapshot or a lost `-wal` can roll back
  channel state, so a force-close broadcasts a revoked commitment and the
  peer claims all channel funds by penalty. A lost `-wal` or hot `-journal`
  can also corrupt the database. Stop the node, and delete the existing
  `-wal`, `-shm`, and `-journal` only when replacing the database, before
  copying the snapshot in. A pre-upgrade copy (taken after a clean stop
  with neither `-wal` nor `-journal` present, or as an atomic copy of the
  database and its sidecars, or with SQLite's online backup API) is safe to
  restore only while no channel has updated since.
- Export `keys_mnemonic` once off-machine with
  `ldk-server-export-seed-<network>` piped to encryption under
  `set -o pipefail` (or redirected under `umask 077`) and verify it decrypts
  to 24 words. The wrapper requires root (exit `1`), rejects arguments (exit
  `2`), refuses terminal stdout (exit `1`), scrubs the environment, and
  drops privileges with `runuser`. No channel-state backup helper ships.
  Losing the state directory leaves only identity and on-chain funds
  recoverable from `keys_mnemonic`, so only peers can close lost channels
  (inferred). Core dumps are disabled (`LimitCORE=0`), `/run` and `/dev`
  submounts are not writable, and local resolver socket directories stay
  unmasked so the node resolves peer addresses.
- The gRPC admin API binds only to `127.0.0.1` (`grpc.port`). The admin
  macaroon (mode `0400`, readable by the node user and root) grants full
  control, and `ldk-server-cli-<network>` runs as root (dropping privileges)
  or `ldk-server-<network>`, rejecting other users with exit `1`.
- `tls.crt` and `tls.key` are self-signed and generated only when missing.
  When `grpc.tlsHosts` is non-empty and `tls.crt` exists,
  `ldk-server-<network>-tls-check` verifies every host as a whole SAN token
  before start. Adding a host fails start until the operator stops the unit,
  deletes `tls.crt` and `tls.key`, and starts it again. Removing a host
  passes and leaves the old SAN.

## Bitcoind, gossip, and listeners

- Live P2P gossip is the default (`rgsServerUrl = null`). It requires an
  unpruned `bitcoind` because gossip verification reads historical funding
  blocks, and it adds `getblockhash` and `gettxout` to the 11 base RPC
  calls. Setting `rgsServerUrl` switches graph sync to RGS, disables P2P
  gossip relay, omits `getblockhash` and `gettxout`, and drops the local
  `prune` assertion, though a node offline longer than `bitcoind`'s prune
  window still cannot catch up from pruned blocks (inferred).
- Without `alias`, the node announces neither itself nor any channel.
  `announcementAddresses` defaults to `[]` so `bindAddress` never leaks into
  gossip, requires `alias`, allows at most one DNS hostname (BOLT #7 forbids
  more than one `type 5` DNS hostname, excluding IPv4, IPv6, and v3
  `.onion`), and rejects `_`, port `0`, and numeric-TLD hostnames.
- The node authenticates to `bitcoind` (v29 or newer) with a per-user HTTP
  Basic Auth password loaded through systemd `LoadCredential=`, refuses to
  start if empty, and exports it only in `LDK_SERVER_BITCOIND_RPC_PASSWORD`.
  With both `bitcoind.remote` and `rpc.passwordFile` unset,
  `ldk-server-<network>-rpc-password.service` generates a 32-byte random hex
  password once (mode `0600` in a `0700` `StateDirectory`). Both units read
  the file only at start, so rotating or regenerating it requires restarting
  both (a running node stays up blind to the chain if only `bitcoind`
  restarts, inferred). A missing password file fails start with status `243`
  (`CREDENTIALS`) and retries every 30 s, and a local `bitcoind` started
  without the file must restart once it appears. Deleting the auto-generated
  file leaves the `RemainAfterExit=true` generator active, so restarts fail
  with status `243` until both the generator and `bitcoind-<network>`
  restart (inferred). On generator failure, `bitcoind` still starts
  (`WantedBy=`) while `ldk-server` hits a `Requires=` failure that
  `Restart=always` does not retry (inferred). To recover, fix the path, run
  `systemctl reset-failed ldk-server-<network>-rpc-password` if needed,
  start the generator, restart `bitcoind-<network>`, and start
  `ldk-server-<network>`.
- With `bitcoind.remote` set, the module omits local `bitcoind` wiring and
  the local `prune` assertion, and requires an explicit `rpc.passwordFile`
  and an IPv4 address (vendored `bitreq 0.3.8` breaks on IPv6). The remote
  `bitcoind` must whitelist the node's RPC calls and must be unpruned when
  `rgsServerUrl` is unset. Use a remote `bitcoind` only over a trusted
  private link because HTTP Basic Auth is cleartext. The node survives local
  `bitcoind` restarts and resumes syncing, and retries every 30 s if
  `bitcoind` is unreachable at start (inferred).
- P2P listens on `bindAddress` (default `127.0.0.1`) using plain Noise over
  TCP and opens `port` only on `firewall.interfaces`. Default P2P (`39735`,
  `49735`, `59735`) and gRPC (`33536`, `43536`, `53536`) ports overlap
  Linux's default ephemeral range (`32768-60999`); `nix/reserved-ports.nix`
  reserves every enabled service's unprivileged listening ports in
  `net.ipv4.ip_local_reserved_ports` by default (opt out via
  `services.tender-stack.reservedPorts.enable = false` or override the ports or
  sysctl directly).

## Rejected alternatives

- A separate module option naming the build flavour (fork or upstream). That
  claim could drift from `package`, whereas `passthru.tender-stack` travels with the
  derivation through `override` and `overrideAttrs`.
- A NixOS opt-out option bypassing `ldk-server-<network>-state-guard`.
  Leaving such an option enabled in a host configuration would permanently
  disable downgrade and flavour-switch protection on later deployments.
  Safe recovery is reverting the package configuration to a matching or
  newer build, or closing all channels and sweeping funds before starting a
  fresh state directory.
- Upstream LDK Server for the LSP. Its `ldk-node` opens a new channel for
  each JIT buy and has no LSPS2 splice-in.
- PostgreSQL storage. `ldk-node`'s PostgreSQL store holds an exclusive lease
  and panics when lease renewal fails, so every PostgreSQL restart aborts
  the node. A stale backup also creates the revoked-state penalty hazard.
- `bitcoind` cookie authentication. It relies on a local Unix group and
  rotates on every `bitcoind` start, while an `rpc.users` password works
  across container or VM boundaries and limits RPC calls.
- Esplora as the chain source. It adds another server that must submit v3
  packages for zero-fee commitments. This build also has no Electrum source.

## Open questions

- Whether a payment below `1,010,102` msat fails at the channel, as the
  client's 1,000 sat reserve on the LSP's side implies (inferred from
  `rust-lightning`, see `specs/upstream-evidence.md`). `1,010,102` msat is
  known sufficient, not necessary.
