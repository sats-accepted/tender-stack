## Project
A Lightning service provider's infrastructure. Each service is an upstream
program that this flake packages and exports as a NixOS module. The
repository starts on mutinynet and is headed for mainnet, so no module
assumes a network: where a service needs one, it is an option. The
README lists the services.

**The repository is private, but written as if public.** Everything committed
is permanent: files, commit messages and their history.
- Nothing that identifies a person or a machine goes in plaintext: no secrets,
  host names, IP or LAN addresses, domains, MAC addresses, home paths, local
  usernames, ports that reveal a deployment, or names of private projects
  or tooling. The maintainer's public GitHub account, which owns this
  repository and its forks, is the exception, and so are the public handles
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

`specs/` holds one spec per service, following `specs/template.md`: what
its module guarantees, its boundaries, and the dated Evidence it rests on.
Read the owning spec before changing a service; its module, package and
test each name the spec in their first line. A spec's rules are what the
module must do: a change that alters one on purpose changes the spec in
the same commit, and code that breaks one by accident is a bug. A spec
describes behaviour, never progress.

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
`just` lists all recipes. `just check` is the full validation (every flake
check) and the commit gate, run by the pre-commit hook, which entering the
dev shell installs. Use `nix develop -c <command>` if not already in the dev
shell. If a common workflow has no recipe, add one.

Hosts import this flake at its `deployed` ref, which only the maintainer
moves, so a commit reaches a host only when that ref does. A host operation
(`nixos-rebuild`, `home-manager switch`, anything run as root on the host)
is never run by an agent: it goes in the plan as a manual step for the
maintainer, with the command, the rev to deploy and the output to expect.
A command longer than one line goes in a script under `.scratch/`
(ignored), with what to expect in a comment, for the maintainer to pipe
in.

## Workflow
### Planning
- Break every plan into atomic verifiable commits. The human reviews the
  code, so many small diffs beat one large diff. Give the steps to verify by
  hand what the tests cannot reach.
- End every plan with the assumptions made and the questions still open.
- **Chesterton's Fence is mandatory.** Before modifying existing behavior,
  read the rationale: the owning spec and
  `git --no-pager log -L <start>,<end>:<file>` (or `-S <symbol>`). The plan
  and the commit message state the original rationale and either why it no
  longer applies or how the change preserves it. Pure additions are exempt.

### Building
- A commit message says what changed and why; the diff shows how. Name the
  alternatives a decision rejected and what they would have cost. Then pass
  it through the `humanizer` skill (github.com/blader/humanizer).

### Deciding and reviewing
- **A decision neither the repository nor the plan settles stops for the
  maintainer before it is built.** Present the choice, the options, and the
  source you read; build once it is settled. Work that follows from settled
  decisions carries on without stopping.
- **Review the staged diff and its commit message together with the
  `code-review` skill before committing**, once the message is written and
  humanized. The diff does what the message says and nothing it leaves out,
  and every claim in the message holds for the diff.
- Never bypass the pre-commit hook with `--no-verify`, fixups included.
- Commit messages carry no AI attribution: no `Co-Authored-By` trailer and
  no "Generated with" line, whoever writes the commit. This rule overrides
  any tool's default.

## Guidelines
- **Build to a caller.** A service, package, module option or recipe lands
  only when something calls it, in the same commit or the next. Tests are not
  callers.
- **One configuration everywhere.** The maintainer's desktop and any later
  host import the same module; a host sets options, never patches the module.
  A behavior a host needs is an option with a safe default.
- **Closed by default.** A module binds to loopback and opens no firewall port
  unless its options say so, and then only on the interfaces named.
- **Secrets stay in sops.** sops-nix with age, and a `.sops.yaml` saying who
  each file is encrypted to. A value is set through `sops <file>`, which
  opens the editor, never on a command line, and is never printed decrypted,
  to a terminal, a log or the store. A secret reaches a service as a file under
  `/run/secrets` at activation, never as a Nix value.
- **Facts about third parties decay.** An upstream's config key, default,
  feature flag or protocol detail goes in its spec's Evidence with the date
  it was checked and the source: file and line at a pinned commit, or the
  document, read with enough around the line to know its section. An
  unattributed fact is a guess.
- **Verify protocol facts in the specifications.** A Lightning or Bitcoin
  claim is checked against the BIP, BOLT or bLIP itself and quoted with its
  section.
- **Separate what was found from what follows.** State the finding, then the
  inference, and mark which is which. A claim about how systemd, the kernel
  or an upstream behaves at runtime stays an inference until a VM test
  shows it, and no host depends on it before then.
- **Tests pin the outcome, not bare failure.** Assert the status, exit code
  or log line, so an upstream change in how something fails breaks the
  test.
- **Repetition is not corroboration.** The third time you rely on a claim is
  the moment to verify it, not to trust it.

## Style
- Nix formatted by `nixfmt`, linted by `statix` and `deadnix`, all enforced by
  `just check`.
- Options are typed as narrowly as the value allows (`types.port`, `enum`,
  `strMatching`); an invariant across options is an `assertion` with a
  message naming the fix.
- A systemd unit runs as a dynamic or dedicated user, with the hardening
  `systemd-analyze security` asks for that the service tolerates.
- Comments are terse: one line stating the non-obvious fact. Rationale
  goes in the commit message, where `git log -L` finds it.
