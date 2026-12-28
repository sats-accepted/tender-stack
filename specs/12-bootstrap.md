# Spec 12: lsp bootstrap

## Motivation

A deployment that has booted is not yet ready. Its chain has to sync, its
seed has to be backed up, its wallet has to be funded, and its channels have
to be opened. `lsp bootstrap` takes a host through those steps with one
command. You can run it any number of times, and it stops where only the
operator can act.

Rejected:
- A systemd service or timer that opens channels. It would spend on-chain
  funds with nobody watching the outcome.
- A script around `ldk-server-cli`. If the answer to an open is lost, the
  open has to be remembered, or the next run opens a second channel.

## Behaviour

### Invocation

`lsp bootstrap` is a subcommand of `lsp` (spec 11). It reads the manifest
named by `--manifest`, else by `LSP_BOOTSTRAP_MANIFEST`, else
`/etc/lsp/bootstrap.json`, which `nixosModules.deployment` writes for the
host. It runs as root.

`--once`, the default, makes one pass. `--watch` repeats the pass every
`--interval` seconds (default 15, from 1 to 3600) as long as time or a
deposit can resolve the pause. On any other pause, it exits with that pause.
`--help` lists the flags.

The exit status is one of these:

- 0 when ready.
- 10 when paused.
- 1 for a runtime, lock, or state error.
- 2 for a command line that cannot be read, or a flag that the state does not
  allow.

With `--json`, each report is one line that holds `ok`, `status` (`ready` or
`paused`), `profile`, `network`, `node_id`, `stages`, `pause` (with `reason`
and `stage`), `peers`, `balances`, `lsps2`, `unverified`, and `next_steps`.
An error report has `ok: false`, `status: "error"`, `error_kind` (`usage`,
`runtime`, `lock_busy`, or `corrupt_state`), and `errors`. Each entry in
`errors` is an object with `code` and `message`. `--watch` prints a line when
the pause or a peer's state changes, and flushes each line. Block heights that
move during a sync do not count as a change.

### Stages

A pass checks `sync`, `seed`, `channels`, and `fund` in that order, then
`verify`. It stops at the first stage that pauses. `wallet-backend` has only
`sync`, and only `full-lsp` has `verify`.

- **`sync`** passes when all of these hold:
  - `lsp status --json --check` finds every unit healthy. On a node profile,
    that includes the node's unit.
  - `bitcoind` is out of initial block download, with as many blocks as
    headers.
  - The node's best block is within one of `bitcoind`'s.

  A `bitcoind` or node query that fails in this stage pauses with the failure.
- **`seed`** passes once the operator has run with `--confirm-seed-backup`.
  The confirmation is recorded before the first pass, so it works while the
  chain syncs. `lsp bootstrap` never reads the seed.
- **`channels`** looks only at outbound channels. A declared peer's channel
  that has a funding output is recorded as opened. A declared peer with
  channels is ready when one of them is ready with a confirmation and is
  usable, and none of them is closing. If the peer is announced, that channel
  must also be announced with six confirmations. The peer's other channels do
  not block the stage. No other open starts in either of these cases:
  - A declared peer with channels is not ready.
  - A channel to a recorded peer that has since been removed from the file is
    not ready with a confirmation.
- **`fund`** requires the spendable balance to cover, for every unopened peer,
  its capacity, `--fee-buffer-sats` (default 2,000, from 1 to 10,000,000), and
  25,000 sat of anchor reserve. If the balance falls short, the stage pauses
  with a deposit address. It saves the address before it prints it, and shows
  the same address again until the wallet is funded. When the balance covers
  the total, it connects to the first unopened peer in file order and opens
  one channel.
- **`verify`** reports the node id, the LSPS2 terms, and
  `lsps2_ceiling_sats` beside the spendable balance. `lsps2_ceiling_sats` is
  the largest channel that one JIT open takes from the wallet. The stage lists
  `lsps2_jit_open` and `inbound_liquidity` as not verified.

When several peers block `channels`, the reported pause is the first of these
that applies:

1. Closing.
2. Awaiting confirmations.
3. Announced peer with an unannounced channel.
4. Awaiting six confirmations.
5. Offline.
6. Below the peer's minimum.
7. Rejected.
8. Failed.
9. Timed out.
10. Outcome unknown.
11. Previously closed.

### Opening

Each declared peer has one recorded state. The connection is made first, then
the attempt is saved, then `open-channel` runs. So a peer that is offline is
never left as an attempt.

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

A peer's minimum is read from the text that the peer sent, never from the text
of our side. The parser reads the wording of LND, CLN, or LDK. It reads the
minimum before the text is cut to the 256 printable characters that are kept.
The peer stays blocked while its `capacity_sats` is at or below the refused
capacity, or below the stated minimum.

A recorded open is never repeated by itself. A peer waits for the operator if
it is blocked, rejected, failed, timed out, or unknown, or if its channel is
gone. `--retry-peer` returns a declared peer to unopened if it is attempting,
blocked, rejected, failed, or timed out. `--reopen-peer` returns an opened
peer to unopened if it has no outbound channel left, live or closing. Both
flags apply once, before the first pass. Either all of the changes apply or
none do.

A connection that fails, or that closes before the open, exits 1 under
`--once`. `--watch` retries it three times and then exits 1.

## Boundaries

- It runs `lsp status`, `bitcoin-cli-<net>`, and `ldk-server-cli-<net>`. It
  names `ldk-server-export-seed-<net>` to the operator without running it.
- The host holds the progress in `/var/lib/lsp-bootstrap/<net>` (0700), with
  `state.json` (0600) and `lock`. The directory holds no secret.
- It never closes a channel, never sends funds other than by opening a
  declared peer's channel, and never changes a service's configuration.
- The manifest states the peers, the terms, and the commands. A changed
  `lsp.toml` takes effect when the host is rebuilt.
- The peer decides what it accepts. `min_channel_sats` in `lsp.toml` only
  refuses a capacity at build time.

## Failure modes

- Two runs at once: the second exits 1 (`lock_busy`).
- A `state.json` that cannot be read, or that has another version, exits 1
  (`corrupt_state`) and is left alone. Deleting it forgets which peers were
  attempted or opened. A funded channel is found again from the node.
- A state directory, lock, state file, or temporary file that is a symlink
  exits 1 and is not followed.
- A killed run leaves the state that was saved before its last step. A run
  killed during an open leaves the peer attempting. A later run resolves that
  peer from the node's channels, or reports it as unknown.
- A lost answer from the server leaves an open that may still fund. It is
  reported as unknown. If you run `--retry-peer` before the channel is listed,
  it can open a second channel.
- A command that passes its deadline (30 s, or 90 s for an open) is killed.
  Killing the `ldk-server-cli-<net>` wrapper may leave the client that it
  started running until the client's own wait ends (inference: no test shows
  it).
- A node restored from its seed onto a fresh host has no state file, so the
  operator confirms the backup again.

## Constraints

- The `lsp-bootstrap` crate has no dependency outside `tools/`. The `lsp`
  front end over it depends on `clap`.
- `ldk-server-cli` is read at the pinned revisions of the fork and of
  upstream. Another revision may print other JSON or other errors.

## Evidence

Checked 2026-12-27 against ldk-server `7da514d196ef`:

- `open-channel --wait` exits 0 when the funding transaction is broadcast, 1
  on a request or stream error, 2 when the open fails, and 3 on its timeout.
  It prints `Channel open initiated: <user_channel_id>` to stderr once the
  server has answered: `ldk-server-cli/src/open_channel_wait.rs:21-88`,
  `src/event_wait.rs:17-18`.
- A server error prints as `Error (<kind>): <message>`, exit 1:
  `ldk-server-cli/src/main.rs:1874-1884`. `ConnectionFailed` and
  `InsufficientFunds` are of the kind `Lightning Error`:
  `ldk-server/src/api/error.rs:108-128`.
- The event and `list-channels` print enums as integers. They print the
  event's details as one object named after the variant, such as
  `reason.details.counterparty_force_closed.peer_msg`:
  `ldk-server-grpc/src/events.rs:99-151`, `src/types.rs:795`. A channel's
  `funding_txo` is `{txid, vout}`, and the event's `funding_txo` is a string.
- `ChannelShutdownState` is 1 for a channel that is not shutting down, and 2
  or more while it closes: `ldk-server-grpc/src/types.rs:1731-1743`.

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
- LND: `chan size of %v is below min chan size of %v`, with amounts written as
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
  through the pass that sees it and the next pass.
  `tools/lsp/tests/bootstrap.rs` runs the built program against stand-ins
  for the host's commands.
- `tests/deployment-assertions.nix` has the built program read the manifest
  that Nix writes.
- `tests/bootstrap.nix` runs the installed program on regtest. It takes a
  `full-lsp` from initial block download through two announced opens, one at a
  time, to ready, then a rerun and a closed channel. It also takes a
  `wallet-backend` to ready. It reaches no rejection, timeout, or unknown
  outcome.
- An LDK peer asks for 6 confirmations before `channel_ready`
  (`lightning/src/util/config.rs:270` at `8653ce2e17a3`), so its announced
  channel awaits confirmations until then, as that test shows. The wait for
  six confirmations on a ready channel needs a peer that asks for fewer, and
  no VM test reaches it.

## Open questions

None.
