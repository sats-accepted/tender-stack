# Spec 11: The deployment file

## Motivation

Without this file, an operator who wants one of spec 09's four hosts has to
learn the service modules' options before the first build. In `lsp.toml`
the operator states the profile, the network, and the few choices a
deployment makes. `nixosModules.deployment` turns the file into module
options. The module can check the file key by key, and a later tool can
write it without writing Nix.

Rejected:

- A Nix attribute set as the input. The operator would need to know the
  module system to read its errors, and any expression would be valid input.
- A public `settings` option beside `configFile`. It would be a second way
  to set what the profile and service options already set.
- Secrets in the file. Nix copies the file to the world-readable store.

## Behaviour

When `services.lsp.deployment.configFile` is `null`, the default, the module
must set nothing. `nixosModules.deployment` works without
`nixosModules.default`.

### Strictness

- Evaluation must fail on any key the schema does not declare and on any
  value of the wrong type, anywhere in the file. That includes keys and
  values under a table that is off.
- A key that starts with `_` fails evaluation. So does a string where a
  table belongs.
- A missing required key fails evaluation.
- Each rule under Profiles and Cross-key rules fails as an assertion that
  names the TOML keys. While any of these assertions fails, the module sets
  nothing else.

### Keys

Three keys are required. `schema_version` must be `1`. `profile` is
`private-node`, `routing-node`, `wallet-backend`, or `full-lsp`. `network`
is `mainnet`, `mutinynet`, `testnet4`, `signet`, or `regtest`. A new
optional table does not change `schema_version`, and neither does
`[[peers]]`, an optional array of tables.

| Table | Keys | Sets |
| ----- | ---- | ---- |
| `[host]` | `hostname`, `hardened` (default true) | `networking.hostName` at priority 900 and `profiles.hardenedHost.enable` |
| `[bitcoind]` | `txindex`, `db_cache` | `bitcoind.<net>.txindex`, `.dbCache` |
| `[bitcoind.p2p]` | `listen`, `port`, `bind`, `firewall_interfaces` | `bitcoind.<net>.p2p.*` |
| `[node]` | `alias`, `announcement_addresses`, `bind_address`, `firewall_interfaces`, `log_level` | the profile's `alias`. Announcement addresses go through `profiles.routingNode` or `ldk-server.<net>`. The rest go on `ldk-server.<net>` |
| `[lsps2]` | `advertise_service` (default false); required `opening_fee_ppm`, `min_opening_fee_msat`, `min_payment_size_msat`, `max_payment_size_msat`, `over_provisioning_ppm` | `profiles.fullLsp.lsps2` |
| `[lsps2]` | optional `min_channel_lifetime`, `max_client_to_self_delay`, `client_trusts_lsp`, `disable_client_reserve`, `existing_client_buys`, `inbound_splice_min_depth` | `ldk-server.<net>.lsps2.*`, only while its `lsps2.enable` is on |
| `[wallet_backend.fulcrum]` | `enable` (default false) | `profiles.walletBackend.fulcrum.enable` |
| `[wallet_backend.rgs]` | `enable`, `peers` | the profile's `rgs` |
| `[backup]` | `type` (`posix`, the default, or `s3`), `directory` | the profile's `backupDir` |
| `[backup.encryption]` | `enable` (default false), `passphrase_file` | `backup.encryption` of each cluster |
| `[backup.s3]` | required `bucket`, `endpoint`, `region`, `key_file`, `secret_key_file`, `path_prefix`; `uri_style` (default `host`) | `backup.s3` of each cluster |
| `[proxy]` | `enable` (default true), `bind_addresses`, `firewall_interfaces`, `http_redirect` | `proxy.*` |
| `[proxy.acme]` | `enable` (default true), `accept_terms` (default false), `email`, `dns_provider`, `environment_file` | `proxy.acme.*` |
| `[proxy.vss]`, `[proxy.esplora]`, `[proxy.rgs]` | required `domain`; `ssl_certificate`, `ssl_certificate_key`; `[proxy.vss]` also `max_request_body_size` (default 4194304) | the network's vhost, and the body size on `vss-server.<net>` while the proxy is on |
| `[metrics]` | `node_exporter_port`, `remote_write_url`, `remote_write_bearer_token_file`, `scrape_interval`, `max_disk_usage_per_url`, `external_labels` (default empty) | `metrics.enable`, `metrics.nodeExporter.port`, and, with a URL, `metrics.vmagent.*` (spec 13) |
| `[[peers]]` | required `uri`, `capacity_sats`; `announce`, `min_channel_sats` | no option. These are channels to open, and the rules below apply to them |

`[metrics]` is off when absent. An empty table turns on node_exporter
alone, and `remote_write_url` also turns on vmagent. The URL is an `http` or
`https` URL without userinfo, spaces, or commas. The token file is a path
outside `/nix/store` that does not contain `%`. The interval and size are
written in the form that spec 13's options take. `external_labels` is a
table of strings.

`uri` is `<node id>@<address>`. The node id is a compressed public key in 66
lowercase hex characters. The address is one that
`node.announcement_addresses` would accept. `capacity_sats` and
`min_channel_sats` range from 1,000 to 100,000,000,000.
`min_channel_sats` is the smallest channel the peer is known to accept.

Option names are under `services.lsp`, and `<net>` is the file's `network`.
Each value has the type of the option it sets, except these four, which are
narrower: `host.hostname` cannot contain `_`, `bitcoind.p2p.port` cannot be
0, `bitcoind.p2p.bind` cannot be empty, and `max_request_body_size` cannot be
unset.

A key without a default sets nothing when left out. A key with a default
sets its value whenever its outer table is present, and `[host]` always
counts as present. The keys with defaults are `hardened`,
`advertise_service`, `fulcrum.enable`, `uri_style`, `proxy.enable`,
`acme.enable`, `accept_terms`, and, while the proxy is on and has
`[proxy.vss]`, `max_request_body_size`. There are two exceptions:
`backup.type = "posix"` and `encryption.enable = false` set nothing, because
they are the options' own defaults.

The module sets every value with `mkDefault`, and `hostname` at priority
900. A host's plain definition of the same option therefore wins.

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
- On testnet4, the module refuses `wallet_backend.rgs.enable = true`,
  `wallet_backend.rgs.peers`, and `[proxy.rgs]` under an enabled proxy.
- `wallet_backend.rgs.peers` is refused while RGS is off. RGS is off with
  `enable = false`, and also when `enable` is left out on regtest or signet.
- `backup.type = "posix"` requires `directory` and refuses `[backup.s3]`.
- `backup.type = "s3"` requires `[backup.s3]` and encryption, and refuses
  `directory`.
- `passphrase_file` is required with `encryption.enable = true` and refused
  without it.
- While the proxy and `proxy.acme.enable` are on:
  - Each `domain` has at least two labels.
  - `email` is `local@domain`, without whitespace, where `domain` is a DNS
    hostname of at least two labels.
  - `dns_provider` is one or more of `A-Z`, `a-z`, `0-9`, `.`, `_`, and `-`.
- `metrics.remote_write_bearer_token_file`, `scrape_interval`,
  `max_disk_usage_per_url`, and a non-empty `external_labels` require
  `remote_write_url`.
- An external label's name is a letter followed by letters, digits, and `_`.
  A key that starts with `_` fails evaluation. A label's value contains no
  ASCII control character.
- No two `[[peers]]` entries have the same node id.
- A peer's `capacity_sats` is at least its `min_channel_sats`.
- `announce = true` is refused under `private-node`, and under `full-lsp`
  without `node.alias`.

### Backups

With `type = "posix"`, a `[backup]` table puts each cluster's repository
under `directory`, as spec 09 describes. With `type = "s3"`, it enables each
cluster's backup with `path` set to `<path_prefix>/vss-<net>-postgresql` or
`<path_prefix>/rgs-<net>-postgresql`. `path_prefix` starts with `/`, has no
trailing slash, and cannot be `/` alone. This lets you tell apart two
deployments that share a bucket. Encryption applies to VSS and, while
`rgs.<net>.enable` is on, to RGS.

### lsp

`packages.<system>.lsp`, also `packages.<system>.default`, is one command
with the subcommands `init` (below), `bootstrap` (spec 12), `status`
(spec 10), and `skill`. The package puts git on its `PATH`. A command line
that `lsp` cannot read exits 2, and the error never repeats a value that was
typed.

`lsp skill` prints `skills/deploy-lsp/SKILL.md`, the deployment workflow for
AI agents, byte for byte and writes nothing. `lsp init --skill` does the
same.

### lsp init

`lsp init` writes a deployment without writing Nix. `lsp init <dir>` creates
its repository from `templates/default`. `lsp init --toml-only [path|-]`
writes `lsp.toml` alone, where the path defaults to `lsp.toml` and `-` is
stdout. `lsp init --help` lists the flags.

Without `--non-interactive`, `lsp init` asks for the deployment:

- Questions go to stderr. It asks only the questions of the chosen profile,
  in groups headed `[step/total]`.
- It asks about `[host] hardened`, `[bitcoind]`, `[bitcoind.p2p]`, the
  `[node]` keys other than `alias`, `proxy.firewall_interfaces`, and
  `proxy.vss.max_request_body_size` only on request. Otherwise they keep
  their defaults.
- A blank `full-lsp` alias leaves `advertise_service` false, and it does not
  ask about it.
- It asks again when a rule refuses an answer.
- You can back out of RGS without public peers, the S3 backup, and the TLS
  proxy.
- Input that ends early writes nothing.
- It shows the file and its warnings, and writes only after you confirm. A
  blank answer confirms.
- It asks for the paths of secrets, never their values.
- It refuses standard input that is not a terminal.

With `--non-interactive`, the deployment comes from the flags. Without it, a
flag that states part of a deployment is refused.

`--json` requires `--non-interactive` and conflicts with `--toml-only -`,
because stdout then holds the file. With `--json`, stdout holds one JSON
object and stderr holds nothing. The exit status is the same as without it.

On success the object has these fields:

- `ok`: `true`.
- `mode`: `scaffold` or `toml-only`.
- `profile`, `network`: the same as in `lsp.toml`.
- `path`: the directory or file named.
- `files_written`: for `scaffold`, names within `path`. For `toml-only`,
  `path` alone.
- `files_kept`: template files that `--force` left as they were.
- `untracked_kept`: the `files_kept` that git does not track. It is empty
  with `--no-git`.
- `git_initialized`: whether this run ran `git init`.
- `warnings`: objects with `code` and `message`.
- `secret_paths`: the files the target host must provide.
- `next_steps`: the commands and instructions to follow, in order.

On failure the object has `ok`: `false`, `error_kind`, and `errors`. Each
error is an object with `code`, `field` (a flag, an `lsp.toml` key or table,
or `null`), and `message`. `error_kind` is `usage`, with exit 2, or one of
`validation`, `downgrade`, and `io`, with exit 1. `io` covers every other
refused or failed write.

A command line that contains `--json` and cannot be read is reported this way
too. `--help`, `--version`, and `--skill` print their text regardless. A
failure to write stdout itself is reported on stderr.

After it writes a repository or a file without `--json`, `lsp init` prints to
stderr what it wrote, which secret files the target host needs, and, for a
repository, the commands to run next. When it writes to stdout, stderr gets
nothing beyond questions and warnings.

A repository holds the template's files, with the written `lsp.toml` in place
of the template's. Files that `lsp init` writes there are 0644, and
directories it creates are 0755. Unless `--no-git` is given, it runs
`git init -b main` when `<dir>` has no `.git`, and `git add -f` on the files
it wrote. It removes every `GIT_*` variable from git's environment.

- Without `--force`, it refuses to write over any file or symlink, and checks
  every name before it writes the first one.
- `--force` replaces `lsp.toml` atomically and adds the missing template
  files. It changes no other existing file. It names the kept files that git
  does not track, with the command that adds them.
- It refuses to replace a symlinked `lsp.toml`, and one it cannot read or
  that is not UTF-8.
- `--toml-only` follows the same rules for the one file it writes.

Before it replaces an `lsp.toml`, `lsp init` refuses to move from
`full-lsp` to `private-node` or `routing-node` on the same network (see
Failure modes). The move goes through only if you pass
`--allow-fork-downgrade` or, when asked, type `downgrade`. The guard reads
`profile` and `network` above the first table. A profile it cannot make out
counts as `full-lsp`. A network it cannot make out, or one that is absent,
counts as the same network. The guard sees only the file being replaced. It
does not see the node's state, a file written elsewhere or to stdout, or an
earlier move through `wallet-backend`.

In both modes:

- The file shows unset optional keys and tables as comments. It shows only
  those the profile and network accept, each with its default or an example,
  and with that network's ports. The S3 and POSIX backup examples are
  alternatives. A `[backup]`, `[proxy]`, or `[metrics]` table that is set
  lists none of its unset keys or tables. An unset key is never written as an
  active one, because that would override the modules' own default, such as
  Fulcrum's `txindex`.
- It refuses a value or a combination that would fail a rule above or an
  assertion of the modules the file configures, and writes nothing.
- These fail: a flag that the profile does not take, a repeated scalar flag,
  two flags that contradict each other, and a flag that is missing the flag
  it depends on. An explicit `--lsps2-*` term overrides
  `--lsps2-preset default`.
- Any `--metrics*` flag writes `[metrics]`. `--metrics-label <key=value>` is
  repeated, once for each name. The questions do not ask about metrics.
- A flag that names a secret takes the file's path. No error contains or
  prints the value of a secret path. An unknown flag is named without
  anything attached to it, and a stray argument is reported by its position.
- A command line it cannot read, and questions without a terminal, exit 2. A
  refused deployment, an abandoned questionnaire, and a failed write exit 1.
- A listener beyond loopback without a firewall interface is written, with a
  warning that its port stays closed.
- Announcement addresses with a loopback `node.bind_address` are written,
  with a warning.
- LSPS2 terms that spec 05 advises against are written, with a warning. Those
  terms are a fee reaching 2% (`opening_fee_ppm` of 20,000 or more, or a
  minimum fee of at least 2% of `min_payment_size_msat`),
  `min_payment_size_msat` under 1,000,000, or `inbound_splice_min_depth = 0`.
- A peer with `capacity_sats` under 20,000 is written, with a warning.
- `--peer <uri>,<capacity_sats>[,announce=<bool>][,min=<sats>]`, once for
  each peer, writes `[[peers]]`. The questions do not ask for peers. A node
  profile's file without any peers holds a commented example.

`lsp init` is stricter than the modules in these cases:

- `node.alias` that is blank or holds a line break.
- `proxy.acme.email` that holds a space by Unicode's definition.
- A firewall interface that is not 1 to 15 characters of `A-Z`, `a-z`,
  `0-9`, `.`, `_`, and `-`, or that is `.`, `..`, or an IPv4 address.
- A `wallet_backend.rgs.peers` entry whose host is not an IPv4 address, a
  bracketed IPv6 address, a v3 onion, or a DNS hostname, or whose port is not
  1 to 65535.
- A secret path that names anything under `/nix/store`, directly or through
  `//`, `/./`, or `/../`, or that holds a line break or NUL.

## Boundaries

The module sets options of the profiles, services, and metrics. Specs 01 to
10 and 13 define what those options do. The module's only input is the file.

When `configFile` is set, the module also:

- Installs `lsp`.
- Writes `/etc/lsp/bootstrap.json`, the manifest that `lsp bootstrap`
  (spec 12) reads. The module builds it from the file. For `node.alias`, the
  LSPS2 terms, and each peer's `announce`, it uses the node's options, so a
  host's definition wins there too. A peer without `announce` is announced
  when the node has an alias.
- Registers `/var/lib/lsp-bootstrap/<net>` as a state directory.
- Fails evaluation when `services.lsp.status.enable` is off, or when a peer
  has `announce = true` and the node has no alias.

Other boundaries:

- Change `network` only in `lsp.toml`. If you override a profile's network in
  Nix, the service settings stay on the file's network.
- Listeners stay on loopback and no port opens unless `[node]`,
  `[bitcoind.p2p]`, or `[proxy]` says so.
- A host that changes `backup.type` back to `posix` in Nix must also clear
  the file's `s3`, which takes `lib.mkForce null`.
- The file has no key for a node's port or an S3 CA certificate. A host sets
  those options in Nix.
- Secret keys name files outside the Nix store. The deployment provides them.

## Failure modes

- Changing `profile` from `full-lsp` to `private-node` or `routing-node` on
  the same network moves a node that has run our fork onto upstream's package
  over the same state directory. That move is untested and unsafe (spec 05).
  The module cannot see the state. It refuses `[lsps2]` under those profiles
  with that warning, but a file with `[lsps2]` removed evaluates.
- `[bitcoind.p2p] listen = true` without `bind` makes Bitcoin Core listen on
  every interface.
- Nix reports a wrong type or unknown key under
  `services.lsp.deployment._settings`, followed by the key's path in the
  file.

## Constraints

Every local user can read the file and every value in it through the Nix
store. That does not extend to the files it names.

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
- With `bitcoind.p2p.listen` and an empty `bind`, the module does not pass
  Core a `-bind` (`nix/bitcoind/module.nix`, `p2pBinds`), and Core then binds
  every interface (spec 02).
- `tests/deployment.nix` boots each profile's file under
  `tests/fixtures/` on regtest, one VM at a time. On each it verifies that the
  services' units are the ones `lsp status` reports, that `--check` exits 0,
  and that nothing listens on TCP beyond loopback. It also verifies these:
  - Under `private-node`, the hardening sysctls, upstream's package, and no
    Esplora, Fulcrum, RGS, or VSS unit.
  - Under `routing-node`, `alias` and `announcement_addresses` in the node's
    config.
  - Under `wallet-backend`, no `ldk-server` unit.
  - Under `full-lsp`, an LSPS2 section.

  `wallet-backend` and `full-lsp` run the backup check before `lsp status`,
  and both serve Esplora's tip.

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
- `checks.lsp-lint` runs `cargo fmt --check` and clippy over `tools/`, with
  warnings denied.

Checked 2026-12-27 for `[[peers]]`:

- ldk-node opens an announced channel only with a node alias and listening
  addresses, and fails it otherwise: `may_announce_channel`,
  `src/config.rs:633-643` and `src/lib.rs:1885-1888` at `04b9ad35a2a2`,
  which ldk-server `7da514d196ef` pins.
- LND's default `minchansize` is 20,000 sat: `funding/manager.go`,
  `MinChanFundingSize`, at `v0.19.3-beta`.

Checked 2026-12-28 for `[metrics]`:

- `nix/metrics/module.nix` types the URL, interval, size, and token file,
  and asserts label names. It does not check label values. The control
  character rule belongs to `lsp.toml` alone.
- With vmagent on, the module registers `/var/lib/lsp-vmagent` and
  `/var/lib/private/lsp-vmagent` as state directories, so `lsp init`
  refuses a backup directory over them. `tests/init-scenarios.nix` runs that
  refusal and each `[metrics]` rule against both `lsp init` and the modules.

## Open questions

None.
