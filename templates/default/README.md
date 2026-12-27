# Lightning deployment

One host running
[lightning-service-provider](https://github.com/amackillop/lightning-service-provider),
described by `lsp.toml`.

## Quickstart

A repository made with `lsp init` already has its `lsp.toml` and, unless
made with `--no-git`, a git repository with its files staged: `cd <dir>`
and skip to `nix develop`. By hand instead:

```sh
mkdir <dir> && cd <dir>
nix flake init -t github:amackillop/lightning-service-provider
git init && git add -A   # right away: the flake sees only files git tracks
$EDITOR lsp.toml
nix develop              # just, nixfmt, statix, deadnix
just check
just vm
```

Commit `flake.lock` with the rest; `nix flake update lsp` moves to a newer
commit of the modules.

## Local VM

`just vm` boots the deployment under QEMU without root, on any Linux host
with Nix, with 4 cores, 8 GiB of memory and a disk of up to 40 GiB. The
console logs in as root; `lsp status` reports the services, and Ctrl-a x
quits. No port is forwarded into the VM, and SSH is off.

The disk is `$XDG_STATE_HOME/lsp-vm/node.qcow2` (`~/.local/state` when
unset) and is kept between runs. It holds the node's keys, so deleting it
loses any funds they control. `[backup]` does not cover them.

Back up the node's seed (`keys_mnemonic`) off the machine. As root, pipe
`ldk-server-export-seed-<network>` into encryption such as `age` or `gpg`.
`wallet-backend` runs no node and has none.

## A real host

Add the machine's `hardware-configuration.nix`, then a bootloader and your
SSH key in `host.nix`:

```sh
git add hardware-configuration.nix
```

`nixosConfigurations.node` (x86_64-linux) exists only once git tracks that
file. On the host:

```sh
nixos-rebuild switch --flake .#node
```

A host that runs the node does not get `vm.nix`, so no console logs in by
itself.

## Secrets

`lsp.toml` is world-readable in the Nix store. Keys such as
`passphrase_file` name files that you provide on the host, with
[sops-nix](https://github.com/Mic92/sops-nix) or by hand.
