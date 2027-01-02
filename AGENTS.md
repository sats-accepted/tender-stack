## Project
A Lightning service provider's infrastructure. Each service is an upstream
program that this flake packages and exports as a NixOS module. The
repository starts on mutinynet and is headed for mainnet, so no module
assumes a network: where a service needs one, it is an option. The
README lists the services.

**The repository is public.** Everything committed
is permanent: files, commit messages and their history.
- Nothing that identifies a person or a machine goes in plaintext: no secrets,
  host names, IP or LAN addresses, domains, MAC addresses, home paths, local
  usernames, ports that reveal a deployment, or names of private projects
  or tooling. The public GitHub organisation and maintainer account owning
  this repository and its forks are exceptions, and so are the public handles
  and repository paths that cite upstream code and its authors, and a
  public network's own parameters, such as its seed peers. Deployment
  specifics live in the host's own configuration, or in sops when this
  repository must hold them.
- A caller is described by what it is and what it needs (an ldk-node client
  using signature auth), never named: the services serve any such client.
- A reader must be able to follow every reason from the repo and the public
  sources it cites. A pointer to something they cannot open is not a reason.
- Code from elsewhere enters only under a license compatible with this
  repository's, and its commit names the source.

`specs/` holds four contract documents (UK spelling, sentence-case headings):
`specs/architecture.md` (cross-service boundaries, networking, security,
backups, regtest, profiles and metrics), `specs/ldk-server-fork.md` (the
LDK Server fork, LSPS2 contract and upgrade/downgrade safety),
`specs/deployment-and-bootstrap.md` (`tender-stack.toml`, `tender-stack init`,
`tender-stack status` and `tender-stack bootstrap`), and
`specs/upstream-evidence.md` (pinned external and third-party facts).
NixOS `mkOption` descriptions, `assertions`, and `tests/*.nix` own
per-service options and wiring; `specs/` owns cross-service boundaries,
safety and protocol invariants, CLI contracts, and pinned upstream
evidence. Read the owning spec before changing a service; its module, package and test each name the spec in their first line
(`# Spec: specs/<name>.md: ...`). A spec's rules are what the module must
do: a change that alters one on purpose changes the spec in the same commit,
and code that breaks one by accident is a bug. A spec describes behaviour,
never progress.

`PLAN.md` (what ships next) sits at the root, untracked, because it decays
on purpose. Ticking a step or rewriting the plan is an edit, never a
commit. A reason that must outlast the plan goes in the spec it changes,
or in a commit message.

## Upstream code
Upstream code comes in pinned: as a flake input at a commit, or, where
nixpkgs builds the project from a signed release, as nixpkgs' verified
source. A patch goes on a branch of our fork of that project. A flake input
then moves to the fork's commit; a nixpkgs-built package applies the
branch's commits with `fetchpatch`, the branch cut from that release's tag,
and asserts nixpkgs' version so a bump stops evaluation. Fork branches are
never force-pushed, and pushes are the maintainer's.

## Commands
`just` lists all recipes. `just pre-commit` is the fast commit gate
(style, hygiene, shellcheck, and local `tools/` Rust and offline
`cargo-deny` checks; runs without Nix evaluation, package builds, or
NixOS VM tests), run by `.githooks/pre-commit` (installed when entering
the dev shell; falls back to `nix develop` if a required tool is missing
from `PATH`). `nix flake check` runs fast non-VM checks (`checks.<system>.*`), while NixOS
VM tests live under `nixosTests.<system>.*`. `just check` runs every non-VM
flake check, package, and devShell for the current system in parallel via
`nix-fast-build` (bounded memory and concurrency; extra flags forward to
`nix-fast-build`). `just test-vm <name>` runs a single NixOS VM test while
iterating, and `just test-vms` runs every NixOS VM test in parallel via
`nix-fast-build`. The local merge gate is `just check` plus targeted
`just test-vm <name>` runs for affected tests; GitHub Actions covers the full
38-VM matrix across 6 KVM shards in `.github/workflows/nixos-tests.yml`.
Reserve full local `just test-vms` runs for cross-cutting flake, module, or
NixOS-version bumps, and skip VM re-runs for doc-, comment-, or
commit-message-only edits once the code tree has passed. `just warm` pins GC
roots under `.gcroots/` for the devShell and crane dependency closures so Nix
GC keeps them warm. `just cve-scan` scans a
representative host closure with `vulnix`, and `just cargo-audit` audits
`tools/Cargo.lock` and every shipped Rust service `Cargo.lock` with
`cargo-audit`. Use `nix develop -c <command>` if not already in the dev shell.
If a common workflow has no recipe, add one.

Hosts import this flake at its `deployed` ref, which only the maintainer
moves, so a commit reaches a host only when that ref does. A host operation
(`nixos-rebuild`, `home-manager switch`, anything run as root on the host)
is never run by an agent: it goes in the plan as a manual step for the
maintainer, with the command, the rev to deploy and the output to expect.
A command longer than one line goes in a script under `.scratch/`
(ignored), with what to expect in a comment, for the maintainer to pipe
in.

A staging deployment kept in a separate repository may test these modules
in a guest on mutinynet without host operations. Production deployments and
every `deployed` ref stay the maintainer's.

## Guidelines
- **One configuration everywhere.** The maintainer's desktop and any later
  host import the same module; a host sets options, never patches the module.
  A behavior a host needs is an option with a safe default.
- **Closed by default.** A module binds to loopback and opens no firewall port
  unless its options say so, and then only on the interfaces named.
- **Secrets stay in sops.** sops-nix with age, and a `.sops.yaml` saying who
  each file is encrypted to. A value is set through `sops <file>`, which
  opens the editor, never on a command line, and is never printed decrypted,
  to a terminal, a log or the store. Operator-supplied secrets reach a
  service as a file under `/run/secrets` at activation, never as a Nix
  value. A machine-generated, same-host regenerable credential that never
  leaves the machine may live in a `0700` `StateDirectory` (file mode
  `0600`) when the module also keeps an explicit file option for external
  secret managers.
- **Split evidence by who owns the truth.**
  - *`specs/upstream-evidence.md`:* external and third-party facts that code
    cannot show (pinned upstream or fork internals, config keys,
    defaults, feature flags, nixpkgs quirks, protocol quotes, systemd or
    kernel behaviour). Group by dependency
    under `###` headings with the date checked and pinned source
    (`file:line` or doc section), and overwrite entries in place when a
    pin bumps; never add date-grouped diary headings. A claim about how
    systemd, the kernel, or an upstream behaves at runtime stays an
    inference until a VM test shows it, and no host depends on it before
    then.
  - *1-line code comments:* line-specific hazards right beside the
    constant or call.
  - *Commit messages (`git log -L` / `-S`):* dated verification runs,
    live VM measurements, security scores, and Chesterton's Fence
    rationale.
  - *Delete from specs:* prose summaries of our own tests, flake checks,
    and internal modules (code and tests own those). Move genuine
    untested gaps to `Open questions` or `Failure modes`.
- **Verify protocol facts with the `bkb` MCP tool.** BIPs, BOLTs, bLIPs, and
  LSPS specs in full text. Check any Lightning or Bitcoin claim there before
  relying on it and quote the spec text with its section in
  `specs/upstream-evidence.md`.

## Style
- Nix formatted by `nixfmt`, linted by `statix` and `deadnix`, all enforced by
  `just check`.
- Options are typed as narrowly as the value allows (`types.port`, `enum`,
  `strMatching`); an invariant across options is an `assertion` with a
  message naming the fix.
- A systemd unit runs as a dynamic or dedicated user, with the hardening
  `systemd-analyze security` asks for that the service tolerates.
