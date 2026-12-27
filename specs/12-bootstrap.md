# Spec 12: lsp bootstrap

## Motivation

A deployment that has booted is not yet ready: its chain has to sync, its
seed has to be backed up, its wallet has to be funded and its channels
opened. `lsp bootstrap` takes a host through those steps with one command
that can be run any number of times, and stops where only the operator can
act.

Rejected:
- A systemd service or timer that opens channels: it would spend on-chain
  funds with nobody watching the outcome.
- A script around `ldk-server-cli`: an open whose answer is lost has to be
  remembered, or the next run opens a second channel.

## Behaviour

### Invocation

`lsp bootstrap` is a subcommand of `lsp` (spec 11). It reads the manifest
named by `--manifest`, else by `LSP_BOOTSTRAP_MANIFEST`, else
`/etc/lsp/bootstrap.json`, which `nixosModules.deployment` writes for the
host. It runs as root.

`--once`, the default, makes one pass. `--watch` repeats it every
`--interval` seconds (15, or 1 to 3600) while the pause is one that time or
a deposit resolves, and otherwise exits with it. `--help` lists the flags.

The exit status is 0 when ready, 10 when paused, 1 for a runtime, lock or
state error and 2 for a command line that cannot be read or a flag the state
does not allow.

With `--json` each report is one line holding `ok`, `status` (`ready` or
`paused`), `profile`, `network`, `node_id`, `stages`, `pause` (with `reason`
and `stage`), `peers`, `balances`, `lsps2`, `unverified` and `next_steps`.
An error is `ok: false`, `status: "error"`, `error_kind` (`usage`,
`runtime`, `lock_busy` or `corrupt_state`) and `errors`, objects with `code`
and `message`. `--watch` prints a line when the pause or a peer's state
changes, and flushes each one. Block heights moving during a sync do not
count as a change.

### Stages

A pass checks `sync`, `seed`, `channels` and `fund` in that order, then
`verify`, and stops at the first that pauses. `wallet-backend` has `sync`
alone, and only `full-lsp` has `verify`.

- **`sync`**: `lsp status --json --check` finds every unit healthy, among them the
  node's on a node profile; `bitcoind` is out of initial block download with
  as many blocks as headers; and the node's best block is within one of
  `bitcoind`'s. A `bitcoind` or node query that fails here pauses with the
  failure.
- **`seed`**: the operator has run with `--confirm-seed-backup`, which is
  recorded before the first pass, so it works while the chain syncs.
  `lsp bootstrap` never reads the seed.
- **`channels`**: looks at outbound channels alone. A declared peer's channel
  with a funding output is recorded as opened. A declared peer with channels
  is ready when one of them is ready with a confirmation, is usable and, where
  the peer is announced, is announced with six, and none is closing; its other
  channels hold nothing up. No other open starts while a declared peer with
  channels is not ready, or while a channel to a recorded peer since removed
  from the file is not ready with a confirmation.
- **`fund`**: the spendable balance covers, for every unopened peer, its
  capacity, `--fee-buffer-sats` (2,000, or 1 to 10,000,000) and 25,000 sat of
  anchor reserve. Short of that it pauses with a deposit address, which it
  saves before printing and shows again until the wallet is funded. Then it
  connects to the first unopened peer in file order and opens one channel.
- **`verify`**: reports the node id, the LSPS2 terms and
  `lsps2_ceiling_sats`, the largest channel one JIT open takes from the
  wallet, beside the spendable balance. It lists `lsps2_jit_open` and
  `inbound_liquidity` as not verified.

Where several peers hold up `channels`, the pause reported is the first of:
closing, awaiting confirmations, announced peer with an unannounced channel,
awaiting six confirmations, offline, below the peer's minimum, rejected,
failed, timed out, outcome unknown, previously closed.

### Opening

Each declared peer has one recorded state. An attempt is saved before
`open-channel` runs, and the connection is made before that, so a peer that
is offline is never left as an attempt.

| What `open-channel --wait` did | State | Pause |
| ------------------------------ | ----- | ----- |
| Broadcast the funding transaction | opened | awaiting confirmations |
| Peer's rejection states a minimum | blocked, with the minimum | below the peer's minimum |
| Peer rejected it otherwise | rejected | rejected |
| Our side failed the channel, or the server refused the request | failed | open failed |
| Insufficient funds | unopened, with a higher balance to wait for | awaiting funds |
| Peer disconnected before the open | unopened | connection failed |
| Initiated and not resolved in time | timed out | open timed out |
| Anything else | attempting | outcome unknown |

A peer's minimum is read from the text the peer sent, never from our side's,
in the wording of LND, CLN or LDK, and before the text is cut to the 256
printable characters that are kept. The peer stays blocked while its
`capacity_sats` is at or below the refused capacity, or below the stated
minimum.

A recorded open is never repeated by itself: a peer that is blocked,
rejected, failed, timed out, unknown or whose channel is gone waits for the
operator. `--retry-peer` returns a declared peer that is attempting, blocked,
rejected, failed or timed out to unopened. `--reopen-peer` does so for an
opened peer with no outbound channel left, live or closing. Both apply once,
before the first pass, all of them or none.

A connection that fails, or closes before the open, exits 1 under `--once`.
`--watch` retries it three times and then exits 1.

## Boundaries

- It runs `lsp status`, `bitcoin-cli-<net>` and `ldk-server-cli-<net>`, and
  names `ldk-server-export-seed-<net>` to the operator without running it.
- The host holds the progress: `/var/lib/lsp-bootstrap/<net>` (0700), with
  `state.json` (0600) and `lock`. It holds no secret.
- It never closes a channel, sends funds other than by opening a declared
  peer's channel, or changes a service's configuration.
- The manifest states the peers, the terms and the commands. A changed
  `lsp.toml` takes effect when the host is rebuilt.
- What a peer accepts is the peer's: `min_channel_sats` in `lsp.toml` only
  refuses a capacity at build time.

## Failure modes

- Two runs at once: the second exits 1 (`lock_busy`).
- A `state.json` that cannot be read, or has another version, exits 1
  (`corrupt_state`) and is left alone. Deleting it forgets which peers were
  attempted or opened; a funded channel is found again from the node.
- A state directory, lock, state file or temporary that is a symlink exits 1
  and is not followed.
- A killed run leaves the state saved before its last step. One killed during
  an open leaves the peer attempting, which a later run resolves from the
  node's channels or reports as unknown.
- A lost answer from the server leaves an open that may still fund. It is
  reported as unknown, and `--retry-peer` before the channel is listed can
  open a second one.
- A command past its deadline (30 s, or 90 s for an open) is killed. Killing
  the `ldk-server-cli-<net>` wrapper may leave the client it started running
  until its own wait ends (inference: no test shows it).
- A node restored from its seed onto a fresh host has no state file, so the
  operator confirms the backup again.

## Constraints

- The `lsp-bootstrap` crate has no dependency outside `tools/`; the `lsp`
  front end over it depends on `clap`.
- `ldk-server-cli` is read at the fork's and upstream's pinned revisions;
  another revision may print other JSON or other errors.

## Evidence

Checked 2026-12-27 against ldk-server `7da514d196ef`:

- `open-channel --wait` exits 0 when the funding transaction is broadcast, 1
  on a request or stream error, 2 when the open fails and 3 on its timeout,
  and prints `Channel open initiated: <user_channel_id>` to stderr once the
  server has answered: `ldk-server-cli/src/open_channel_wait.rs:21-88`,
  `src/event_wait.rs:17-18`.
- A server error prints as `Error (<kind>): <message>`, exit 1:
  `ldk-server-cli/src/main.rs:1874-1884`. `ConnectionFailed` and
  `InsufficientFunds` are of the kind `Lightning Error`:
  `ldk-server/src/api/error.rs:108-128`.
- The event and `list-channels` print enums as integers, and the event's
  details as one object named after the variant, such as
  `reason.details.counterparty_force_closed.peer_msg`:
  `ldk-server-grpc/src/events.rs:99-151`, `src/types.rs:795`. A channel's
  `funding_txo` is `{txid, vout}`, the event's a string.
- `ChannelShutdownState` is 1 for a channel not shutting down and 2 or more
  while it closes: `ldk-server-grpc/src/types.rs:1731-1743`.

Checked 2026-12-27 against ldk-node `04b9ad35a2a2`, which that ldk-server
pins:

- `Network connection closed.` and `The available funds are insufficient to
  complete the given operation.`: `src/error.rs:172` and `:235-236`.
- `open_channel` connects and checks funds before `create_channel`, and
  answers only after it: `src/lib.rs:1539-1670`. So an answer that is lost
  says nothing about the channel.
- Each anchor channel holds 25,000 sat of reserve, with no cap:
  `src/config.rs:40`, `src/lib.rs:3507-3524`.
- A JIT open's channel is the amount forwarded plus the over-provisioning:
  `jit_liquidity_sats`, `src/liquidity/service/lsps2.rs:1844-1848`.

Checked 2026-12-27 for a peer's rejection:

- LDK: `Funding satoshis (<X>) is less than the user specified limit (<Y>)`:
  `lightning/src/ln/channel.rs:4386-4391` at rust-lightning `8653ce2e17a3`.
- LND: `chan size of %v is below min chan size of %v`, amounts written as
  `0.00020000 BTC` or `1 BTC`: `lnwallet/errors.go:138-143` and
  `funding/manager.go:1523` at `v0.19.3-beta`, `Amount.Format` in
  btcd `btcutil/v1.1.5`.
- CLN: `channel capacity with funding …, channel capacity is <X>sat, which is
  below <Y>sat`, where `<Y>` is a minimum of usable capacity:
  `openingd/common.c` and `fmt_amount_sat` in `common/amount.c` at `v25.12`.
- `trust_own_funding_0conf` defaults to true, so a channel can be ready with
  no confirmation: `lightning/src/util/config.rs:412` at `8653ce2e17a3`.

Checked 2026-12-27 in this repository:

- The unit tests of `tools/lsp-bootstrap` run every row of the table above
  through the pass that sees it and the next one, and
  `tools/lsp/tests/bootstrap.rs` runs the built program against stand-ins
  for the host's commands.
- `tests/deployment-assertions.nix` has the built program read the manifest
  Nix writes.
- `tests/bootstrap.nix` runs the installed program on regtest: a `full-lsp`
  from initial block download through two announced opens, one at a time,
  to ready, a rerun and a closed channel, and a `wallet-backend` to ready.
  It reaches no rejection, timeout or unknown outcome.
- An LDK peer asks for 6 confirmations before `channel_ready`
  (`lightning/src/util/config.rs:270` at `8653ce2e17a3`), so its announced
  channel awaits confirmations until then, as that test shows. The wait for
  six confirmations on a ready channel takes a peer that asks for fewer, and
  no VM test reaches it.

## Open questions

None.
