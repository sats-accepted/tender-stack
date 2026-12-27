# Spec 11: The deployment file

## Motivation

An operator who wants one of spec 09's four hosts otherwise has to learn
the service modules' options before the first build. One TOML file,
`lsp.toml`, states the profile, the network and the few choices a
deployment makes, and `nixosModules.deployment` turns it into those
options. A file can be checked key by key, and a later tool can write it
without writing Nix.

Rejected:
- A Nix attribute set as the input: the operator would need the module
  system to read its errors, and any expression would be valid input.
- A public `settings` option beside `configFile`: it would be a second way
  to set what the profile and service options already set.
- Secrets in the file: it is copied to the world-readable Nix store.

## Behaviour

With `services.lsp.deployment.configFile = null`, the default, the module
must set nothing. `nixosModules.deployment` works without
`nixosModules.default`.

### Strictness

- Evaluation must fail on any key the schema does not declare and on any
  value of the wrong type, anywhere in the file, including under a table
  that is off.
- A key starting with `_` fails evaluation, as does a string where a
  table belongs.
- A required key that is absent fails evaluation.
- Each rule under Profiles and Cross-key rules fails as an assertion that
  names the TOML keys, and while one fails the module sets nothing else.

### Keys

`schema_version` (must be `1`), `profile` (`private-node`,
`routing-node`, `wallet-backend` or `full-lsp`) and `network` (`mainnet`,
`mutinynet`, `testnet4`, `signet` or `regtest`) are required. A new
optional table keeps `schema_version = 1`, as does `[[peers]]`, an
optional array of tables.

| Table | Keys | Sets |
| ----- | ---- | ---- |
| `[host]` | `hostname`, `hardened` (default true) | `networking.hostName` at priority 900; `profiles.hardenedHost.enable` |
| `[bitcoind]` | `txindex`, `db_cache` | `bitcoind.<net>.txindex`, `.dbCache` |
| `[bitcoind.p2p]` | `listen`, `port`, `bind`, `firewall_interfaces` | `bitcoind.<net>.p2p.*` |
| `[node]` | `alias`, `announcement_addresses`, `bind_address`, `firewall_interfaces`, `log_level` | the profile's `alias`; announcement addresses through `profiles.routingNode` or `ldk-server.<net>`; the rest on `ldk-server.<net>` |
| `[lsps2]` | `advertise_service` (default false); required `opening_fee_ppm`, `min_opening_fee_msat`, `min_payment_size_msat`, `max_payment_size_msat`, `over_provisioning_ppm` | `profiles.fullLsp.lsps2` |
| `[lsps2]` | optional `min_channel_lifetime`, `max_client_to_self_delay`, `client_trusts_lsp`, `disable_client_reserve`, `existing_client_buys`, `inbound_splice_min_depth` | `ldk-server.<net>.lsps2.*`, only while its `lsps2.enable` is on |
| `[wallet_backend.fulcrum]` | `enable` (default false) | `profiles.walletBackend.fulcrum.enable` |
| `[wallet_backend.rgs]` | `enable`, `peers` | the profile's `rgs` |
| `[backup]` | `type` (`posix`, the default, or `s3`), `directory` | the profile's `backupDir` |
| `[backup.encryption]` | `enable` (default false), `passphrase_file` | `backup.encryption` of each cluster |
| `[backup.s3]` | required `bucket`, `endpoint`, `region`, `key_file`, `secret_key_file`, `path_prefix`; `uri_style` (default `host`) | `backup.s3` of each cluster |
| `[proxy]` | `enable` (default true), `bind_addresses`, `firewall_interfaces`, `http_redirect` | `proxy.*` |
| `[proxy.acme]` | `enable` (default true), `accept_terms` (default false), `email`, `dns_provider`, `environment_file` | `proxy.acme.*` |
| `[proxy.vss]`, `[proxy.esplora]`, `[proxy.rgs]` | required `domain`; `ssl_certificate`, `ssl_certificate_key`; `[proxy.vss]` also `max_request_body_size` (default 4194304) | the network's vhost; the body size on `vss-server.<net>` while the proxy is on |
| `[metrics]` | `node_exporter_port`, `remote_write_url`, `remote_write_bearer_token_file`, `scrape_interval`, `max_disk_usage_per_url`, `external_labels` (default empty) | `metrics.enable`; `metrics.nodeExporter.port`; with a URL, `metrics.vmagent.*` (spec 13) |
| `[[peers]]` | required `uri`, `capacity_sats`; `announce`, `min_channel_sats` | no option: channels to open, held to the rules below |

`[metrics]` is off when absent, and an empty table turns on node_exporter
alone. `remote_write_url` also turns on vmagent. It is an `http` or `https`
URL without userinfo, spaces or commas, the token file is a path outside
`/nix/store` without `%`, and the interval and size are written as spec
13's options take them. `external_labels` is a table of strings.

`uri` is `<node id>@<address>`, the node id a compressed public key in 66
lowercase hex characters and the address one that
`node.announcement_addresses` would take. `capacity_sats` and
`min_channel_sats` are 1,000 to 100,000,000,000. `min_channel_sats` is
the smallest channel the peer is known to accept.

Option names are under `services.lsp`, `<net>` is the file's `network`,
and each value has the type of the option it sets, except four that are
narrower: `host.hostname` takes no `_`, `bitcoind.p2p.port` is not 0,
`bitcoind.p2p.bind` is not empty, and `max_request_body_size` cannot be
unset.

A key without a default sets nothing when left out. A key with a default
sets it whenever its outer table is present, `[host]` always counting as
present: `hardened`, `advertise_service`, `fulcrum.enable`, `uri_style`,
`proxy.enable`, `acme.enable`, `accept_terms` and, while the proxy is on
and has `[proxy.vss]`, `max_request_body_size`. The exceptions are
`backup.type = "posix"` and `encryption.enable = false`, which set
nothing: they are the options' own defaults.

Every value is set with `mkDefault` (`hostname` at priority 900), so a
host's plain definition of the same option wins.

### Profiles

| | `private-node` | `routing-node` | `wallet-backend` | `full-lsp` |
| - | - | - | - | - |
| mainnet | refused | refused | allowed | refused |
| `[node]` | without `alias` and `announcement_addresses` | `alias` required | refused | allowed |
| `[lsps2]` | refused | refused | refused | required |
| `[wallet_backend]`, `[backup]`, `[proxy]` | refused | refused | allowed | allowed |
| `[[peers]]` | allowed | allowed | refused | allowed |

### Cross-key rules

- `lsps2.client_trusts_lsp = true` requires `existing_client_buys` set to
  `open` or `splice_or_open` (spec 05).
- On testnet4, `wallet_backend.rgs.enable = true`,
  `wallet_backend.rgs.peers` and an enabled proxy's `[proxy.rgs]` are
  refused.
- `wallet_backend.rgs.peers` is refused while RGS is off: `enable =
  false`, or left out on regtest or signet.
- `backup.type = "posix"` requires `directory` and refuses `[backup.s3]`.
- `backup.type = "s3"` requires `[backup.s3]` and encryption, and refuses
  `directory`.
- `passphrase_file` is required with `encryption.enable = true` and
  refused without it.
- While the proxy and `proxy.acme.enable` are on: each `domain` has at
  least two labels; `email` is `local@domain`, without whitespace, where
  `domain` is a DNS hostname of at least two labels; and `dns_provider`
  is one or more of `A-Z`, `a-z`, `0-9`, `.`, `_` and `-`.
- `metrics.remote_write_bearer_token_file`, `scrape_interval`,
  `max_disk_usage_per_url` and a non-empty `external_labels` require
  `remote_write_url`.
- An external label's name is a letter followed by letters, digits and `_`
  (a key starting with `_` fails evaluation), and its value holds no ASCII
  control character.
- No two `[[peers]]` entries have the same node id.
- A peer's `capacity_sats` is at least its `min_channel_sats`.
- `announce = true` is refused under `private-node`, and under `full-lsp`
  without `node.alias`.

### Backups

A `[backup]` table with `posix` puts each cluster's repository under
`directory` as spec 09 describes, and with `s3` enables each cluster's
backup with `path` `<path_prefix>/vss-<net>-postgresql` or
`<path_prefix>/rgs-<net>-postgresql`. `path_prefix` starts with `/`, has
no trailing slash and cannot be `/` alone, so two deployments sharing a
bucket can be told apart. Encryption applies to VSS and, while
`rgs.<net>.enable` is on, to RGS.

### lsp

`packages.<system>.lsp`, also `packages.<system>.default`, is one command
with the subcommands `init` (below), `bootstrap` (spec 12), `status`
(spec 10) and `skill`. The package puts git on its `PATH`. A command line
it cannot read exits 2, and the error never repeats a value that was
typed.

`lsp skill` prints `skills/deploy-lsp/SKILL.md`, the deployment workflow
for AI agents, byte for byte and writes nothing. `lsp init --skill` does
the same.

### lsp init

`lsp init` writes a deployment without writing Nix. `lsp init <dir>` makes
its repository from `templates/default`, and `lsp init --toml-only
[path|-]` writes `lsp.toml` alone, where the path defaults to `lsp.toml`
and `-` is stdout. `lsp init --help` lists the flags.

Without `--non-interactive` it asks for the deployment:

- Questions go to stderr, and only those of the chosen profile are asked,
  in groups headed `[step/total]`.
- `[host] hardened`, `[bitcoind]`, `[bitcoind.p2p]`, the `[node]` keys
  other than `alias`, `proxy.firewall_interfaces` and
  `proxy.vss.max_request_body_size` are asked only on request, and
  otherwise keep their defaults.
- A blank `full-lsp` alias leaves `advertise_service` false unasked.
- An answer a rule refuses is asked again.
- RGS without public peers, the S3 backup and the TLS proxy can each be
  backed out of.
- Input that ends early writes nothing.
- It shows the file and its warnings, and writes only once that is
  confirmed; a blank answer confirms.
- It asks for the paths of secrets, never their values.
- Standard input that is not a terminal is refused.

With `--non-interactive` the deployment comes from the flags, and a flag
that states part of a deployment is refused without it.

`--json` requires `--non-interactive` and conflicts with `--toml-only -`,
whose stdout holds the file. With it, stdout holds one JSON object and
stderr nothing, and the exit status is the same as without it.

On success the object has:

- `ok`: `true`.
- `mode`: `scaffold` or `toml-only`.
- `profile`, `network`: as in `lsp.toml`.
- `path`: the directory or file named.
- `files_written`: for `scaffold`, names within `path`; for `toml-only`,
  `path` alone.
- `files_kept`: template files `--force` left as they were.
- `untracked_kept`: those of `files_kept` that git does not track; empty
  with `--no-git`.
- `git_initialized`: whether this run ran `git init`.
- `warnings`: objects with `code` and `message`.
- `secret_paths`: the files the target host must provide.
- `next_steps`: the commands and instructions to follow, in order.

On failure it has `ok`: `false`, `error_kind` and `errors`, objects with
`code`, `field` (a flag, an `lsp.toml` key or table, or `null`) and
`message`. `error_kind` is `usage` (exit 2), or, with exit 1, `validation`,
`downgrade` or `io`, which covers every other refused or failed write. A
command line that holds `--json` and cannot be read is reported this way
too. `--help`, `--version` and `--skill` print their text regardless. A
failure to write stdout itself is reported on stderr.

Once it has written a repository or a file without `--json`, it says on stderr what it
wrote, which secret files the target host needs and, for a repository,
the commands to run next. Writing to stdout adds nothing to stderr beyond
questions and warnings.

A repository holds the template's files, with the written `lsp.toml` in
place of the template's. Files it writes there are 0644 and directories it
creates 0755.
Unless `--no-git` is given, it runs `git init -b main` where `<dir>` has no
`.git` and `git add -f` on the files it wrote, with every `GIT_*` variable
removed from git's environment.

- Without `--force` it refuses to write over any file or symlink, and
  checks every name before writing the first.
- `--force` replaces `lsp.toml`, atomically, and adds the template files
  that are missing. It changes no other existing file, and names those it
  kept that git does not track, with the command that adds them.
- It refuses to replace a symlinked `lsp.toml`, and one it cannot read or
  that is not UTF-8.
- `--toml-only` follows the same rules for the one file it writes.

Before replacing an `lsp.toml`, it refuses to move from `full-lsp` to
`private-node` or `routing-node` on the same network (see Failure modes)
unless `--allow-fork-downgrade` is given or, when asking, `downgrade` is
typed. It reads `profile` and `network` above the first table. A profile it
cannot make out counts as `full-lsp`, a network it cannot make out or that
is absent as the same one. The guard sees only the file being replaced: not
the node's state, a file written elsewhere or to stdout, or an earlier
move through `wallet-backend`.

In either mode:

- The file shows unset optional keys and tables as comments, only those
  the profile and network accept, each with its default or an example
  and with that network's ports. The S3 and POSIX backup examples are
  alternatives. A `[backup]`, `[proxy]` or `[metrics]` table that is set
  lists none of its unset keys or tables. An unset key is never written as
  an active one, which would override the modules' own default, such as
  Fulcrum's `txindex`.
- It refuses a value or a combination that would fail a rule above or an
  assertion of the modules the file configures, and writes nothing.
- A flag that the profile does not take, a repeated scalar flag, two flags
  that contradict each other and a flag missing the one it depends on each
  fail. An explicit `--lsps2-*` term overrides `--lsps2-preset default`.
- Any `--metrics*` flag writes `[metrics]`. `--metrics-label <key=value>`
  is repeated, once for each name. The questions do not ask about metrics.
- A flag that names a secret takes the file's path. No error holds or
  prints the value of a secret path, an unknown flag is named without
  anything attached to it, and a stray argument is reported by its
  position.
- A command line it cannot read, and questions without a terminal, exit 2;
  a refused deployment, an abandoned questionnaire and a failed write exit
  1.
- A listener beyond loopback without a firewall interface is written, with
  a warning that its port stays closed.
- Announcement addresses with a loopback `node.bind_address` are written,
  with a warning.
- LSPS2 terms that spec 05 advises against are written, with a warning: a
  fee reaching 2% (`opening_fee_ppm` 20,000 or more, or a minimum fee of
  at least 2% of `min_payment_size_msat`), `min_payment_size_msat` under
  1,000,000, or `inbound_splice_min_depth = 0`.
- A peer with `capacity_sats` under 20,000 is written, with a warning.
- `--peer
  <uri>,<capacity_sats>[,announce=<bool>][,min=<sats>]`,
  once for each peer, writes `[[peers]]`. The questions do not ask for
  peers. A node profile's file without any holds a commented example.

It is stricter than the modules in these cases:
- `node.alias` that is blank or holds a line break.
- `proxy.acme.email` holding a space by Unicode's definition.
- A firewall interface that is not 1 to 15 of `A-Z`, `a-z`, `0-9`, `.`,
  `_` and `-`, or is `.`, `..` or an IPv4 address.
- A `wallet_backend.rgs.peers` entry whose host is not an IPv4 address, a
  bracketed IPv6 address, a v3 onion or a DNS hostname, or whose port is
  not 1 to 65535.
- A secret path naming anything under `/nix/store` (directly or through
  `//`, `/./` or `/../`), or holding a line break or NUL.

## Boundaries

The module sets options of the profiles, services and metrics; what they do
is specs 01 to 10's and 13's. Its only input is the file.

With `configFile` set it also installs `lsp` and writes
`/etc/lsp/bootstrap.json`, the manifest `lsp bootstrap` (spec 12) reads,
built from the file and, for `node.alias`, the LSPS2 terms and each peer's
`announce`, from the node's options, so a host's definition wins there too. A peer without `announce` is announced when the node has an alias. It
registers `/var/lib/lsp-bootstrap/<net>` as a state directory, and fails
evaluation when `services.lsp.status.enable` is off or a peer has
`announce = true` and the node has no alias.

- `network` is changed in `lsp.toml` only. Overriding a profile's network
  in Nix leaves the service settings on the file's network.
- Listeners stay on loopback and no port opens unless `[node]`,
  `[bitcoind.p2p]` or `[proxy]` says so.
- A host turning `backup.type` back to `posix` in Nix must also clear the
  file's `s3`, which takes `lib.mkForce null`.
- The file has no key for a node's port or an S3 CA certificate. A host
  sets those options in Nix.
- Secret keys name files outside the Nix store, which the deployment
  provides.

## Failure modes

- Changing `profile` from `full-lsp` to `private-node` or `routing-node` on
  the same network moves a node that has run our fork onto upstream's
  package over the same state directory. That is untested and unsafe
  (spec 05). The module cannot see the state: it refuses `[lsps2]` under
  those profiles with that warning, but a file with `[lsps2]` removed
  evaluates.
- `[bitcoind.p2p] listen = true` without `bind` makes Bitcoin Core listen
  on every interface.
- A wrong type or unknown key is reported by Nix under
  `services.lsp.deployment._settings`, followed by the key's path in the
  file.

## Constraints

The file and every value in it, other than the files it names, are
readable by every local user through the Nix store.

## Evidence

Checked 2026-12-26 against nixpkgs `d33083e70a19`, which this flake locks,
with Nix 2.35.6.

- `types.submodule` sets `shorthandOnlyDefinesConfig`, so a definition
  that is not an attribute set is imported as a module:
  `lib/types.nix:1953-1958` and `:2161-2173`. A string holding a path
  passes.
- The module system rebuilds any type with `getSubModules` from its
  modules, which drops a `check` added around a submodule:
  `lib/modules.nix:1673-1684`. The schema's tables set `getSubModules` to
  null.
- `tests/deployment-assertions.nix`: a string naming a module file is
  refused where a table belongs, a `[_module]` table is refused, and an
  unknown key and a wrong type under a disabled `[proxy]` fail. It also
  evaluates each profile's file under `tests/fixtures/`, each refusal
  above, and the values each key sets.
- `bitcoind.p2p.listen` with an empty `bind` passes Core no `-bind`
  (`nix/bitcoind/module.nix`, `p2pBinds`), and Core then binds every
  interface (spec 02).
- `tests/deployment.nix` boots each profile's file under
  `tests/fixtures/` on regtest, one VM at a time, and verifies on each that
  its services' units are the ones `lsp status` reports, that `--check`
  exits 0 and that nothing listens on TCP beyond loopback. It also verifies
  the hardening sysctls under `private-node`; no Esplora, Fulcrum, RGS or
  VSS unit and upstream's package under `private-node`; `alias` and
  `announcement_addresses` in the node's config under `routing-node`; no
  `ldk-server` unit under `wallet-backend`; and an LSPS2 section under
  `full-lsp`. `wallet-backend` and `full-lsp` run the backup check before
  `lsp status`, and both serve Esplora's tip.

Checked 2026-12-27 for `lsp init`:

- A channel is announced only if `open_channel` set `announce_channel`;
  otherwise a node "MUST NOT send the `announcement_signatures` message"
  (BOLT #7, The `announcement_signatures` Message). The alias question
  says so.

- ldk-server trims `node.alias` and refuses more than 32 bytes, but accepts
  an empty result: `ldk-server/src/util/config.rs:1508-1519` at
  `fa329db4a31e` and `:1596-1607` at `7da514d196ef`.
- A module's `inStore = false` refuses only a path named like a store
  object: `types.pathWith` (`lib/types.nix:998`) accepts `/nix/store/foo`,
  evaluated against the locked nixpkgs.
- `tools/lsp-init` mirrors the rules of `nix/deployment/schema.nix`,
  `nix/address.nix`, `nix/listener.nix`, `nix/backups.nix`,
  `nix/postgresql.nix`, `nix/bitcoind/module.nix`,
  `nix/ldk-server/module.nix`, `nix/proxy/module.nix`,
  `nix/rgs/module.nix` and `nix/profiles/module.nix`; its unit tests run
  in the package's build.

- git reads `GIT_DIR`, `GIT_WORK_TREE` and `GIT_INDEX_FILE` in place of
  the repository around its working directory (git(1), Environment
  Variables); `tools/lsp/tests/init.rs` runs a scaffold with all three
  set.
- The tests of `tools/lsp-init` and `tools/lsp` run the scaffold,
  `--force`, the guard and the questionnaire in the package's build. The
  terminal check itself is tested only in its refusing direction.
- `checks.lsp-lint` runs `cargo fmt --check` and clippy, warnings denied,
  over `tools/`.

Checked 2026-12-27 for `[[peers]]`:

- ldk-node opens an announced channel only with a node alias and listening
  addresses, and fails it otherwise: `may_announce_channel`,
  `src/config.rs:633-643` and `src/lib.rs:1885-1888` at `04b9ad35a2a2`,
  which ldk-server `7da514d196ef` pins.
- LND's default `minchansize` is 20,000 sat: `funding/manager.go`,
  `MinChanFundingSize`, at `v0.19.3-beta`.

Checked 2026-12-28 for `[metrics]`:

- `nix/metrics/module.nix` types the URL, interval, size and token file,
  and asserts label names. It holds label values to nothing: the control
  character rule is this file's own.
- With vmagent on, the module registers `/var/lib/lsp-vmagent` and
  `/var/lib/private/lsp-vmagent` as state directories, so `lsp init`
  refuses a backup directory over them. `tests/init-scenarios.nix` runs
  that and each `[metrics]` rule against both.

## Open questions

None.
