# Spec NN: Service

One spec per service: what its module guarantees and the external facts
that guarantee rests on. A spec describes behaviour, never progress;
what ships next belongs in the plan. Use UK spelling and sentence-case
headings.

## Motivation

What calls this service and why it exists. Include `Rejected:` items, if
any, for alternatives that were considered and ruled out, with the
reason each was rejected.

## Behaviour

Observable rules, state transitions, tables, and invariants that a test
or reader can check: "When X, the module must Y." Do not copy typed
schemas, CLI flags, or JSON DTOs field by field when the code owns them;
name the invariants, exit codes, and security guards, and point to the
owning file for exact fields.

## Failure modes

What can go wrong and what the module does about it, as the operator
sees it. Where state is lost, say whose it is and how it comes back.
Record genuine untested gaps here or under `Open questions`.

## Boundaries & constraints

What the module owns, what it leaves to the host or the network, what it
assumes of each, and the hard limits on the solution: security
properties, supported networks, and compatibility with callers.

## External evidence

External and third-party facts that the code cannot show: pinned
upstream or fork internals, nixpkgs quirks, protocol quotes (BIPs,
BOLTs, bLIPs, LSPS), and systemd or kernel behaviour. Group entries
under `### <dependency>` sub-headings. Each entry names the claim, the
pinned source (file and line at a commit, or document section), and the
date checked. Overwrite entries in place when a pin bumps; never add
date-grouped diary headings. Mark inferences as such.

Do not summarise our own tests, flake checks, or internal modules here;
code, tests, and commit messages own those.

## Open questions

What is undecided and what would settle it. Omit this heading completely
when there are no open questions.
